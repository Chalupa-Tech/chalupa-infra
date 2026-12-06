package report

import (
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/measure"
)

func ctr(id, store, name string, readers any, signal, alert string) *contract.Contract {
	return &contract.Contract{ID: id, Name: name, Path: "data-contracts/" + store + "/" + name + ".yaml",
		Description: map[string]string{"purpose": "p"},
		SLA:         []map[string]any{{"property": "retention", "value": "unlimited"}},
		Custom: []contract.Prop{
			{Property: "replaceability", Value: "irreplaceable"},
			{Property: "readers", Value: readers},
			{Property: "lossSignal", Value: map[string]any{"signal": signal, "alert": alert}},
		}}
}

func TestRenderLists(t *testing.T) {
	f := func(v float64) *float64 { return &v }
	in := Input{
		Contracts: []*contract.Contract{
			ctr("a", "timescaledb", "lonely", "none", "none", "none"),
			ctr("b", "nats", "full", []any{"x"}, "bytes metric", "none"),
			ctr("c", "timescaledb", "watched", []any{"x", "y"}, "a counter", "AnAlert"),
		},
		Measured: &measure.Measured{CollectedAt: "2026-12-05T12:00:00Z",
			Datasets: map[string]*measure.Dataset{"b": {AtLimit: true, DaysToLimit: f(0), Limit: "stream max_bytes"}},
			Jobs:     []measure.Job{{Proc: "policy_compression", Hypertable: "public.quotes", Config: `{"compress_after":"7 days"}`}}},
		Declared: []Declared{
			{Table: "public.quotes", Policy: "retention", Interval: "30 days", File: "init.sql"},
			{Table: "public.quotes", Policy: "compression", Interval: "7 days", File: "init.sql"},
		},
	}
	out := Render(in)
	section := func(h string) string {
		i := strings.Index(out, "## "+h)
		if i < 0 {
			t.Fatalf("no section %q", h)
		}
		rest := out[i+3:]
		if j := strings.Index(rest, "\n## "); j >= 0 {
			rest = rest[:j]
		}
		return rest
	}
	if s := section("No reader"); !strings.Contains(s, "lonely") || strings.Contains(s, "watched") {
		t.Errorf("No reader:\n%s", s)
	}
	if s := section("No loss signal"); !strings.Contains(s, "lonely") || strings.Contains(s, "full") {
		t.Errorf("No loss signal:\n%s", s)
	}
	if s := section("A loss signal no alert reads"); !strings.Contains(s, "full") || strings.Contains(s, "watched") {
		t.Errorf("unalerted:\n%s", s)
	}
	if s := section("A cap within"); !strings.Contains(s, "full") || !strings.Contains(s, "at the cap now") {
		t.Errorf("cap:\n%s", s)
	}
	if s := section("Declared policy not live"); !strings.Contains(s, "retention 30 days") || strings.Contains(s, "compression 7 days") {
		t.Errorf("drift:\n%s", s)
	}
	if Render(in) != out {
		t.Fatal("render is not deterministic")
	}
	// The nats store sorts before timescaledb in the summary.
	if strings.Index(out, "[full]") > strings.Index(out, "[lonely]") {
		t.Error("store order")
	}
}

func TestCellEscapesPipes(t *testing.T) {
	if got := cell("a | b\n c"); got != `a \| b c` {
		t.Fatalf("cell = %q", got)
	}
}

func TestDriftComparesIntervals(t *testing.T) {
	jobs := []measure.Job{{Proc: "policy_retention", Hypertable: "public.orders", Config: `{"drop_after":"1 day"}`},
		{Proc: "policy_retention", Hypertable: "public.quotes", Config: `{"drop_after":"30 days"}`}}
	got := Drift([]Declared{{Table: "public.orders", Policy: "retention", Interval: "1 year", File: "f.sql"},
		{Table: "public.quotes", Policy: "retention", Interval: "30 days", File: "f.sql"}}, jobs)
	if len(got) != 1 || !strings.Contains(got[0], "public.orders") || !strings.Contains(got[0], "live job has 1 day") {
		t.Fatalf("drift %v", got)
	}
	for _, c := range []struct {
		a, b string
		same bool
	}{
		{"1 y", "1 year", true}, {"90 d", "90 days", true}, {"14d", "14 days", true}, {"1 y", "1 day", false},
		{"x", "x", false}, {"30 days", "1 month", false}, {"7 days 12 hours", "7 days", false},
		{labelInterval("7 days (from 004.sql)"), "7 days", true}, {"7 days", "7 days -23:00:00", false},
		{"7 days trailing words", "7 days", false}, {"-1 day", "-24:00:00", false}, {"1 day -01:00:00", "1 day -01:00:00", true}, {"00:05:00", "5 minutes", true}, {"1 day", "24 hours", false},
	} {
		if got := sameInterval(c.a, c.b); got != c.same {
			t.Errorf("sameInterval(%q, %q) = %v", c.a, c.b, got)
		}
	}
}

func TestPolicyLabelDrift(t *testing.T) {
	c := &contract.Contract{ID: "x", Custom: []contract.Prop{
		{Property: "measure", Value: map[string]any{"kind": "hypertable", "target": "public.e", "timeColumn": "t"}},
		{Property: "policy", Value: map[string]any{"retention": "none",
			"compression": map[string]any{"declared": "7 days", "live": "7 days"}}}}}
	jobs := []measure.Job{{Proc: "policy_compression", Hypertable: "public.e", Config: `{"compress_after":"7 days"}`}}
	if got := PolicyLabelDrift([]*contract.Contract{c}, jobs); len(got) != 0 {
		t.Fatalf("matching job flagged: %v", got)
	}
	jobs[0].Paused = "not scheduled"
	if got := PolicyLabelDrift([]*contract.Contract{c}, jobs); len(got) != 1 || !strings.Contains(got[0], "no active job") {
		t.Fatalf("paused job not flagged: %v", got)
	}
	if got := PolicyLabelDrift([]*contract.Contract{c}, nil); len(got) != 1 {
		t.Fatalf("missing job not flagged: %v", got)
	}
}

func TestUnknownAlertIsNotAlerted(t *testing.T) {
	c := ctr("u", "nats", "unsure", []any{"x"}, "a counter", "unknown: not looked at")
	if got := lossCell(c); got != "alert unknown" {
		t.Fatalf("lossCell = %q", got)
	}
	out := Render(Input{Contracts: []*contract.Contract{c}, Measured: &measure.Measured{}})
	i := strings.Index(out, "## A loss signal no alert reads")
	j := strings.Index(out[i+3:], "## ")
	if !strings.Contains(out[i:i+3+j], "unsure") {
		t.Fatalf("an unknown alert must be listed as possibly unread:\n%s", out[i:i+3+j])
	}
}

func TestClaimsAndMeasurementsApart(t *testing.T) {
	c := ctr("a", "timescaledb", "t", []any{"x"}, "s", "A")
	out := Render(Input{Contracts: []*contract.Contract{c}, Measured: &measure.Measured{
		Datasets: map[string]*measure.Dataset{"a": {Details: []string{"d1"}}}}})
	ci, mi := strings.Index(out, "**Contract claims**"), strings.Index(out, "**Measured**")
	if ci < 0 || mi < ci {
		t.Fatal("per-dataset claims must come before, and apart from, measurements")
	}
	if r := strings.Index(out, "| Readers |"); r < ci || r > mi {
		t.Fatal("readers is a claim")
	}
	if d := strings.Index(out, "| Detail | d1 |"); d < mi {
		t.Fatal("a detail is a measurement")
	}
	if !strings.Contains(out, "Readers (claimed)") || !strings.Contains(out, "Loss signal (claimed)") {
		t.Fatal("summary columns from the contract must say claimed")
	}
}

func TestNotReadIsSaid(t *testing.T) {
	m := &measure.Measured{AllowedErrors: true, VolumesNotRead: true, NodesNotRead: true,
		Volumes:  []measure.Volume{{Namespace: "n", Name: "v", CapacityUnknown: true}},
		Nodes:    []measure.Node{{Name: "a", NotRead: []string{"root filesystem"}}},
		Database: &measure.Database{Name: "market", NotRead: true}}
	out := Render(Input{Measured: m})
	for _, want := range []string{"-allow-errors", "PersistentVolumeClaim list could not be read", "node list could not be read",
		"| unknown |", "not read: root filesystem", "size not read"} {
		if !strings.Contains(out, want) {
			t.Errorf("report does not say %q", want)
		}
	}
}

func TestPartlyAlertedLossSignal(t *testing.T) {
	c := ctr("p", "timescaledb", "partial", []any{"x"}, "a counter by reason", "none for a and b; AnAlert covers c only")
	out := Render(Input{Contracts: []*contract.Contract{c}, Measured: &measure.Measured{}})
	if !strings.Contains(out, "alerts, as the contract records them: none for a and b; AnAlert covers c only") {
		t.Fatal("a partly alerted signal must say which reasons no alert reads")
	}
}
