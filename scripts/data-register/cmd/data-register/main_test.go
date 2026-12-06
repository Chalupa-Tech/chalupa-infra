package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/inventory"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/measure"
)

func TestVanished(t *testing.T) {
	old := &measure.Measured{Streams: []measure.Stream{{Name: "A"}, {Name: "B"}},
		Relations: []measure.Relation{{Name: "public.x"}, {Name: "public.y"}}}
	cur := &measure.Measured{Streams: []measure.Stream{{Name: "A"}}, Relations: []measure.Relation{{Name: "public.x"}}}
	if got, want := vanished(old, cur, nil), []string{"stream B", "relation public.y"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	if got := vanished(old, cur, []string{"B", "public.y"}); len(got) != 0 {
		t.Fatalf("retired names still reported: %v", got)
	}
}

func TestRetireMustNameSomething(t *testing.T) {
	old := &measure.Measured{Streams: []measure.Stream{{Name: "A"}}, Relations: []measure.Relation{{Name: "public.x"}}}
	if err := unknownRetired(old, []string{"A", "public.x"}); err != nil {
		t.Fatal(err)
	}
	if err := unknownRetired(old, []string{"A", "tpyo"}); err == nil || !strings.Contains(err.Error(), "tpyo") {
		t.Fatalf("got %v", err)
	}
}

func TestMeasuredProblemsListsErrorsAndWarnings(t *testing.T) {
	m := &measure.Measured{Warnings: []string{"w1"}, Datasets: map[string]*measure.Dataset{
		"b": {Errors: []string{"e2"}}, "a": {Errors: []string{"e1"}}, "c": {}, "d": nil}}
	want := []string{"dataset a: e1", "dataset b: e2", "warning: w1"}
	if got := measuredProblems(m); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v", got)
	}
	if got := measuredProblems(&measure.Measured{}); len(got) != 0 {
		t.Fatalf("clean run has problems: %v", got)
	}
}

// root writes a minimal repository whose only contract-less state is a
// measured.json with the given Measured.
func root(t *testing.T, m *measure.Measured) string {
	t.Helper()
	r := t.TempDir()
	put := func(rel, body string) {
		p := filepath.Join(r, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	put(inventory.CatalogFile, `{"source":"s","timescaledb":"x","relations":[{"name":"public.x","kind":"table"}]}`)
	for _, f := range inventory.AlertRuleSources {
		put(f, `expr: x{stream_name="A"}`)
	}
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	put("data-contracts/measured.json", string(b))
	return r
}

func TestBuildFlagsRecordedErrorsUnlessAllowed(t *testing.T) {
	m := &measure.Measured{Streams: []measure.Stream{{Name: "A"}}, Relations: []measure.Relation{{Name: "public.x"}},
		Warnings: []string{"volumes: not collected"}, Datasets: map[string]*measure.Dataset{"a": {Errors: []string{"boom"}}}}
	s, err := build(root(t, m))
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(s.problems, "\n"); !strings.Contains(got, "dataset a: boom") || !strings.Contains(got, "volumes: not collected") {
		t.Fatalf("problems %q", got)
	}
	m.AllowedErrors = true
	s, err = build(root(t, m))
	if err != nil {
		t.Fatal(err)
	}
	if len(s.problems) != 0 {
		t.Fatalf("allowed errors still problems: %v", s.problems)
	}
}

func TestReportFailsOnProblems(t *testing.T) {
	m := &measure.Measured{Datasets: map[string]*measure.Dataset{}} // no streams: a problem
	r := root(t, m)
	if err := writeReport(r); err == nil {
		t.Fatal("report exited zero with problems")
	}
	if _, err := os.Stat(filepath.Join(r, "data-contracts", "REPORT.md")); err != nil {
		t.Fatalf("REPORT.md not written before failing: %v", err)
	}
}
