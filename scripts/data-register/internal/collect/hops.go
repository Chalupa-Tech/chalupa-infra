package collect

import (
	"fmt"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// A hop is one stream-to-table step whose messages the producer counts as it
// publishes them, one count a message (data-estate phase 2, session 483). The
// check compares the producer's counter over a day with what the table holds
// of the same day: both end at one instant, 10 minutes before the
// collection's pinned time, so a message published in the last minutes and
// not yet written is not counted as lost. The PromQL reads name that instant
// with the @ modifier, so VictoriaMetrics' own adjustment of a recent
// evaluation time cannot move them, and the SQL names it as a timestamp.
//
// The counter is read at VictoriaMetrics' scrapes, every 30 s, so each end
// of its day sits up to a scrape before the table's, and a row's time is the
// message's envelope time, set just before it is published. The slack is what
// the producer published in the two minutes around each end (one before, one
// after), read as two separate counts, so it covers the unscraped tail and a
// quiet end allows almost nothing. A scrape gap at an end would leave a
// batch published there in neither the day nor the edge count, so the
// verdict is given only when every producer series the day holds has a
// sample in the minute before each end and in the minute after it, so the
// scrapes bracket the cutoff and any unscraped tail falls in the slack; it is
// not read otherwise (entries 16 #1, 23 #1, 25 #1). Series are counted, not
// samples, so one healthy series cannot stand in for another; a day with a
// rollout (a series that starts or ends inside it) is therefore not read. A
// difference past the slack is messages lost or
// doubled between the producer and the table; the count of rows written twice
// under one identity is reported beside it.
//
// option_snapshots is not a hop: the counter counts an option chain's parts
// (go-schwab-feed internal/feed/publisher.go sendOption) and the table keeps
// no part number, so the two sides have no unit in common (Codex review,
// session 483, entry 10 #1).
//
// What the check cannot see: a loss of up to twice the slack, since a batch
// after the counter's last scrape before the end is in the slack, not the day;
// a loss and a doubling of equal size cancel in
// the count (the doubled count shows the second where the table has no
// unique key); a producer pod that publishes and exits between two scrapes
// is not in the counter, which shows as more rows than published, a
// disagreement, unless its messages were also lost; and a keyed hop (one
// message, several rows) counts messages present, not rows missing from a
// message. Session 483 counted each hop against the stream (per symbol and
// day for quotes, per index and time for movers, per time for accounts) and
// found them equal, and the counters equal to the table over the day to
// 2026-12-15 18:00 UTC.
type hop struct {
	stream string // the stream the messages cross; a contract declares it
	kind   string // the counter's type label
	// keyed is a hop whose message is several rows, all under key; the
	// count compared is then of distinct keys, and the fact says so. Every
	// hop names a key, since the read counts it either way: for one that is
	// not keyed, the first two columns of its row's id.
	keyed bool
	key   [2]string
	// id is the columns that identify one row, a column repeated to fill
	// the five: two rows with one id are one message written twice.
	id [5]string
}

// hops is keyed by the table a contract measures.
var hops = map[string]hop{
	"public.quotes": {stream: "SCHWAB_MARKET", kind: "quote",
		key: [2]string{"symbol", "time"},
		id:  [5]string{"symbol", "time", "time", "time", "time"}},
	"public.account_snapshots": {stream: "SCHWAB_MARKET", kind: "account",
		key: [2]string{"source", "time"},
		id:  [5]string{"source", "time", "time", "time", "time"}},
	"public.movers": {stream: "SCHWAB_MARKET", kind: "movers", keyed: true,
		key: [2]string{"index_symbol", "time"},
		id:  [5]string{"index_symbol", "time", "symbol", "symbol", "symbol"}},
}

const (
	hopNamespace = "schwab-ddowell"
	hopEndAgo    = 600 // seconds before the collection the day ends
)

// hopQueries are the PromQL reads of a hop for the day ending at end (Unix
// seconds): the messages of the day, those of the two minutes around each
// end of it, the producer series the day holds, and the series with a sample
// in the minute before and after each end, and those whose process ran from
// the day's start; each is read at its own fixed instant. All are rounded, since a count is read only as a whole number.
func hopQueries(h hop, end int64) (day, endEdge, startEdge, daySeries string, series [5]string) {
	sel := fmt.Sprintf(`schwab_feed_nats_publishes_total{namespace=%q,type=%q}`, hopNamespace, h.kind)
	start := end - 86400
	day = fmt.Sprintf(`round(sum by (type) (increase(%s[1d] @ %d)))`, sel, end)
	endEdge = fmt.Sprintf(`round(sum by (type) (increase(%s[2m] @ %d)))`, sel, end+60)
	startEdge = fmt.Sprintf(`round(sum by (type) (increase(%s[2m] @ %d)))`, sel, start+60)
	daySeries = fmt.Sprintf(`count by (type) (count_over_time(%s[1d] @ %d))`, sel, end)
	for i, at := range [4]int64{end, end + 60, start, start + 60} {
		// of the day's own series: one that began after it does not stand
		// in for one that is missing
		series[i] = fmt.Sprintf(`count by (type) (count_over_time(%s[1d] @ %d) and count_over_time(%s[1m] @ %d))`, sel, end, sel, at)
	}
	// a counter that began again inside the day has lost what it counted
	// after its last scrape: the producer's process is as old as the day
	series[4] = fmt.Sprintf(`count by (type) (count_over_time(%s[1d] @ %d) and on (job, instance, namespace, pod, container) process_start_time_seconds{namespace=%q} @ %d <= %d)`, sel, end, hopNamespace, end, start)
	return day, endEdge, startEdge, daySeries, series
}

// hop appends the hop fact of a table that has one; g guards the table's
// time column.
func (c *Collector) hop(d *snapshot.Dataset, k *contract.Contract, g *source.Guard) {
	ms := k.Measure()
	h, ok := hops[ms.Target]
	if !ok {
		return
	}
	want := map[string]string{"type": h.kind}
	end := c.src.At - hopEndAgo
	qDay, qEnd, qStart, qDaySeries, qSeries := hopQueries(h, end)
	v, _ := c.promQL("promql:hop-day", qDay)
	published := v.ScalarOf(value.Count, want)
	e1, _ := c.promQL("promql:hop-end-edge", qEnd)
	e0, _ := c.promQL("promql:hop-start-edge", qStart)
	slack := value.Sum(value.Count, e1.ScalarOf(value.Count, want), e0.ScalarOf(value.Count, want))
	ds, _ := c.promQL("promql:hop-day-series", qDaySeries)
	all := ds.ScalarOf(value.Count, want)
	brackets := []value.Value{value.AtLeast(all, 1)}
	for _, q := range qSeries {
		n, _ := c.promQL("promql:hop-series", q)
		// every series of the day is in it: as many, no fewer
		brackets = append(brackets, value.AtLeast(value.Minus(value.Count, n.ScalarOf(value.Count, want), all), 0))
	}
	covered := value.And(brackets...)

	rows := value.Unread(value.Count, value.ReadFailed)
	keys, distinct := rows, rows
	q := source.QuoteIdent
	res, _ := c.src.Query("sql:hop", c.Cfg.DB, g, fmt.Sprintf(
		`select count(*) as hop_rows, count(distinct (%[3]s, %[4]s)) as hop_keys, count(distinct (%[5]s, %[6]s, %[7]s, %[8]s, %[9]s)) as hop_distinct from %[1]s where %[2]s > to_timestamp(%[11]d) and %[2]s <= to_timestamp(%[10]d)`,
		q(ms.Target), q(ms.TimeColumn), q(h.key[0]), q(h.key[1]),
		q(h.id[0]), q(h.id[1]), q(h.id[2]), q(h.id[3]), q(h.id[4]), end, end-86400))
	if res != nil {
		if row, ok := res.One(); ok {
			rows = row.Num("hop_rows", value.Count)
			keys = row.Num("hop_keys", value.Count)
			distinct = row.Num("hop_distinct", value.Count)
		}
	}
	held, key := rows, value.Key("hop.day")
	if h.keyed {
		held, key = keys, "hop.day.snapshots"
	}
	// of a day not covered the counter has a part, which is no day's number
	part := value.Unread(value.Count, value.Partial)
	published, slack = value.When(covered, published, part), value.When(covered, slack, part)
	diff := value.Minus(value.Count, published, held)
	agrees := value.When(covered, value.And(
		value.AtLeast(value.Minus(value.Count, slack, diff), 0),
		value.AtLeast(value.Sum(value.Count, slack, diff), 0)),
		value.Unread(value.Flag, value.NoSample))
	d.Facts = append(d.Facts, value.F(key,
		"stream", c.names.N(value.NStream, h.stream, ""),
		"published", published, "held", held, "slack", slack, "covered", covered, "agrees", agrees,
		"doubled", value.Minus(value.Count, rows, distinct)))
}
