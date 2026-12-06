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

// diff lists every change between healthy and faulted that is not allowed:
// a value that changed and still reads as known, or a structural change
// (a fact, row or entry added or lost) without the problem or flag that
// says why.
func diff(h, f any, path string, excused func(string) bool, out *[]string) {
	hm, hIsMap := h.(map[string]any)
	fm, fIsMap := f.(map[string]any)
	if hIsMap && fIsMap && isValue(hm) && isValue(fm) {
		hb, _ := json.Marshal(hm)
		fb, _ := json.Marshal(fm)
		if !bytes.Equal(hb, fb) && known(fm) && !tableNotRead(path) && !(downgradeOK && downgrade(hm, fm)) {
			*out = append(*out, fmt.Sprintf("%s: %s became %s", path, hb, fb))
		}
		return
	}
	switch {
	case hIsMap && fIsMap:
		keys := map[string]bool{}
		for k := range hm {
			keys[k] = true
		}
		for k := range fm {
			keys[k] = true
		}
		for k := range keys {
			p := path + "/" + k
			_, inH := hm[k]
			_, inF := fm[k]
			if inH != inF {
				if k == "problems" || k == "warnings" || k == "volumesNotRead" || k == "nodesNotRead" || excused(p) {
					continue
				}
				*out = append(*out, p+": present in one run only")
				continue
			}
			diff(hm[k], fm[k], p, excused, out)
		}
	default:
		ha, hIsArr := h.([]any)
		fa, fIsArr := f.([]any)
		if hIsArr && fIsArr {
			if len(ha) != len(fa) {
				if !excused(path) {
					*out = append(*out, fmt.Sprintf("%s: %d entries became %d", path, len(ha), len(fa)))
				}
				return
			}
			for i := range ha {
				diff(ha[i], fa[i], fmt.Sprintf("%s[%d]", path, i), excused, out)
			}
			return
		}
		hb, _ := json.Marshal(h)
		fb, _ := json.Marshal(f)
		if !bytes.Equal(hb, fb) && !excused(path) {
			*out = append(*out, fmt.Sprintf("%s: %s became %s", path, hb, fb))
		}
	}
}

// downgradeOK lets a value keep its number or text at lower trust
// (measured to provisional or estimate): the generator's oracle.
var downgradeOK bool

func downgrade(h, f map[string]any) bool {
	if h["state"] != "measured" || (f["state"] != "provisional" && f["state"] != "estimate") {
		return false
	}
	return fmt.Sprint(h["num"]) == fmt.Sprint(f["num"]) && fmt.Sprint(h["text"]) == fmt.Sprint(f["text"])
}

// notRead holds, for the run being compared, whether the volume and node
// tables are marked not read: the report then says in bold that the table
// is empty or partial, so its rows prove nothing either way.
var notRead = map[string]bool{}

func tableNotRead(path string) bool {
	for _, t := range []string{"volumes", "nodes"} {
		if strings.HasPrefix(path, "/"+t+"[") && notRead[t] {
			return true
		}
	}
	return false
}

// excuser allows a structural change under a dataset that records a
// problem, and under the volume or node table when it is marked not read
// or the run has warnings.
func excuser(f map[string]any) func(string) bool {
	return func(p string) bool {
		parts := strings.Split(p, "/")
		if len(parts) >= 3 && parts[1] == "datasets" {
			d, _ := f["datasets"].(map[string]any)[parts[2]].(map[string]any)
			pr, _ := d["problems"].([]any)
			return len(pr) > 0
		}
		if len(parts) >= 2 && (strings.HasPrefix(parts[1], "volumes") || strings.HasPrefix(parts[1], "nodes")) {
			w, _ := f["warnings"].([]any)
			return f["volumesNotRead"] == true || f["nodesNotRead"] == true || len(w) > 0
		}
		return false
	}
}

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
	hw := &world{}
	hc := collector(hw)
	healthy, err := hc.Collect()
	if err != nil {
		t.Fatal(err)
	}
	ht := tree(healthy)
	calls := hc.Calls()
	runs, failures := 0, 0
	for i, call := range calls {
		// the answer as the world serves it: completed, and bracketed
		body, _ := (&world{}).Kubectl(call.Args...)
		for _, ft := range faultsFor(body, call.Access()) {
			runs++
			fw := &faulted{w: &world{}, target: i, fault: ft.apply}
			c := &Collector{R: fw, Cfg: DefaultConfig, Contracts: contracts(), Site: site(), Now: hc.Now}
			s, err := c.Collect()
			name := fmt.Sprintf("call %d %s (%s), fault %q [%s]", i, call.Read, routeOf(call.Args), ft.name, ft.class)
			if err != nil {
				if ft.class == "unused" {
					t.Errorf("%s: stopped the run, but the field is not read: %v", name, err)
					failures++
				}
				continue
			}
			ftree := tree(s)
			notRead["volumes"], notRead["nodes"] = s.VolumesNotRead, s.NodesNotRead
			var bad []string
			if strings.HasPrefix(ft.name, "delete ") && validAbsent[routeOf(call.Args)+" "+strings.TrimPrefix(ft.name, "delete ")] != "" {
				continue
			}
			switch ft.class {
			case "optional":
				continue
			case "unused":
				diff(ht, ftree, "", func(string) bool { return false }, &bad)
			default:
				diff(ht, ftree, "", excuser(ftree), &bad)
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
	t.Logf("%d calls, %d faulted runs, %d failed", len(calls), runs, failures)
	if runs < 300 {
		t.Errorf("only %d faulted runs: the healthy world is too thin to exercise the decoders", runs)
	}
}
