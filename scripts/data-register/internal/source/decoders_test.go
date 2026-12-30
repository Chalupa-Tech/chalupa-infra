package source

import (
	"fmt"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

func vec(t *testing.T, body string) (*Vector, *Problem, *Fetcher, Mark) {
	t.Helper()
	f := &Fetcher{R: on(&fakeRunner{body: []byte(body)})}
	m := f.Mark()
	v, p := f.PromQL("q", "/base", "up")
	return v, p, f, m
}

func ok(t *testing.T, body string) (*Vector, *Fetcher, Mark) {
	t.Helper()
	v, p, f, m := vec(t, body)
	if p != nil || v == nil {
		t.Fatalf("decode: %v", p)
	}
	return v, f, m
}

func sample(labels string, val string) string {
	return fmt.Sprintf(`{"metric":{%s},"value":[1764000000.1,%q]}`, labels, val)
}

func body(samples ...string) string {
	s := ""
	for i, x := range samples {
		if i > 0 {
			s += ","
		}
		s += x
	}
	return `{"status":"success","data":{"resultType":"vector","result":[` + s + `]}}`
}

func TestVectorStatusError(t *testing.T) {
	v, p, f, m := vec(t, `{"status":"error","errorType":"bad_data","error":"nope"}`)
	if v != nil || p == nil || p.Kind != Status {
		t.Fatalf("got %v %v", v, p)
	}
	if got := f.ProblemsSince(m); len(got) != 1 || got[0].Kind != Status {
		t.Errorf("problems: %v", got)
	}
}

func TestVectorMatrixIsProblem(t *testing.T) {
	v, p, f, m := vec(t, `{"status":"success","data":{"resultType":"matrix","result":[]}}`)
	if v != nil || p == nil {
		t.Fatalf("matrix accepted: %v %v", v, p)
	}
	if got := f.ProblemsSince(m); len(got) != 1 {
		t.Errorf("problems: %v", got)
	}
}

func TestVectorMissingStatus(t *testing.T) {
	if v, p, _, _ := vec(t, `{"data":{"resultType":"vector","result":[]}}`); v != nil || p == nil {
		t.Errorf("no status accepted")
	}
}

func TestVectorBadSampleFailsWholeRead(t *testing.T) {
	for _, bad := range []string{"x", "NaN", "+Inf", ""} {
		v, p, f, m := vec(t, body(sample(`"a":"1"`, "5"), sample(`"a":"2"`, bad)))
		if v != nil || p == nil || p.Kind != Shape {
			t.Errorf("%q: got %v %v", bad, v, p)
		}
		if got := f.ProblemsSince(m); len(got) != 1 {
			t.Errorf("%q: problems %v", bad, got)
		}
	}
	// a numeric (non-string) sample value is also malformed
	if v, p, _, _ := vec(t, `{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1,5]}]}}`); v != nil || p == nil {
		t.Error("number-typed sample value accepted")
	}
	if v, p, _, _ := vec(t, `{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1]}]}}`); v != nil || p == nil {
		t.Error("one-element pair accepted")
	}
}

func TestScalar(t *testing.T) {
	v, f, m := ok(t, body(sample(``, "42")))
	if got := v.scalar(value.Count); got.State != value.Measured || got.F() != 42 {
		t.Errorf("one: %v", got)
	}
	if len(f.ProblemsSince(m)) != 0 {
		t.Errorf("problems on one sample")
	}

	v, f, m = ok(t, body())
	if got := v.scalar(value.Count); got.State != value.NotRead || got.Why != value.NoSample || got.Num != nil {
		t.Errorf("zero: %v", got)
	}
	if len(f.ProblemsSince(m)) != 0 {
		t.Errorf("no samples is not a problem: %v", f.ProblemsSince(m))
	}

	v, f, m = ok(t, body(sample(`"a":"1"`, "1"), sample(`"a":"2"`, "2")))
	if got := v.scalar(value.Count); got.State != value.NotRead || got.Num != nil {
		t.Errorf("two: %v", got)
	}
	if got := f.ProblemsSince(m); len(got) != 1 || got[0] != (Problem{Read: "q", Kind: Ambiguous}) {
		t.Errorf("two: problems %v", got)
	}

	var nilv *Vector
	if got := nilv.scalar(value.Count); got.State != value.NotRead {
		t.Errorf("nil: %v", got)
	}
}

// A scalar read names the series it asked for (Codex review 345 #3, 369
// #1): a raw selector's sample must carry the labels asked for, and an
// aggregate's label set must be exactly its by-labels, so another
// exporter's series or a second instance is not read as the store's.
func TestScalarNamesItsSeries(t *testing.T) {
	want := map[string]string{"stream_name": "EVENTS", "account": "$G", "server_name": "nats-0"}
	v, f, m := ok(t, body(sample(`"stream_name":"EVENTS","account":"$G","server_name":"nats-0","pod":"nats-0"`, "5")))
	if got := v.ScalarOf(value.PerDay, want); got.State != value.Measured || got.F() != 5 || len(f.ProblemsSince(m)) != 0 {
		t.Errorf("the series asked for: %v %v", got, f.ProblemsSince(m))
	}
	for name, labels := range map[string]string{
		"another server":  `"stream_name":"EVENTS","account":"$G","server_name":"nats-1"`,
		"another account": `"stream_name":"EVENTS","account":"OTHER","server_name":"nats-0"`,
		"no account":      `"stream_name":"EVENTS","server_name":"nats-0"`,
	} {
		v, f, m := ok(t, body(sample(labels, "5")))
		if got := v.ScalarOf(value.PerDay, want); got.Known() || got.Why != value.Conflict {
			t.Errorf("%s: read as the leader's series: %v", name, got)
		}
		if ps := f.ProblemsSince(m); !slices.ContainsFunc(ps, func(p Problem) bool { return p.Kind == Mismatch }) {
			t.Errorf("%s: no mismatch among %v", name, ps)
		}
	}
	by := map[string]string{"job": "vmsingle-vmstack", "instance": ""}
	v, f, m = ok(t, body(sample(`"job":"vmsingle-vmstack","instance":"10.0.0.1:8428"`, "7")))
	if got := v.AggregateOf(value.Bytes, by); got.State != value.Measured || got.F() != 7 || len(f.ProblemsSince(m)) != 0 {
		t.Errorf("the store's aggregate: %v %v", got, f.ProblemsSince(m))
	}
	for name, b := range map[string]string{
		"an aggregate without its labels": body(sample(``, "7")),
		"another job":                     body(sample(`"job":"other","instance":"10.0.0.1:8428"`, "7")),
		"an extra label":                  body(sample(`"job":"vmsingle-vmstack","instance":"10.0.0.1:8428","type":"indexdb"`, "7")),
		"no instance":                     body(sample(`"job":"vmsingle-vmstack"`, "7")),
		"two instances":                   body(sample(`"job":"vmsingle-vmstack","instance":"a"`, "7"), sample(`"job":"vmsingle-vmstack","instance":"b"`, "7")),
	} {
		v, _, _ := ok(t, b)
		if got := v.AggregateOf(value.Bytes, by); got.Known() {
			t.Errorf("%s: read as the store's aggregate: %v", name, got)
		}
	}
	flag := map[string]string{"name": "retentionPeriod", "job": "vmsingle-vmstack"}
	v, _, _ = ok(t, body(sample(`"name":"retentionPeriod","job":"vmsingle-vmstack","value":"30d"`, "1")))
	if got := v.OneLabelOf("value", "duration-flag", flag); !got.Known() {
		t.Errorf("the flag asked for: %v", got)
	}
	for name, labels := range map[string]string{
		"another flag": `"name":"retention.maxDiskSpaceUsageBytes","job":"vmsingle-vmstack","value":"5GiB"`,
		"another job":  `"name":"retentionPeriod","job":"other","value":"30d"`,
		"no job":       `"name":"retentionPeriod","value":"30d"`,
	} {
		v, f, m := ok(t, body(sample(labels, "1")))
		if got := v.OneLabelOf("value", "duration-flag", flag); got.Known() {
			t.Errorf("%s: read as the store's flag: %v", name, got)
		}
		if ps := f.ProblemsSince(m); !slices.ContainsFunc(ps, func(p Problem) bool { return p.Kind == Mismatch }) {
			t.Errorf("%s: no mismatch among %v", name, ps)
		}
	}
}

// A sample whose key cannot be read may be any key's, so no key is
// trusted (finding e2#39; this test used to keep the other sample).
func TestKeyedMissingLabelIsShape(t *testing.T) {
	v, f, m := ok(t, body(sample(`"a":"1"`, "1"), sample(`"b":"x"`, "2")))
	got := v.keyed("a")
	if len(got) != 0 {
		t.Errorf("keyed: %v", got)
	}
	ps := f.ProblemsSince(m)
	if len(ps) != 1 || ps[0] != (Problem{Read: "q", Kind: Shape}) {
		t.Errorf("problems: %v", ps)
	}
	// an empty label value is as good as missing
	v, f, m = ok(t, body(sample(`"a":""`, "1")))
	if got := v.keyed("a"); len(got) != 0 {
		t.Errorf("empty label keyed: %v", got)
	}
	if ps := f.ProblemsSince(m); len(ps) != 1 || ps[0].Kind != Shape {
		t.Errorf("problems: %v", ps)
	}
}

func TestKeyedRepeatedKeyIsAmbiguous(t *testing.T) {
	v, f, m := ok(t, body(sample(`"a":"1"`, "1"), sample(`"a":"1"`, "2"), sample(`"a":"1"`, "3"), sample(`"a":"2"`, "4")))
	got := v.keyed("a")
	if _, has := got["1"]; has || got["2"] != 4 || len(got) != 1 {
		t.Errorf("keyed: %v", got)
	}
	ps := f.ProblemsSince(m)
	if len(ps) != 1 || ps[0] != (Problem{Read: "q", Kind: Ambiguous}) {
		t.Errorf("problems: %v", ps)
	}
}

func TestKeyedMultiLabelAndBy(t *testing.T) {
	v, f, m := ok(t, body(sample(`"ns":"n","pod":"p"`, "7")))
	if got := v.keyed("ns", "pod"); got["n/p"] != 7 {
		t.Errorf("keyed: %v", got)
	}
	want := map[string]string{"pod": "p"}
	if x := v.Values(value.Bytes, want, "ns")["n"]; x.Kind != value.Bytes || x.F() != 7 {
		t.Errorf("values: %v", x)
	}
	if len(f.ProblemsSince(m)) != 0 {
		t.Error("problems")
	}
	if _, good := v.label(5, "ns"); good {
		t.Error("out of range label")
	}
}

func TestVectorLabelAccessRecorded(t *testing.T) {
	v, f, _ := ok(t, body(sample(`"a":"1"`, "1")))
	v.keyed("a")
	if !f.Calls[0].Access()["data.result[].metric.a"] {
		t.Errorf("access: %v", f.Calls[0].Access())
	}
}

var seriesLine = regexp.MustCompile(`^([a-z_]+)(?:\{(.*)\})? (\S+)$`)

// scraped is each line, a series as a store exposes it, as the metrics
// store answers for it: under the labels its scrape adds.
func scraped(t *testing.T, target string, lines ...string) string {
	t.Helper()
	var out []string
	for _, l := range lines {
		m := seriesLine.FindStringSubmatch(l)
		if m == nil {
			t.Fatalf("not a series: %q", l)
		}
		labels := `"__name__":"` + m[1] + `",` + target
		for _, x := range regexp.MustCompile(`([a-z_]+)=("[^"]*")`).FindAllStringSubmatch(m[2], -1) {
			labels += `,"` + x[1] + `":` + x[2]
		}
		out = append(out, sample(labels, m[3]))
	}
	return body(out...)
}

// target is the labels of the scrape fam asks for.
const target = `"job":"j","instance":"10.0.0.9:1","namespace":"ns","service":"j","pod":"p-0","container":"c","endpoint":"http","prometheus":"x/y"`

func famOf(body string) (*Families, *Problem, *Fetcher, Mark) {
	f := &Fetcher{R: on(&fakeRunner{body: []byte(body)})}
	m := f.Mark()
	fs, p := f.Scraped("m", "/base", "j", PinTo(Pod{ip: "10.0.0.9"}, 1), "m", "n")
	return fs, p, f, m
}

func fam(t *testing.T, text string) (*Families, *Problem, *Fetcher, Mark) {
	t.Helper()
	return famOf(scraped(t, target, strings.Split(strings.TrimSpace(text), "\n")...))
}

func TestFamiliesSumMatching(t *testing.T) {
	fs, p, f, m := fam(t, "m{type=\"alpha\"} 1\nm{type=\"alpine\"} 2\nm{type=\"beta\"} 4\n")
	if p != nil {
		t.Fatal(p)
	}
	if got := fs.Sum("m", "type", "", value.Count); got.F() != 7 {
		t.Errorf("all: %v", got)
	}
	if got := fs.Sum("m", "type", "alp", value.Count); got.F() != 3 {
		t.Errorf("substring: %v", got)
	}
	if l, good := fs.label("m", map[string]string{"type": "beta"}, "type"); !good || l != "beta" {
		t.Errorf("label: %q %v", l, good)
	}
	if ps := f.ProblemsSince(m); len(ps) != 0 {
		t.Errorf("problems: %v", ps)
	}
}

// Phase 1ma, ranking: a sum is of the samples the recipe knows. A metric
// split by another label, or by one more, is not that metric.
func TestFamiliesSumNamesItsLabel(t *testing.T) {
	for name, c := range map[string]struct{ body, by string }{
		"another label":               {"m{kind=\"a\"} 1\n", "type"},
		"one more label":              {"m{type=\"a\",x=\"1\"} 1\n", "type"},
		"a label where none is known": {"m{type=\"a\"} 1\n", ""},
		"no label":                    {"m 1\n", "type"},
	} {
		fs, p, f, m := fam(t, c.body)
		if p != nil {
			t.Fatal(p)
		}
		if got := fs.Sum("m", c.by, "", value.Count); got.Known() {
			t.Errorf("%s: read as %v", name, got)
		}
		if ps := f.ProblemsSince(m); len(ps) != 1 || ps[0].Kind != Mismatch {
			t.Errorf("%s: problems %v", name, ps)
		}
	}
}

// Phase 1ma, ranking: the recipe asks for metrics the store always has, so
// one that is absent is not read, and the read says so; it is not "nothing
// to count".
func TestFamiliesAbsentIsNotRead(t *testing.T) {
	for name, c := range map[string][3]string{
		"no such metric":     {"absent_metric", "type", ""},
		"no sample matching": {"m", "type", "x"},
	} {
		fs, p, f, m := fam(t, "m{type=\"a\"} 1\n")
		if p != nil {
			t.Fatal(p)
		}
		if got := fs.Sum(c[0], c[1], c[2], value.Count); got.State != value.NotRead || got.Why != value.NotExposed {
			t.Errorf("%s: %v", name, got)
		}
		if ps := f.ProblemsSince(m); len(ps) != 1 || ps[0].Kind != Missing {
			t.Errorf("%s: problems %v", name, ps)
		}
	}
	var nilf *Families
	if got := nilf.Sum("m", "", "", value.Count); got.State != value.NotRead {
		t.Errorf("nil: %v", got)
	}
}

// Phase 1ma, numeric: a sum is of the exporter's own text, exactly.
func TestFamiliesSumIsExact(t *testing.T) {
	for name, c := range map[string]struct {
		body string
		want float64
		ok   bool
	}{
		"whole":                      {"m{type=\"a\"} 1e3\nm{type=\"b\"} 5\n", 1005, true},
		"a value the float rounds":   {"m{type=\"a\"} 9007199254740993\n", 0, false},
		"a fraction the float drops": {"m{type=\"a\"} 9007199254740990.6\n", 0, false},
		"a sum the float rounds":     {"m{type=\"a\"} 9007199254740992\nm{type=\"b\"} 1\n", 0, false},
	} {
		fs, p, _, _ := fam(t, c.body)
		if p != nil {
			t.Fatal(p)
		}
		// a number that is no whole count or bytes may be rounded
		if got := fs.Sum("m", "type", "", value.Seconds); !got.Known() {
			t.Errorf("%s, as seconds: %v", name, got)
		}
		if got := fs.Sum("m", "type", "", value.Bytes); got.Known() != c.ok {
			t.Errorf("%s, as bytes: %v", name, got)
		}
		if got := fs.Sum("m", "type", "", value.Count); got.Known() != c.ok || c.ok && got.F() != c.want {
			t.Errorf("%s: %v", name, got)
		}
	}
}

// A metric with no labels is its one sample.
func TestFamiliesSumOfOneSample(t *testing.T) {
	fs, p, _, _ := fam(t, "m 5\nn{a=\"1\"} 5\n")
	if p != nil {
		t.Fatal(p)
	}
	if got := fs.Sum("m", "", "", value.Count); !got.Known() || got.F() != 5 {
		t.Errorf("one sample: %v", got)
	}
	if got := fs.Sum("n", "", "", value.Count); got.Known() {
		t.Errorf("a sample with a label: %v", got)
	}
}

// A store's metrics are its own job's, of the one instance asked for, each
// series once, and there are some: anything else is no answer (phase 3zu).
func TestScrapedIsTheStoresOwn(t *testing.T) {
	at := func(old, with string) string { return strings.Replace(target, old, with, 1) }
	for name, c := range map[string]struct {
		body string
		want ProblemKind
	}{
		"another job":       {scraped(t, at(`"j"`, `"k"`), "m 5"), Mismatch},
		"another instance":  {scraped(t, at("10.0.0.9", "10.0.0.8"), "m 5"), Mismatch},
		"no instance":       {scraped(t, at(`"instance":"10.0.0.9:1",`, ""), "m 5"), Shape},
		"one of each":       {strings.Replace(scraped(t, target, "m 5", "n 6"), "10.0.0.9:1", "10.0.0.8:1", 1), Mismatch},
		"no name":           {body(sample(target, "5")), Shape},
		"not scraped":       {body(), Empty},
		"two containers'":   {body(sample(`"__name__":"m",`+target, "5"), sample(`"__name__":"m",`+at(`"c"`, `"d"`), "5")), Ambiguous},
		"an unfinished one": {`{"status":"success","isPartial":true,"data":{"resultType":"vector","result":[]}}`, Partial},
	} {
		fs, p, f, m := famOf(c.body)
		if fs != nil || p == nil || p.Kind != c.want {
			t.Errorf("%s: %v, %v, want %s", name, fs, p, c.want)
			continue
		}
		if got := f.ProblemsSince(m); len(got) != 1 || got[0].Read != "m" {
			t.Errorf("%s: problems %v", name, got)
		}
	}
	f := &Fetcher{R: on(&fakeRunner{body: []byte(scraped(t, target, "m 5"))})}
	if _, p := f.Scraped("m", "/base", "j", PinTo(Pod{ip: "10.0.0.9"}, 1), "m", "n"); p != nil {
		t.Fatal(p)
	}
	if a := strings.Join(f.Calls[0].Args, " "); !strings.Contains(a, "%7B__name__%3D~%22m%7Cn%22%2Cjob%3D%22j%22%7D") {
		t.Errorf("asked for %s", a)
	}
}

func TestScrapedFailedCall(t *testing.T) {
	f := &Fetcher{R: on(&fakeRunner{err: fmt.Errorf("down")})}
	m := f.Mark()
	fs, p := f.Scraped("m", "/base", "j", PinTo(Pod{ip: "10.0.0.9"}, 1), "m")
	if fs != nil || p == nil || p.Kind != Failed {
		t.Fatalf("%v %v", fs, p)
	}
	if got := f.ProblemsSince(m); len(got) != 1 || got[0].Kind != Failed {
		t.Errorf("problems %v", got)
	}
}

// An answer that says it may be incomplete is not read (P7): e2#37.
func TestVectorPartialAnswer(t *testing.T) {
	for _, b := range []string{
		`{"status":"success","warnings":["some shards did not answer"],"data":{"resultType":"vector","result":[` + sample(``, "1") + `]}}`,
		`{"status":"success","isPartial":true,"data":{"resultType":"vector","result":[` + sample(``, "1") + `]}}`,
	} {
		if v, p, _, _ := vec(t, b); p == nil || p.Kind != Partial || v != nil {
			t.Errorf("%s: %v", b, p)
		}
	}
	if _, p, _, _ := vec(t, `{"status":"success","isPartial":false,"warnings":[],"data":{"resultType":"vector","result":[]}}`); p != nil {
		t.Errorf("a whole answer refused: %v", p)
	}
}

// A sample without its metric object is not read (P1): e2#38.
func TestVectorSampleNeedsMetric(t *testing.T) {
	if _, p, _, _ := vec(t, `{"status":"success","data":{"resultType":"vector","result":[{"value":[1,"7"]}]}}`); p == nil {
		t.Error("a sample with no metric object read")
	}
	if v, p, _, _ := vec(t, body(sample(``, "7"))); p != nil || v.scalar(value.Count).F() != 7 {
		t.Errorf("an aggregate's empty metric refused: %v", p)
	}
}

// A key derived from labels that differ collides: both are left out and
// the read is ambiguous (P3): e2#32, e2#64, e4#45.
func TestKeyedByDerivedCollision(t *testing.T) {
	v, f, m := ok(t, body(sample(`"instance":"10.0.0.1:9100"`, "1"), sample(`"instance":"10.0.0.1:9101"`, "2"), sample(`"instance":"10.0.0.2:9100"`, "3")))
	ip := func(get func(string) (string, bool)) (string, bool) {
		s, ok := get("instance")
		h, _, _ := strings.Cut(s, ":")
		return h, ok
	}
	got := v.keyedBy(ip, "instance")
	if _, ok := got["10.0.0.1"]; ok || got["10.0.0.2"] != 3 {
		t.Errorf("keyed: %v", got)
	}
	if ps := f.ProblemsSince(m); len(ps) != 1 || ps[0].Kind != Ambiguous {
		t.Errorf("problems: %v", ps)
	}
}

// A series held twice is ambiguous; a flag sample that does not carry
// the label asked for does not let another one answer (P3): e2#40, e2#41,
// e4#41.
func TestScrapedDuplicates(t *testing.T) {
	if _, p, _, _ := fam(t, "m{type=\"a\"} 10\nm{type=\"a\"} 20\n"); p == nil || p.Kind != Ambiguous {
		t.Errorf("duplicate series: %v", p)
	}
	fs, p, _, _ := fam(t, "n{name=\"cap\",value=\"10GB\"} 1\nn{name=\"cap\"} 1\n")
	if p != nil {
		t.Fatal(p)
	}
	if s, ok := fs.label("n", map[string]string{"name": "cap"}, "value"); ok {
		t.Errorf("ambiguous flag answered %q", s)
	}
}

// Codex review 466 #6 and #7: a whole number is read from the server's
// text, not from the float it rounds to, and a number's text is bounded
// before it is expanded.
func TestWholeNumbersFromTheWireText(t *testing.T) {
	by := map[string]string{"job": "j", "instance": ""}
	for text, want := range map[string]bool{"5": true, "1.2345e+09": true, "4536597527": true, "5.0000000000000001": false, "5.5": false} {
		v, _, _ := ok(t, body(sample(`"job":"j","instance":"i"`, text)))
		if got := v.AggregateOf(value.Bytes, by); got.Known() != want {
			t.Errorf("bytes %q: %v, want known %v", text, got, want)
		}
	}
	// and through a keyed read (Codex review 466 entry 10 #7)
	for text, want := range map[string]bool{"5": true, "5.0000000000000001": false} {
		v, _, _ := ok(t, body(sample(`"job":"j","instance":"i"`, text)))
		if got := v.Values(value.Bytes, map[string]string{"job": "j"}, "instance")["i"]; got.Known() != want {
			t.Errorf("keyed bytes %q: %v, want known %v", text, got, want)
		}
	}
	// a rate need not be whole
	v, _, _ := ok(t, body(sample(`"job":"j","instance":"i"`, "5.5")))
	if got := v.AggregateOf(value.PerDay, by); !got.Known() || got.F() != 5.5 {
		t.Errorf("a rate of 5.5: %v", got)
	}
	// nor is it another number than the server wrote (Codex review 591 #6)
	v, _, _ = ok(t, body(sample(`"job":"j","instance":"i"`, "5.50000000000000000001")))
	if got := v.AggregateOf(value.PerDay, by); got.Known() {
		t.Errorf("a rate of 5.50000000000000000001: %v", got)
	}
	// an evaluation time whose exponent would expand without bound
	huge := `{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1e99999999,"1"]}]}}`
	if _, p, _, _ := vec(t, huge); p == nil {
		t.Error("an evaluation time of 1e99999999 decoded")
	}
	// 1e-65 first: without the exponent bound the owner's parser takes
	// minutes over the next ones (seen in session 466's restoration run),
	// so a missing bound must fail here before it reaches them
	for _, q := range []string{"1e-65", "1e65", "1e2147483648"} {
		if n, ok := parseQuantity(q); ok {
			t.Fatalf("quantity %q read as %d", q, n)
		}
	}
	if n, ok := parseQuantity("1e9"); !ok || n != 1_000_000_000 {
		t.Errorf("quantity 1e9: %d %v", n, ok)
	}
}

// A recipe's read of a label is recorded under that label, for the fault
// tests to take away, and a sum over no label records none.
func TestFamiliesRecordsTheLabelsRead(t *testing.T) {
	fs, p, _, _ := famOf(scraped(t, target, `m{type="a"} 5`, "n 6"))
	if p != nil {
		t.Fatal(p)
	}
	read := func(l string) bool { return fs.doc.s.access["data.result[].metric."+l] }
	fs.Sum("n", "", "", value.Count)
	if read("") || read("type") {
		t.Errorf("a sum over no label recorded %v", fs.doc.s.access)
	}
	if fs.Sum("m", "type", "", value.Count, "a"); !read("type") {
		t.Errorf("the label a sum is split by is not recorded: %v", fs.doc.s.access)
	}
}
