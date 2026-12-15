package collect

import (
	"fmt"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// A hop is one stream-to-table step whose messages the producer counts as it
// publishes them (data-estate phase 2, session 483). The check compares the
// producer's counter over a day with what the table holds of the same day:
// both reads end 10 minutes before the collection's pinned time, so a
// message published in the last minutes and not yet written is not counted
// as lost, and both use that one instant, not each read's own now.
//
// The counter is read at VictoriaMetrics' scrapes, every 30 s, so each end
// of its day can sit up to a scrape before the table's, and a row's time is
// the message's envelope time, set as it is published. The slack is what
// the producer published in the two minutes before each end, read from the
// same counter, so a quiet end allows almost nothing. A difference past it
// is messages lost or doubled between the producer and the table; the count
// of rows written twice under one identity is reported beside it.
//
// What the check cannot see: a loss and a doubling of equal size cancel in
// the count (the doubled count shows the second where the table has no
// unique key); a producer pod that publishes and exits between two scrapes
// is not in the counter, which shows as more rows than published, a
// disagreement, unless its messages were also lost; and a keyed hop (one
// message, several rows) counts messages present, not rows missing from a
// message. Session 483 counted each hop message by message against the
// stream and found them equal, and the counters equal to the table over the
// day to 2026-12-15 18:00 UTC.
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
	"public.option_snapshots": {stream: "SCHWAB_MARKET", kind: "options", keyed: true,
		key: [2]string{"symbol", "snapshot_at"},
		id:  [5]string{"symbol", "snapshot_at", "expiry", "strike", "type"}},
}

const (
	hopNamespace = "schwab-ddowell"
	hopEndAgo    = 600 // seconds before the collection the day ends
)

// hopQueries are the PromQL reads of a hop, both evaluated at the
// collection's pinned time: the messages of the day, and those of the two
// minutes before each end of it. Both are rounded, since a count is read
// only as a whole number.
func hopQueries(h hop) (day, edges string) {
	sel := fmt.Sprintf(`schwab_feed_nats_publishes_total{namespace=%q,type=%q}`, hopNamespace, h.kind)
	day = fmt.Sprintf(`round(sum by (type) (increase(%s[1d] offset 10m)))`, sel)
	edges = fmt.Sprintf(`round(sum by (type) (increase(%[1]s[2m] offset 10m)) + sum by (type) (increase(%[1]s[2m] offset 1d10m)))`, sel)
	return day, edges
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
	qDay, qEdges := hopQueries(h)
	v, _ := c.src.PromQL("promql:hop-day", c.Cfg.VMBase, qDay)
	published := v.ScalarOf(value.Count, want)
	e, _ := c.src.PromQL("promql:hop-edges", c.Cfg.VMBase, qEdges)
	slack := e.ScalarOf(value.Count, want)

	rows := value.Unread(value.Count, value.ReadFailed)
	keys, distinct := rows, rows
	q := source.QuoteIdent
	end := c.src.At - hopEndAgo
	res, _ := c.src.Query("sql:hop", c.Cfg.DB, g, fmt.Sprintf(
		`select count(*) as hop_rows, count(distinct (%[3]s, %[4]s)) as hop_keys, count(distinct (%[5]s, %[6]s, %[7]s, %[8]s, %[9]s)) as hop_distinct from %[1]s where %[2]s > to_timestamp(%[10]d) - interval '1 day' and %[2]s <= to_timestamp(%[10]d)`,
		q(ms.Target), q(ms.TimeColumn), q(h.key[0]), q(h.key[1]),
		q(h.id[0]), q(h.id[1]), q(h.id[2]), q(h.id[3]), q(h.id[4]), end))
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
	diff := value.Minus(value.Count, published, held)
	agrees := value.And(
		value.AtLeast(value.Minus(value.Count, slack, diff), 0),
		value.AtLeast(value.Sum(value.Count, slack, diff), 0))
	d.Facts = append(d.Facts, value.F(key,
		"stream", c.names.N(value.NStream, h.stream, ""),
		"published", published, "held", held, "slack", slack, "agrees", agrees,
		"doubled", value.Minus(value.Count, rows, distinct)))
}
