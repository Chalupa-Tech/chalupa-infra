package source

import (
	"bytes"
	"encoding/json"
	"io"
	"k8s.io/apimachinery/pkg/api/resource"
	"math"
	"regexp"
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
	// prov marks a document read from a copy that is not the source of
	// truth (a NATS follower): every value made from it is provisional, not
	// only the ones a recipe remembers to mark (brief P6, e2#24, e4#36).
	prov bool
}

// Provisional marks d and everything read through it as from a follower.
func (d *Doc) Provisional() *Doc {
	if d == nil {
		return nil
	}
	c := *d
	c.prov = true
	return &c
}

// state gives a value made from d d's provenance.
func (d *Doc) state(v value.Value) value.Value {
	if d != nil && d.prov {
		return value.As(v, value.Provisional, value.Follower)
	}
	return v
}

type sink struct {
	read     string
	problems map[string]string // path -> what was wrong
	access   map[string]bool   // path pattern -> required by some access
	// rows: the response is the rows of an SQL query, whose every column is
	// there, null or not: one that is absent is a fault, never a null
	rows bool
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
// or null; bad is true when something on the way is not an object, or when
// an SQL row does not have the column.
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
			return nil, full, false, !has && d.s.rows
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

// opt reads an optional field. ok is false when it is absent or null;
// bad is true when something on the way is not an object, which is a
// problem: an optional accessor then answers "not read", never "absent".
func (d *Doc) opt(path string) (any, string, bool) {
	v, full, ok, _ := d.optBad(path)
	return v, full, ok
}

func (d *Doc) optBad(path string) (any, string, bool, bool) {
	v, full, ok, bad := d.lookup(path, false)
	if bad {
		d.fail(full, "not an object on the way, or a column the row does not have")
	}
	return v, full, ok, bad
}

func (d *Doc) child(v any, path string) *Doc { return &Doc{v: v, path: path, s: d.s, prov: d.prov} }

// Has reports a present, non-null field without requiring it.
func (d *Doc) has(path string) bool { _, _, ok := d.opt(path); return ok }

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
	v, full, ok, _ := d.optBad(path)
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
func (d *Doc) str(path string) (string, bool) {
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
func (d *Doc) optStr(path string) (string, bool) {
	v, full, ok, bad := d.optBad(path)
	if !ok {
		return "", !bad
	}
	s, isStr := v.(string)
	if !isStr {
		d.fail(full, "not a string")
		return "", false
	}
	return s, true
}

// StrMap is an object of strings at path; absent is empty.
func (d *Doc) strMap(path string) (map[string]string, bool) {
	v, full, ok, bad := d.optBad(path)
	// The map's entries are data, not fields: removing one is another
	// valid answer, which the fault test must not treat as a fault.
	if _, seen := d.s.access[full+".*"]; !seen {
		d.s.access[full+".*"] = false
	}
	out := map[string]string{}
	if !ok {
		return out, !bad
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
func (d *Doc) boolean(path string) (bool, bool) {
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
func (d *Doc) optBool(path string) (bool, bool) {
	v, full, ok, bad := d.optBad(path)
	if !ok {
		return false, !bad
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
func (d *Doc) float(path string) (float64, bool) {
	v, full, ok := d.req(path)
	if !ok {
		return 0, false
	}
	// from the number's own text: a float that would write back another
	// number is not that number
	n, isNum := v.(json.Number)
	if !isNum {
		d.fail(full, "not a number")
		return 0, false
	}
	r, ok := exactNumber(string(n))
	if !ok {
		d.fail(full, "not a number")
		return 0, false
	}
	f, ok := value.Keeps(r)
	if !ok {
		d.fail(full, "more digits than a value keeps")
		return 0, false
	}
	return f, true
}

// Int is the whole number at path (required), read from the number's own
// text: never through a float, which rounds above 2^53 (finding e2#65).
func (d *Doc) integer(path string) (int64, bool) {
	v, full, ok := d.req(path)
	if !ok {
		return 0, false
	}
	n, isNum := v.(json.Number)
	if !isNum {
		d.fail(full, "not a number")
		return 0, false
	}
	i, err := strconv.ParseInt(string(n), 10, 64)
	if err != nil {
		d.fail(full, "not a whole number in range")
		return 0, false
	}
	return i, true
}

// OptInt is the whole number at path; absent is def.
func (d *Doc) optInt(path string, def int64) (int64, bool) {
	_, _, ok, bad := d.optBad(path)
	if !ok {
		return def, !bad
	}
	return d.integer(path)
}

// Num is the number at path as a measured value of kind k; a negative
// count or size is malformed.
func (d *Doc) Num(path string, k value.Kind) value.Value { return d.state(d.num0(path, k)) }

func (d *Doc) num0(path string, k value.Kind) value.Value {
	if k == value.Count || k == value.Bytes {
		return d.whole0(path, k)
	}
	f, ok := d.float(path)
	if !ok {
		return value.Unread(k, value.Missing)
	}
	return value.Of(k, f)
}

// whole0 is a count or size read from the number's own text, never through
// a float (Codex review 345 #10): "5.0000000000000001" is not 5, and a
// number past float64's exact integers is malformed, not rounded to one.
// A whole number written with a fraction or an exponent ("5.0", "5e0") is
// refused too: the sources write counts as integers.
func (d *Doc) whole0(path string, k value.Kind) value.Value {
	v, full, ok := d.req(path)
	if !ok {
		return value.Unread(k, value.Missing)
	}
	n, isNum := v.(json.Number)
	if !isNum {
		d.fail(full, "not a number")
		return value.Unread(k, value.Missing)
	}
	i, err := strconv.ParseInt(string(n), 10, 64)
	switch {
	case err != nil:
		d.fail(full, "not a whole number in range")
		return value.Unread(k, value.Missing)
	case i < 0:
		d.fail(full, "negative")
		return value.Unread(k, value.Missing)
	case i >= value.MaxExact:
		d.fail(full, "past the exact integers")
		return value.Unread(k, value.Missing)
	}
	return value.Of(k, float64(i))
}

// OptNum is Num with absence meaning the value given.
func (d *Doc) OptNum(path string, k value.Kind, absent value.Value) value.Value {
	return d.state(d.optNum0(path, k, absent))
}

func (d *Doc) optNum0(path string, k value.Kind, absent value.Value) value.Value {
	_, _, ok, bad := d.optBad(path)
	if bad {
		return value.Unread(k, value.Missing)
	}
	if !ok {
		return absent
	}
	return d.Num(path, k)
}

// Time is the RFC 3339 time at path (required). The zero time some APIs
// write for "none" is not applicable, not a moment.
func (d *Doc) Time(path string) value.Value { return d.state(d.time0(path)) }

func (d *Doc) time0(path string) value.Value {
	s, ok := d.str(path)
	if !ok {
		return value.Unread(value.Time, value.Missing)
	}
	return d.timeOf(path, s)
}

// TimeOrNone is the time at path (required) from an owner that writes
// Go's zero time for "none": NATS's state.first_ts of a stream holding no
// message. That zero time is not applicable, not a sentinel; the Unix
// epoch and any other malformed time still fail. Use it only where the
// owner documents the zero time so (the live run of session 466 showed
// NATS does).
func (d *Doc) TimeOrNone(path string) value.Value {
	if s, ok := d.str(path); ok && s == goZeroTime {
		return d.state(value.NA(value.Time, value.Empty))
	}
	return d.Time(path)
}

const goZeroTime = "0001-01-01T00:00:00Z"

// OptTime is the time at path; absent or empty is "never" (not applicable).
func (d *Doc) OptTime(path string) value.Value { return d.state(d.optTime0(path)) }

func (d *Doc) optTime0(path string) value.Value {
	s, ok := d.optStr(path)
	if !ok {
		return value.Unread(value.Time, value.Missing)
	}
	if s == "" {
		return value.NA(value.Time, value.Empty)
	}
	return d.timeOf(path, s)
}

// OptRowTime is the time at path of a table's rows; null is "never" (not
// applicable), and an empty text or a column that is not there is no time. A row can be of any day a calendar has, so the
// Unix epoch and the days before it are times here: prices go back to 1969.
// Only the year of Go's zero time is still a time nobody set.
func (d *Doc) OptRowTime(path string) value.Value { return d.state(d.optRowTime0(path)) }

func (d *Doc) optRowTime0(path string) value.Value {
	if _, _, ok, bad := d.optBad(path); !ok && !bad {
		return value.NA(value.Time, value.Empty)
	}
	s, ok := d.optStr(path)
	if !ok {
		return value.Unread(value.Time, value.Missing)
	}
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil || t.Year() <= 1 {
		d.fail(join(d.path, path), "not a row's time")
		return value.Unread(value.Time, value.Missing)
	}
	return value.At(t)
}

func (d *Doc) timeOf(path, s string) value.Value {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		d.fail(join(d.path, path), "not an RFC 3339 time")
		return value.Unread(value.Time, value.Missing)
	}
	// Go's zero time and the Unix epoch are what a writer prints for a
	// time it never set: a sentinel, not a moment anything happened
	// (Codex review 345 #8).
	if t.IsZero() || !t.After(time.Unix(0, 0)) {
		d.fail(join(d.path, path), "a zero-time sentinel")
		return value.Unread(value.Time, value.Missing)
	}
	return value.At(t)
}

// Word is the string at path as a word of set (required); a string outside
// the set is withheld, not a problem: the response is well formed.
func (d *Doc) Word(path, set string) value.Value { return d.state(d.word0(path, set)) }

func (d *Doc) word0(path, set string) value.Value {
	s, ok := d.str(path)
	if !ok {
		return value.UnreadWord(set, value.Missing)
	}
	return value.W(set, s)
}

// OptWord is Word with absence meaning the word given.
func (d *Doc) OptWord(path, set, absent string) value.Value {
	return d.state(d.optWord0(path, set, absent))
}

func (d *Doc) optWord0(path, set, absent string) value.Value {
	s, ok := d.optStr(path)
	if !ok {
		return value.UnreadWord(set, value.Missing)
	}
	if !d.has(path) {
		s = absent
	}
	return value.W(set, s)
}

// Name is the string at path as a checked name (required).
func (d *Doc) Name(n value.Names, k value.NameKind, path, scope string) value.Value {
	return d.state(d.name0(n, k, path, scope))
}

func (d *Doc) name0(n value.Names, k value.NameKind, path, scope string) value.Value {
	s, ok := d.str(path)
	if !ok {
		return value.UnreadName(k, value.Missing)
	}
	return n.N(k, s, scope)
}

// SelfName is the document itself (an array element) as a checked name.
func (d *Doc) SelfName(n value.Names, k value.NameKind, scope string) value.Value {
	return d.state(d.selfName0(n, k, scope))
}

func (d *Doc) selfName0(n value.Names, k value.NameKind, scope string) value.Value {
	s, ok := d.strSelf()
	if !ok {
		return value.UnreadName(k, value.Missing)
	}
	return n.N(k, s, scope)
}

// SelfWord is this element as a word of set (an array of words); a word
// outside the set is a fault in the read.
func (d *Doc) selfWord(set string) (string, bool) {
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
func (d *Doc) Quantity(path string) value.Value { return d.state(d.quantity0(path)) }

func (d *Doc) quantity0(path string) value.Value {
	s, ok := d.str(path)
	if !ok {
		return value.Unread(value.Bytes, value.Missing)
	}
	n, ok := parseQuantity(s)
	if !ok {
		d.fail(join(d.path, path), "not a quantity")
		return value.Unread(value.Bytes, value.Missing)
	}
	return value.Of(value.Bytes, float64(n))
}

// parseQuantity parses a Kubernetes quantity with the owner's own parser,
// k8s.io/apimachinery's resource.ParseQuantity (brief source K8), not a
// port of its grammar: a port covered a subset and differed at the edges
// (Codex review 345 #11). It returns whole bytes rounded up, as
// Quantity.Value does. A negative quantity, one the owner clamped to the
// int64 maximum (it does so for any larger), or text over
// 64 bytes is not a size.
var reExponent = regexp.MustCompile(`[eE]([+-]?[0-9]+)$`)

func parseQuantity(s string) (int64, bool) {
	if len(s) > 64 {
		return 0, false
	}
	// the owner's parser narrows an exponent to int32 and expands it while
	// rounding: an exponent beyond 64 is refused before it runs (Codex
	// review 466 #6, #7)
	if m := reExponent.FindStringSubmatch(s); m != nil {
		if e, err := strconv.Atoi(m[1]); err != nil || e > 64 || e < -64 {
			return 0, false
		}
	}
	q, err := resource.ParseQuantity(s)
	if err != nil || q.Sign() < 0 || q.CmpInt64(math.MaxInt64) >= 0 {
		return 0, false
	}
	return q.Value(), true
}
