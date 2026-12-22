package collect

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// The generator (brief 2026-12-read-layer-primitives, "The generator"):
// faults that keep every answer well formed and make it wrong. The fault
// injection test deletes and garbles fields; these duplicate, rename,
// swap, contradict and empty them, the way a real cluster answers wrongly.
//
// Its oracle has two parts (phase 1h, Codex review 345 #15).
//
// The principle (violations, oracle_test.go): a value that changed must
// read as not known, unless it is the same payload at lower trust or
// allowedKnownChange names it with a reason; a row added or lost needs a
// problem naming the faulted read where it lives.
//
// The expectations (testdata/generator.json): for every mutation, the
// values it invalidates and what each becomes, or that the run stops.
// A collector must invalidate every value named there and change nothing
// else; an answer that is unchanged where a value must be invalidated
// fails. The file is written from a reviewed collector with
// -update-generator, and its diff is the review of what a change to the
// collector does to wrong answers. TestBrokenCollectors (restore_test.go)
// proves the expectations fail collectors with known defects restored.

var updateGenerator = flag.Bool("update-generator", false, "rewrite testdata/generator.json from this collector")

const generatorFile = "testdata/generator.json"

// mutation is one well-formed wrong answer.
type mutation struct {
	name  string
	apply func(any) (any, bool) // false: does not apply to this body
}

// wordSet is the closed set a word belongs to, for the sets the register
// reads (limit and job.setting are chosen by the collector, not read).
func wordSet(s string) []string {
	var sets []string
	for set := range value.Words {
		sets = append(sets, set)
	}
	sort.Strings(sets)
	for _, set := range sets {
		if strings.HasPrefix(set, "limit") || set == "job.setting" {
			continue
		}
		for _, w := range value.Words[set] {
			if w == s {
				return value.Words[set]
			}
		}
	}
	return nil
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

// identityKeys name what an entry is, not what it says: a disagreeing
// copy keeps them, so it is the same thing saying something else.
var identityKeys = map[string]bool{"metadata": true, "name": true, "id": true, "uid": true, "namespace": true,
	"kind": true, "apiVersion": true, "type": true, "stream_name": true, "server_id": true, "server_name": true,
	"metric": true, "view": true, "ht": true}

// alternatives collects, per key, every distinct string the body holds
// under that key: a disagreeing copy says another of them (another
// server as leader, another subject), so it stays well formed.
func alternatives(v any, key string, out map[string][]string) {
	switch x := v.(type) {
	case map[string]any:
		for k, e := range x {
			alternatives(e, k, out)
		}
	case []any:
		for _, e := range x {
			alternatives(e, key, out)
		}
	case string:
		for _, s := range out[key] {
			if s == x {
				return
			}
		}
		out[key] = append(out[key], x)
	}
}

func other(s string, among []string) (string, bool) {
	for i, w := range among {
		if w == s {
			for j := 1; j < len(among); j++ {
				if o := among[(i+j)%len(among)]; o != s {
					return o, true
				}
			}
		}
	}
	return "", false
}

// disagree changes everything an entry says except its identity: every
// number, flag, time, word (to another of its set) and string (to another
// the body holds under the same key).
func disagree(v any, key string, alts map[string][]string) any {
	switch x := v.(type) {
	case map[string]any:
		out := map[string]any{}
		for k, e := range x {
			if identityKeys[k] {
				out[k] = e
				continue
			}
			// a sample's evaluation time is the query's, not the sample's:
			// "evaluated at another time" varies it on its own
			if pair, ok := e.([]any); ok && k == "value" && len(pair) == 2 {
				out[k] = []any{pair[0], disagree(pair[1], k, alts)}
				continue
			}
			out[k] = disagree(e, k, alts)
		}
		return out
	case []any:
		out := make([]any, len(x))
		for i, e := range x {
			out[i] = disagree(e, key, alts)
		}
		return out
	case json.Number:
		// written as the sources write it: a whole number stays an
		// integer's text, never a float's exponent form
		if i, err := strconv.ParseInt(string(x), 10, 64); err == nil {
			return json.Number(strconv.FormatInt(i+1, 10))
		}
		if f, err := x.Float64(); err == nil {
			return json.Number(strconv.FormatFloat(f+1, 'f', -1, 64))
		}
	case bool:
		return !x
	case string:
		if t, err := time.Parse(time.RFC3339Nano, x); err == nil {
			return t.Add(time.Hour).Format(time.RFC3339Nano)
		}
		if o, ok := other(x, wordSet(x)); ok {
			return o
		}
		if o, ok := other(x, alts[key]); ok {
			return o
		}
	}
	return v
}

// rename gives an entry another identity: its name, or every label of a
// series, or the relation it describes.
func rename(e any) (any, bool) {
	m, ok := clone(e).(map[string]any)
	if !ok {
		return e, false
	}
	if md, ok := m["metadata"].(map[string]any); ok {
		if n, ok := md["name"].(string); ok {
			md["name"] = n + "-renamed"
			return m, true
		}
	}
	for _, k := range []string{"name", "ht", "view", "hypertable"} {
		if n, ok := m[k].(string); ok {
			m[k] = n + "-renamed"
			return m, true
		}
	}
	if ls, ok := m["metric"].(map[string]any); ok && len(ls) > 0 {
		for k, l := range ls {
			if s, ok := l.(string); ok && k != "__name__" {
				ls[k] = s + "-renamed"
			}
		}
		return m, true
	}
	return e, false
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
	alts := map[string][]string{}
	for _, d := range docs {
		alternatives(d, "", alts)
	}
	for _, p := range ps {
		p := p
		// a list entry twice, and twice saying something else: the same
		// thing reported twice, or two things under one identity
		for _, dis := range []bool{false, true} {
			dis := dis
			name := "duplicate " + p
			if dis {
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
					if dis {
						extra = disagree(extra, "", alts)
					}
					applied = true
					return append(append([]any{}, a...), extra)
				}), applied
			}})
		}
		// the first entry under another identity: what it described is
		// gone, and something undeclared is there
		ms = append(ms, mutation{"renamed " + p, func(v any) (any, bool) {
			applied := false
			return at(v, p, func(e any) any {
				a, ok := e.([]any)
				if !ok || len(a) == 0 {
					return e
				}
				r, ok := rename(a[0])
				if !ok {
					return e
				}
				applied = true
				return append([]any{r}, a[1:]...)
			}), applied
		}})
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
	// a metric answer evaluated a minute away from the instant asked: its
	// values cannot be joined with the others (Codex review 345 #3)
	ms = append(ms, mutation{"evaluated at another time", func(v any) (any, bool) {
		applied := false
		return at(v, "data.result", func(e any) any {
			a, ok := e.([]any)
			if !ok {
				return e
			}
			a = clone(a).([]any)
			for _, r := range a {
				m, _ := r.(map[string]any)
				if pair, ok := m["value"].([]any); ok && len(pair) == 2 {
					if t, ok := pair[0].(json.Number); ok {
						if f, err := t.Float64(); err == nil {
							pair[0], applied = json.Number(fmt.Sprint(f+60)), true
						}
					}
				}
			}
			return a
		}), applied
	}})
	// a word of a closed set replaced by one outside it
	ms = append(ms, mutation{"unknown words", func(v any) (any, bool) {
		applied := false
		var walk func(any) any
		walk = func(x any) any {
			switch y := x.(type) {
			case map[string]any:
				out := map[string]any{}
				for k, e := range y {
					if s, ok := e.(string); ok && wordSet(s) != nil && k != "name" && k != "kind" {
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
	// an API answer that says it did not succeed, or may be incomplete,
	// with its data intact (Q1, Q2a)
	for _, f := range []struct {
		name string
		set  func(map[string]any)
	}{
		{"status error", func(m map[string]any) { m["status"] = "error" }},
		{"warnings", func(m map[string]any) { m["warnings"] = []any{"some series were dropped"} }},
		{"isPartial", func(m map[string]any) { m["isPartial"] = true }},
	} {
		f := f
		ms = append(ms, mutation{"answer: " + f.name, func(v any) (any, bool) {
			m, ok := clone(v).(map[string]any)
			if !ok || m["status"] != "success" {
				return v, false
			}
			f.set(m)
			return m, true
		}})
	}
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
		alts := map[string][]string{}
		alternatives(docs[0], "", alts)
		ms = append(ms, mutation{"disagreeing copy: stream config", func(any) (any, bool) {
			return []any{at(clone(docs[0]), "account_details[].stream_detail[].config", func(e any) any { return disagree(e, "config", alts) })}, true
		}})
	}
	return ms
}

// allowedKnownChange names, per mutation, the values that may change and
// still read as known, and the facts that may come or go, each with the
// reason the new answer is right.
var allowedKnownChange = func() map[string]map[string]string {
	const other = "/datasets/obs.vl/facts[log.other]/args/lines"
	const named = "/datasets/obs.vl/facts[log.workload(schwab-ddowell/go-paper-trader)]"
	workload := func(why string) map[string]string {
		return map[string]string{other: why + ": its lines move into the lines counted, not named, which is what log.other is",
			named: why + ": it is not named"}
	}
	const oneOwner = "a workload is named only while the API server shows one owner running a container of that name in scope, and this answer does not show go-paper-trader so"
	consumers := map[string]string{}
	for _, st := range []string{"nats.events", "nats.market", "nats.tokens"} {
		consumers["/datasets/"+st+"/facts[consumer]"] = "a consumer one server holds and no other lists is a real one (a one-replica consumer lives on one server), so a renamed copy is one more consumer, its name withheld"
	}
	return map[string]map[string]string{
		"pods | renamed items[].spec.containers":                        workload("a container named in the spec with no status of its own may be running, so the name has two owners"),
		"pods | duplicate items[].status.containerStatuses":             workload(oneOwner),
		"pods | disagreeing duplicate items[].status.containerStatuses": workload(oneOwner),
		"pods | renamed items[].status.containerStatuses":               workload(oneOwner),
		"pods | unknown words":                                          workload(oneOwner),
		"logsql | disagreeing duplicate ":                               {other: "the duplicate is a line for an in-scope container that is not running: it is counted, not named, which is what log.other is, and nothing in the answer can show a line the store returns false"},
		"jobs | emptied conditions": {
			"/datasets/backups.openbao/facts[cron.latest]/args/run": "a Job whose pods ended before Kubernetes wrote its terminal condition is unfinished (K7); the fixture's status.succeeded is a count, not a verdict",
		},
		"jsz nats-0 | renamed account_details[].stream_detail[].consumer_detail": consumers,
		"jsz nats-1 | renamed account_details[].stream_detail[].consumer_detail": consumers,
		"jsz nats-2 | renamed account_details[].stream_detail[].consumer_detail": consumers,
		"pvcs | unknown words": {
			"/datasets/obs.vt/facts[volume.young(observability/server-volume-victoria-traces-vt-single-server-0)]": "a claim whose phase is no Kubernetes word is not said to be bound, and the note on a young volume is of a bound one; volume.phase says the phase was not read",
		},
		"backups | unknown words": {
			"/datasets/backups.cnpg/facts[backup.phase]":       "a phase that is no CloudNativePG word is counted under backup.other-phase",
			"/datasets/backups.cnpg/facts[backup.phase#2]":     "a phase that is no CloudNativePG word is counted under backup.other-phase",
			"/datasets/backups.cnpg/facts[backup.other-phase]": "it counts the Backups whose phase is none of CloudNativePG's words",
		},
	}
}()

// expectation is what one mutation must do: stop the run, or change
// exactly these leaves to these payloads ("" is lost).
type expectation struct {
	Stops   string            `json:"stops,omitempty"` // the error the run stops with
	Changes map[string]string `json:"changes,omitempty"`
}

func (e expectation) does() string {
	if e.Stops == "" {
		return "answer"
	}
	return "stop with " + strconv.Quote(e.Stops)
}

// stopSaysWhy: a run that stops on a wrong answer names the read that was
// wrong, or it stopped for something else.
func stopSaysWhy(err, read string) bool {
	for _, r := range readFamily(read) {
		if strings.Contains(err, r) {
			return true
		}
	}
	return false
}

// generated is one generated fault: the call it replaces and its body.
type generated struct {
	key   string // route | mutation, unique
	call  int
	read  string
	route string
	body  []byte
}

// generate lists every generated fault of a healthy fake collection.
func generate(t *testing.T) ([]generated, *Collector) {
	hc := collector(&world{})
	if _, err := hc.Collect(); err != nil {
		t.Fatal(err)
	}
	var out []generated
	seen := map[string]int{}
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
			v, ok := m.apply(nil)
			if !ok {
				continue
			}
			key := route + " | " + m.name
			if seen[key]++; seen[key] > 1 {
				key = fmt.Sprintf("%s #%d", key, seen[key])
			}
			out = append(out, generated{key: key, call: i, read: call.Read, route: route, body: rebuildDocs(v.([]any))})
		}
	}
	return out, hc
}

func readExpectations(t *testing.T, file string) map[string]expectation {
	b, err := os.ReadFile(file)
	if err != nil {
		t.Fatalf("%v: run go test ./internal/collect -run 'TestGenerator|TestFaultInjection' -update-generator", err)
	}
	var ex map[string]expectation
	if err := json.Unmarshal(b, &ex); err != nil {
		t.Fatal(err)
	}
	return ex
}

func writeExpectations(t *testing.T, file string, got map[string]expectation) {
	b, _ := json.MarshalIndent(got, "", " ")
	if err := os.MkdirAll("testdata", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, append(b, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
}

// meets checks one faulted run against its expectation: every leaf the
// expectation names has become exactly that payload, its state and reason
// included (a value not read for another reason was refused by another
// check), and every other leaf is unchanged.
func meets(ex expectation, h, f flat) []string {
	var bad []string
	got := changes(h, f)
	for p, want := range ex.Changes {
		fv, changed := got[p]
		switch {
		case changed && fv == want:
		case !changed:
			bad = append(bad, fmt.Sprintf("%s: unchanged (%s), must become %s", p, h[p], orLost(want)))
		default:
			bad = append(bad, fmt.Sprintf("%s: became %s, must become %s", p, orLost(fv), orLost(want)))
		}
	}
	for p, fv := range got {
		if _, ok := ex.Changes[p]; !ok {
			bad = append(bad, fmt.Sprintf("%s: %s became %s, and nothing expects it to change", p, orLost(h[p]), orLost(fv)))
		}
	}
	sort.Strings(bad)
	return bad
}

func orLost(s string) string {
	if s == "" {
		return "(absent)"
	}
	return s
}

func TestGenerator(t *testing.T) {
	t.Parallel()
	gs, hc := generate(t)
	healthy, _ := collector(&world{}).Collect()
	h := flatten(tree(healthy))
	var ex map[string]expectation
	if !*updateGenerator {
		ex = readExpectations(t, generatorFile)
	}
	got := map[string]expectation{}
	stopped, failures, invalidating := 0, 0, 0
	for _, g := range gs {
		body := g.body
		fw := &faulted{w: &world{}, target: g.call, fault: func([]byte) ([]byte, error) { return body, nil }}
		c := &Collector{R: source.Answering(fw.Kubectl), Cfg: DefaultConfig, Contracts: contracts(), Site: site(), Now: hc.Now}
		s, err := c.Collect()
		var bad []string
		if err != nil {
			stopped++
			got[g.key] = expectation{Stops: err.Error()}
			// a fault expected to answer that stops the run is a change
			// too: a collector that stops on everything must not pass
			// (Codex review 369 #3), nor one that stops for another reason
			if want, ok := ex[g.key]; ok && want.Stops != err.Error() && !*updateGenerator {
				bad = append(bad, fmt.Sprintf("the run must %s, and it stopped: %v", want.does(), err))
			}
			if !stopSaysWhy(err.Error(), g.read) {
				bad = append(bad, fmt.Sprintf("the run stopped, and its error does not name %s: %v", g.read, err))
			}
		} else {
			f := flatten(tree(s))
			e := expectation{Changes: changes(h, f)}
			got[g.key] = e
			if len(e.Changes) > 0 {
				invalidating++
			}
			bad = violations(h, f, g.read, strings.Contains(g.key, "| renamed "), allowedKnownChange[g.key])
			if want, ok := ex[g.key]; ok && !*updateGenerator {
				if want.Stops != "" {
					bad = append(bad, "the run must "+want.does()+", and it answered")
				} else {
					bad = append(bad, meets(want, h, f)...)
				}
			}
		}
		if _, ok := ex[g.key]; !ok && !*updateGenerator {
			bad = append(bad, "no expectation: run go test -run TestGenerator -update-generator and review the diff")
		}
		if len(bad) > 0 {
			failures++
			if len(bad) > 40 {
				bad = append(bad[:40], fmt.Sprintf("... %d more", len(bad)-40))
			}
			t.Errorf("call %d %s, %s:\n  %s", g.call, g.read, g.key, strings.Join(bad, "\n  "))
		}
	}
	for k := range ex {
		if _, ok := got[k]; !ok {
			t.Errorf("%s: expected in %s, but no longer generated", k, generatorFile)
		}
	}
	t.Logf("%d calls, %d generated faults, %d stopped the run, %d changed the answer, %d failed the oracle",
		len(hc.Calls()), len(gs), stopped, invalidating, failures)
	if len(gs) < 200 {
		t.Errorf("only %d generated faults", len(gs))
	}
	if *updateGenerator && failures == 0 {
		writeExpectations(t, generatorFile, got)
	}
}
