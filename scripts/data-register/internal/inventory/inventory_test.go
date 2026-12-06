package inventory

import (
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

func TestStreams(t *testing.T) {
	root := t.TempDir()
	write(t, root, AlertRuleSources[0], `expr: nats_stream_total_messages{stream_name="EVENTS"} > 0`)
	s, err := Streams(root)
	if err != nil || s["EVENTS"] == "" {
		t.Fatalf("%v %v", s, err)
	}
	write(t, root, AlertRuleSources[0], `expr: up == 0`)
	if _, err := Streams(root); err == nil {
		t.Fatal("a rule file naming no stream must fail")
	}
}
