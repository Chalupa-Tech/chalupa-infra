package collect

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
)

// faulted is the world with the n-th call's answer replaced.
type faulted struct {
	w      *world
	target int
	fault  func([]byte) ([]byte, error)
	n      int
}

func (f *faulted) Kubectl(args ...string) ([]byte, error) {
	b, err := f.w.Kubectl(args...)
	i := f.n
	f.n++
	if i == f.target && err == nil {
		return f.fault(b)
	}
	return b, err
}

type fault struct {
	name string
	// class: "required" (the change must show as an error or not read),
	// "optional" (absence is a valid world: anything goes), "unused" (the
	// output must not change).
	class string
	apply func([]byte) ([]byte, error)
}

// bodyParts splits an answer of several JSON lines (a psql answer: token,
// rows, token; a LogsQL answer) into its documents.
func bodyParts(b []byte) (prefix []byte, docs [][]byte) {
	s := string(b)
	if strings.Count(strings.TrimSpace(s), "\n") > 0 && strings.HasPrefix(strings.TrimSpace(s), "{") {
		var out [][]byte
		for _, l := range strings.Split(strings.TrimSpace(s), "\n") {
			out = append(out, []byte(l))
		}
		return nil, out
	}
	return nil, [][]byte{b}
}

func decodeAny(b []byte) (any, bool) {
	d := json.NewDecoder(bytes.NewReader(b))
	d.UseNumber()
	var v any
	if d.Decode(&v) != nil {
		return nil, false
	}
	return v, true
}

// patterns lists every key path in v, arrays elided as [].
func patterns(v any, path string, out map[string]bool) {
	switch x := v.(type) {
	case map[string]any:
		for k, e := range x {
			p := k
			if path != "" {
				p = path + "." + k
			}
			out[p] = true
			patterns(e, p, out)
		}
	case []any:
		for _, e := range x {
			patterns(e, path+"[]", out)
		}
	}
}

// edit applies f to every value at pattern p; f returns the new value and
// whether to keep the key.
func edit(v any, path, p string, f func(any) (any, bool)) any {
	switch x := v.(type) {
	case map[string]any:
		out := map[string]any{}
		for k, e := range x {
			kp := k
			if path != "" {
				kp = path + "." + k
			}
			if kp == p {
				if nv, keep := f(e); keep {
					out[k] = nv
				}
				continue
			}
			out[k] = edit(e, kp, p, f)
		}
		return out
	case []any:
		out := make([]any, len(x))
		for i, e := range x {
			out[i] = edit(e, path+"[]", p, f)
		}
		return out
	}
	return v
}

func hasNumberAt(v any, path, p string) bool {
	found := false
	edit(v, path, p, func(e any) (any, bool) {
		if _, ok := e.(json.Number); ok {
			found = true
		}
		return e, true
	})
	return found
}

// classify says what deleting pattern p may do, from how the recipes read it.
func classify(access map[string]bool, p string) string {
	if _, ok := access[p]; !ok {
		for a := p; strings.Contains(a, "."); {
			a = a[:strings.LastIndex(a, ".")]
			if _, whole := access[a+".*"]; whole {
				return "optional" // an entry of a map read as data
			}
		}
	}
	if req, ok := access[p]; ok {
		if req {
			return "required"
		}
		return "optional"
	}
	seen, req := false, false
	for a, r := range access {
		if strings.HasPrefix(a, p+".") || strings.HasPrefix(a, p+"[]") {
			seen, req = true, req || r
		}
	}
	switch {
	case req:
		return "required"
	case seen:
		return "optional"
	}
	return "unused"
}

var sampleLine = regexp.MustCompile(`^([a-zA-Z_:][a-zA-Z0-9_:]*(\{[^}]*\})?) (\S+)$`)

func faultsFor(body []byte, access map[string]bool) []fault {
	fs := []fault{
		{"error", "required", func([]byte) ([]byte, error) { return nil, errors.New("fault") }},
		{"empty body", "required", func([]byte) ([]byte, error) { return []byte(""), nil }},
		{"{}", "required", func([]byte) ([]byte, error) { return []byte("{}"), nil }},
	}
	prefix, docs := bodyParts(body)
	if _, ok := decodeAny(docs[0]); !ok {
		// Prometheus exposition text
		lines := strings.Split(string(body), "\n")
		fs = append(fs, fault{"sample timestamps", "unused", func([]byte) ([]byte, error) {
			out := make([]string, len(lines))
			for i, l := range lines {
				out[i] = l
				if sampleLine.MatchString(l) {
					out[i] = l + " 1764000000000"
				}
			}
			return []byte(strings.Join(out, "\n")), nil
		}})
		metrics := map[string]bool{}
		for _, l := range lines {
			if m := sampleLine.FindStringSubmatch(l); m != nil {
				metrics[strings.SplitN(m[1], "{", 2)[0]] = true
			}
		}
		for m := range metrics {
			m := m
			fs = append(fs, fault{"garbled " + m, "required", func([]byte) ([]byte, error) {
				out := make([]string, len(lines))
				for i, l := range lines {
					out[i] = l
					if sm := sampleLine.FindStringSubmatch(l); sm != nil && strings.SplitN(sm[1], "{", 2)[0] == m {
						out[i] = sm[1] + " x1"
					}
				}
				return []byte(strings.Join(out, "\n")), nil
			}})
		}
		return fs
	}
	all := map[string]bool{}
	for _, d := range docs {
		v, _ := decodeAny(d)
		patterns(v, "", all)
	}
	rebuild := func(f func(any) any) ([]byte, error) {
		var parts []string
		for _, d := range docs {
			v, _ := decodeAny(d)
			b, _ := json.Marshal(f(v))
			parts = append(parts, string(b))
		}
		return append(append([]byte{}, prefix...), []byte(strings.Join(parts, "\n"))...), nil
	}
	ps := make([]string, 0, len(all))
	for p := range all {
		ps = append(ps, p)
	}
	sort.Strings(ps)
	for _, p := range ps {
		p := p
		fs = append(fs, fault{"delete " + p, classify(access, p), func([]byte) ([]byte, error) {
			return rebuild(func(v any) any { return edit(v, "", p, func(any) (any, bool) { return nil, false }) })
		}})
		v0, _ := decodeAny(docs[0])
		if hasNumberAt(v0, "", p) {
			class := "required"
			if classify(access, p) == "unused" {
				class = "unused"
			}
			fs = append(fs, fault{"garbled number " + p, class, func([]byte) ([]byte, error) {
				return rebuild(func(v any) any {
					return edit(v, "", p, func(e any) (any, bool) {
						if _, ok := e.(json.Number); ok {
							return "12x", true
						}
						return e, true
					})
				})
			}})
		}
	}
	return fs
}

// tree is a snapshot as generic JSON.
func tree(s *snapshot.Snapshot) map[string]any {
	b, _ := json.Marshal(s)
	var v map[string]any
	json.Unmarshal(b, &v)
	return v
}

func isValue(m map[string]any) bool { _, a := m["state"]; _, b := m["kind"]; return a && b }

func known(m map[string]any) bool {
	switch m["state"] {
	case "measured", "estimate", "provisional":
		return true
	}
	return false
}

// faultsFile pins what the loss of an optional field does where the oracle
// cannot tell it from a wrong answer: its diff is reviewed, as the
// generator's is.
const faultsFile = "testdata/faults.json"

// validAbsent are fields whose absence everywhere is still a real cluster,
// so deleting them may change the output without a problem.
var validAbsent = map[string]string{
	"backups items[].status":                               "a Backup the operator has not started has no status, and no phase",
	"etcd items[].status":                                  "a snapshot file still being written has no status and is not ready",
	"longhorn-engines items[].status":                      "an engine just created has no replica modes yet",
	"jsz nats-0 account_details[].stream_detail[].cluster": "a copy with no cluster block names no leader: the stream's counts are then provisional",
	"jsz nats-1 account_details[].stream_detail[].cluster": "a copy with no cluster block names no leader: the stream's counts are then provisional",
	"jsz nats-2 account_details[].stream_detail[].cluster": "a copy with no cluster block names no leader: the stream's counts are then provisional",
}

func TestFaultInjection(t *testing.T) {
	t.Parallel()
	hw := &world{}
	hc := collector(hw)
	healthy, err := hc.Collect()
	if err != nil {
		t.Fatal(err)
	}
	ht := flatten(tree(healthy))
	calls := hc.Calls()
	runs, failures := 0, 0
	pinned, got, keys := map[string]expectation{}, map[string]expectation{}, map[string]int{}
	if !*updateGenerator {
		pinned = readExpectations(t, faultsFile)
	}
	for i, call := range calls {
		// the answer as the world serves it: completed, and bracketed
		body, _ := (&world{}).Kubectl(call.Args...)
		for _, ft := range faultsFor(body, call.Access()) {
			runs++
			fw := &faulted{w: &world{}, target: i, fault: ft.apply}
			c := &Collector{R: source.Answering(fw.Kubectl), Cfg: DefaultConfig, Contracts: contracts(), Site: site(), Now: hc.Now}
			s, err := c.Collect()
			name := fmt.Sprintf("call %d %s (%s), fault %q [%s]", i, call.Read, routeOf(call.Args), ft.name, ft.class)
			if err != nil {
				if ft.class == "unused" {
					t.Errorf("%s: stopped the run, but the field is not read: %v", name, err)
					failures++
				} else if !stopSaysWhy(err.Error(), call.Read) {
					t.Errorf("%s: the run stopped, and its error does not name the read: %v", name, err)
					failures++
				}
				continue
			}
			f := flatten(tree(s))
			var bad []string
			// an optional field, or one a real cluster may lack: what its
			// loss does is judged by the same oracle, and where that forbids
			// the change, by the expectation (testdata/faults.json) reviewed
			lawful := ft.class == "optional" || strings.HasPrefix(ft.name, "delete ") && validAbsent[routeOf(call.Args)+" "+strings.TrimPrefix(ft.name, "delete ")] != ""
			key := ""
			if lawful {
				if bad = violations(ht, f, call.Read, false, nil); len(bad) == 0 {
					continue
				}
				key = routeOf(call.Args) + " | " + ft.name
				if keys[key]++; keys[key] > 1 {
					key = fmt.Sprintf("%s #%d", key, keys[key])
				}
				got[key] = expectation{Changes: changes(ht, f)}
				if want, ok := pinned[key]; ok || *updateGenerator {
					if bad = nil; ok && !*updateGenerator {
						bad = meets(want, ht, f)
					}
				}
			}
			switch {
			case lawful:
			case ft.class == "unused":
				for p, fv := range changes(ht, f) {
					bad = append(bad, fmt.Sprintf("%s: %s became %s, and the field is not read", p, orLost(ht[p]), orLost(fv)))
				}
				sort.Strings(bad)
			default:
				bad = violations(ht, f, call.Read, false, nil)
			}
			if len(bad) > 0 {
				failures++
				if failures <= 40 {
					sort.Strings(bad)
					if len(bad) > 4 {
						bad = append(bad[:4], fmt.Sprintf("... %d more", len(bad)-4))
					}
					t.Errorf("%s:\n  %s", name, strings.Join(bad, "\n  "))
				}
			}
		}
	}
	for k := range pinned {
		if _, ok := got[k]; !ok {
			t.Errorf("%s: expected in %s, and the fault no longer changes anything the oracle forbids", k, faultsFile)
		}
	}
	if *updateGenerator && failures == 0 {
		writeExpectations(t, faultsFile, got)
	}
	t.Logf("%d calls, %d faulted runs, %d of optional fields pinned, %d failed", len(calls), runs, len(got), failures)
	if runs < 300 {
		t.Errorf("only %d faulted runs: the healthy world is too thin to exercise the decoders", runs)
	}
}
