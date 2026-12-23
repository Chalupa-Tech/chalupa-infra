package collect

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

// The oracle the fault test and the generator share (phase 1h, Codex
// review 345 #15). A snapshot is flattened to its leaves, each a whole
// value.Value payload (a list's items included) or a scalar, with rows
// keyed by their identity, not their position: a row added or lost then
// shows as that row, and every other row is still compared.

// flat is a snapshot's leaves: path -> canonical JSON.
type flat map[string]string

func flatten(v any) flat {
	out := flat{}
	flattenAt(v, "", out)
	return out
}

func flattenAt(v any, path string, out flat) {
	switch x := v.(type) {
	case map[string]any:
		if isValue(x) || isProblem(x) || len(x) == 0 {
			out[path] = canon(x)
			return
		}
		for k, e := range x {
			flattenAt(e, path+"/"+k, out)
		}
	case []any:
		if len(x) == 0 {
			out[path] = "[]"
			return
		}
		seen := map[string]int{}
		for i, e := range x {
			k := rowKey(e, i)
			seen[k]++
			if seen[k] > 1 {
				k = fmt.Sprintf("%s#%d", k, seen[k])
			}
			flattenAt(e, path+"["+k+"]", out)
		}
	default:
		out[path] = canon(x)
	}
}

func canon(v any) string { b, _ := json.Marshal(v); return string(b) }

func isProblem(m map[string]any) bool {
	_, r := m["read"]
	_, k := m["kind"]
	return r && k && len(m) == 2
}

// rowKey is a row's identity: its name, its id, a fact's key or a
// problem's read and kind; a row whose name was not read keeps its place.
func rowKey(e any, i int) string {
	m, ok := e.(map[string]any)
	if !ok {
		return fmt.Sprint(i)
	}
	for _, f := range []string{"name", "id"} {
		if n, ok := m[f].(map[string]any); ok && isValue(n) {
			if t, ok := n["text"].(string); ok && t != "" {
				return t
			}
			if x, ok := n["num"]; ok {
				return f + "=" + fmt.Sprint(x)
			}
		}
	}
	if k, ok := m["key"].(string); ok {
		// a fact is its phrase and the names it is about
		args, _ := m["args"].(map[string]any)
		var ns []string
		for _, a := range args {
			if v, ok := a.(map[string]any); ok && v["kind"] == "name" {
				if t, ok := v["text"].(string); ok {
					ns = append(ns, t)
				}
			}
		}
		sort.Strings(ns)
		if len(ns) > 0 {
			return k + "(" + strings.Join(ns, ",") + ")"
		}
		return k
	}
	if isProblem(m) {
		return fmt.Sprint(m["read"], " ", m["kind"])
	}
	return fmt.Sprint(i)
}

// leafNotKnown: the leaf is a value that is not read or withheld. Not
// applicable is a statement (there is nothing to measure), so a value
// that becomes n/a under a wrong answer has changed, not been invalidated.
func leafNotKnown(s string) bool {
	var m map[string]any
	if json.Unmarshal([]byte(s), &m) != nil || !isValue(m) {
		return false
	}
	return m["state"] == "not-read" || m["state"] == "withheld"
}

// trust orders the known states, most trusted first.
var trust = map[any]int{"measured": 0, "estimate": 1, "provisional": 2}

// downgraded: f is h at lower trust (measured to estimate or provisional,
// estimate to provisional) with the reason it is, the whole payload
// otherwise equal, each list item likewise no more trusted than before.
func downgraded(h, f string) bool {
	var hv, fv any
	if json.Unmarshal([]byte(h), &hv) != nil || json.Unmarshal([]byte(f), &fv) != nil {
		return false
	}
	lower := false
	var strip func(h, f any) (any, any, bool)
	strip = func(h, f any) (any, any, bool) {
		hm, ok1 := h.(map[string]any)
		fm, ok2 := f.(map[string]any)
		if !ok1 || !ok2 || !isValue(hm) || !isValue(fm) {
			return h, f, false
		}
		th, okh := trust[hm["state"]]
		tf, okf := trust[fm["state"]]
		if !okh || !okf || tf < th {
			return h, f, false
		}
		if tf > th && fm["why"] == nil {
			return h, f, false // lower trust without its reason
		}
		lower = lower || tf > th
		hm, fm = clone(hm).(map[string]any), clone(fm).(map[string]any)
		for _, k := range []string{"state", "why"} {
			delete(hm, k)
			delete(fm, k)
		}
		hi, _ := hm["items"].([]any)
		fi, _ := fm["items"].([]any)
		if len(hi) != len(fi) {
			return h, f, false
		}
		for i := range hi {
			a, b, ok := strip(hi[i], fi[i])
			if !ok {
				return h, f, false
			}
			hi[i], fi[i] = a, b
		}
		return hm, fm, true
	}
	a, b, ok := strip(hv, fv)
	return ok && lower && canon(a) == canon(b)
}

// changes is every leaf that differs: path -> the faulted leaf, or "" when
// the faulted run lost it.
func changes(h, f flat) map[string]string {
	out := map[string]string{}
	for p, hv := range h {
		if fv, ok := f[p]; !ok {
			out[p] = ""
		} else if fv != hv {
			out[p] = fv
		}
	}
	for p, fv := range f {
		if _, ok := h[p]; !ok {
			out[p] = fv
		}
	}
	return out
}

func isSayWhy(p string) bool {
	return strings.Contains(p, "/problems[") || strings.HasPrefix(p, "/warnings[") ||
		p == "/volumesNotRead" || p == "/nodesNotRead" || strings.HasSuffix(p, "/problems") || p == "/warnings"
}

// saysWhy: the faulted run records, where p lives, a problem or warning
// naming the faulted read (read), or marks p's table as not read. Only
// that excuses a row added or lost; an unrelated unread value or warning
// does not.
func saysWhy(f flat, p, read string) bool {
	for _, r := range readFamily(read) {
		if saysWhy1(f, p, r) {
			return true
		}
	}
	return false
}

// readFamily is a read's id and the ids of the families it belongs to:
// jsz:nats-0 is one of the reads a problem names as jsz.
func readFamily(read string) []string {
	out := []string{read}
	for i := len(read) - 1; i > 0; i-- {
		if read[i] == ':' {
			out = append(out, read[:i])
		}
	}
	return out
}

func saysWhy1(f flat, p, read string) bool {
	parts := strings.SplitN(strings.TrimPrefix(p, "/"), "/", 3)
	if len(parts) >= 2 && parts[0] == "datasets" {
		// a shared Kubernetes list the dataset needs was not read whole;
		// which of the lists (claims, volumes, Longhorn's) is at fault
		// cannot always be told, and the problem names the inventory
		if strings.HasPrefix(read, "kube:") && hasSuffixKey(f, "/datasets/"+parts[1]+"/problems[", " inventory]") {
			return true
		}
		return hasPrefixKey(f, "/datasets/"+parts[1]+"/problems["+read+" ")
	}
	switch {
	case strings.HasPrefix(p, "/volumes[") && f["/volumesNotRead"] == "true",
		strings.HasPrefix(p, "/nodes[") && f["/nodesNotRead"] == "true":
		return true
	}
	return hasPrefixKey(f, "/warnings["+read+" ")
}

func hasSuffixKey(f flat, prefix, suffix string) bool {
	for k := range f {
		if strings.HasPrefix(k, prefix) && strings.HasSuffix(k, suffix) {
			return true
		}
	}
	return false
}

func hasPrefixKey(f flat, prefix string) bool {
	for k := range f {
		if strings.HasPrefix(k, prefix) {
			return true
		}
	}
	return false
}

// rowOf is the table row a path lies in (a stream, consumer, relation,
// job, volume or node, keyed by identity), or "" when it lies in none.
func rowOf(p string) string {
	for _, t := range []string{"/consumers[", "/streams[", "/relations[", "/jobs[", "/volumes[", "/nodes["} {
		if i := strings.LastIndex(p, t); i >= 0 {
			if j := strings.Index(p[i+len(t):], "]"); j >= 0 {
				return p[:i+len(t)+j+1]
			}
		}
	}
	return ""
}

// factOf is the fact a path lies in, or "".
func factOf(p string) string {
	if i := strings.Index(p, "/facts["); i >= 0 {
		if j := strings.Index(p[i:], "]/"); j >= 0 {
			return p[:i+j+1]
		}
	}
	return ""
}

// rowsAdded: the table row lies in has a row the healthy run did not.
func rowsAdded(h, f flat, row string) bool {
	table := row[:strings.LastIndex(row, "[")+1]
	for p := range f {
		if r := rowOf(p); strings.HasPrefix(r, table) && !hasPrefixKey(h, r+"/") {
			return true
		}
	}
	return false
}

// factNotKnown: the fact is there and one of its arguments is not known,
// so the sentence itself says something could not be read.
func factNotKnown(f flat, fact string) bool {
	for k, v := range f {
		if strings.HasPrefix(k, fact+"/args/") && leafNotKnown(v) {
			return true
		}
	}
	return false
}

// violations is every change the oracle forbids for a fault of read:
//   - a value that changed and still reads as known, or became not
//     applicable, unless it is the same payload at lower trust or allowed
//     names it with a reason;
//   - a row added whose identity is known, without a problem naming read
//     where it lives (an undeclared name is withheld: counted, not
//     written);
//   - a row lost without a problem naming read, unless the fault gave
//     the object another identity (renamed) and the table has a row for it
//     under that one;
//   - a problem the healthy run had that is gone;
//   - a fact (a sentence of the report) that came or went without a
//     problem naming read, unless one of its own arguments says it is not
//     known, or allowed names the fact with a reason.
func violations(h, f flat, read string, renamed bool, allowed map[string]string) []string {
	var bad []string
	ch := changes(h, f)
	for p, fv := range ch {
		hv, inH := h[p]
		row := rowOf(p)
		fact := factOf(p)
		factMoved := fact != "" && (h[fact+"/key"] == "") != (f[fact+"/key"] == "")
		rowAdded := row != "" && !hasPrefixKey(h, row+"/")
		rowLost := row != "" && !hasPrefixKey(f, row+"/")
		switch {
		case isSayWhy(p):
			if inH && fv == "" && hv != "[]" && hv != "false" {
				bad = append(bad, p+": the healthy run's problem is gone")
			}
		case allowed[p] != "":
		case factMoved:
			if !saysWhy(f, p, read) && allowed[fact] == "" && !factNotKnown(f, fact) {
				bad = append(bad, fmt.Sprintf("%s: a fact that came or went without a problem naming %s", p, read))
			}
		case rowAdded:
			if !leafNotKnown(f[row+"/name"]) && !saysWhy(f, p, read) {
				bad = append(bad, fmt.Sprintf("%s: a row added under a known name without a problem naming %s", p, read))
			}
		case rowLost:
			if !(renamed && rowsAdded(h, f, row)) && !saysWhy(f, p, read) {
				bad = append(bad, fmt.Sprintf("%s: a row lost without a problem naming %s", p, read))
			}
		case fv != "" && leafNotKnown(fv):
		case fv == "" || !inH:
			if !saysWhy(f, p, read) {
				what := "added"
				if fv == "" {
					what = "lost"
				}
				bad = append(bad, fmt.Sprintf("%s: %s without a problem naming %s", p, what, read))
			}
		case downgraded(hv, fv):
		default:
			bad = append(bad, fmt.Sprintf("%s: %s became %s", p, hv, fv))
		}
	}
	sort.Strings(bad)
	return bad
}
