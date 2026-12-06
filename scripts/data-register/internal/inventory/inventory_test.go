package inventory

import (
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func write(t *testing.T, root, rel, body string) {
	t.Helper()
	p := filepath.Join(root, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestLoadCatalog(t *testing.T) {
	root := t.TempDir()
	write(t, root, CatalogFile, `{"source": "x", "timescaledb": "2.19.3",
	  "relations": [{"name": "public.quotes", "kind": "hypertable"}, {"name": "remote.ledger", "kind": "foreign"}],
	  "policies": [{"table": "public.quotes", "policy": "compression", "interval": "7 days", "scheduled": true},
	               {"table": "public.orders", "policy": "retention", "interval": "1 year", "scheduled": false}]}`)
	c, err := LoadCatalog(root)
	if err != nil {
		t.Fatal(err)
	}
	ps := c.ScheduledPolicies()
	if len(ps) != 1 || ps[0].Table != "public.quotes" || ps[0].Interval != "7 days" {
		t.Fatalf("a paused policy is not declared: %+v", ps)
	}
	for name, body := range map[string]string{
		"empty":         `{"relations": []}`,
		"unknown field": `{"relations": [{"name": "public.a", "kind": "table"}], "extra": 1}`,
		"bad kind":      `{"relations": [{"name": "public.a", "kind": "sequence"}]}`,
		"bad policy":    `{"relations": [{"name": "public.a", "kind": "table"}], "policies": [{"table": "public.a", "policy": "reorder"}]}`,
	} {
		write(t, root, CatalogFile, body)
		if _, err := LoadCatalog(root); err == nil {
			t.Errorf("%s: loaded", name)
		}
	}
	if _, err := LoadCatalog(t.TempDir()); err == nil || !strings.Contains(err.Error(), "OUT=") {
		t.Errorf("a missing catalog must fail and say how to make it: %v", err)
	}
}

func rules(exprs ...string) string {
	s := "apiVersion: operator.victoriametrics.com/v1beta1\nkind: VMRule\nspec:\n  groups:\n    - name: g\n      rules:\n"
	for i, e := range exprs {
		s += "        - alert: A" + string(rune('a'+i)) + "\n          expr: |\n            " + e + "\n" +
			"          annotations:\n            summary: \"on {{ \"{{\" }} $labels.stream_name {{ \"}}\" }}\"\n"
	}
	return s
}

func TestStreams(t *testing.T) {
	root := t.TempDir()
	write(t, root, AlertRuleSources[0], rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`))
	s, err := Streams(root)
	if err != nil || s["EVENTS"] == "" {
		t.Fatalf("%v %v", s, err)
	}
	write(t, root, AlertRuleSources[0], rules(`up == 0`))
	if _, err := Streams(root); err == nil {
		t.Fatal("a rule file naming no stream must fail")
	}
}

// Acceptance case 7: a stream named only in a regular-expression matcher is
// a stream the alert rules name; phase 1's pattern took only stream_name="X"
// and missed it. A matcher whose streams cannot be listed is an error.
func TestStreamsRegexMatcher(t *testing.T) {
	root := t.TempDir()
	write(t, root, AlertRuleSources[0], rules(
		`nats_stream_total_messages{stream_name="EVENTS"} > 0`,
		`max by (stream_name) (nats_consumer_num_pending{stream_name=~"SCHWAB_MARKET|HIDDEN"}) > 10`,
		`absent(nats_stream_total_messages{stream_name!="OTHER"})`))
	s, err := Streams(root)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"EVENTS", "SCHWAB_MARKET", "HIDDEN", "OTHER"} {
		if s[want] == "" {
			t.Errorf("stream %s not found: %v", want, s)
		}
	}
	write(t, root, AlertRuleSources[0], rules(`nats_stream_total_messages{stream_name=~"SCHWAB_.*"} > 0`))
	if _, err := Streams(root); err == nil || !strings.Contains(err.Error(), "cannot be listed") {
		t.Fatalf("an unlistable matcher must fail: %v", err)
	}
	write(t, root, AlertRuleSources[0], rules(`nats_stream_total_messages{stream_name="A"`))
	if _, err := Streams(root); err == nil {
		t.Fatal("an expression that does not parse must fail")
	}
}

func TestStreamsInTheRepository(t *testing.T) {
	s, err := Streams("../../../..")
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"EVENTS", "SCHWAB_MARKET", "SCHWAB_TOKENS"} {
		if s[want] == "" {
			t.Errorf("stream %s not found in the alert rules: %v", want, s)
		}
	}
}

func TestLoadNames(t *testing.T) {
	n, err := LoadNames("../../../..")
	if err != nil {
		t.Fatal(err)
	}
	for _, k := range value.SiteKinds {
		if len(n[k]) == 0 {
			t.Errorf("no %s names", k)
		}
	}
	if !n[value.NVolume]["schwab-ddowell/timescaledb-1"] {
		t.Error("the database volume is not declared")
	}
}
