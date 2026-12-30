package contract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

const good = `apiVersion: v3.2.0
kind: DataContract
id: timescaledb.market.public.t
name: t
version: 1.0.0
status: active
description: { purpose: a table }
servers: [ { server: db, type: postgresql } ]
schema:
  - { name: t, physicalName: public.t, physicalType: table }
slaProperties:
  - { property: retention, value: unlimited }
customProperties:
  - { property: replaceability, value: irreplaceable }
  - { property: replay, value: 'window 48h (stream X)' }
  - { property: producer, value: svc }
  - { property: transport, value: NATS stream X }
  - { property: readers, value: none }
  - { property: clock, value: { event: time, receipt: none } }
  - { property: policy, value: none }
  - { property: aging, value: none }
  - { property: quality, value: unknown }
  - { property: backup, value: none }
  - { property: lossSignal, value: { signal: none, alert: none } }
  - { property: alerts, value: none }
  - { property: sensitivity, value: public market data }
  - { property: measure, value: { kind: hypertable, target: public.t, timeColumn: time } }
`

func write(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "timescaledb", "t.yaml")
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestValidContract(t *testing.T) {
	c, err := Load(write(t, good))
	if err != nil {
		t.Fatal(err)
	}
	if p := Validate(c); len(p) != 0 {
		t.Fatalf("unexpected problems: %v", p)
	}
	if c.Store() != "timescaledb" || c.Relations()[0] != "public.t" || c.Retention() != "unlimited" {
		t.Fatalf("accessors: %s %v %s", c.Store(), c.Relations(), c.Retention())
	}
}

func TestValidateCatches(t *testing.T) {
	cases := map[string]struct{ from, to, want string }{
		"missing label":       {"  - { property: backup, value: none }\n", "", "missing label backup"},
		"empty label":         {"{ property: producer, value: svc }", "{ property: producer, value: '' }", "missing label producer"},
		"bad replaceability":  {"value: irreplaceable }", "value: precious }", "replaceability"},
		"no replay":           {"  - { property: replay, value: 'window 48h (stream X)' }\n", "", "missing label replay"},
		"replay without why":  {"'window 48h (stream X)'", "none", "replay"},
		"replay no window":    {"'window 48h (stream X)'", "'window (stream X)'", "replay"},
		"replay on a volume":  {"kind: hypertable, target: public.t, timeColumn: time", "kind: pvc, target: ns/v", "only for a table"},
		"flat loss signal":    {"value: { signal: none, alert: none } }", "value: none }", "lossSignal must be"},
		"unknown kind":        {"kind: hypertable,", "kind: lake,", "measure kind"},
		"target not schema":   {"target: public.t,", "target: public.u,", "not a schema physicalName"},
		"no time column":      {", timeColumn: time }", " }", "needs timeColumn"},
		"comma split sla":     {"value: unlimited }", "value: unlimited, description: kept, never deleted }", "not an ODCS SLA key"},
		"comma split label":   {"value: { event: time, receipt: none } }", "value: { event: time, receipt: none, or not } }", "has a space in it"},
		"null list entry":     {"value: { event: time, receipt: none } }", "value: { event: time, receipt: [null] } }", "list entry 1"},
		"numeric key":         {"value: { event: time, receipt: none } }", "value: { event: time, receipt: { 1: x } } }", "not a string key"},
		"measure unknown key": {"timeColumn: time }", "timeColumn: time, extra: x }", `unknown key "extra"`},
		"measure non-string":  {"timeColumn: time }", "timeColumn: 5 }", "measure.timeColumn must be a string"},
		"pvc target":          {"kind: hypertable, target: public.t, timeColumn: time", "kind: pvc, target: just-a-name", "must be namespace/name"},
		"policy no live":      {"{ property: policy, value: none }", "{ property: policy, value: { retention: { declared: none } } }", "without a live key"},
		"policy list":         {"{ property: policy, value: none }", "{ property: policy, value: [a] }", "policy must be"},
		"comma null key":      {"value: { event: time, receipt: none } }", "value: { event: time (a, b), receipt: none } }", `key "b)"`},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			body := strings.Replace(good, tc.from, tc.to, 1)
			if body == good {
				t.Fatalf("replacement %q did not apply", tc.from)
			}
			c, err := Load(write(t, body))
			if err != nil {
				t.Fatal(err)
			}
			if p := strings.Join(Validate(c), "\n"); !strings.Contains(p, tc.want) {
				t.Fatalf("want %q in problems, got:\n%s", tc.want, p)
			}
		})
	}
}

func TestUnknownKeyRejected(t *testing.T) {
	if _, err := Load(write(t, good+"owner: someone\n")); err == nil {
		t.Fatal("a key outside the subset loaded without error")
	}
}

func TestReplaceabilityByPart(t *testing.T) {
	body := strings.Replace(good, "{ property: replaceability, value: irreplaceable }",
		"{ property: replaceability, value: { a: derived, b: 'refetchable-until 8 months' } }", 1)
	c, err := Load(write(t, body))
	if err != nil {
		t.Fatal(err)
	}
	if p := Validate(c); len(p) != 0 {
		t.Fatalf("unexpected problems: %v", p)
	}
}

func TestTextAndNone(t *testing.T) {
	v := map[string]any{"b": []any{"x", "y"}, "a": map[string]any{"c": "d"}}
	if got := Text(map[string]any{"alert": "none", "signal": "s", "zeta": "z", "after": "7d", "tier": "hot"}); got != "tier: hot, after: 7d, signal: s, alert: none, zeta: z" {
		t.Fatalf("Text order = %q", got)
	}
	if got := Text(v); got != "a: (c: d), b: x; y" {
		t.Fatalf("Text = %q", got)
	}
	for _, x := range []any{"none", "None found", []any{"none on the table"}, []any{}} {
		if !IsNone(x) {
			t.Errorf("IsNone(%v) = false", x)
		}
	}
	for _, x := range []any{"go-notify", []any{"none on the table", "a dashboard"}} {
		if IsNone(x) {
			t.Errorf("IsNone(%v) = true", x)
		}
	}
}

func TestYmlContractIsAnError(t *testing.T) {
	p := write(t, good)
	if err := os.WriteFile(filepath.Join(filepath.Dir(p), "u.yml"), []byte(good), 0o644); err != nil {
		t.Fatal(err)
	}
	_, err := LoadAll(filepath.Dir(filepath.Dir(p)))
	if err == nil || !strings.Contains(err.Error(), "use .yaml") {
		t.Fatalf("want a .yml error, got %v", err)
	}
}

func TestTableNamesSkipsIndexesAndOtherObjects(t *testing.T) {
	c := &Contract{Schema: []Object{
		{PhysicalName: "public.candles", PhysicalType: "table"},
		{PhysicalName: "candles_1d", PhysicalType: "view"},
		{PhysicalName: "public.candles_idx", PhysicalType: "index"},
		{PhysicalName: "events.finnhub.headline", PhysicalType: "subject"},
		{PhysicalName: "", PhysicalType: "table"},
		{PhysicalName: "marketstore_", PhysicalType: "metric"},
	}}
	got := strings.Join(c.TableNames(), ",")
	if got != "public.candles,public.candles_1d" {
		t.Fatalf("TableNames = %s", got)
	}
}

// A byte cap claim is a size or "unlimited"; "unlimited" is a value of no
// other number slot.
func TestByteCapClaimGrammar(t *testing.T) {
	bytes := value.Slot{Name: "maxBytes", Kind: value.Bytes}
	for _, ok := range []any{"256Mi", "unlimited", " Unlimited ", 268435456, "268435456"} {
		if why := EqualsFits(bytes, ok); why != "" {
			t.Errorf("%v does not fit a byte cap: %s", ok, why)
		}
	}
	for _, bad := range []any{"lots", "256 megs", true, "none"} {
		if EqualsFits(bytes, bad) == "" {
			t.Errorf("%v fits a byte cap", bad)
		}
	}
	if EqualsFits(value.Slot{Name: "replicas", Kind: value.Count}, "unlimited") == "" {
		t.Error("unlimited fits a count")
	}
	if EqualsFits(value.Slot{Name: "maxAge", Kind: value.Seconds}, "unlimited") != "" {
		t.Error("unlimited does not fit an age")
	}
}

// What the register reads by name it reads whole: a second retention would
// be passed over, and a label it does not know read as one that is missing.
func TestOneRetentionAndKnownLabels(t *testing.T) {
	for want, edit := range map[string][2]string{
		"a second retention":            {"  - { property: retention, value: unlimited }\n", "  - { property: retention, value: unlimited }\n  - { property: retention, value: 30, unit: d }\n"},
		"or one of a single element":    {"value: unlimited }", "value: unlimited, element: t.a }"},
		"label claim is not one the re": {"customProperties:\n", "customProperties:\n  - { property: claim, value: [x] }\n"},
	} {
		c, err := Load(write(t, strings.Replace(good, edit[0], edit[1], 1)))
		if err != nil {
			t.Fatal(err)
		}
		if p := strings.Join(Validate(c), "\n"); !strings.Contains(p, want) {
			t.Errorf("want %q: %s", want, p)
		}
	}
}

func TestCheckReplay(t *testing.T) {
	load := func(body string) *Contract {
		c, err := Load(write(t, body))
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	const age, limits = "{ measure: stream.config.maxAge, equals: 48h }", "{ measure: stream.config.retention, equals: limits }"
	const queue = "{ measure: stream.config.retention, equals: workqueue }"
	stream := func(claims ...string) *Contract {
		body := strings.Replace(good, "kind: hypertable, target: public.t, timeColumn: time", "kind: nats-stream, target: X", 1)
		return load(body + "  - { property: claims, value: [" + strings.Join(claims, ", ") + "] }\n")
	}
	table := load(good)
	okBody := strings.Replace(good, "kind: hypertable, target: public.t, timeColumn: time", "kind: nats-stream, target: X", 1) + "  - { property: claims, value: [" + age + ", " + limits + "] }\n"
	bucket := load(strings.ReplaceAll(strings.ReplaceAll(okBody, "target: X", "target: KV_X"), "(stream X)", "(stream KV_X)"))
	tableWith := func(old, new string) *Contract { return load(strings.Replace(good, old, new, 1)) }
	own := func(replay string) *Contract {
		body := strings.Replace(good, "kind: hypertable, target: public.t, timeColumn: time", "kind: nats-stream, target: X", 1)
		body = strings.Replace(body, "'window 48h (stream X)'", replay, 1)
		return load(body + "  - { property: claims, value: [" + age + ", " + limits + "] }\n")
	}
	parts := func(transport string) *Contract {
		body := strings.Replace(good, "'window 48h (stream X)'", "{ a: 'window 48h (stream X)', b: 'window 48h (stream X)' }", 1)
		return load(strings.Replace(body, "NATS stream X }", transport+" }", 1))
	}
	ok := stream(age, limits)
	for name, tc := range map[string]struct {
		cs   []*Contract
		want string
	}{
		"offered":            {[]*Contract{ok, table}, ""},
		"other spelling":     {[]*Contract{stream("{ measure: stream.config.maxAge, equals: 2 days }", limits)}, ""},
		"other age":          {[]*Contract{stream("{ measure: stream.config.maxAge, equals: 7d }", limits)}, "not the one claimed"},
		"no age":             {[]*Contract{stream(limits)}, "not the one claimed"},
		"work queue":         {[]*Contract{stream(age, queue)}, "retention, limits"},
		"interest":           {[]*Contract{stream(age, "{ measure: stream.config.retention, equals: interest }")}, "retention, limits"},
		"two retentions":     {[]*Contract{stream(age, limits, queue)}, "needs one claim"},
		"two contracts":      {[]*Contract{ok, stream(age, limits)}, "already has a contract"},
		"full":               {[]*Contract{own("'full (stream X)'")}, "no stream can show full"},
		"unreadable window":  {[]*Contract{own("'window 1000000000000000h (stream X)'")}, "can be read"},
		"another stream's":   {[]*Contract{own("'window 48h (stream Y)'")}, "must name itself"},
		"longer name":        {[]*Contract{ok, tableWith("NATS stream X }", "NATS stream X_HISTORY }")}, "does not name"},
		"dashed name":        {[]*Contract{ok, tableWith("NATS stream X }", "NATS stream X-ARCHIVE }")}, "does not name"},
		"parts, one source":  {[]*Contract{ok, parts("{ a: NATS stream X, b: NATS stream X }")}, ""},
		"borrowed part":      {[]*Contract{ok, parts("{ a: NATS stream X, b: NATS stream X_HISTORY }")}, "transport b does not name"},
		"whole, a part not":  {[]*Contract{ok, tableWith("NATS stream X }", "{ a: NATS stream X, b: direct } }")}, "transport b does not name"},
		"proposed source":    {[]*Contract{load(strings.Replace(string(okBody), "status: active", "status: proposed", 1)), table}, "only a proposed"},
		"bucket":             {[]*Contract{bucket}, "not a log"},
		"stream map":         {[]*Contract{own("{ a: 'window 48h (stream X)' }")}, "not a map"},
		"trailing hyphen":    {[]*Contract{ok, tableWith("'window 48h (stream X)'", "'window 48h (stream X-)'")}, "of a stream contract"},
		"nested part":        {[]*Contract{ok, parts("{ a: NATS stream X, b: { route: direct } }")}, "transport b does not name"},
		"unnamed part":       {[]*Contract{ok, tableWith("'window 48h (stream X)'", "{ '': 'window 48h (stream X)' }")}, "no name"},
		"a view":             {[]*Contract{ok, tableWith("kind: hypertable, target: public.t, timeColumn: time", "kind: view, target: public.t")}, "into a view"},
		"parts, one text":    {[]*Contract{ok, parts("NATS stream X")}, "must be a map"},
		"no such stream":     {[]*Contract{table}, "of a stream contract"},
		"table not fed by X": {[]*Contract{ok, load(strings.Replace(good, "NATS stream X }", "direct }", 1))}, "does not name"},
		"stream offers none": {[]*Contract{load(strings.Replace(strings.Replace(good, "'window 48h (stream X)'", "'none (queue)'", 1), "kind: hypertable, target: public.t, timeColumn: time", "kind: nats-stream, target: X", 1)), table}, "does not offer"},
	} {
		got := strings.Join(CheckReplay(tc.cs), "; ")
		if (tc.want == "") != (got == "") || !strings.Contains(got, tc.want) {
			t.Errorf("%s: got %q, want %q", name, got, tc.want)
		}
	}
}
