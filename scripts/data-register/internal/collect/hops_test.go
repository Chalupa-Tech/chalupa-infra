package collect

import (
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

func hopFact(t *testing.T, w *world) value.Fact {
	t.Helper()
	fs := factsOf(run(t, w).Datasets["db.quotes"], "hop.day")
	if len(fs) != 1 {
		t.Fatalf("hop.day facts: %d, want 1", len(fs))
	}
	return fs[0]
}

// The healthy world: 78,802 published, 78,790 in the table, slack 372 (two
// minutes at 186 a minute): they agree.
func TestHopAgreesWithinTwoBusyMinutes(t *testing.T) {
	f := hopFact(t, &world{})
	if got := value.Format(f.Args["published"]); got != "78,802" {
		t.Errorf("published %s", got)
	}
	if got := value.Format(f.Args["slack"]); got != "372" {
		t.Errorf("slack %s", got)
	}
	if !f.Args["agrees"].True() {
		t.Errorf("agrees %s, want true", value.Format(f.Args["agrees"]))
	}
	if s := f.Args["stream"]; s.State != value.Measured || s.Text != "SCHWAB_MARKET" {
		t.Errorf("stream %+v", s)
	}
}

// What the check is for: the table holds a thousand fewer rows of the day
// than the producer published (lost between the stream and the table).
func TestHopFindsRowsLostBetweenStreamAndTable(t *testing.T) {
	w := &world{edit: rewrite("sql hop public.quotes", func(v any) any {
		return []any{map[string]any{"hop": 77802}}
	})}
	f := hopFact(t, w)
	a := f.Args["agrees"]
	if !a.Known() || a.True() {
		t.Errorf("agrees %s, want a known false", value.Format(a))
	}
	// and as many more rows than published (doubled) is found the same way
	w = &world{edit: rewrite("sql hop public.quotes", func(v any) any {
		return []any{map[string]any{"hop": 79802}}
	})}
	if a := hopFact(t, w).Args["agrees"]; !a.Known() || a.True() {
		t.Errorf("doubled: agrees %s, want a known false", value.Format(a))
	}
}

// A counter not scraped is not a loss: the flag is not read, never false.
func TestHopCounterNotReadIsNotALoss(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if r == `promql round(sum by (type) (increase(schwab_feed_nats_publishes_total{namespace="schwab-ddowell",type="quote"}[1d] offset 10m)))` {
			return vector(), nil
		}
		return b, nil
	}}
	a := hopFact(t, w).Args["agrees"]
	if a.Known() {
		t.Errorf("agrees %s, want not read", value.Format(a))
	}
}
