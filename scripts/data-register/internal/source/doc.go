package source

import (
	"bytes"
	"encoding/json"
	"io"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Doc is a decoded JSON document read through accessors that fail closed:
// a field an accessor requires that is absent, null or of the wrong type is
// a problem recorded against the read, and the accessor returns a Value
// that is not read (or false), never a zero. Optional accessors name what
// absence means; a present field of the wrong type is still a problem.
//
// Every access is recorded by path pattern (array indexes elided), so the
// fault-injection test knows which fields a recipe treats as optional.
type Doc struct {
	v    any
	path string
	s    *sink
}

type sink struct {
	read     string
	problems map[string]string // path -> what was wrong
	access   map[string]bool   // path pattern -> required by some access
}

// Decode parses one JSON document. A body that is not JSON is a decode
// problem for the read; its text goes nowhere.
func Decode(read string, b []byte) (*Doc, *Problem) {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return nil, &Problem{Read: read, Kind: NotJSON}
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, &Problem{Read: read, Kind: NotJSON} // trailing data
	}
	if !uniqueKeys(b) {
		// Two values for one key: which one a reader would take is a guess.
		return nil, &Problem{Read: read, Kind: Ambiguous}
	}
	return newDoc(read, v), nil
}

// uniqueKeys reports that no JSON object in b repeats a key.
func uniqueKeys(b []byte) bool {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.UseNumber()
	type frame struct {
		obj     bool
		keys    map[string]bool
		wantKey bool
	}
	var stack []*frame
	for {
		t, err := dec.Token()
		if err == io.EOF {
			return true
		}
		if err != nil {
			return false
		}
		var top *frame
		if len(stack) > 0 {
			top = stack[len(stack)-1]
		}
		switch x := t.(type) {
		case json.Delim:
			switch x {
			case '{', '[':
				if top != nil && top.obj {
					top.wantKey = true
				}
				stack = append(stack, &frame{obj: x == '{', keys: map[string]bool{}, wantKey: x == '{'})
				continue
			default:
				stack = stack[:len(stack)-1]
				if len(stack) > 0 && stack[len(stack)-1].obj {
					stack[len(stack)-1].wantKey = true
				}
				continue
			}
		case string:
			if top != nil && top.obj && top.wantKey {
				if top.keys[x] {
					return false
				}
				top.keys[x] = true
				top.wantKey = false
				continue
			}
		}
		if top != nil && top.obj {
			top.wantKey = true
		}
	}
}

func newDoc(read string, v any) *Doc {
	return &Doc{v: v, s: &sink{read: read, problems: map[string]string{}, access: map[string]bool{}}}
}

// Problems lists what the accessors found wrong, in path order, as at most
// one Problem: the fields are in the local log.
func (d *Doc) Problems() []Problem {
	if d == nil || len(d.s.problems) == 0 {
		return nil
	}
	return []Problem{{Read: d.s.read, Kind: Shape}}
}

func (d *Doc) count() int {
	if d == nil {
		return 0
	}
	return len(d.s.problems)
}

// OK reports that no accessor has found a fault in this response yet: a
// count or list built from it is whole only if it is still OK afterwards.
func (d *Doc) OK() bool { return d != nil && len(d.s.problems) == 0 }

// Detail lists each field problem, for the local log.
func (d *Doc) Detail() []string {
	var out []string
	for p, w := range d.s.problems {
		out = append(out, p+": "+w)
	}
	sort.Strings(out)
	return out
}

// Access is the recorded accesses: path pattern -> required.
func (d *Doc) Access() map[string]bool { return d.s.access }

func join(a, b string) string {
	if a == "" {
		return b
	}
	return a + "." + b
}

func (d *Doc) fail(path, what string) {
	if _, ok := d.s.problems[path]; !ok {
		d.s.problems[path] = what
	}
}

// lookup walks a dotted path. ok is false when a key on the way is absent
// or null; bad is true when something on the way is not an object.
func (d *Doc) lookup(path string, required bool) (v any, full string, ok bool, bad bool) {
	full = join(d.path, path)
	pat := full
	if prev, seen := d.s.access[pat]; !seen || (!prev && required) {
		d.s.access[pat] = required
	}
	cur := d.v
	for _, k := range strings.Split(path, ".") {
		m, isMap := cur.(map[string]any)
		if !isMap {
			return nil, full, false, cur != nil
		}
		x, has := m[k]
		if !has || x == nil {
			return nil, full, false, false
		}
		cur = x
	}
	return cur, full, true, false
}

func (d *Doc) req(path string) (any, string, bool) {
	v, full, ok, _ := d.lookup(path, true)
	if !ok {
		d.fail(full, "missing")
	}
	return v, full, ok
}

func (d *Doc) opt(path string) (any, string, bool) {
	v, full, ok, bad := d.lookup(path, false)
	if bad {
		d.fail(full, "not an object on the way")
	}
	return v, full, ok
}

func (d *Doc) child(v any, path string) *Doc { return &Doc{v: v, path: path, s: d.s} }

// Has reports a present, non-null field without requiring it.
func (d *Doc) Has(path string) bool { _, _, ok := d.opt(path); return ok }

// At is the object at path (required).
func (d *Doc) At(path string) *Doc {
	v, full, ok := d.req(path)
	if !ok {
		return d.child(nil, full)
	}
	if _, isMap := v.(map[string]any); !isMap {
		d.fail(full, "not an object")
		return d.child(nil, full)
	}
	return d.child(v, full)
}

// Items is the array at path (required); its elements' paths end in [].
func (d *Doc) Items(path string) []*Doc {
	v, full, ok := d.req(path)
	if !ok {
		return nil
	}
	return d.items(v, full)
}

// OptItems is the array at path, empty when absent.
func (d *Doc) OptItems(path string) []*Doc {
	v, full, ok := d.opt(path)
	if !ok {
		return nil
	}
	return d.items(v, full)
}

func (d *Doc) items(v any, full string) []*Doc {
	a, isArr := v.([]any)
	if !isArr {
		d.fail(full, "not an array")
		return nil
	}
	out := make([]*Doc, len(a))
	for i, x := range a {
		out[i] = d.child(x, full+"[]")
	}
	return out
}

// Elems is the document itself as an array (a psql result, a sample's value).
func (d *Doc) Elems() []*Doc {
	if d.v == nil {
		d.fail(d.path, "missing")
		return nil
	}
	return d.items(d.v, d.path)
}

// Str is the string at path (required).
func (d *Doc) Str(path string) (string, bool) {
	v, full, ok := d.req(path)
	if !ok {
		return "", false
	}
	s, isStr := v.(string)
	if !isStr {
		d.fail(full, "not a string")
		return "", false
	}
	return s, true
}

// OptStr is the string at path; absent is "" and ok. A present non-string
// is a problem and not ok.
func (d *Doc) OptStr(path string) (string, bool) {
	v, full, ok := d.opt(path)
	if !ok {
		return "", true
	}
	s, isStr := v.(string)
	if !isStr {
		d.fail(full, "not a string")
		return "", false
	}
	return s, true
}

// StrMap is an object of strings at path; absent is empty.
func (d *Doc) StrMap(path string) (map[string]string, bool) {
	v, full, ok := d.opt(path)
	// The map's entries are data, not fields: removing one is another
	// valid answer, which the fault test must not treat as a fault.
	if _, seen := d.s.access[full+".*"]; !seen {
		d.s.access[full+".*"] = false
	}
	out := map[string]string{}
	if !ok {
		return out, true
	}
	m, isMap := v.(map[string]any)
	if !isMap {
		d.fail(full, "not an object")
		return out, false
	}
	for k, x := range m {
		s, isStr := x.(string)
		if !isStr {
			d.fail(full, "not an object of strings")
			return out, false
		}
		out[k] = s
	}
	return out, true
}

// Bool is the boolean at path (required).
func (d *Doc) Bool(path string) (bool, bool) {
	v, full, ok := d.req(path)
	if !ok {
		return false, false
	}
	b, isB := v.(bool)
	if !isB {
		d.fail(full, "not a boolean")
		return false, false
	}
	return b, true
}

// OptBool is the boolean at path; absent is false.
func (d *Doc) OptBool(path string) (bool, bool) {
	v, full, ok := d.opt(path)
	if !ok {
		return false, true
	}
	b, isB := v.(bool)
	if !isB {
		d.fail(full, "not a boolean")
		return false, false
	}
	return b, true
}

func number(v any) (float64, bool) {
	n, isNum := v.(json.Number)
	if !isNum {
		return 0, false
	}
	f, err := strconv.ParseFloat(string(n), 64)
	if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
		return 0, false
	}
	return f, true
}

// Float is the number at path (required).
func (d *Doc) Float(path string) (float64, bool) {
	v, full, ok := d.req(path)
	if !ok {
		return 0, false
	}
	f, isNum := number(v)
	if !isNum {
		d.fail(full, "not a number")
		return 0, false
	}
	return f, true
}

// Int is the whole number at path (required).
func (d *Doc) Int(path string) (int64, bool) {
	f, ok := d.Float(path)
	if !ok {
		return 0, false
	}
	if f != math.Trunc(f) || math.Abs(f) > 1<<53 {
		d.fail(join(d.path, path), "not a whole number")
		return 0, false
	}
	return int64(f), true
}

// OptInt is the whole number at path; absent is def.
func (d *Doc) OptInt(path string, def int64) (int64, bool) {
	if !d.Has(path) {
		return def, true
	}
	return d.Int(path)
}

// Num is the number at path as a measured value of kind k; a negative
// count or size is malformed.
func (d *Doc) Num(path string, k value.Kind) value.Value {
	f, ok := d.Float(path)
	if !ok {
		return value.Unread(k, value.Missing)
	}
	if f < 0 && (k == value.Count || k == value.Bytes) {
		d.fail(join(d.path, path), "negative")
		return value.Unread(k, value.Missing)
	}
	if k == value.Count || k == value.Bytes {
		if f != math.Trunc(f) {
			d.fail(join(d.path, path), "not a whole number")
			return value.Unread(k, value.Missing)
		}
	}
	return value.Of(k, f)
}

// OptNum is Num with absence meaning the value given.
func (d *Doc) OptNum(path string, k value.Kind, absent value.Value) value.Value {
	if !d.Has(path) {
		return absent
	}
	return d.Num(path, k)
}

// Time is the RFC 3339 time at path (required). The zero time some APIs
// write for "none" is not applicable, not a moment.
func (d *Doc) Time(path string) value.Value {
	s, ok := d.Str(path)
	if !ok {
		return value.Unread(value.Time, value.Missing)
	}
	return d.timeOf(path, s)
}

// OptTime is the time at path; absent or empty is "never" (not applicable).
func (d *Doc) OptTime(path string) value.Value {
	s, ok := d.OptStr(path)
	if !ok {
		return value.Unread(value.Time, value.Missing)
	}
	if s == "" {
		return value.NA(value.Time, value.Empty)
	}
	return d.timeOf(path, s)
}

func (d *Doc) timeOf(path, s string) value.Value {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		d.fail(join(d.path, path), "not an RFC 3339 time")
		return value.Unread(value.Time, value.Missing)
	}
	return value.At(t)
}

// Word is the string at path as a word of set (required); a string outside
// the set is withheld, not a problem: the response is well formed.
func (d *Doc) Word(path, set string) value.Value {
	s, ok := d.Str(path)
	if !ok {
		return value.UnreadWord(set, value.Missing)
	}
	return value.W(set, s)
}

// OptWord is Word with absence meaning the word given.
func (d *Doc) OptWord(path, set, absent string) value.Value {
	s, ok := d.OptStr(path)
	if !ok {
		return value.UnreadWord(set, value.Missing)
	}
	if !d.Has(path) {
		s = absent
	}
	return value.W(set, s)
}

// Name is the string at path as a checked name (required).
func (d *Doc) Name(n value.Names, k value.NameKind, path, scope string) value.Value {
	s, ok := d.Str(path)
	if !ok {
		return value.UnreadName(k, value.Missing)
	}
	return n.N(k, s, scope)
}

// SelfName is the document itself (an array element) as a checked name.
func (d *Doc) SelfName(n value.Names, k value.NameKind, scope string) value.Value {
	s, ok := d.strSelf()
	if !ok {
		return value.UnreadName(k, value.Missing)
	}
	return n.N(k, s, scope)
}

// SelfWord is this element as a word of set (an array of words); a word
// outside the set is a fault in the read.
func (d *Doc) SelfWord(set string) (string, bool) {
	s, ok := d.strSelf()
	if ok && !value.InSet(set, s) {
		d.fail(d.path, "not a word of "+set)
		return "", false
	}
	return s, ok
}

// Fail records a fault a recipe found in this response that no accessor
// can see (a value that contradicts another).
func (d *Doc) Fail(path, what string) { d.fail(join(d.path, path), what) }

// Quantity is a Kubernetes quantity string at path as bytes (required).
func (d *Doc) Quantity(path string) value.Value {
	s, ok := d.Str(path)
	if !ok {
		return value.Unread(value.Bytes, value.Missing)
	}
	n, ok := ParseQuantity(s)
	if !ok {
		d.fail(join(d.path, path), "not a quantity")
		return value.Unread(value.Bytes, value.Missing)
	}
	return value.Of(value.Bytes, float64(n))
}

// ParseQuantity parses a Kubernetes quantity: a plain or decimal number with
// an optional k, M, G, T, P, E or Ki, Mi, Gi, Ti, Pi, Ei suffix.
func ParseQuantity(s string) (int64, bool) {
	s = strings.TrimSpace(s)
	mult := map[string]float64{
		"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40, "Pi": 1 << 50, "Ei": 1 << 60,
		"k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "P": 1e15, "E": 1e18,
	}
	num, m := s, 1.0
	for _, suf := range []string{"Ki", "Mi", "Gi", "Ti", "Pi", "Ei", "k", "M", "G", "T", "P", "E"} {
		if strings.HasSuffix(s, suf) {
			num, m = strings.TrimSuffix(s, suf), mult[suf]
			break
		}
	}
	if num == "" || strings.ContainsAny(num, "eE") {
		return 0, false
	}
	v, err := strconv.ParseFloat(num, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) || v < 0 || v*m >= math.MaxInt64 {
		return 0, false
	}
	return int64(v * m), true
}
