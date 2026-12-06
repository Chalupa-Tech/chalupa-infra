package collect

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// The generator (brief 2026-12-read-layer-primitives, "The generator"):
// faults that keep every answer well formed and make it wrong. The fault
// injection test deletes and garbles fields; these duplicate, rename,
// swap and empty them, the way a real cluster answers wrongly.
//
// Its oracle, value by value: a value the fault invalidates is not read in
// the faulted run, or the run stops. A value that differs from the healthy
// run and still reads as known fails the test, unless it is the same
// value at lower trust (measured to provisional or estimate). A dataset
// whose facts change must carry the problem that says why.

// mutation is one well-formed wrong answer.
type mutation struct {
	name  string
	apply func(any) (any, bool) // false: does not apply to this body
}

// wordValues are the strings that are words of a closed set the register
// keeps: replacing one with a word outside the set is an unknown enum.
func wordValues() map[string]bool {
	out := map[string]bool{}
	for set, ws := range value.Words {
		if strings.HasPrefix(set, "limit") || set == "job.setting" {
			continue // chosen by the collector, not read
		}
		for _, w := range ws {
			out[w] = true
		}
	}
	return out
}

func clone(v any) any {
	b, _ := json.Marshal(v)
	out, _ := decodeAny(b)
	return out
}

// arrays lists every array of objects in v, by pattern.
func arrays(v any, path string, out map[string]bool) {
	switch x := v.(type) {
	case map[string]any:
		for k, e := range x {
			p := k
			if path != "" {
				p = path + "." + k
			}
			arrays(e, p, out)
		}
	case []any:
		if len(x) > 0 {
			if _, ok := x[0].(map[string]any); ok {
				out[path] = true
			}
		}
		for _, e := range x {
			arrays(e, path+"[]", out)
		}
	}
}

// at applies f to every value at pattern p (see edit).
func at(v any, p string, f func(any) any) any {
	if p == "" {
		return f(v) // the body itself is the list
	}
	return edit(v, "", p, func(e any) (any, bool) { return f(e), true })
}

// bump changes every number except an identity (id), so a copy bumped is
// the same thing saying something else.
func bump(v any) any {
	switch x := v.(type) {
	case map[string]any:
		out := map[string]any{}
		for k, e := range x {
			if k == "id" {
				out[k] = e
				continue
			}
			out[k] = bump(e)
		}
		return out
	case []any:
		out := make([]any, len(x))
		for i, e := range x {
			out[i] = bump(e)
		}
		return out
	case json.Number:
		if f, err := x.Float64(); err == nil {
			return json.Number(fmt.Sprint(f + 1))
		}
	}
	return v
}

func mutationsFor(route string, docs []any) []mutation {
	var ms []mutation
	pats := map[string]bool{}
	for _, d := range docs {
		arrays(d, "", pats)
	}
	ps := make([]string, 0, len(pats))
	for p := range pats {
		ps = append(ps, p)
	}
	sort.Strings(ps)
	for _, p := range ps {
		p := p
		// a list entry twice, and twice with every number changed: the same
		// thing reported twice, or two things under one identity
		for _, disagree := range []bool{false, true} {
			disagree := disagree
			name := "duplicate " + p
			if disagree {
				name = "disagreeing duplicate " + p
			}
			ms = append(ms, mutation{name, func(v any) (any, bool) {
				applied := false
				return at(v, p, func(e any) any {
					a, ok := e.([]any)
					if !ok || len(a) == 0 {
						return e
					}
					extra := clone(a[0])
					if disagree {
						extra = bump(extra)
					}
					applied = true
					return append(append([]any{}, a...), extra)
				}), applied
			}})
		}
		// two entries trade uids: every reference by uid now points at the
		// other one
		ms = append(ms, mutation{"swapped uids " + p, func(v any) (any, bool) {
			applied := false
			return at(v, p, func(e any) any {
				a, ok := e.([]any)
				if !ok || len(a) < 2 {
					return e
				}
				a = clone(a).([]any)
				m0, _ := a[0].(map[string]any)["metadata"].(map[string]any)
				m1, _ := a[1].(map[string]any)["metadata"].(map[string]any)
				if m0 == nil || m1 == nil || m0["uid"] == nil || m1["uid"] == nil {
					return e
				}
				m0["uid"], m1["uid"] = m1["uid"], m0["uid"]
				applied = true
				return a
			}), applied
		}})
	}
	// every condition list emptied
	ms = append(ms, mutation{"emptied conditions", func(v any) (any, bool) {
		applied := false
		var walk func(any) any
		walk = func(x any) any {
			switch y := x.(type) {
			case map[string]any:
				out := map[string]any{}
				for k, e := range y {
					if k == "conditions" {
						if _, ok := e.([]any); ok {
							out[k], applied = []any{}, true
							continue
						}
					}
					out[k] = walk(e)
				}
				return out
			case []any:
				out := make([]any, len(y))
				for i, e := range y {
					out[i] = walk(e)
				}
				return out
			}
			return x
		}
		return walk(v), applied
	}})
	// a word of a closed set replaced by one outside it
	words := wordValues()
	ms = append(ms, mutation{"unknown words", func(v any) (any, bool) {
		applied := false
		var walk func(any) any
		walk = func(x any) any {
			switch y := x.(type) {
			case map[string]any:
				out := map[string]any{}
				for k, e := range y {
					if s, ok := e.(string); ok && words[s] && k != "name" && k != "kind" {
						out[k], applied = s+"Unheard", true
						continue
					}
					out[k] = walk(e)
				}
				return out
			case []any:
				out := make([]any, len(y))
				for i, e := range y {
					out[i] = walk(e)
				}
				return out
			}
			return x
		}
		return walk(v), applied
	}})
	return ms
}

// rebuildDocs joins documents as the world serves them, one per line.
func rebuildDocs(docs []any) []byte {
	var parts []string
	for _, d := range docs {
		b, _ := json.Marshal(d)
		parts = append(parts, string(b))
	}
	return []byte(strings.Join(parts, "\n") + "\n")
}

// streamFaults are faults of one document of several: a SQL bracket token
// that differs between before and after, and a NATS server whose copy of a
// stream's configuration disagrees with the others'.
func streamFaults(route string, docs []any) []mutation {
	var ms []mutation
	if strings.HasPrefix(route, "sql ") && len(docs) == 3 {
		for _, f := range []string{"started", "db", "rel", "parts"} {
			f := f
			ms = append(ms, mutation{"bracket: " + f + " changed after the read", func(any) (any, bool) {
				after, ok := clone(docs[2]).(map[string]any)
				if !ok || after[f] == nil {
					return nil, false
				}
				if ps, ok := after[f].([]any); ok {
					after[f] = append(ps, "99999") // a partition attached during the scan
				} else {
					after[f] = "moved"
				}
				return []any{docs[0], docs[1], after}, true
			}})
		}
	}
	if strings.HasPrefix(route, "jsz ") && len(docs) == 1 {
		ms = append(ms, mutation{"disagreeing copy: stream config", func(any) (any, bool) {
			return []any{at(clone(docs[0]), "account_details[].stream_detail[].config", bump)}, true
		}})
	}
	return ms
}

// allowedKnownChange lists mutations under which a known value may change,
// with the reason the new value is right.
var allowedKnownChange = map[string]string{
	"jobs emptied conditions": "a Job whose pods ended before Kubernetes wrote its terminal condition is unfinished (K7); the fixture's status.succeeded is a count, not a verdict",
}

func TestGenerator(t *testing.T) {
	hc := collector(&world{})
	healthy, err := hc.Collect()
	if err != nil {
		t.Fatal(err)
	}
	ht := tree(healthy)
	runs, failures, stopped := 0, 0, 0
	for i, call := range hc.Calls() {
		route := routeOf(call.Args)
		body, _ := (&world{}).Kubectl(call.Args...)
		_, parts := bodyParts(body)
		var docs []any
		for _, p := range parts {
			v, ok := decodeAny(p)
			if !ok {
				docs = nil
				break
			}
			docs = append(docs, v)
		}
		if len(docs) == 0 {
			continue // exposition text: the fault injection test covers it
		}
		var ms []mutation
		if len(docs) == 1 {
			for _, m := range mutationsFor(route, docs) {
				m := m
				ms = append(ms, mutation{m.name, func(any) (any, bool) {
					v, ok := m.apply(clone(docs[0]))
					return []any{v}, ok
				}})
			}
		} else if !strings.HasPrefix(route, "sql ") || len(docs) != 3 {
			// several lines, one row each (LogsQL): the lines are the list
			for _, m := range mutationsFor(route, []any{docs}) {
				m := m
				ms = append(ms, mutation{m.name, func(any) (any, bool) {
					v, ok := m.apply(clone(docs))
					return v, ok
				}})
			}
		} else {
			// several documents (SQL: token, rows, token): mutate the rows
			for _, m := range mutationsFor(route, docs[1:2]) {
				m := m
				ms = append(ms, mutation{m.name, func(any) (any, bool) {
					v, ok := m.apply(clone(docs[1]))
					return []any{docs[0], v, docs[2]}, ok
				}})
			}
		}
		ms = append(ms, streamFaults(route, docs)...)
		for _, m := range ms {
			out, ok := m.apply(nil)
			if !ok {
				continue
			}
			faultedBody := rebuildDocs(out.([]any))
			runs++
			fw := &faulted{w: &world{}, target: i, fault: func([]byte) ([]byte, error) { return faultedBody, nil }}
			c := &Collector{R: fw, Cfg: DefaultConfig, Contracts: contracts(), Site: site(), Now: hc.Now}
			s, err := c.Collect()
			name := fmt.Sprintf("call %d %s (%s), %s", i, call.Read, route, m.name)
			if err != nil {
				stopped++
				continue
			}
			if why := allowedKnownChange[route+" "+m.name]; why != "" {
				continue
			}
			ft := tree(s)
			notRead["volumes"], notRead["nodes"] = s.VolumesNotRead, s.NodesNotRead
			var bad []string
			downgradeOK = true
			ex := excuser(ft)
			diff(ht, ft, "", func(p string) bool { return ex(p) || saysWhy(ht, ft, p) }, &bad)
			downgradeOK = false
			if len(bad) > 0 {
				failures++
				sort.Strings(bad)
				if len(bad) > 40 {
					bad = append(bad[:40], fmt.Sprintf("... %d more", len(bad)-40))
				}
				t.Errorf("%s:\n  %s", name, strings.Join(bad, "\n  "))
			}
		}
	}
	t.Logf("%d calls, %d generated faults, %d stopped the run, %d failed the oracle", len(hc.Calls()), runs, stopped, failures)
	if runs < 200 {
		t.Errorf("only %d generated faults", runs)
	}
}

// saysWhy excuses a structural change under a dataset that is visibly less
// known than in the healthy run: it holds more values that are not read.
func saysWhy(h, f map[string]any, p string) bool {
	parts := strings.Split(p, "/")
	if len(parts) < 3 || parts[1] != "datasets" {
		return false
	}
	hd, _ := h["datasets"].(map[string]any)[parts[2]]
	fd, _ := f["datasets"].(map[string]any)[parts[2]]
	return unread(fd) > unread(hd)
}

func unread(v any) int {
	n := 0
	switch x := v.(type) {
	case map[string]any:
		if isValue(x) && (x["state"] == "not-read" || x["state"] == "withheld") {
			return 1
		}
		for _, e := range x {
			n += unread(e)
		}
	case []any:
		for _, e := range x {
			n += unread(e)
		}
	}
	return n
}
