package wanted

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
)

const root = "../../../../data-contracts"

func repoEntries(t *testing.T) []*Entry {
	t.Helper()
	es, err := LoadAll(root)
	if err != nil {
		t.Fatal(err)
	}
	if len(es) < 10 {
		t.Fatalf("only %d wanted entries", len(es))
	}
	return es
}

func TestRepoEntriesAreValid(t *testing.T) {
	for _, e := range repoEntries(t) {
		if p := Validate(e); len(p) > 0 {
			t.Errorf("%s: %v", e.RelPath, p)
		}
	}
	if d := Duplicates(repoEntries(t)); len(d) > 0 {
		t.Error(d)
	}
}

// The collected loader must not read wanted/: a wanted entry has no
// servers, schema or measure, so it would fail as a contract.
func TestCollectedLoaderSkipsWanted(t *testing.T) {
	cs, err := contract.LoadAll(root)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range cs {
		if strings.Contains(c.Path, "/wanted/") {
			t.Errorf("collected loader read %s", c.Path)
		}
	}
}

func byName(t *testing.T, name string) *Entry {
	t.Helper()
	for _, e := range repoEntries(t) {
		if e.Name == name {
			return e
		}
	}
	t.Fatalf("no wanted entry %s", name)
	return nil
}

// mutated returns a repo entry after f, validated.
func mutated(t *testing.T, f func(*Entry)) []string {
	t.Helper()
	e := byName(t, "EDGAR_EARNINGS_DATES")
	f(e)
	return Validate(e)
}

func set(e *Entry, label string, v any) {
	for i, p := range e.Custom {
		if p.Property == label {
			e.Custom[i].Value = v
			return
		}
	}
	e.Custom = append(e.Custom, contract.Prop{Property: label, Value: v})
}

func drop(e *Entry, label string) {
	var out []contract.Prop
	for _, p := range e.Custom {
		if p.Property != label {
			out = append(out, p)
		}
	}
	e.Custom = out
}

func TestValidateRejects(t *testing.T) {
	cases := []struct {
		name string
		f    func(*Entry)
		want string
	}{
		{"missing label", func(e *Entry) { drop(e, "cost") }, "missing label cost"},
		{"every label is required", func(e *Entry) { drop(e, "appearsAs") }, "missing label appearsAs"},
		{"status", func(e *Entry) { e.Status = "active" }, `status "active"`},
		{"a measure label", func(e *Entry) { set(e, "measure", map[string]any{"kind": "table"}) }, "label measure is not a wanted label"},
		{"a readers label", func(e *Entry) { set(e, "readers", "none") }, "label readers is not a wanted label"},
		{"priced cost on a wanted status", func(e *Entry) { set(e, "cost", "priced, not bought: $1") }, "status must be priced"},
		{"bought cost on a wanted status", func(e *Entry) { set(e, "cost", "bought: $1 a year") }, "go together"},
		{"bought status on a free cost", func(e *Entry) { e.Status = StatusBought }, "go together"},
		{"priced status on a free cost", func(e *Entry) { e.Status = StatusPriced }, "needs a cost that starts with"},
		{"cost that is neither", func(e *Entry) { set(e, "cost", "cheap") }, "must be free, unknown"},
		{"backfillable answer", func(e *Entry) { set(e, "backfillable", map[string]any{"answer": "maybe", "reason": "x"}) }, "backfillable must be"},
		{"rank zero", func(e *Entry) { set(e, "priority", map[string]any{"rank": 0, "basis": "b", "override": "none"}) }, "priority.rank"},
		{"override without a reason", func(e *Entry) {
			set(e, "priority", map[string]any{"rank": 1, "basis": "b", "override": map[string]any{"rank": 1, "by": "o", "date": "d"}})
		}, "priority.override.reason"},
		{"appearsAs without a list", func(e *Entry) { set(e, "appearsAs", map[string]any{"streams": []any{}, "tables": []any{}}) }, "appearsAs.subjectsLike must be a list"},
		{"table without a schema", func(e *Entry) {
			set(e, "appearsAs", map[string]any{"streams": []any{}, "tables": []any{"events"}, "subjectsLike": []any{}})
		}, "must be schema.name"},
		{"an empty string field", func(e *Entry) { set(e, "source", map[string]any{"what": "", "where": "w", "terms": "t"}) }, "source.what"},
		{"id outside wanted.", func(e *Entry) { e.ID = "nats.nats.nats.x" }, `must start with "wanted."`},
	}
	for _, c := range cases {
		probs := mutated(t, c.f)
		if !strings.Contains(strings.Join(probs, "\n"), c.want) {
			t.Errorf("%s: want a problem containing %q, got %v", c.name, c.want, probs)
		}
	}
}

func TestRankPrefersOverride(t *testing.T) {
	e := repoEntries(t)[0]
	base := e.Rank()
	set(e, "priority", map[string]any{"rank": base, "basis": "b", "override": map[string]any{"rank": 99, "by": "o", "date": "d", "reason": "r"}})
	if e.Rank() != 99 || !e.Overridden() {
		t.Fatalf("rank %d overridden %v, want 99 true", e.Rank(), e.Overridden())
	}
	if p := Validate(e); len(p) > 0 {
		t.Fatal(p)
	}
}

func TestPromoted(t *testing.T) {
	es := repoEntries(t)
	// No entry in the repo names a subject now (listing snapshots, the last one to, was promoted), so
	// one entry is given the pattern the promotion check has to match.
	snap := es[0]
	set(snap, "appearsAs", map[string]any{"streams": []any{}, "tables": []any{}, "subjectsLike": []any{"events.nasdaq_trader.>"}})
	ex := Existing{Streams: map[string]string{}, Tables: map[string]string{}, Subjects: map[string]string{}, Names: map[string]string{}}
	if p := Promoted(es, ex); len(p) != 0 {
		t.Fatalf("nothing exists yet: %v", p)
	}
	ex.Subjects["events.nasdaq_trader.listing"] = "data-contracts/nats/x.yaml"
	if p := Promoted(es, ex); len(p) != 1 || !strings.Contains(p[0], "events.nasdaq_trader.listing") || !strings.Contains(p[0], snap.Name) {
		t.Fatalf("a subject matching a pattern: %v", p)
	}
	ex.Subjects = map[string]string{"events.>": "x"} // routing, not data
	if p := Promoted(es, ex); len(p) != 0 {
		t.Fatalf("a routing wildcard promoted an entry: %v", p)
	}
	ex.Subjects = map[string]string{"events.nasdaq_trader.snapshot.daily": "x"} // the shipped pattern ends in >, any depth
	if p := Promoted(es, ex); len(p) != 1 {
		t.Fatalf("a deeper subject under the shipped prefix: %v", p)
	}
	ex.Subjects = map[string]string{"events.nasdaq_trader": "x"} // > needs a token
	if p := Promoted(es, ex); len(p) != 0 {
		t.Fatalf("the bare prefix matched a > pattern: %v", p)
	}
	es = repoEntries(t)
	ex = Existing{Names: map[string]string{strings.ToLower(es[0].Name): "data-contracts/x.yaml"}}
	if p := Promoted(es, ex); len(p) != 1 || !strings.Contains(p[0], "contract") {
		t.Fatalf("a collected contract with the same name: %v", p)
	}
	es = repoEntries(t)
	set(es[0], "appearsAs", map[string]any{"streams": []any{"EVENTS"}, "tables": []any{"public.candles"}, "subjectsLike": []any{}})
	ex = Existing{Streams: map[string]string{"EVENTS": "live"}, Tables: map[string]string{"public.candles": "chart"}}
	if p := Promoted(es, ex); len(p) != 2 {
		t.Fatalf("a stream and a table: %v", p)
	}
}

// Two entries watching one stream, table or subject family would both be
// promoted when either dataset ships, so the register refuses the overlap.
func TestDuplicatesRefusesSharedSignals(t *testing.T) {
	for _, tc := range []struct {
		name string
		a, b map[string]any
		want int
	}{
		{"shared stream", map[string]any{"streams": []any{"ZZTEST"}}, map[string]any{"streams": []any{"ZZTEST"}}, 1},
		{"shared table", map[string]any{"tables": []any{"public.zz_test"}}, map[string]any{"tables": []any{"public.zz_test"}}, 1},
		{"nested subjects", map[string]any{"subjectsLike": []any{"zztest.>"}}, map[string]any{"subjectsLike": []any{"zztest.curve"}}, 1},
		{"sibling subjects", map[string]any{"subjectsLike": []any{"zztest.a.>"}}, map[string]any{"subjectsLike": []any{"zztest.b.>"}}, 0},
		{"crossing wildcards", map[string]any{"subjectsLike": []any{"zztest.*.filing"}}, map[string]any{"subjectsLike": []any{"zztest.statements.*"}}, 1},
		{"tail against one token", map[string]any{"subjectsLike": []any{"zztest.>"}}, map[string]any{"subjectsLike": []any{"zztest"}}, 0},
		{"different lengths", map[string]any{"subjectsLike": []any{"zztest.*"}}, map[string]any{"subjectsLike": []any{"zztest.a.b"}}, 0},
		{"stream named like a table", map[string]any{"streams": []any{"ZZX"}}, map[string]any{"tables": []any{"ZZX"}}, 0},
	} {
		es := repoEntries(t)
		set(es[0], "appearsAs", tc.a)
		set(es[1], "appearsAs", tc.b)
		var got []string
		for _, d := range Duplicates(es) {
			if strings.Contains(d, "overlaps") {
				got = append(got, d)
			}
		}
		if len(got) != tc.want {
			t.Errorf("%s: %v", tc.name, got)
		}
	}
}

func TestLoadRejectsSourceDeclaration(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "wanted"), 0o755); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(root, "wanted", "osap-predictors.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"servers", "schema", "slaProperties"} {
		bad := string(b) + key + ":\n  - x: 1\n"
		if err := os.WriteFile(filepath.Join(dir, "wanted", "x.yaml"), []byte(bad), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadAll(dir); err == nil || !strings.Contains(err.Error(), key) {
			t.Errorf("%s: want a load error naming it, got %v", key, err)
		}
	}
	if es, err := LoadAll(t.TempDir()); err != nil || len(es) != 0 {
		t.Errorf("no wanted directory: %v %v", es, err)
	}
}

func TestSubjectWithin(t *testing.T) {
	for _, c := range []struct {
		collected, wanted string
		want              bool
	}{
		{"events.nasdaq.listing", "events.nasdaq.*", true},
		{"events.nasdaq.snapshot.daily", "events.nasdaq.>", true},
		{"events.nasdaq.snapshot.>", "events.nasdaq.>", true}, // narrower than the family
		{"events.nasdaq.>", "events.nasdaq.>", true},
		{"events.nasdaq.*", "events.nasdaq.>", true},
		{"events.nasdaq.listing", "events.nasdaq.listing", true},
		{"events.nasdaq.*", "events.nasdaq.listing", false}, // broader than the wanted subject
		{"events.>", "events.nasdaq.>", false},              // a routing wildcard
		{"events.>", "events.nasdaq.listing", false},
		{"events.nasdaq.>", "events.nasdaq.*", false},
		{"events.nasdaq.listing.extra", "events.nasdaq.*", false}, // * is one token
		{"events.nasdaq", "events.nasdaq.>", false},               // > needs a token
		{"events.nasdaq.x", "events.nasdaq", false},
		{"events.a", "events.b", false},
	} {
		if got := subjectWithin(c.collected, c.wanted); got != c.want {
			t.Errorf("subjectWithin(%q, %q) = %v, want %v", c.collected, c.wanted, got, c.want)
		}
	}
}

func TestLoadRejectsASecondDocument(t *testing.T) {
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "wanted"), 0o755); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(root, "wanted", "osap-predictors.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	for name, tail := range map[string]string{
		"a second entry":  "---\n" + string(b),
		"malformed after": "---\n: : not yaml [\n",
		"a bare document": "---\nservers:\n  - server: x\n",
	} {
		if err := os.WriteFile(filepath.Join(dir, "wanted", "x.yaml"), []byte(string(b)+tail), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadAll(dir); err == nil || !strings.Contains(err.Error(), "more than one YAML document") {
			t.Errorf("%s: want a load error about a second document, got %v", name, err)
		}
	}
}

func TestValidateRejectsMalformedNames(t *testing.T) {
	appears := func(streams, tables, subjects string) func(*Entry) {
		return func(e *Entry) {
			l := func(s string) []any {
				if s == "" {
					return []any{}
				}
				return []any{s}
			}
			set(e, "appearsAs", map[string]any{"streams": l(streams), "tables": l(tables), "subjectsLike": l(subjects)})
		}
	}
	for name, c := range map[string]struct {
		f    func(*Entry)
		want string
	}{
		"a stream with a trailing space":  {appears("EVENTS ", "", ""), "appearsAs.streams"},
		"a table with a trailing space":   {appears("", "public.candles ", ""), "appearsAs.tables"},
		"a subject with a trailing space": {appears("", "", "events.finnhub.headline "), "appearsAs.subjectsLike"},
		"a table without a schema":        {appears("", "candles", ""), "appearsAs.tables"},
		"a > before the last token":       {appears("", "", "events.>.headlines"), "must be the last token"},
		"a * inside a token":              {appears("", "", "events.nas*.x"), "a token must be"},
		"a name with a pipe":              {func(e *Entry) { e.Name = "Earnings | dates" }, "name"},
		"a name with a space":             {func(e *Entry) { e.Name = "Earnings dates" }, "name"},
		"an id with a space":              {func(e *Entry) { e.ID = "wanted.x y" }, "id"},
	} {
		if probs := mutated(t, c.f); !strings.Contains(strings.Join(probs, "\n"), c.want) {
			t.Errorf("%s: want a problem containing %q, got %v", name, c.want, probs)
		}
	}
}

// An unreadable directory below wanted/ is an error, not an empty list.
func TestLoadAllPropagatesTraversalErrors(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads every directory")
	}
	dir := t.TempDir()
	nested := filepath.Join(dir, "wanted", "nested")
	if err := os.MkdirAll(nested, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(nested, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(nested, 0o755) })
	if es, err := LoadAll(dir); err == nil {
		t.Fatalf("an unreadable nested directory gave %d entries and no error", len(es))
	}
}
