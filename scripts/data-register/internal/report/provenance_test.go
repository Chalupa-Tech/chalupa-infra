package report

import (
	"fmt"
	"regexp"
	"sort"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// mutate rewrites every word a contract says (descriptions, status, labels,
// retention, schema names and descriptions, the equals of each claim) and
// leaves what identifies it and what the collector reads (id, name, path,
// measure, a claim's measure and subject).
func mutate(c *contract.Contract, f func(string) string) {
	var walk func(v any) any
	walk = func(v any) any {
		switch x := v.(type) {
		case string:
			return f(x)
		case int:
			return x + 1
		case float64:
			return x + 1
		case bool:
			return !x
		case []any:
			out := make([]any, len(x))
			for i, e := range x {
				out[i] = walk(e)
			}
			return out
		case map[string]any:
			out := map[string]any{}
			for k, e := range x {
				out[k] = walk(e)
			}
			return out
		}
		return v
	}
	for k, v := range c.Description {
		c.Description[k] = f(v)
	}
	c.Status = f(c.Status)
	for i, p := range c.Custom {
		switch p.Property {
		case "measure":
		case "claims":
			l, _ := p.Value.([]any)
			for _, x := range l {
				if m, ok := x.(map[string]any); ok {
					m["equals"] = walk(m["equals"])
				}
			}
		default:
			c.Custom[i].Value = walk(p.Value)
		}
	}
	for _, s := range c.SLA {
		for k, v := range s {
			if k != "property" {
				s[k] = walk(v)
			}
		}
	}
	for i := range c.Schema {
		c.Schema[i].Name = f(c.Schema[i].Name)
		c.Schema[i].Description = f(c.Schema[i].Description)
	}
}

var marked = regexp.MustCompile(Open + `[^` + Close + `]*` + Close)

// lcs pairs equal lines of a and b; it returns, for each line of a, the
// index of its partner in b or -1.
func lcs(a, b []string) []int {
	n, m := len(a), len(b)
	t := make([][]int32, n+1)
	for i := range t {
		t[i] = make([]int32, m+1)
	}
	for i := n - 1; i >= 0; i-- {
		for j := m - 1; j >= 0; j-- {
			if a[i] == b[j] {
				t[i][j] = t[i+1][j+1] + 1
			} else if t[i+1][j] >= t[i][j+1] {
				t[i][j] = t[i+1][j]
			} else {
				t[i][j] = t[i][j+1]
			}
		}
	}
	pair := make([]int, n)
	for i := range pair {
		pair[i] = -1
	}
	for i, j := 0, 0; i < n && j < m; {
		switch {
		case a[i] == b[j]:
			pair[i] = j
			i++
			j++
		case t[i+1][j] >= t[i][j+1]:
			i++
		default:
			j++
		}
	}
	return pair
}

// unmarked is a line with every marked span removed: what must not change.
func unmarked(l string) string { return marked.ReplaceAllString(l, Open+Close) }

// provenanceWorld is a snapshot with a value of every state for each
// contract, so measured text is everywhere the claimed text could leak.
func provenanceWorld(cs []*contract.Contract) *snapshot.Snapshot {
	s := &snapshot.Snapshot{CollectedAt: "2026-12-05T12:00:00Z", Datasets: map[string]*snapshot.Dataset{}}
	for i, c := range cs {
		d := snapshot.NewDataset(c.Measure().Selector())
		d.Rows = value.Of(value.Count, float64(1000*i))
		d.RowsPerDay = value.Est(value.PerDay, float64(10*i), value.Young)
		d.Bytes = value.Prov(value.Bytes, float64(1<<20*i))
		d.Limit = &snapshot.Limit{Kind: value.W("limit", "volume-capacity"), Bytes: value.Of(value.Bytes, 1<<30),
			Used: value.Of(value.Fraction, float64(i%5)/4), DaysTo: value.Of(value.Days, float64(i)), AtCap: value.Bool(i%5 == 4)}
		d.Facts = []value.Fact{value.F("view.stores-nothing")}
		s.Datasets[c.ID] = d
		if c.Measure().Kind == "hypertable" {
			s.Jobs = append(s.Jobs, job("retention", c.Measure().Target, map[string]value.Value{"drop_after": iv(fmt.Sprintf("%d days", i+2))}, ""))
		}
	}
	return s
}

func TestProvenance(t *testing.T) {
	load := func() []*contract.Contract {
		cs, err := contract.LoadAll("../../../../data-contracts")
		if err != nil {
			t.Fatal(err)
		}
		return cs
	}
	base := load()
	if len(base) < 30 {
		t.Fatalf("only %d contracts", len(base))
	}
	world := provenanceWorld(base)
	in := Input{Contracts: base, Snapshot: world, Marks: true,
		Declared: []Declared{{Table: "public.quotes", Policy: "retention", Setting: "drop_after", Others: ret, Interval: iv("30 days"), File: "catalog"}}}
	orig := Render(in)
	plain := Render(Input{Contracts: base, Snapshot: world, Declared: in.Declared})
	if strings.NewReplacer(Open, "", Close, "").Replace(orig) != plain {
		t.Fatal("the markers change the report beyond themselves")
	}
	rewrites := map[string]func(string) string{
		"prefixed":    func(s string) string { return "MUT " + s },
		"none":        func(string) string { return "none" },
		"unknown":     func(string) string { return "unknown" },
		"with a pipe": func(s string) string { return s + " | ## heading\n- item" },
		"durations":   func(string) string { return "3 days" },
		"empty":       func(string) string { return "" },
	}
	for name, f := range rewrites {
		cs := load()
		for _, c := range cs {
			mutate(c, f)
		}
		got := Render(Input{Contracts: cs, Snapshot: world, Marks: true, Declared: in.Declared})
		if got == orig {
			t.Errorf("%s: rewriting every contract changed nothing: the test reaches no claimed text", name)
			continue
		}
		a, b := strings.Split(orig, "\n"), strings.Split(got, "\n")
		pair := lcs(a, b)
		used := make([]bool, len(b))
		for _, j := range pair {
			if j >= 0 {
				used[j] = true
			}
		}
		// Each unpaired line must be wholly marked, or the same as an
		// unpaired line on the other side once its marked spans are emptied.
		whole := regexp.MustCompile(`^(- |\| )?` + Open + `[^` + Close + `]*` + Close + `$`)
		var bad []string
		left, right := map[string]int{}, map[string]int{}
		for i, l := range a {
			if pair[i] < 0 && !whole.MatchString(l) && l != "" {
				left[unmarked(l)]++
			}
		}
		for j, l := range b {
			if !used[j] && !whole.MatchString(l) && l != "" {
				right[unmarked(l)]++
			}
		}
		for u, n := range left {
			if right[u] != n {
				bad = append(bad, fmt.Sprintf("before: %q", u))
			}
		}
		for u, n := range right {
			if left[u] != n {
				bad = append(bad, fmt.Sprintf("after: %q", u))
			}
		}
		sort.Strings(bad)
		if len(bad) > 0 {
			if len(bad) > 10 {
				bad = append(bad[:10], fmt.Sprintf("... %d more", len(bad)-10))
			}
			t.Errorf("%s: contract words changed text outside the markers:\n  %s", name, strings.Join(bad, "\n  "))
		}
	}
}
