package report

import (
	"fmt"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/wanted"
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

func section(t *testing.T, out, h string) string {
	t.Helper()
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

func iv(s string) value.Value { return value.W("interval", s) }

func job(policy, table string, settings map[string]value.Value, paused string) snapshot.Job {
	p := value.NAWord("job.paused")
	if paused != "" {
		p = value.W("job.paused", paused)
	}
	return snapshot.Job{Policy: value.W("job.policy", policy), Hypertable: value.Value{State: value.Measured, Kind: value.Name, Set: "relation", Text: table},
		Settings: settings, Paused: p}
}

func atCap(used float64) *snapshot.Limit {
	return &snapshot.Limit{Kind: value.W("limit", "stream-max-bytes"), Bytes: value.Of(value.Bytes, 1<<30),
		Used: value.Of(value.Fraction, used), DaysTo: value.NA(value.Days, value.NoGrowth), AtCap: value.Bool(used >= 0.98)}
}

func TestRenderLists(t *testing.T) {
	b := snapshot.NewDataset("x")
	b.Limit = atCap(0.999)
	in := Input{
		Contracts: []*contract.Contract{
			ctr("a", "timescaledb", "lonely", "none", "none", "none"),
			ctr("b", "nats", "full", []any{"x"}, "bytes metric", "none"),
			ctr("c", "timescaledb", "watched", []any{"x", "y"}, "a counter", "AnAlert"),
		},
		Snapshot: &snapshot.Snapshot{CollectedAt: "2026-12-05T12:00:00Z", Datasets: map[string]*snapshot.Dataset{"b": b},
			Jobs: []snapshot.Job{job("compression", "public.quotes", map[string]value.Value{"compress_after": iv("7 days")}, "")}},
		Declared: []Declared{
			{Table: "public.quotes", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("30 days"), File: "init.sql"},
			{Table: "public.quotes", Policy: "compression", Setting: "compress_after", Others: comp, Interval: iv("7 days"), File: "init.sql"},
		},
	}
	out := Render(in)
	if s := section(t, out, "Contracts that record no reader"); !strings.Contains(s, "lonely") || strings.Contains(s, "watched") {
		t.Errorf("no reader:\n%s", s)
	}
	if s := section(t, out, "Contracts that record no loss signal"); !strings.Contains(s, "lonely") || strings.Contains(s, "full") {
		t.Errorf("no loss signal:\n%s", s)
	}
	if s := section(t, out, "Contracts that record a loss signal no alert reads"); !strings.Contains(s, "full") || strings.Contains(s, "watched") {
		t.Errorf("unalerted:\n%s", s)
	}
	if s := section(t, out, "Declared policy not live"); !strings.Contains(s, "retention drop_after 30 days declared") || strings.Contains(s, "compression compress_after 7 days") {
		t.Errorf("drift:\n%s", s)
	}
	if Render(in) != out {
		t.Fatal("render is not deterministic")
	}
	if strings.Index(out, "[full]") > strings.Index(out, "[lonely]") {
		t.Error("store order: nats sorts before timescaledb")
	}
}

// Acceptance case 10: a store at or over its cap is in the cap list
// whatever its projection says; phase 1 listed only a store whose days to
// the limit were known (report.go:127 at 817b179).
func TestCapListIncludesAtCap(t *testing.T) {
	over := snapshot.NewDataset("x")
	over.Limit = atCap(1.04) // over the cap, no growth: no projection
	unread := snapshot.NewDataset("x")
	unread.Limit = &snapshot.Limit{Kind: value.W("limit", "volume-nominal"), Bytes: value.Of(value.Bytes, 1<<30),
		Used: value.Unread(value.Fraction, value.LocalPath), DaysTo: value.Unread(value.Days, value.Partial), AtCap: value.NA(value.Flag, "")}
	s := &snapshot.Snapshot{Datasets: map[string]*snapshot.Dataset{"o": over, "u": unread},
		Volumes: []snapshot.Volume{{Name: value.Value{State: value.Measured, Kind: value.Name, Set: "volume", Text: "ns/full"},
			Capacity: value.Of(value.Bytes, 103), Usable: value.Of(value.Bytes, 100), Used: value.Of(value.Bytes, 99), DaysToFull: value.NA(value.Days, value.NoGrowth)}}}
	out := render(Input{Contracts: []*contract.Contract{ctr("o", "nats", "over", "none", "none", "none"), ctr("u", "platform", "unread", "none", "none", "none")}, Snapshot: s})
	cap := section(t, out, "A cap within")
	for _, want := range []string{"[over](#o): stream max_bytes 1.0 GiB: at the cap now, 104% used", "volume ns/full: 98% full or more now", "Not checked", "[unread](#u): limit used not read"} {
		if !strings.Contains(cap, want) {
			t.Errorf("cap list lacks %q:\n%s", want, cap)
		}
	}
	if !strings.Contains(out, "| **at cap** |") {
		t.Error("summary must say at cap")
	}
}

// Acceptance case 11: the lists drawn from contract labels say so; phase 1
// headed them "No reader" and "No loss signal", as findings.
func TestListsSayContractsRecord(t *testing.T) {
	c := ctr("u", "nats", "unsure", "unknown", "unknown", "unknown")
	out := render(Input{Contracts: []*contract.Contract{c}})
	for _, h := range []string{"## No reader", "## No loss signal", "## A loss signal no alert reads"} {
		if strings.Contains(out, h+"\n") {
			t.Errorf("heading %q states a claim as a finding", h)
		}
	}
	if s := section(t, out, "Contracts that record no reader"); !strings.Contains(s, "the contract records its readers as not yet known") {
		t.Errorf("no reader:\n%s", s)
	}
}

// Acceptance case 12: intervals are compared in seconds as PostgreSQL
// computes them; phase 1 parsed interval text in Go and called equal
// intervals different (sameInterval("1 day", "24 hours") was false).
func TestDriftInSeconds(t *testing.T) {
	jobs := []snapshot.Job{
		job("retention", "public.orders", map[string]value.Value{"drop_after": iv("1 year")}, ""),
		job("retention", "public.quotes", map[string]value.Value{"drop_after": iv("1 day 12:00:00")}, ""),
		job("retention", "public.movers", map[string]value.Value{"drop_after": iv("1 day")}, ""),
		job("retention", "public.paused", map[string]value.Value{"drop_after": iv("1 day")}, "not scheduled"),
		job("retention", "public.unread", map[string]value.Value{"drop_after": value.UnreadWord("interval", value.Missing)}, ""),
	}
	got := Drift([]Declared{
		{Table: "public.orders", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("1 year"), File: "f"},         // "1 year"
		{Table: "public.quotes", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("1 day 12:00:00"), File: "f"}, // "1 day 12:00:00" and "36 hours"
		{Table: "public.movers", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("90 days"), File: "f"},
		{Table: "public.paused", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("1 day"), File: "f"},
		{Table: "public.unread", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("1 day"), File: "f"},
	}, jobs)
	want := []string{
		"public.movers: retention drop_after 90 days declared in `f`, live job has 1 day",
		"public.paused: retention drop_after 1 day declared in `f`, the live job is paused (not scheduled) and does nothing",
		"public.unread: retention drop_after 1 day declared in `f`, not compared: live not read (a field was missing or malformed)",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("drift:\n%s", strings.Join(got, "\n"))
	}
	stated := func(ret, unit string) *contract.Contract {
		c := ctr("x", "timescaledb", "x", "none", "none", "none")
		c.SLA = []map[string]any{{"property": "retention", "value": ret, "unit": unit}}
		c.Custom = append(c.Custom, contract.Prop{Property: "measure", Value: map[string]any{"kind": "hypertable", "target": "public.orders", "timeColumn": "t"}})
		return c
	}
	if d := ContractDrift([]*contract.Contract{stated("1", "y")}, jobs); len(d) != 0 {
		t.Errorf("1 y against a year's seconds: %v", d)
	}
	if d := ContractDrift([]*contract.Contract{stated("2", "y")}, jobs); len(d) != 1 {
		t.Errorf("2 y against one year: %v", d)
	}
}

func TestClaimsChecked(t *testing.T) {
	c := ctr("n", "nats", "stream", []any{"x"}, "s", "A")
	c.Custom = append(c.Custom, contract.Prop{Property: "claims", Value: []any{
		map[string]any{"measure": "consumer.filters", "subject": "store", "equals": []any{"q.>"}},
		map[string]any{"measure": "consumer.filters", "subject": "other", "equals": []any{"z.>"}},
		map[string]any{"measure": "stream.config.maxAge", "equals": "48h"},
		map[string]any{"measure": "stream.config.retention", "equals": "limits"},
	}})
	subj := func(s string) value.Value {
		return value.Value{State: value.Measured, Kind: value.Name, Set: "subject", Text: s}
	}
	cons := func(name string, filters ...value.Value) value.Fact {
		return value.F("consumer", "consumer", value.Value{State: value.Measured, Kind: value.Name, Set: "consumer", Text: name},
			"kind", value.W("consumer.kind", "durable"), "filters", value.ListOf(filters...), "pending", value.Of(value.Count, 0),
			"ackPending", value.Of(value.Count, 0), "lastActive", value.NA(value.Time, ""))
	}
	d := snapshot.NewDataset("x")
	d.Facts = []value.Fact{cons("store", subj("q.>")), cons("other", subj("y.>")),
		value.F("stream.config", "retention", value.W("stream.retention", "limits"), "maxAge", value.Unread(value.Seconds, value.Missing), "maxBytes", value.Unread(value.Bytes, value.Missing),
			"discard", value.W("stream.discard", "old"), "replicas", value.Of(value.Count, 3))}
	got := map[string]Verdict{}
	for _, x := range CheckClaims(c, d) {
		got[x.Says()] = x.Verdict
	}
	want := map[string]Verdict{
		"consumer.filters of store is q.>": Matches, "consumer.filters of other is z.>": Differs,
		"stream.config.maxAge is 48h": NotChecked, "stream.config.retention is limits": Matches,
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s: %s, want %s", k, got[k], v)
		}
	}
	out := render(Input{Contracts: []*contract.Contract{c}, Snapshot: &snapshot.Snapshot{Datasets: map[string]*snapshot.Dataset{"n": d}}})
	if s := section(t, out, "Claims the cluster contradicts"); !strings.Contains(s, "consumer.filters of other is z.>, cluster y.>") || !strings.Contains(s, "maxAge is 48h, cluster not read") {
		t.Errorf("claims section:\n%s", s)
	}
}

// streamClaims builds a stream dataset with the given limits and consumer
// facts, and the claims a contract could make about them.
func streamFacts(maxAge, maxBytes value.Value, listed value.Value, consumers ...string) *snapshot.Dataset {
	d := snapshot.NewDataset("x")
	d.Facts = append(d.Facts, value.F("stream.config", "retention", value.W("stream.retention", "limits"), "maxAge", maxAge, "maxBytes", maxBytes,
		"discard", value.W("stream.discard", "old"), "replicas", value.Of(value.Count, 3)))
	if listed.Kind != "" {
		d.Facts = append(d.Facts, value.F("stream.consumers", "count", listed))
	}
	for _, n := range consumers {
		d.Facts = append(d.Facts, value.F("consumer", "consumer", value.Value{State: value.Measured, Kind: value.Name, Set: "consumer", Text: n},
			"kind", value.W("consumer.kind", "durable"), "filters", value.ListOf(), "pending", value.Of(value.Count, 0),
			"ackPending", value.Of(value.Count, 0), "lastActive", value.NA(value.Time, "")))
	}
	return d
}

func claimVerdicts(t *testing.T, claims []any, d *snapshot.Dataset) map[string]Checked {
	t.Helper()
	c := ctr("n", "nats", "stream", []any{"x"}, "s", "A")
	c.Custom = append(c.Custom, contract.Prop{Property: "claims", Value: claims})
	got := map[string]Checked{}
	for _, x := range CheckClaims(c, d) {
		got[x.Says()] = x
	}
	return got
}

func TestClaimedDurableMissingFromWholeList(t *testing.T) {
	claims := []any{
		map[string]any{"measure": "consumer.kind", "subject": "store", "equals": "durable"},
		map[string]any{"measure": "consumer.kind", "subject": "gone", "equals": "durable"},
	}
	limit := value.Of(value.Bytes, 1)
	age := value.Of(value.Seconds, 60)
	whole := value.Of(value.Count, 1)
	cases := []struct {
		name   string
		listed value.Value // zero Kind: no stream.consumers fact
		want   map[string]Verdict
	}{
		// the list was read whole: the one present durable matches, the missing one contradicts
		{"read whole", whole, map[string]Verdict{"consumer.kind of store is durable": Matches, "consumer.kind of gone is durable": Differs}},
		// not read whole: an absent durable is unread, never a contradiction
		{"not read whole", value.Unread(value.Count, value.Partial), map[string]Verdict{"consumer.kind of store is durable": Matches, "consumer.kind of gone is durable": NotChecked}},
		{"follower copy", value.Unread(value.Count, value.Follower), map[string]Verdict{"consumer.kind of store is durable": Matches, "consumer.kind of gone is durable": NotChecked}},
		// a dataset with no stream.consumers fact (an older collection) stays unread
		{"no fact", value.Value{}, map[string]Verdict{"consumer.kind of store is durable": Matches, "consumer.kind of gone is durable": NotChecked}},
	}
	for _, tc := range cases {
		got := claimVerdicts(t, claims, streamFacts(age, limit, tc.listed, "store"))
		for k, v := range tc.want {
			if got[k].Verdict != v {
				t.Errorf("%s: %s is %s, want %s", tc.name, k, got[k].Verdict, v)
			}
		}
	}
	// the contradiction names what was found
	got := claimVerdicts(t, claims, streamFacts(age, limit, whole, "store"))
	if m := value.Format(got["consumer.kind of gone is durable"].Measured); m != "not among those listed" {
		t.Errorf("measured = %q", m)
	}
	// an empty whole list contradicts every claimed durable
	got = claimVerdicts(t, claims, streamFacts(age, limit, value.Of(value.Count, 0)))
	if got["consumer.kind of store is durable"].Verdict != Differs {
		t.Errorf("empty whole list: %s", got["consumer.kind of store is durable"].Verdict)
	}
}

func TestClaimsOfStreamLimits(t *testing.T) {
	unlimited := func(k value.Kind) value.Value { return value.NA(k, value.Unlimited) }
	claims := []any{
		map[string]any{"measure": "stream.config.maxAge", "equals": "unlimited"},
		map[string]any{"measure": "stream.config.maxBytes", "equals": "unlimited"},
		map[string]any{"measure": "stream.config.maxBytes", "equals": "256Mi"},
	}
	byte256 := value.Of(value.Bytes, 256<<20)
	cases := []struct {
		name               string
		age, bytes         value.Value
		wantAge, wantBytes Verdict // the "unlimited" claims
		wantCap            Verdict // the 256Mi claim
	}{
		{"both unlimited", unlimited(value.Seconds), unlimited(value.Bytes), Matches, Matches, Differs},
		{"a cap and an age were set", value.Of(value.Seconds, 3600), byte256, Differs, Differs, Matches},
		{"another cap", value.Of(value.Seconds, 3600), value.Of(value.Bytes, 512<<20), Differs, Differs, Differs},
		{"unread", value.Unread(value.Seconds, value.Missing), value.Unread(value.Bytes, value.Conflict), NotChecked, NotChecked, NotChecked},
	}
	for _, tc := range cases {
		got := claimVerdicts(t, claims, streamFacts(tc.age, tc.bytes, value.Value{}))
		for says, want := range map[string]Verdict{
			"stream.config.maxAge is unlimited": tc.wantAge, "stream.config.maxBytes is 256Mi": tc.wantCap} {
			if got[says].Verdict != want {
				t.Errorf("%s: %s is %s, want %s", tc.name, says, got[says].Verdict, want)
			}
		}
		// two claims share the maxBytes slot; the unlimited one reads "is unlimited"
		var nBytes int
		for _, x := range CheckClaims(claimsContract(claims), streamFacts(tc.age, tc.bytes, value.Value{})) {
			if x.Claim.Measure == "stream.config.maxBytes" && x.Claim.Equals == "unlimited" {
				nBytes++
				if x.Verdict != tc.wantBytes {
					t.Errorf("%s: maxBytes unlimited is %s, want %s", tc.name, x.Verdict, tc.wantBytes)
				}
			}
		}
		if nBytes != 1 {
			t.Errorf("%s: %d unlimited byte claims", tc.name, nBytes)
		}
	}
	// the shown form of a finite age and of no limit
	if f := value.Format(unlimited(value.Seconds)) + "/" + value.Format(unlimited(value.Bytes)) + "/" + value.Format(value.Of(value.Seconds, 48*3600)); f != "unlimited/unlimited/2 days" {
		t.Errorf("shown as %q", f)
	}
}

// A consumer row read beside a list that was not read whole cannot
// contradict (R8), a pause fact that is not written says nothing about the
// consumer (R14), and a follower's copy is not the owner's answer.
func TestConsumerClaimsNeedAWholeList(t *testing.T) {
	filters := []any{map[string]any{"measure": "consumer.kind", "subject": "store", "equals": "ephemeral"},
		map[string]any{"measure": "consumer.paused.consumer", "subject": "store", "equals": "store"},
		map[string]any{"measure": "consumer.paused.consumer", "subject": "gone", "equals": "gone"}}
	age, limit := value.Of(value.Seconds, 60), value.Of(value.Bytes, 1)
	says := func(l string) string { return "consumer.kind of store is ephemeral" }
	cases := []struct {
		name   string
		listed value.Value
		want   Verdict // the kind claim, which the one durable row contradicts
	}{
		{"whole", value.Of(value.Count, 1), Differs},
		{"not whole", value.Unread(value.Count, value.Partial), NotChecked},
		{"no fact", value.Value{}, Differs},
	}
	for _, tc := range cases {
		got := claimVerdicts(t, filters, streamFacts(age, limit, tc.listed, "store"))
		if v := got[says("")].Verdict; v != tc.want {
			t.Errorf("%s: the row's kind is %s, want %s", tc.name, v, tc.want)
		}
		// the pause fact is written for a paused consumer only: a listed
		// consumer without one is not absent
		if v := got["consumer.paused.consumer of store is store"].Verdict; v == Differs {
			t.Errorf("%s: a listed consumer with no pause fact is absent", tc.name)
		}
	}
	// a consumer that is not listed is absent from a whole list, whatever it is claimed to be
	got := claimVerdicts(t, filters, streamFacts(age, limit, value.Of(value.Count, 1), "store"))
	if got["consumer.paused.consumer of gone is gone"].Verdict != Differs {
		t.Errorf("a missing consumer's pause claim: %s", got["consumer.paused.consumer of gone is gone"].Verdict)
	}
	// provisional: a follower's number, matching or not, checks nothing
	prov := value.As(value.Of(value.Bytes, 256<<20), value.Provisional, value.Follower)
	got = claimVerdicts(t, []any{map[string]any{"measure": "stream.config.maxBytes", "equals": "256Mi"},
		map[string]any{"measure": "stream.config.maxAge", "equals": "1h"}}, streamFacts(value.As(value.Of(value.Seconds, 60), value.Provisional, value.Follower), prov, value.Value{}))
	if len(got) != 2 {
		t.Fatalf("%d claims of 2 checked", len(got))
	}
	for k, x := range got {
		if x.Verdict != NotChecked {
			t.Errorf("%s: a provisional value is %s", k, x.Verdict)
		}
	}
}

// A whole list proves a consumer absent only when every consumer in it has a
// name the collection kept: one whose name was withheld may be the claimed one.
func TestWithheldConsumerNameIsNotAbsence(t *testing.T) {
	claims := []any{map[string]any{"measure": "consumer.kind", "subject": "gone", "equals": "durable"}}
	d := streamFacts(value.Of(value.Seconds, 60), value.Of(value.Bytes, 1), value.Of(value.Count, 1))
	d.Facts = append(d.Facts, value.F("consumer", "consumer", value.Value{State: value.Withheld, Kind: value.Name, Set: "consumer"},
		"kind", value.W("consumer.kind", "durable"), "filters", value.ListOf(), "pending", value.Of(value.Count, 0),
		"ackPending", value.Of(value.Count, 0), "lastActive", value.NA(value.Time, "")))
	if v := claimVerdicts(t, claims, d)["consumer.kind of gone is durable"].Verdict; v != NotChecked {
		t.Errorf("a withheld name beside a whole list: %s", v)
	}
}

func claimsContract(claims []any) *contract.Contract {
	c := ctr("n", "nats", "stream", []any{"x"}, "s", "A")
	c.Custom = append(c.Custom, contract.Prop{Property: "claims", Value: claims})
	return c
}

func TestCellEscapesPipes(t *testing.T) {
	if got := cell("a | b\n c"); got != `a \| b c` {
		t.Fatalf("cell = %q", got)
	}
}

func TestNotReadIsSaid(t *testing.T) {
	s := &snapshot.Snapshot{AllowedErrors: true, VolumesNotRead: true, NodesNotRead: true,
		Volumes: []snapshot.Volume{{Name: value.Value{State: value.Measured, Kind: value.Name, Set: "volume", Text: "n/v"},
			Capacity: value.Unread(value.Bytes, value.Missing), Used: value.Unread(value.Bytes, value.LocalPath)}},
		Nodes:    []snapshot.Node{{Name: value.Value{State: value.Measured, Kind: value.Name, Set: "node", Text: "a"}, Ready: value.UnreadWord("node.ready", value.Missing), RootSize: value.Unread(value.Bytes, value.NoSample)}},
		Database: &snapshot.Database{Name: value.Value{State: value.Measured, Kind: value.Name, Set: "database", Text: "market"}, Bytes: value.Unread(value.Bytes, value.ReadFailed)}}
	out := render(Input{Snapshot: s})
	for _, want := range []string{"-allow-errors", "PersistentVolumeClaim list could not be read", "node list could not be read",
		"| n/v |", "used not read (local-path volume", "| a | not read | not read |", "Database `market`: not read (the read failed)"} {
		if !strings.Contains(out, want) {
			t.Errorf("report does not say %q", want)
		}
	}
	if strings.Contains(out, "| 0 B |") {
		t.Error("a value not read printed as zero")
	}
}

func TestPartlyAlertedLossSignal(t *testing.T) {
	c := ctr("p", "timescaledb", "partial", []any{"x"}, "a counter by reason", "none for a and b; AnAlert covers c only")
	out := render(Input{Contracts: []*contract.Contract{c}})
	if !strings.Contains(out, "the contract records its alerts as: none for a and b; AnAlert covers c only") {
		t.Fatal("a partly alerted signal must say which reasons no alert reads")
	}
}

func TestClaimsAndMeasurementsApart(t *testing.T) {
	c := ctr("a", "timescaledb", "t", []any{"x"}, "s", "A")
	d := snapshot.NewDataset("x")
	d.Facts = []value.Fact{value.F("view.stores-nothing")}
	out := render(Input{Contracts: []*contract.Contract{c}, Snapshot: &snapshot.Snapshot{Datasets: map[string]*snapshot.Dataset{"a": d}}})
	ci, mi := strings.Index(out, "**Contract claims**"), strings.Index(out, "**Measured**")
	if ci < 0 || mi < ci {
		t.Fatal("per-dataset claims must come before, and apart from, measurements")
	}
	if r := strings.Index(out, "| Readers |"); r < ci || r > mi {
		t.Fatal("readers is a claim")
	}
	if !strings.Contains(out, "Readers (claimed)") || !strings.Contains(out, "Loss signal (claimed)") {
		t.Fatal("summary columns from the contract must say claimed")
	}
}

// A contract whose measure changed after the collection shows nothing of
// the old measurement: review #12, #21.
// render is Render with each test dataset collected for its contract's
// measure, as collect would have it.
func render(in Input) string {
	if in.Snapshot != nil {
		for _, c := range in.Contracts {
			if d := in.Snapshot.Datasets[c.ID]; d != nil {
				d.Selector = c.Measure().Selector()
			}
		}
	}
	return Render(in)
}

func TestChangedSelectorShowsNoMeasurement(t *testing.T) {
	cs, err := contract.LoadAll("../../../../data-contracts")
	if err != nil {
		t.Fatal(err)
	}
	var ev *contract.Contract
	for _, c := range cs {
		if c.Measure().Target == "EVENTS" {
			ev = c
		}
	}
	d := snapshot.NewDataset(ev.Measure().Selector())
	d.Rows = value.Of(value.Count, 7654321)
	s := &snapshot.Snapshot{CollectedAt: "2026-12-05T12:00:00Z", Datasets: map[string]*snapshot.Dataset{ev.ID: d}}
	if out := Render(Input{Contracts: []*contract.Contract{ev}, Snapshot: s}); !strings.Contains(out, "7,654,321") {
		t.Fatal("the test reaches no measured row count")
	}
	for i, p := range ev.Custom {
		if p.Property == "measure" {
			ev.Custom[i].Value = map[string]any{"kind": "nats-stream", "target": "SCHWAB_MARKET"}
		}
	}
	if ev.Measure().Target != "SCHWAB_MARKET" {
		t.Fatalf("measure not changed: %v", ev.Measure())
	}
	if out := Render(Input{Contracts: []*contract.Contract{ev}, Snapshot: s}); strings.Contains(out, "7,654,321") {
		t.Fatal("a measurement of the old target is shown under the changed contract")
	}
}

func TestWantedSectionSaysNotCollected(t *testing.T) {
	es, err := wanted.LoadAll("../../../../data-contracts")
	if err != nil || len(es) < 10 {
		t.Fatalf("%d entries, %v", len(es), err)
	}
	out := Render(Input{Wanted: es})
	sec := out[strings.Index(out, "## Wanted datasets"):]
	sec = sec[:strings.Index(sec[3:], "\n## ")+3]
	rows := 0
	lastRank := 0
	for _, l := range strings.Split(sec, "\n") {
		if !strings.HasPrefix(l, "| ") || strings.HasPrefix(l, "| Rank") {
			continue
		}
		rows++
		if strings.Count(l, NotCollected) != 2 {
			t.Errorf("a wanted row without both measurement cells saying %q: %s", NotCollected, l)
		}
		var n int
		if _, err := fmt.Sscanf(l, "| %d |", &n); err != nil || n < lastRank {
			t.Errorf("rows not ranked ascending (%d after %d): %s", n, lastRank, l)
		}
		lastRank = n
	}
	if rows != len(es) {
		t.Errorf("%d rows for %d entries", rows, len(es))
	}
	if strings.Contains(sec, "| - |") || strings.Contains(sec, "|  |") {
		t.Error("a blank or dash cell in the wanted section")
	}
}

func TestWantedOverrideReordersAndShows(t *testing.T) {
	es, _ := wanted.LoadAll("../../../../data-contracts")
	for _, e := range es {
		if e.Rank() != 13 {
			continue
		}
		for i, p := range e.Custom {
			if p.Property == "priority" {
				e.Custom[i].Value = map[string]any{"rank": 13, "basis": "b", "override": map[string]any{"rank": 2, "by": "o", "date": "d", "reason": "r"}}
			}
		}
	}
	out := Render(Input{Wanted: es})
	i := strings.Index(out, "| 2 (override) |")
	j := strings.Index(out, "| 3 | [")
	if i < 0 || j < 0 || i > j {
		t.Fatalf("an override to rank 2 should list before rank 3, marked: override at %d, rank 3 at %d", i, j)
	}
}

// Every word of a wanted entry is claimed text: with marks on, removing the
// marks gives the plain report, and rewriting every entry changes only
// marked text.
func TestWantedTextIsAllClaimed(t *testing.T) {
	load := func() []*wanted.Entry {
		es, err := wanted.LoadAll("../../../../data-contracts")
		if err != nil {
			t.Fatal(err)
		}
		return es
	}
	es := load()
	marked := Render(Input{Wanted: es, Marks: true})
	plain := Render(Input{Wanted: es})
	if strings.NewReplacer(Open, "", Close, "").Replace(marked) != plain {
		t.Fatal("the markers change the report beyond themselves")
	}
	es2 := load()
	for _, e := range es2 {
		e.Status = "ZZ " + e.Status
		e.Description["purpose"] = "ZZ"
		for i, p := range e.Custom {
			if s, ok := p.Value.(string); ok {
				e.Custom[i].Value = "ZZ " + s
			}
		}
	}
	got := Render(Input{Wanted: es2, Marks: true})
	if n := strings.Count(got, "ZZ"); n < len(es2) {
		t.Fatalf("%d rewritten texts of %d entries in the report", n, len(es2))
	}
	for _, l := range strings.Split(got, "\n") {
		if strings.Contains(l, "ZZ") && !strings.Contains(l, Open) {
			t.Errorf("rewritten entry text outside a mark: %s", l)
		}
		if i := strings.Index(l, "ZZ"); i >= 0 {
			if strings.Count(l[:i], Open) <= strings.Count(l[:i], Close) {
				t.Errorf("rewritten text not inside a mark: %s", l)
			}
		}
	}
}

var (
	ret  = []string{"drop_after", "drop_created_before"}
	comp = []string{"compress_after", "compress_created_before"}
)

// e4#61: a policy by creation age is compared by its own setting, and one
// that changed between creation age and data age is drift whatever the
// durations. e2#93: two durations the report rounds alike still read
// differently.
func TestDriftBySetting(t *testing.T) {
	jobs := []snapshot.Job{
		job("retention", "public.created", map[string]value.Value{"drop_created_before": iv("30 days")}, ""),
		job("retention", "public.switched", map[string]value.Value{"drop_created_before": iv("30 days")}, ""),
		job("compression", "public.half", map[string]value.Value{"compress_after": iv("01:30:00.5")}, ""),
		job("compression", "public.hours", map[string]value.Value{"compress_after": iv("01:30:01")}, ""),
		job("retention", "public.both", map[string]value.Value{"drop_after": value.UnreadWord("interval", value.Conflict), "drop_created_before": value.UnreadWord("interval", value.Conflict)}, ""),
	}
	got := Drift([]Declared{
		{Table: "public.created", Policy: "retention", Setting: "drop_created_before", Others: ret, Interval: iv("30 days"), File: "f"},
		{Table: "public.switched", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("30 days"), File: "f"},
		{Table: "public.half", Policy: "compression", Setting: "compress_after", Others: comp, Interval: iv("01:30:00.5"), File: "f"},
		{Table: "public.hours", Policy: "compression", Setting: "compress_after", Others: comp, Interval: iv("01:30:00"), File: "f"},
		{Table: "public.both", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("1 day"), File: "f"},
	}, jobs)
	want := []string{
		"public.both: retention drop_after 1 day declared in `f`, the live job names both drop_after and drop_created_before: which one applies is not known",
		"public.hours: compression compress_after 01:30:00 declared in `f`, live job has 01:30:01",
		"public.switched: retention drop_after 30 days declared in `f`, the live job is defined by drop_created_before (30 days)",
	}
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("drift:\n%s", strings.Join(got, "\n"))
	}
}

// Phase 1ma, policy: every live job counts, one nothing declares is listed,
// and a pause that was not read is not "running" or "paused".
func TestDriftSeesEveryLiveJob(t *testing.T) {
	d := func(table, policy, setting string, others []string, i string) Declared {
		return Declared{Table: table, Policy: policy, Setting: setting, Others: others, Interval: iv(i), File: "f"}
	}
	one := func(i string) map[string]value.Value { return map[string]value.Value{"drop_after": iv(i)} }
	unread := job("retention", "public.a", one("1 day"), "")
	unread.Paused = value.UnreadWord("job.paused", value.Missing)
	nameless := job("retention", "", one("1 day"), "")
	nameless.Hypertable = value.Value{State: value.Withheld, Kind: value.Name, Set: "relation", Why: value.Unreviewed}
	refresh := job("refresh", "public.c", map[string]value.Value{"start_offset": iv("3 days"), "end_offset": iv("02:00:00")}, "")
	open := job("refresh", "public.c", map[string]value.Value{"start_offset": {State: value.NotApplicable, Kind: value.Word, Set: "interval", Why: value.Unlimited}, "end_offset": iv("01:00:00")}, "")
	a := []Declared{d("public.a", "retention", "drop_after", ret, "1 day")}
	c := []Declared{d("public.c", "refresh", "start_offset", nil, "3 days"), d("public.c", "refresh", "end_offset", nil, "01:00:00")}
	const aHead = "public.a: retention drop_after 1 day declared in `f`"
	for _, x := range []struct {
		name     string
		declared []Declared
		jobs     []snapshot.Job
		want     []string
	}{
		{"as declared", a, []snapshot.Job{job("retention", "public.a", one("24:00:00"), "")}, nil},
		{"a second job", a, []snapshot.Job{job("retention", "public.a", one("1 day"), ""), job("retention", "public.a", one("2 days"), "")},
			[]string{aHead + ", 2 live jobs run it", aHead + ", live job has 2 days"}},
		{"a month for 30 days", []Declared{d("public.a", "retention", "drop_after", ret, "30 days")}, []snapshot.Job{job("retention", "public.a", one("1 mon"), "")},
			[]string{"public.a: retention drop_after 30 days declared in `f`, live job has 1 mon"}},
		{"a pause not read", a, []snapshot.Job{unread}, []string{aHead + ", not compared: whether the live job is paused is not read (a field was missing or malformed)"}},
		{"declared paused, a pause not read", []Declared{{Table: "public.a", Policy: "retention", Setting: "drop_after", Interval: iv("1 day"), File: "f", Paused: true}}, []snapshot.Job{unread},
			[]string{aHead + ", not compared: whether the live job is paused is not read (a field was missing or malformed)"}},
		{"declared nowhere, a pause not read", nil, []snapshot.Job{unread},
			[]string{"public.a: a live retention job (drop_after 1 day), whether it is paused not read (a field was missing or malformed), and the repository's SQL declares none"}},
		{"two jobs, both paused", a, []snapshot.Job{job("retention", "public.a", one("1 day"), "not scheduled"), job("retention", "public.a", one("1 day"), "next start infinity")},
			[]string{aHead + ", the 2 live jobs are paused (next start infinity, not scheduled) and do nothing"}},
		{"declared nowhere", nil, []snapshot.Job{job("compression", "public.b", map[string]value.Value{"compress_after": iv("7 days")}, ""), nameless, job("other", "public.b", nil, ""),
			job("retention", "public.b", one("1 day"), "not scheduled")},
			[]string{"(unreviewed relation name): a live retention job (drop_after 1 day), and the repository's SQL declares none",
				"public.b: a live compression job (compress_after 7 days), and the repository's SQL declares none"}},
		{"declared paused, and running", []Declared{{Table: "public.b", Policy: "retention", Setting: "drop_after", Interval: iv("1 day"), File: "f", Paused: true}}, []snapshot.Job{job("retention", "public.b", one("1 day"), "")},
			[]string{"public.b: retention drop_after 1 day declared in `f` and left paused, and a live job runs it"}},
		{"declared paused, and paused", []Declared{{Table: "public.b", Policy: "retention", Setting: "drop_after", Interval: iv("1 day"), File: "f", Paused: true}}, []snapshot.Job{job("retention", "public.b", one("1 day"), "not scheduled")}, nil},
		{"a refresh window", c, []snapshot.Job{refresh}, []string{"public.c: refresh end_offset 01:00:00 declared in `f`, live job has 02:00:00"}},
		{"an unbounded window, as declared", []Declared{{Table: "public.c", Policy: "refresh", Setting: "start_offset", File: "f",
			Interval: value.Value{State: value.NotApplicable, Kind: value.Word, Set: "interval", Why: value.Unlimited}}}, []snapshot.Job{open}, nil},
		{"an unbounded window", c, []snapshot.Job{open}, []string{"public.c: refresh start_offset 3 days declared in `f`, not compared: live unlimited"}},
	} {
		if got := Drift(x.declared, x.jobs); strings.Join(got, "\n") != strings.Join(x.want, "\n") {
			t.Errorf("%s:\n%s", x.name, strings.Join(got, "\n"))
		}
	}
}

func TestContractDriftSeesEveryRetentionJob(t *testing.T) {
	stated := func(v, unit string) []*contract.Contract {
		c := ctr("x", "timescaledb", "x", "none", "none", "none")
		c.SLA = []map[string]any{{"property": "retention", "value": v, "unit": unit}}
		c.Custom = append(c.Custom, contract.Prop{Property: "measure", Value: map[string]any{"kind": "hypertable", "target": "public.a", "timeColumn": "t"}})
		return []*contract.Contract{c}
	}
	after := func(i string) snapshot.Job {
		return job("retention", "public.a", map[string]value.Value{"drop_after": iv(i)}, "")
	}
	created := job("retention", "public.a", map[string]value.Value{"drop_created_before": iv("30 days")}, "")
	unread := after("30 days")
	unread.Paused = value.UnreadWord("job.paused", value.Missing)
	for _, x := range []struct {
		name  string
		cs    []*contract.Contract
		jobs  []snapshot.Job
		lines int
	}{
		{"30 d", stated("30", "d"), []snapshot.Job{after("30 days")}, 0},
		{"720 h", stated("720", "h"), []snapshot.Job{after("30 days")}, 0},
		{"a month for 30 d", stated("30", "d"), []snapshot.Job{after("1 mon")}, 1},
		{"1 mon", stated("1", "mon"), []snapshot.Job{after("1 mon")}, 0},
		{"by creation age", stated("30", "d"), []snapshot.Job{created}, -1},
		{"a second job", stated("30", "d"), []snapshot.Job{after("30 days"), after("1 day")}, 1},
		{"a pause not read", stated("30", "d"), []snapshot.Job{unread}, 1},
		{"unlimited, by creation age", stated("unlimited", ""), []snapshot.Job{created}, 1},
		{"unlimited", stated("unlimited", ""), nil, 0},
		{"part of a month", stated("1.5", "mon"), []snapshot.Job{after("1 mon")}, 1},
		{"part of a month, no job", stated("0.5", "y"), nil, 1},
		{"not stated", stated("unknown", ""), nil, 0},
	} {
		got := ContractDrift(x.cs, x.jobs)
		if x.lines < 0 { // one line, which says what the job goes by
			if len(got) != 1 || !strings.Contains(got[0], "drops by creation age (30 days)") {
				t.Errorf("%s: %v", x.name, got)
			}
		} else if len(got) != x.lines {
			t.Errorf("%s: %v", x.name, got)
		}
	}
	// a job whose defining setting is not there is not said to do anything
	got := ContractDrift(stated("30", "d"), []snapshot.Job{job("retention", "public.a", nil, "")})
	if len(got) != 1 || !strings.Contains(got[0], "not compared: the live job does not name one setting") {
		t.Errorf("no setting that defines it: %v", got)
	}
}

// "None." is said only of what was checked.
func TestCapListSaysWhatItDidNotCheck(t *testing.T) {
	d := snapshot.NewDataset("x")
	d.Limit = &snapshot.Limit{Kind: value.W("limit", "stream-max-bytes"), Bytes: value.Of(value.Bytes, 1<<30), Used: value.Of(value.Fraction, 0.5),
		DaysTo: value.Unread(value.Days, value.Partial), AtCap: value.Bool(false)}
	in := Input{Contracts: []*contract.Contract{ctr("u", "nats", "unread", "none", "none", "none")}, Snapshot: &snapshot.Snapshot{Datasets: map[string]*snapshot.Dataset{"u": d}}}
	if s := section(t, render(in), "A cap within"); !strings.Contains(s, "[unread](#u): days to its limit not read") || strings.Contains(s, "None.") {
		t.Errorf("a projection not read:\n%s", s)
	}
	d.Limit.DaysTo = value.NA(value.Days, value.NoGrowth)
	if s := section(t, render(in), "A cap within"); !strings.Contains(s, "None.") {
		t.Errorf("all checked:\n%s", s)
	}
	d.Limit.DaysTo = value.NA(value.Days, value.Drains)
	if s := section(t, render(in), "A cap within"); !strings.Contains(s, "[unread](#u): 50% used, and its growth is not projected") || strings.Contains(s, "None.") {
		t.Errorf("a queue:\n%s", s)
	}
	d.Limit.DaysTo = value.NA(value.Days, value.NoGrowth)
	d.Limit.AtCap = value.As(value.Bool(true), value.Provisional, value.Follower)
	if s := section(t, render(in), "A cap within"); !strings.Contains(s, "at the cap now (provisional)") {
		t.Errorf("a follower's figure:\n%s", s)
	}
	d.Limit.AtCap = value.Bool(false)
	in.Contracts = append(in.Contracts, ctr("new", "nats", "new", "none", "none", "none"))
	if s := section(t, render(in), "A cap within"); !strings.Contains(s, "[new](#new): not collected since") || strings.Contains(s, "None.") {
		t.Errorf("a contract not collected yet:\n%s", s)
	}
	in.Contracts = in.Contracts[:1]
	in.Snapshot.Volumes = []snapshot.Volume{{Name: value.Value{State: value.Measured, Kind: value.Name, Set: "volume", Text: "ns/new"},
		Capacity: value.Of(value.Bytes, 103), Usable: value.Of(value.Bytes, 100), Used: value.Of(value.Bytes, 90), DaysToFull: value.NA(value.Days, value.Young)}}
	if s := section(t, render(in), "A cap within"); !strings.Contains(s, "volume ns/new: days to full") || strings.Contains(s, "None.") {
		t.Errorf("a volume with no history:\n%s", s)
	}
	in.Snapshot.Volumes = nil
	in.Snapshot.VolumesNotRead = true
	if s := section(t, render(in), "A cap within"); !strings.Contains(s, "the volumes: their list was not read whole") || strings.Contains(s, "None.") {
		t.Errorf("volumes not read:\n%s", s)
	}
}

func TestNoJobsIsNoDrift(t *testing.T) {
	in := Input{Declared: []Declared{{Table: "public.a", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("1 day"), File: "f"}},
		Snapshot: &snapshot.Snapshot{Datasets: map[string]*snapshot.Dataset{}}}
	if s := section(t, render(in), "Declared policy not live"); !strings.Contains(s, "Not compared") || strings.Contains(s, "no live job") {
		t.Errorf("no jobs read:\n%s", s)
	}
}

// An aggregate's retention is stated and enforced as a table's is.
func TestAggregateRetentionDrift(t *testing.T) {
	c := ctr("x", "timescaledb", "x", "none", "none", "none")
	c.Custom = append(c.Custom, contract.Prop{Property: "measure", Value: map[string]any{"kind": "cagg", "target": "public.a"}})
	live := []snapshot.Job{job("retention", "public.a", map[string]value.Value{"drop_after": iv("30 days")}, "")}
	if got := ContractDrift([]*contract.Contract{c}, live); len(got) != 1 || !strings.Contains(got[0], "unlimited retention, live job drops after 30 days") {
		t.Errorf("an unlimited aggregate with a live retention job: %v", got)
	}
}

// What no collection has read is said to be that, not a read that failed,
// and no claim on it is said to hold.
func TestUncollectedSaysSo(t *testing.T) {
	c := ctr("new", "nats", "new", "none", "none", "none")
	c.Custom = append(c.Custom, contract.Prop{Property: "claims", Value: []any{map[string]any{"measure": "stream.config.replicas", "equals": 3}}})
	out := render(Input{Contracts: []*contract.Contract{c}, Snapshot: &snapshot.Snapshot{Datasets: map[string]*snapshot.Dataset{}}})
	if strings.Contains(out, "the read failed") || !strings.Contains(out, "| Rows | not read (not collected since its contract was written") {
		t.Errorf("a dataset nobody read:\n%s", out)
	}
	s := section(t, out, "Claims the cluster contradicts")
	if !strings.Contains(s, "None among those checked.") || strings.Contains(s, "malformed") || !strings.Contains(s, "cluster not read (not collected since") {
		t.Errorf("its claim:\n%s", s)
	}
}
