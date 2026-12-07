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
	  "policies": [{"table": "public.quotes", "policy": "compression", "setting": "compress_after", "interval": "7 days", "seconds": 604800.5, "scheduled": true},
	               {"table": "public.orders", "policy": "retention", "setting": "drop_created_before", "interval": "1 year", "seconds": null, "scheduled": false}]}`)
	c, err := LoadCatalog(root)
	if err != nil {
		t.Fatal(err)
	}
	ps := c.ScheduledPolicies()
	if len(ps) != 1 || ps[0].Table != "public.quotes" || ps[0].Interval != "7 days" {
		t.Fatalf("a paused policy is not declared: %+v", ps)
	}
	// e2#85, e2#93: PostgreSQL's seconds are kept as it computed them
	if ps[0].Seconds == nil || *ps[0].Seconds != 604800.5 || ps[0].Setting != "compress_after" {
		t.Fatalf("seconds or setting changed on the way in: %+v", ps[0])
	}
	rel := `{"name": "public.a", "kind": "table"}`
	pol := func(extra string) string {
		return `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "interval": "1 day", "scheduled": true` + extra + `}]}`
	}
	for name, body := range map[string]string{
		"empty":         `{"relations": []}`,
		"unknown field": `{"relations": [` + rel + `], "extra": 1}`,
		"bad kind":      `{"relations": [{"name": "public.a", "kind": "sequence"}]}`,
		"bad policy":    `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "reorder", "setting": "drop_after", "seconds": 1}]}`,
		// e4#71: one complete document with unique keys, and seconds present
		"repeated key":      pol(`, "setting": "drop_after", "seconds": 86400, "seconds": 172800`),
		"trailing document": pol(`, "setting": "drop_after", "seconds": 86400`) + ` {"relations": []}`,
		"missing seconds":   pol(`, "setting": "drop_after"`),
		"negative seconds":  pol(`, "setting": "drop_after", "seconds": -1`),
		"relation twice":    `{"relations": [` + rel + `, ` + rel + `]}`,
		"policy twice":      `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "setting": "drop_after", "seconds": 1, "scheduled": true}, {"table": "public.a", "policy": "retention", "setting": "drop_created_before", "seconds": 2, "scheduled": true}]}`,
		// e4#61: the setting that defines the policy is named, and is one of its own
		"no setting":         pol(`, "seconds": 86400`),
		"another's setting":  pol(`, "setting": "compress_after", "seconds": 86400`),
		"repeated inner key": `{"relations": [{"name": "public.a", "name": "public.b", "kind": "table"}]}`,
		// Codex review 369 #6: keys spelled exactly, the schedule stated
		"case-variant key":    pol(`, "setting": "drop_after", "seconds": 86400, "Seconds": 1`),
		"schedule not stated": `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "setting": "drop_after", "seconds": 1}]}`,
		"null schedule":       `{"relations": [` + rel + `], "policies": [{"table": "public.a", "policy": "retention", "setting": "drop_after", "seconds": 1, "scheduled": null}]}`,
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

// e2#78: every YAML document of a rule file is read. e4#46: a Helm action
// inside an expression is refused, not replaced. e2#79: a matcher's names
// come from the regular expression's parse tree, so a non-capturing group
// or a factored alternation is listed, and a repeat is not.
func TestStreamsReadWhatIsDeployed(t *testing.T) {
	root := t.TempDir()
	write(t, root, AlertRuleSources[0], rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`)+"---\n"+
		rules(`nats_stream_total_messages{stream_name="SECOND"} > 0`))
	s, err := Streams(root)
	if err != nil || s["SECOND"] == "" {
		t.Fatalf("a second document's stream is not read: %v %v", s, err)
	}
	write(t, root, AlertRuleSources[0], rules(`nats_stream_total_messages{stream_name="EVENTS"} > 0`)+"---\nkind: ConfigMap\n")
	if _, err := Streams(root); err == nil {
		t.Error("a document that is not a VMRule is read as one with no rules")
	}
	write(t, root, AlertRuleSources[0], rules(`nats_stream_total_messages{stream_name="{{ .Values.stream }}"} > 0`))
	if _, err := Streams(root); err == nil || !strings.Contains(err.Error(), "Helm action") {
		t.Errorf("a templated expression is checked as something it is not: %v", err)
	}
	// Codex review 369 #5: an action anywhere but an annotation or label
	// value changes what is deployed without changing what is read
	head := "apiVersion: operator.victoriametrics.com/v1beta1\nkind: VMRule\nspec:\n  groups:\n    - name: g\n      rules:\n" +
		"        - alert: A\n          expr: nats_stream_total_messages{stream_name=\"EVENTS\"} > 0\n"
	for name, body := range map[string]string{
		"an action supplying a rule key": head + "        - alert: B\n          {{ .Values.exprLine }}\n",
		"an action as a whole rule":      head + "        {{- include \"rule\" . }}\n",
		"a multi-line action":            head + "          annotations:\n            summary: \"{{ if .Values.x\n            }}y{{ end }}\"\n",
		"a rule without an expression":   head + "        - alert: B\n          for: 5m\n",
		"an action in a label key":       head + "          labels:\n            \"{{ .Values.k }}\": v\n",
		// entry 4 #1: a conditional split across two values, an action in
		// a comment, a raw action that would span lines
		"a conditional across two values": head + "          annotations:\n            a: \"{{ if .Values.x }}\"\n            b: \"{{ end }}\"\n",
		"an action in a comment":          head + "        # {{ if .Values.x }}\n        - alert: B\n          expr: nats_stream_total_messages{stream_name=\"SECOND\"} > 0\n        # {{ end }}\n",
		"a value action in a comment":     head + "        # {{ .Values.rules | quote }}\n",
		"a raw action across lines":       head + "          annotations:\n            a: {{\n`x`}}\n",
		// the sweep of entry 4's classes
		"a value action unquoted":        head + "          annotations:\n            a: {{ .Values.a }}\n",
		"a value action that trims":      head + "          annotations:\n            a: x {{ .Values.a | quote -}}\n",
		"an anchor and alias":            head + "          annotations:\n            a: &x b\n            c: *x\n",
		"an expression reused by alias":  strings.Replace(head, "expr: nats", "expr: &e nats", 1) + "        - alert: B\n          expr: *e\n",
		"a merge key":                    head + "          annotations:\n            <<: {a: b}\n",
		"an explicit tag":                head + "          annotations:\n            a: !!str b\n",
		"an action in metadata labels":   strings.Replace(head, "kind: VMRule\n", "kind: VMRule\nmetadata:\n  labels:\n    sel: {{ .Values.sel | quote }}\n", 1),
		"a raw action in a plain scalar": head + "          annotations:\n            a: x {{`y: z`}}\n",
	} {
		write(t, root, AlertRuleSources[0], body)
		if _, err := Streams(root); err == nil {
			t.Errorf("%s: read as the rules deployed", name)
		}
	}
	write(t, root, AlertRuleSources[0], head+"          labels:\n            severity: {{ .Values.severity | quote }}\n          annotations:\n            summary: >-\n              {{`{{ $labels.x }}`}}\n")
	if _, err := Streams(root); err != nil {
		t.Errorf("an action in a label or annotation value: %v", err)
	}
	for re, want := range map[string][]string{
		`(?:EVENTS|SCHWAB_MARKET)`:    {"EVENTS", "SCHWAB_MARKET"},
		`SCHWAB_(MARKET|TOKENS)`:      {"SCHWAB_MARKET", "SCHWAB_TOKENS"},
		`A|B`:                         {"A", "B"},
		`EVENTS`:                      {"EVENTS"},
		`(EVENTS|EVENTS)`:             {"EVENTS"},
		`SCHWAB_MARKET|SCHWAB_TOKENS`: {"SCHWAB_MARKET", "SCHWAB_TOKENS"},
		`SCHWAB_.*`:                   nil,
		`(?i)events`:                  nil,
		`EVENTS|.+`:                   nil,
		`S[A-Z][A-Z]`:                 nil, // 676 names
		`EVENTS?`:                     nil,
	} {
		got, ok := literalAlternation(re)
		if want == nil {
			if ok {
				t.Errorf("%s: listed as %v", re, got)
			}
			continue
		}
		if !ok || strings.Join(got, ",") != strings.Join(want, ",") {
			t.Errorf("%s: %v %v, want %v", re, got, ok, want)
		}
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
