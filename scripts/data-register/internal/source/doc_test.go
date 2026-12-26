package source

import (
	"errors"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// fakeRunner answers each kubectl call by the last argument (the path of a
// raw read, or "json" for a get) looked up in answers, or by one body.
type fakeRunner struct {
	body []byte
	err  error
	// byArg maps a substring of the joined args to a body.
	byArg map[string][]byte
	calls [][]string
}

// on is a cluster that answers as r does.
func on(r interface {
	Kubectl(args ...string) ([]byte, error)
}) Runner {
	return Answering(r.Kubectl)
}

func (r *fakeRunner) Kubectl(args ...string) ([]byte, error) {
	r.calls = append(r.calls, args)
	if r.err != nil {
		return nil, r.err
	}
	joined := strings.Join(args, " ")
	for k, b := range r.byArg {
		if strings.Contains(joined, k) {
			return b, nil
		}
	}
	return r.body, nil
}

func mustDecode(t *testing.T, s string) *Doc {
	t.Helper()
	d, p := Decode("r1", []byte(s))
	if p != nil {
		t.Fatalf("decode %q: %v", s, p)
	}
	return d
}

func TestDecodeNotJSON(t *testing.T) {
	for _, s := range []string{"", "not json", `{"a":1} trailing`, `{"a":1}{"b":2}`, `{"a":1} 7`, `{`} {
		d, p := Decode("r1", []byte(s))
		if d != nil || p == nil || p.Kind != NotJSON || p.Read != "r1" {
			t.Errorf("%q: got %v %v", s, d, p)
		}
	}
	if d, p := Decode("r1", []byte("  {\"a\":1}\n ")); d == nil || p != nil {
		t.Errorf("trailing whitespace should be fine: %v", p)
	}
}

func TestRequiredAbsentOrNullIsOneShapeProblem(t *testing.T) {
	d := mustDecode(t, `{"n":null,"s":"x"}`)
	if v := d.Num("absent", value.Count); v.State != value.NotRead || v.Num != nil {
		t.Errorf("absent num: %v", v)
	}
	if got := d.Problems(); len(got) != 1 || got[0].Kind != Shape || got[0].Read != "r1" {
		t.Fatalf("problems: %v", got)
	}
	if d.OK() {
		t.Error("OK after fault")
	}
	if len(d.Detail()) != 1 {
		t.Errorf("detail: %v", d.Detail())
	}

	for name, f := range map[string]func(*Doc) value.Value{
		"str absent":  func(d *Doc) value.Value { _, ok := d.str("nope"); return boolV(ok) },
		"str null":    func(d *Doc) value.Value { _, ok := d.str("n"); return boolV(ok) },
		"num null":    func(d *Doc) value.Value { return d.Num("n", value.Count) },
		"num absent":  func(d *Doc) value.Value { return d.Num("nope", value.Count) },
		"time absent": func(d *Doc) value.Value { return d.Time("nope") },
		"time null":   func(d *Doc) value.Value { return d.Time("n") },
		"num wrong":   func(d *Doc) value.Value { return d.Num("s", value.Count) },
		"time wrong":  func(d *Doc) value.Value { return d.Time("s") },
	} {
		d := mustDecode(t, `{"n":null,"s":"x"}`)
		v := f(d)
		if v.State == value.Measured || v.State == value.Estimate || (v.Num != nil && v.Kind != value.Flag) {
			t.Errorf("%s: yielded %v", name, v)
		}
		if got := d.Problems(); len(got) != 1 || got[0].Kind != Shape {
			t.Errorf("%s: problems %v", name, got)
		}
		if d.OK() {
			t.Errorf("%s: OK", name)
		}
	}
}

func boolV(ok bool) value.Value {
	if ok {
		return value.Bool(true)
	}
	return value.Unread(value.Flag, value.Missing)
}

func TestNumRejectsMalformed(t *testing.T) {
	for name, js := range map[string]string{
		"negative count": `{"x":-1}`,
		"fraction count": `{"x":1.5}`,
		"string":         `{"x":"5"}`,
		"bool":           `{"x":true}`,
	} {
		d := mustDecode(t, js)
		if v := d.Num("x", value.Count); v.State != value.NotRead || v.Why != value.Missing {
			t.Errorf("%s: %v", name, v)
		}
		if d.OK() {
			t.Errorf("%s: no problem", name)
		}
	}
	d := mustDecode(t, `{"x":-1.5}`)
	if v := d.Num("x", value.Seconds); v.F() != -1.5 || !d.OK() {
		t.Errorf("negative seconds allowed: %v", v)
	}
	d = mustDecode(t, `{"x":7}`)
	if v := d.Num("x", value.Count); v.F() != 7 || v.State != value.Measured || !d.OK() {
		t.Errorf("good: %v", v)
	}
}

func TestTimeValues(t *testing.T) {
	d := mustDecode(t, `{"t":"2026-01-02T03:04:05Z","bad":"yesterday"}`)
	if v := d.Time("t"); v.State != value.Measured || v.Text != "2026-01-02T03:04:05Z" {
		t.Errorf("good: %v", v)
	}
	if !d.OK() {
		t.Error("faulted")
	}
	// Codex review 345 #8: a zero-time sentinel is no time and no "never":
	// the answer is malformed
	for _, z := range []string{"0001-01-01T00:00:00Z", "1970-01-01T00:00:00Z"} {
		zd := mustDecode(t, `{"z":"`+z+`"}`)
		if v := zd.OptTime("z"); v.State != value.NotRead || zd.OK() {
			t.Errorf("sentinel %s: %v ok=%v", z, v, zd.OK())
		}
	}
	if v := d.Time("bad"); v.State != value.NotRead || d.OK() {
		t.Errorf("bad: %v ok=%v", v, d.OK())
	}
}

// A table's rows can be of any day: the epoch and the years before it are
// days like others, and only a time nobody set, or no time, is refused.
func TestRowTimeIsAnyDay(t *testing.T) {
	for _, s := range []string{"1969-12-31T00:00:00Z", "1970-01-01T00:00:00Z", "0002-01-01T00:00:00Z", "6016-06-30T00:00:00Z"} {
		d := mustDecode(t, `{"t":"`+s+`"}`)
		if v := d.OptRowTime("t"); v.State != value.Measured || v.Text != s || !d.OK() {
			t.Errorf("%s: %v ok=%v", s, v, d.OK())
		}
	}
	for _, b := range []string{`"0001-01-01T00:00:00Z"`, `"0001-12-31T00:00:00Z"`, `"yesterday"`, `"infinity"`, `""`, `7`} {
		d := mustDecode(t, `{"t":`+b+`}`)
		if v := d.OptRowTime("t"); v.State != value.NotRead || d.OK() {
			t.Errorf("%s: %v ok=%v", b, v, d.OK())
		}
	}
	d := mustDecode(t, `{"t":null}`)
	if v := d.OptRowTime("t"); v.State != value.NotApplicable || !d.OK() {
		t.Errorf("no rows: %v ok=%v", v, d.OK())
	}
}

func TestOptAccessors(t *testing.T) {
	d := mustDecode(t, `{"x":null}`)
	if s, ok := d.optStr("absent"); s != "" || !ok {
		t.Errorf("OptStr absent: %q %v", s, ok)
	}
	if s, ok := d.optStr("x"); s != "" || !ok {
		t.Errorf("OptStr null: %q %v", s, ok)
	}
	if b, ok := d.optBool("absent"); b || !ok {
		t.Errorf("OptBool absent")
	}
	if v := d.OptNum("absent", value.Count, value.NA(value.Count, value.Empty)); v.State != value.NotApplicable {
		t.Errorf("OptNum absent: %v", v)
	}
	if v := d.OptTime("absent"); v.State != value.NotApplicable || v.Why != value.Empty {
		t.Errorf("OptTime absent: %v", v)
	}
	if n, ok := d.optInt("absent", 9); n != 9 || !ok {
		t.Errorf("OptInt absent")
	}
	if got := d.OptItems("absent"); len(got) != 0 {
		t.Errorf("OptItems absent: %v", got)
	}
	if w := d.OptWord("absent", "pvc.phase", "Bound"); w.State != value.Measured || w.Text != "Bound" {
		t.Errorf("OptWord absent: %v", w)
	}
	if !d.OK() || len(d.Problems()) != 0 {
		t.Fatalf("absent optional recorded a problem: %v", d.Detail())
	}

	for name, f := range map[string]func(*Doc){
		"OptStr":   func(d *Doc) { d.optStr("v") },
		"OptBool":  func(d *Doc) { d.optBool("v") },
		"OptNum":   func(d *Doc) { d.OptNum("v", value.Count, value.NA(value.Count, value.Empty)) },
		"OptTime":  func(d *Doc) { d.OptTime("v") },
		"OptInt":   func(d *Doc) { d.optInt("v", 1) },
		"OptItems": func(d *Doc) { d.OptItems("v") },
		"OptWord":  func(d *Doc) { d.OptWord("v", "pvc.phase", "Bound") },
	} {
		d := mustDecode(t, `{"v":{"a":1}}`)
		f(d)
		if d.OK() || len(d.Problems()) != 1 || d.Problems()[0].Kind != Shape {
			t.Errorf("%s on a wrong-typed present field: no Shape problem", name)
		}
	}
	// a non-object on the way to an optional field is a problem too
	d = mustDecode(t, `{"a":"str"}`)
	d.optStr("a.b")
	if d.OK() {
		t.Error("optional path through a string: no problem")
	}
}

func TestAccessRequiredVsOptional(t *testing.T) {
	d := mustDecode(t, `{"items":[{"metadata":{"name":"a"},"spec":{"x":"1"}},{"metadata":{"name":"b"}}]}`)
	for _, it := range d.Items("items") {
		it.str("metadata.name")
		it.optStr("spec.x")
	}
	acc := d.Access()
	if req, ok := acc["items"]; !ok || !req {
		t.Errorf("items: %v", acc)
	}
	if req, ok := acc["items[].metadata.name"]; !ok || !req {
		t.Errorf("name should be required: %v", acc)
	}
	if req, ok := acc["items[].spec.x"]; !ok || req {
		t.Errorf("spec.x should be optional: %v", acc)
	}
	if !d.OK() {
		t.Errorf("faults: %v", d.Detail())
	}
	// an optional access later made required upgrades the pattern
	d2 := mustDecode(t, `{"a":"x"}`)
	d2.optStr("a")
	d2.str("a")
	if !d2.Access()["a"] {
		t.Error("required access did not upgrade optional")
	}
	d3 := mustDecode(t, `{"a":"x"}`)
	d3.str("a")
	d3.optStr("a")
	if !d3.Access()["a"] {
		t.Error("optional access downgraded required")
	}
}

func TestStrMap(t *testing.T) {
	d := mustDecode(t, `{"metadata":{"labels":{"a":"1","b":"2"}}}`)
	m, ok := d.strMap("metadata.labels")
	if !ok || m["a"] != "1" || len(m) != 2 {
		t.Fatalf("got %v %v", m, ok)
	}
	if req, seen := d.Access()["metadata.labels.*"]; !seen || req {
		t.Errorf("access: %v", d.Access())
	}
	m, ok = d.strMap("metadata.annotations")
	if !ok || len(m) != 0 || !d.OK() {
		t.Errorf("absent map: %v %v", m, ok)
	}
	d = mustDecode(t, `{"l":{"a":1}}`)
	if _, ok := d.strMap("l"); ok || d.OK() {
		t.Error("non-string entry accepted")
	}
}

func TestFailRecordsProblem(t *testing.T) {
	d := mustDecode(t, `{"a":{"b":1}}`)
	if !d.OK() {
		t.Fatal("fresh doc not OK")
	}
	d.At("a").Fail("b", "contradiction")
	if d.OK() {
		t.Error("OK after Fail")
	}
	if got := d.Problems(); len(got) != 1 || got[0].Kind != Shape {
		t.Errorf("problems: %v", got)
	}
	if det := d.Detail(); len(det) != 1 || !strings.Contains(det[0], "a.b") {
		t.Errorf("detail: %v", det)
	}
}

func TestWordAndWithheld(t *testing.T) {
	d := mustDecode(t, `{"p":"Bound","q":"Weird"}`)
	if v := d.Word("p", "pvc.phase"); v.State != value.Measured || v.Text != "Bound" {
		t.Errorf("good: %v", v)
	}
	if v := d.Word("q", "pvc.phase"); v.State != value.Withheld || !d.OK() {
		t.Errorf("outside set: %v ok=%v", v, d.OK())
	}
	if v := d.Word("zz", "pvc.phase"); v.State != value.NotRead {
		t.Errorf("absent: %v", v)
	}
}

func TestAtAndItemsWrongType(t *testing.T) {
	d := mustDecode(t, `{"o":[1],"a":{}}`)
	d.At("o")
	d.Items("a")
	d.At("missing")
	if len(d.Detail()) != 3 {
		t.Errorf("detail: %v", d.Detail())
	}
	if len(d.Problems()) != 1 {
		t.Errorf("one problem per read expected: %v", d.Problems())
	}
}

// The whole Kubernetes quantity grammar (K8), not a subset: exponents and
// milli are valid, and a fraction of a byte rounds up as Quantity.Value
// does, never down to a measured zero (finding e2#88).
func TestParseQuantity(t *testing.T) {
	ok := map[string]int64{
		"1Gi": 1 << 30, "500M": 500_000_000, "12Mi": 12 << 20, "0": 0, "1.5Ki": 1536,
		"2k": 2000, "100": 100, "1Ti": 1 << 40, "1e3": 1000, "12e6": 12_000_000, "1E3": 1000,
		"500m": 1, "1500m": 2, "1E": 1_000_000_000_000_000_000, ".5k": 500, "5.": 5, "+3": 3, "2e-1": 1,
	}
	for s, want := range ok {
		if got, good := parseQuantity(s); !good || got != want {
			t.Errorf("%q: got %d %v want %d", s, got, good, want)
		}
	}
	// 9999Ei the owner clamps to the int64 maximum: a clamped value is no
	// size (Codex review 345 #11)
	for _, s := range []string{"", "garbage", "1e", "-1Gi", "1XB", "1.2.3", "10Zi", "9999Ei", "9223372036854775807", "NaN", "Inf", "1 Gi", strings.Repeat("1", 65)} {
		if got, good := parseQuantity(s); good {
			t.Errorf("%q accepted as %d", s, got)
		}
	}
	// The owner's grammar at its edges, as resource.ParseQuantity reads
	// it (k8s.io/apimachinery v0.34.0): a bare suffix, a bare exponent and
	// a bare point are zero there, so they are zero here.
	for _, s := range []string{"Gi", "e3", "."} {
		if got, good := parseQuantity(s); !good || got != 0 {
			t.Errorf("%q: got %d %v, the owner reads 0", s, got, good)
		}
	}
}

func TestQuantityAccessor(t *testing.T) {
	d := mustDecode(t, `{"c":"1Gi","bad":"lots"}`)
	if v := d.Quantity("c"); v.F() != 1<<30 || v.Kind != value.Bytes {
		t.Errorf("good: %v", v)
	}
	if v := d.Quantity("bad"); v.State != value.NotRead || d.OK() {
		t.Errorf("bad: %v", v)
	}
	d = mustDecode(t, `{}`)
	if v := d.Quantity("c"); v.State != value.NotRead || d.OK() {
		t.Errorf("absent: %v", v)
	}
}

func TestFetcherMarkProblemsSince(t *testing.T) {
	r := &fakeRunner{body: []byte(`{"metadata":{"name":"x"}}`)}
	f := &Fetcher{R: on(r)}
	d1, p := f.RawJSON("early", "/x")
	if p != nil {
		t.Fatal(p)
	}
	m := f.Mark()
	if got := f.ProblemsSince(m); len(got) != 0 {
		t.Fatalf("fresh mark: %v", got)
	}
	// a fault found in an earlier doc after the mark counts
	d1.str("nope")
	got := f.ProblemsSince(m)
	if len(got) != 1 || got[0] != (Problem{Read: "early", Kind: Shape}) {
		t.Fatalf("late fault: %v", got)
	}
	// and so does a fault in a read made after the mark
	d2, _ := f.RawJSON("later", "/y")
	d2.Num("nope", value.Count)
	got = f.ProblemsSince(m)
	if len(got) != 2 || got[0].Read != "early" || got[1] != (Problem{Read: "later", Kind: Shape}) {
		t.Fatalf("got %v", got)
	}
	// a mark taken now sees neither
	if got := f.ProblemsSince(f.Mark()); len(got) != 0 {
		t.Errorf("new mark: %v", got)
	}
	// a fault already present at the mark is not reported again
	m2 := f.Mark()
	if got := f.ProblemsSince(m2); len(got) != 0 {
		t.Errorf("pre-existing faults leaked past the mark: %v", got)
	}
}

func TestFetcherFailedCall(t *testing.T) {
	var log strings.Builder
	f := &Fetcher{R: on(&fakeRunner{err: errors.New("boom secret-detail")}), Log: &log}
	m := f.Mark()
	d, p := f.Kube("pods", Pods, "ns")
	if d != nil || p == nil || p.Kind != Failed || p.Read != "pods" {
		t.Fatalf("got %v %v", d, p)
	}
	got := f.ProblemsSince(m)
	if len(got) != 1 || got[0] != (Problem{Read: "pods", Kind: Failed}) {
		t.Fatalf("got %v", got)
	}
	if !p.Valid() || p.Words() == "" {
		t.Errorf("problem invalid: %v", p)
	}
}

func TestFetcherNotJSONBodyIsProblem(t *testing.T) {
	f := &Fetcher{R: on(&fakeRunner{body: []byte("<html>")})}
	m := f.Mark()
	if d, p := f.RawJSON("r", "/p"); d != nil || p == nil || p.Kind != NotJSON {
		t.Fatalf("%v %v", d, p)
	}
	if got := f.ProblemsSince(m); len(got) != 1 || got[0].Kind != NotJSON {
		t.Errorf("got %v", got)
	}
}

// A named get whose answer is another object, in name or namespace, or has
// no identity, is no answer: no recipe reads it.
func TestKubeNamedGetMismatch(t *testing.T) {
	for _, body := range []string{`{"apiVersion":"v1","kind":"Pod","metadata":{"name":"other","namespace":"ns","uid":"u"}}`, `{"apiVersion":"v1","kind":"Pod","metadata":{"name":"mine","namespace":"other","uid":"u"}}`,
		`{"apiVersion":"v1","kind":"Pod","metadata":{"namespace":"ns","uid":"u"}}`, `{"spec":{}}`} {
		f := &Fetcher{R: on(&fakeRunner{body: []byte(body)})}
		m := f.Mark()
		if d, p := f.KubeGet("one", Pods, "ns", "mine"); p == nil || d != nil {
			t.Fatalf("%s: answer for another object accepted", body)
		}
		if got := f.ProblemsSince(m); len(got) != 1 || got[0].Kind != Shape {
			t.Errorf("%s: got %v", body, got)
		}
	}
	f := &Fetcher{R: on(&fakeRunner{body: []byte(`{"apiVersion":"v1","kind":"Pod","metadata":{"name":"mine","namespace":"ns","uid":"u"}}`)})}
	if d, p := f.KubeGet("one", Pods, "ns", "mine"); p != nil || !d.OK() {
		t.Fatalf("the object asked for refused: %v", p)
	}
}

func TestCallAccess(t *testing.T) {
	f := &Fetcher{R: on(&fakeRunner{body: []byte(`{"apiVersion":"v1","kind":"List","items":[{"apiVersion":"v1","kind":"Pod","metadata":{"namespace":"ns","name":"p","uid":"u"},"a":"1"}]}`)})}
	d, _ := f.Kube("r", Pods, "ns")
	for _, it := range d.Items("items") {
		it.str("a")
	}
	if !f.Calls[0].Access()["items[].a"] {
		t.Errorf("access: %v", f.Calls[0].Access())
	}
}

// A response with a repeated key, or anything after the document, is not
// read: which of two values a reader would take is a guess.
func TestDecodeRefusesAmbiguousJSON(t *testing.T) {
	for _, b := range []string{
		`{"cluster":{"leader":"nats-0","leader":"nats-1"}}`,
		`{"a":1,"a":1}`,
		`[{"x":{"y":1,"y":2}}]`,
		`{"a":1} {"a":2}`,
		`{"a":1}]`,
	} {
		if d, p := Decode("r", []byte(b)); p == nil {
			t.Errorf("%s decoded: %v", b, d)
		}
	}
	for _, b := range []string{`{"a":{"a":1},"b":[{"a":1},{"a":2}]}`, `{"a":1}` + "\n", `[1,"a","a"]`, `{"k":"k","v":{"k":1}}`} {
		if _, p := Decode("r", []byte(b)); p != nil {
			t.Errorf("%s refused: %v", b, p)
		}
	}
}
