package collect

import (
	"fmt"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

func hopFactKey(t *testing.T, w *world, key string) value.Fact {
	t.Helper()
	fs := factsOf(run(t, w).Datasets["db.quotes"], key)
	if len(fs) != 1 {
		t.Fatalf("%s facts: %d, want 1", key, len(fs))
	}
	return fs[0]
}

func hopFact(t *testing.T, w *world) value.Fact { return hopFactKey(t, w, "hop.day") }

// hopRows answers the hop's SQL read with the counts given.
func hopRows(rows, keys, distinct int) func(string, []byte) ([]byte, error) {
	return rewrite("sql hop public.quotes", func(any) any {
		return []any{map[string]any{"hop_rows": rows, "hop_keys": keys, "hop_distinct": distinct}}
	})
}

// The healthy world: 78,802 published, 78,790 in the table, slack 372 (200
// around the day's end and 172 around its start, read separately, so a slack
// made any other way from them is wrong): they agree, and nothing is doubled.
func TestHopAgreesWithinTheEdges(t *testing.T) {
	f := hopFact(t, &world{})
	for arg, want := range map[string]string{"published": "78,802", "held": "78,790", "slack": "372", "doubled": "0"} {
		if got := value.Format(f.Args[arg]); got != want {
			t.Errorf("%s %s, want %s", arg, got, want)
		}
	}
	if !f.Args["agrees"].True() {
		t.Errorf("agrees %s, want true", value.Format(f.Args["agrees"]))
	}
	if s := f.Args["stream"]; s.State != value.Measured || s.Text != "SCHWAB_MARKET" {
		t.Errorf("stream %+v", s)
	}
}

// Both reads end at one instant, 10 minutes before the collection's pinned
// time, and the SQL window is bounded at both ends by it, not by the
// database's own now (Codex review, session 483, entry 2 #1).
func TestHopReadsOneWindow(t *testing.T) {
	w := &world{}
	run(t, w)
	q := w.asked["sql hop public.quotes"]
	if len(q) != 1 {
		t.Fatalf("hop SQL asked %d times", len(q))
	}
	end := fmt.Sprintf("to_timestamp(%d)", now.Unix()-600)
	start := fmt.Sprintf("to_timestamp(%d)", now.Unix()-600-86400)
	for _, want := range []string{
		`"time" > ` + start + ` and`,
		`"time" <= ` + end,
		`count(distinct ("symbol", "time", "time", "time", "time")) as hop_distinct`,
	} {
		if !strings.Contains(q[0], want) {
			t.Errorf("hop SQL lacks %q:\n%s", want, q[0])
		}
	}
	if strings.Contains(q[0], "now()") || strings.Contains(q[0], "interval '") {
		t.Errorf("hop SQL reads the database's now: %s", q[0])
	}
	at := now.Unix() - 600
	want := map[string]bool{
		fmt.Sprintf("[1d] @ %d)", at):          false,
		fmt.Sprintf("[2m] @ %d)", at+60):       false,
		fmt.Sprintf("[2m] @ %d)", at-86400+60): false,
	}
	for r := range w.asked {
		if !strings.HasPrefix(r, "promql ") || !strings.Contains(r, `type="quote"`) {
			continue
		}
		if strings.Contains(r, "offset") {
			t.Errorf("%s reads relative to the evaluation time", r)
		}
		for k := range want {
			if strings.Contains(r, k) {
				want[k] = true
			}
		}
	}
	for k, seen := range want {
		if !seen {
			t.Errorf("no hop read at %s", k)
		}
	}
}

// What the check is for: the table holds a thousand fewer rows of the day
// than the producer published (lost between the stream and the table), or a
// thousand more (doubled).
func TestHopFindsRowsLostBetweenStreamAndTable(t *testing.T) {
	for _, rows := range []int{77802, 79802} {
		a := hopFact(t, &world{edit: hopRows(rows, rows, rows)}).Args["agrees"]
		if !a.Known() || a.True() {
			t.Errorf("rows %d: agrees %s, want a known false", rows, value.Format(a))
		}
	}
}

// A quiet end allows almost nothing: with no message in the two minutes
// before either end, one row missing is a disagreement (entry 2 #5: a slack
// from the day's busiest minute let 372 missing quotes pass).
func TestHopQuietEdgesAllowNoDifference(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "promql ") && strings.Contains(r, "[2m] @ ") && !strings.Contains(r, "count_over_time(") {
			return vector(sample("0", "type", "quote")), nil
		}
		return hopRows(78801, 78801, 78801)(r, b)
	}}
	if a := hopFact(t, w).Args["agrees"]; !a.Known() || a.True() {
		t.Errorf("agrees %s, want a known false", value.Format(a))
	}
}

// A message written twice leaves two rows with one identity, which the
// doubled count shows even when the row count agrees (entry 2 #3).
func TestHopCountsRowsWrittenTwice(t *testing.T) {
	f := hopFact(t, &world{edit: hopRows(78790, 78790, 78700)})
	if got := value.Format(f.Args["doubled"]); got != "90" {
		t.Errorf("doubled %s, want 90", got)
	}
}

// A keyed hop compares distinct message keys, under its own fact, so it
// never reads as rows checked (entry 2 #3).
func TestHopKeyedComparesMessages(t *testing.T) {
	saved := hops["public.quotes"]
	defer func() { hops["public.quotes"] = saved }()
	// the registered movers hop, under the fake world's quote counter
	h := hops["public.movers"]
	h.kind = "quote"
	hops["public.quotes"] = h
	w := &world{edit: hopRows(300000, 78802, 300000)}
	if fs := factsOf(run(t, &world{edit: hopRows(300000, 78802, 300000)}).Datasets["db.quotes"], "hop.day"); len(fs) != 0 {
		t.Errorf("a keyed hop wrote hop.day")
	}
	f := hopFactKey(t, w, "hop.day.snapshots")
	q := w.asked["sql hop public.quotes"]
	if len(q) != 1 || !strings.Contains(q[0], `count(distinct ("index_symbol", "time")) as hop_keys`) ||
		!strings.Contains(q[0], `count(distinct ("index_symbol", "time", "symbol", "symbol", "symbol")) as hop_distinct`) {
		t.Errorf("keyed hop SQL does not count the movers key and id: %v", q)
	}
	if got := value.Format(f.Args["held"]); got != "78,802" {
		t.Errorf("held %s, want the keys", got)
	}
	if !f.Args["agrees"].True() {
		t.Errorf("agrees %s, want true", value.Format(f.Args["agrees"]))
	}
}

// A counter not scraped is not a loss: the flag is not read, never false.
func TestHopCounterNotReadIsNotALoss(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "promql ") && strings.Contains(r, `type="quote"}[1d] @ `) {
			return vector(), nil
		}
		return b, nil
	}}
	a := hopFact(t, w).Args["agrees"]
	if a.Known() {
		t.Errorf("agrees %s, want not read", value.Format(a))
	}
}

// Every column a hop's read names is a column: the fake world does not
// parse SQL, so an empty name ("") reached the cluster once (session 483).
func TestHopsNameEveryColumn(t *testing.T) {
	for target, h := range hops {
		cols := append(h.key[:], h.id[:]...)
		for i, c := range cols {
			if c == "" {
				t.Errorf("%s: column %d is empty", target, i)
			}
		}
		if h.stream == "" || h.kind == "" {
			t.Errorf("%s: stream %q kind %q", target, h.stream, h.kind)
		}
	}
}

// A scrape gap at an end leaves a batch published there in neither the day
// nor the edge count, so when any series of the day is missing from any of
// the four minutes around the ends, the verdict is not read, never true
// (entries 16 #1, 23 #1, 25 #1): here two series over the day and only one in
// that minute, the other still healthy.
func TestHopScrapeGapAtAnEndIsNotAVerdict(t *testing.T) {
	for _, off := range []int64{0, -600, -600 + 60, -600 - 86400, -600 - 86400 + 60} {
		at := fmt.Sprintf("[1m] @ %d)", now.Unix()+off)
		w := &world{edit: func(r string, b []byte) ([]byte, error) {
			if strings.HasPrefix(r, "promql ") && strings.Contains(r, "count_over_time(") {
				if strings.Contains(r, at) {
					return vector(sample("1", "type", "quote")), nil
				}
				return vector(sample("2", "type", "quote")), nil
			}
			return b, nil
		}}
		f := hopFact(t, w)
		if off == 0 { // no minute the hop asks for: both series are in all of them
			if !f.Args["covered"].True() || !f.Args["agrees"].Known() {
				t.Fatalf("two series whole over the day: %+v", f)
			}
			continue
		}
		if c := f.Args["covered"]; !c.Known() || c.True() {
			t.Errorf("%s: covered %s, want a known false", at, value.Format(c))
		}
		if a := f.Args["agrees"]; a.Known() {
			t.Errorf("%s: agrees %s, want not read", at, value.Format(a))
		}
	}
}
