package collect

import (
	"fmt"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// A hop is one stream-to-table step whose messages the producer counts as it
// publishes them, and where each message is one row, or one distinct key, in
// the table (data-estate phase 2, session 483). The check compares the
// producer's counter over a day with what the table holds of that day.
//
// The counter is read at VictoriaMetrics' scrapes, every 30 s, and the table
// at the second, so the two may differ by what a minute at each end of the
// day carries; the slack is two minutes at the day's busiest minute, read
// from the same counter. A difference past that is messages lost or doubled
// between the producer and the table. Session 483 counted each of these hops
// message by message against the stream and found them equal, and the
// counters equal to the table over the day to 2026-12-15 18:00 UTC.
//
// The day ends 10 minutes before the collection, so a message published in
// the last minutes and not yet written is not counted as lost.
type hop struct {
	stream string // the stream the messages cross; a contract declares it
	kind   string // the counter's type label
	// key is what one message is in the table: none when one message is one
	// row, else the two columns of the distinct key one message writes under.
	key []string
}

// hops is keyed by the table a contract measures.
var hops = map[string]hop{
	"public.quotes":            {stream: "SCHWAB_MARKET", kind: "quote"},
	"public.account_snapshots": {stream: "SCHWAB_MARKET", kind: "account"},
	"public.movers":            {stream: "SCHWAB_MARKET", kind: "movers", key: []string{"index_symbol", "time"}},
	"public.option_snapshots":  {stream: "SCHWAB_MARKET", kind: "options", key: []string{"symbol", "snapshot_at"}},
}

const hopNamespace = "schwab-ddowell"

// hopQueries are the PromQL reads of a hop: the messages of the day, and
// the most published in any one minute of it. Both are rounded, since a
// count is read only as a whole number.
func hopQueries(h hop) (day, busiest string) {
	sel := fmt.Sprintf(`schwab_feed_nats_publishes_total{namespace=%q,type=%q}`, hopNamespace, h.kind)
	day = fmt.Sprintf(`round(sum by (type) (increase(%s[1d] offset 10m)))`, sel)
	busiest = fmt.Sprintf(`round(max by (type) (max_over_time((sum by (type) (increase(%s[1m])))[1d:1m] offset 10m)))`, sel)
	return day, busiest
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
	qDay, qBusy := hopQueries(h)
	v, _ := c.src.PromQL("promql:hop-day", c.Cfg.VMBase, qDay)
	published := v.ScalarOf(value.Count, want)
	b, _ := c.src.PromQL("promql:hop-busiest", c.Cfg.VMBase, qBusy)
	busiest := b.ScalarOf(value.Count, want)

	rows := value.Unread(value.Count, value.ReadFailed)
	t, col := source.QuoteIdent(ms.Target), source.QuoteIdent(ms.TimeColumn)
	var res *source.Doc
	if len(h.key) == 0 {
		res, _ = c.src.Query("sql:hop", c.Cfg.DB, g, fmt.Sprintf(
			`select count(*) as hop from %[1]s where %[2]s > now() - interval '1 day 10 minutes' and %[2]s <= now() - interval '10 minutes'`,
			t, col))
	} else {
		res, _ = c.src.Query("sql:hop", c.Cfg.DB, g, fmt.Sprintf(
			`select count(distinct (%[3]s, %[4]s)) as hop from %[1]s where %[2]s > now() - interval '1 day 10 minutes' and %[2]s <= now() - interval '10 minutes'`,
			t, col, source.QuoteIdent(h.key[0]), source.QuoteIdent(h.key[1])))
	}
	if res != nil {
		if row, ok := res.One(); ok {
			rows = row.Num("hop", value.Count)
		}
	}
	slack := value.Scale(value.Count, busiest, 2)
	diff := value.Minus(value.Count, published, rows)
	agrees := value.And(
		value.AtLeast(value.Minus(value.Count, slack, diff), 0),
		value.AtLeast(value.Sum(value.Count, slack, diff), 0))
	d.Facts = append(d.Facts, value.F("hop.day",
		"stream", c.names.N(value.NStream, h.stream, ""),
		"published", published, "rows", rows, "slack", slack, "agrees", agrees))
}
