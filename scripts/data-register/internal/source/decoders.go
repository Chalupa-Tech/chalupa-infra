package source

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math"
	"math/big"
	"regexp"
	"sort"
	"strconv"
	"strings"

	dto "github.com/prometheus/client_model/go"
	"github.com/prometheus/common/expfmt"
	"github.com/prometheus/common/model"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// sample is one PromQL result series. Its labels are read through the
// vector (Keyed, Label), which checks them and records the access.
type vsample struct {
	labels map[string]string
	v      float64
	// kept: v is the number the sample's text says, and is written back
	// as it (value.Keeps), so a number read from it is the one the server
	// wrote (Codex review 466 #6), of whatever kind (591 #6)
	kept bool
}

// exactNumber is a number's decimal text as an exact rational, bounded
// before it is expanded: at most 64 bytes and an exponent of at most three
// digits, so a short text cannot make the collector build a huge integer
// after kubectl has returned (Codex review 466 #7).
func exactNumber(s string) (*big.Rat, bool) {
	if len(s) > 64 || !reNumber.MatchString(s) {
		return nil, false
	}
	return new(big.Rat).SetString(s)
}

var reNumber = regexp.MustCompile(`^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]{1,3})?$`)

// Vector is a decoded instant-query result. Every sample decoded, or the
// whole read is a problem: a partly readable answer is not taken as whole.
type Vector struct {
	Read    string
	samples []vsample
	extra   []Problem
	doc     *Doc
}

func decodeVector(f *Fetcher, read string, d *Doc) (*Vector, *Problem) {
	st, ok := d.str("status")
	if ok && st != "success" {
		return nil, f.failed(&Problem{Read: read, Kind: Status})
	}
	// An answer that says it may be incomplete is not taken as whole:
	// Prometheus' warnings (Q1), VictoriaMetrics' isPartial (Q2a).
	if ws := d.OptItems("warnings"); len(ws) > 0 {
		return nil, f.failed(&Problem{Read: read, Kind: Partial})
	}
	if partial, _ := d.optBool("isPartial"); partial {
		return nil, f.failed(&Problem{Read: read, Kind: Partial})
	}
	if rt, ok := d.str("data.resultType"); ok && rt != "vector" {
		d.fail("data.resultType", "not a vector")
	}
	v := &Vector{Read: read, doc: d}
	for _, r := range d.Items("data.result") {
		// Every sample carries its metric object, empty for an aggregate:
		// a sample without one cannot be told from another (e2#38).
		r.At("metric")
		labels, _ := r.strMap("metric")
		pair := r.Items("value")
		if len(pair) != 2 {
			r.fail(r.path+".value", "not a pair")
			continue
		}
		// the evaluation time: a number, and the one asked for
		// compared exactly, from the number's text: a float rounds a
		// time 100 ns away to the one asked (Codex review 369 #7)
		if t, isNum := pair[0].v.(json.Number); !isNum {
			pair[0].fail(pair[0].path, "not a number")
		} else if r, ok := exactNumber(string(t)); !ok {
			pair[0].fail(pair[0].path, "not a number")
		} else if f.At != 0 && r.Cmp(big.NewRat(f.At, 1)) != 0 {
			pair[0].fail(pair[0].path, "evaluated at another time than the one asked")
		}
		s, ok := pair[1].strSelf()
		if !ok {
			continue
		}
		x, err := strconv.ParseFloat(s, 64)
		if err != nil || math.IsNaN(x) || math.IsInf(x, 0) {
			pair[1].fail(pair[1].path, "not a number")
			continue
		}
		r, ok := exactNumber(s)
		kept := false
		if ok {
			_, kept = value.Keeps(r)
		}
		v.samples = append(v.samples, vsample{labels: labels, v: x, kept: kept})
	}
	if ps := d.Problems(); len(ps) > 0 {
		for _, l := range d.Detail() {
			f.logf("%s: %s", read, l)
		}
		return nil, &ps[0]
	}
	f.track(v)
	return v, nil
}

func (d *Doc) strSelf() (string, bool) {
	s, isStr := d.v.(string)
	if !isStr {
		d.fail(d.path, "not a string")
	}
	return s, isStr
}

// Problems of a vector: a scalar read that found more than one sample, a
// sample without a label a recipe keys on.
func (v *Vector) Problems() []Problem {
	if v == nil {
		return nil
	}
	return v.extra
}

func (v *Vector) count() int {
	if v == nil {
		return 0
	}
	return len(v.extra)
}

func (v *Vector) bad(k ProblemKind) {
	p := Problem{Read: v.Read, Kind: k}
	for _, x := range v.extra {
		if x == p {
			return
		}
	}
	v.extra = append(v.extra, p)
}

// Label is sample i's label; a sample without it is a shape problem.
func (v *Vector) label(i int, name string) (string, bool) {
	if v == nil || i >= len(v.samples) {
		return "", false
	}
	v.doc.s.access["data.result[].metric."+name] = true
	s := v.samples[i].labels[name]
	if s == "" {
		v.bad(Shape)
		return "", false
	}
	return s, true
}

// Keyed is each sample's value keyed by its labels joined with "/" (see
// KeyedBy).
func (v *Vector) keyed(labels ...string) map[string]float64 {
	return v.keyedBy(joined(labels), labels...)
}

// joined is the key of labels' values joined with "/".
func joined(labels []string) func(get func(string) (string, bool)) (string, bool) {
	return func(get func(string) (string, bool)) (string, bool) {
		parts := make([]string, len(labels))
		for j, l := range labels {
			s, ok := get(l)
			if !ok {
				return "", false
			}
			parts[j] = s
		}
		return strings.Join(parts, "/"), true
	}
}

// KeyedBy is each sample's value under the key made from its labels. A
// sample whose key cannot be made is a shape problem, and then no key is
// trusted: the unidentifiable sample may be any of them (e2#39). Two
// samples with one key, including a key derived from labels that differ
// (an IP cut from two instances, e2#32), are ambiguous and both left out.
func (v *Vector) keyedBy(key func(get func(string) (string, bool)) (string, bool), labels ...string) map[string]float64 {
	m := v.keyedSamples(key, labels...)
	if m == nil {
		return nil
	}
	out := make(map[string]float64, len(m))
	for k, s := range m {
		out[k] = s.v
	}
	return out
}

// keyedSamples is keyedBy with each sample whole: its value and whether
// its text was exactly that value.
func (v *Vector) keyedSamples(key func(get func(string) (string, bool)) (string, bool), labels ...string) map[string]vsample {
	if v == nil {
		return nil
	}
	out := map[string]vsample{}
	dup := map[string]bool{}
	for i, s := range v.samples {
		k, ok := key(func(l string) (string, bool) { return v.label(i, l) })
		if !ok {
			// nil, not empty: an answer that cannot be keyed is not an
			// answer with no series in it
			v.bad(Shape)
			return nil
		}
		if _, seen := out[k]; seen || dup[k] {
			v.bad(Ambiguous)
			dup[k] = true
			delete(out, k)
			continue
		}
		out[k] = s
	}
	return out
}

// scalar is the one sample's value as kind k: no sample is not read, more
// than one is ambiguous (a problem, and not read). It is not exported: a
// singleton says nothing of what was measured until its labels are checked
// (Codex review 345 #3, 369 #1), so every read names the series it asked
// for (ScalarOf, AggregateOf).
func (v *Vector) scalar(k value.Kind) value.Value {
	if v == nil {
		return value.Unread(k, value.ReadFailed)
	}
	switch len(v.samples) {
	case 0:
		return value.Unread(k, value.NoSample)
	case 1:
		if !v.samples[0].kept {
			// a number is read from the server's text, not from
			// the float its text rounded to (Codex review 466 #6)
			v.extra = append(v.extra, Problem{Read: v.Read, Kind: Shape})
			return value.Unread(k, value.Missing)
		}
		return value.Of(k, v.samples[0].v)
	}
	v.extra = append(v.extra, Problem{Read: v.Read, Kind: Ambiguous})
	return value.Unread(k, value.Missing)
}

// ScalarOf is the value of the one series a selector named by its labels:
// the one sample must carry each of them with the value asked for. A
// sample for another object is a mismatch, and not read (Codex review 369
// #1). want may not be empty: a selector names its series.
func (v *Vector) ScalarOf(k value.Kind, want map[string]string) value.Value {
	if len(want) == 0 {
		panic("source: ScalarOf without the labels of the series asked for")
	}
	x := v.scalar(k)
	if !x.Known() {
		return x
	}
	if !v.carries(0, want) {
		v.extra = append(v.extra, Problem{Read: v.Read, Kind: Mismatch})
		return value.Unread(k, value.Conflict)
	}
	return x
}

// Pin binds a run of aggregate reads to one instance: the first read that
// answers sets it, and a later read from another instance is a mismatch,
// not read (Codex review 466 #2: each query could answer from a different
// replica of one job).
type Pin struct {
	instance string
	set      bool
}

// PinnedAggregateOf is AggregateOf whose sample must come from the
// instance pin holds, or sets it.
func (v *Vector) PinnedAggregateOf(k value.Kind, by map[string]string, pin *Pin) value.Value {
	x := v.AggregateOf(k, by)
	if !x.Known() {
		return x
	}
	if why, ok := v.onPin(pin); !ok {
		return value.Unread(k, why)
	}
	return x
}

// PinnedOneLabelOf is OneLabelOf whose series must come from the instance
// pin holds, or sets it: a store's flag is the flag of the instance its
// size and rate were read from (Codex review 466 entry 10 #5).
func (v *Vector) PinnedOneLabelOf(label, set string, want map[string]string, pin *Pin) value.Value {
	x := v.OneLabelOf(label, set, want)
	if !x.Known() {
		return x
	}
	if why, ok := v.onPin(pin); !ok {
		return value.UnreadWord(set, why)
	}
	return x
}

// onPin checks the one sample's instance against pin, setting it if unset.
func (v *Vector) onPin(pin *Pin) (value.Reason, bool) {
	inst, ok := v.label(0, "instance")
	switch {
	case !ok || inst == "":
		v.extra = append(v.extra, Problem{Read: v.Read, Kind: Shape})
		return value.Missing, false
	case !pin.set:
		pin.instance, pin.set = inst, true
	case inst != pin.instance:
		v.extra = append(v.extra, Problem{Read: v.Read, Kind: Mismatch})
		return value.Conflict, false
	}
	return "", true
}

// AggregateOf is the value of an aggregate read by the labels of by: the
// query aggregates by exactly those labels ("sum by (job, instance)"), so
// the one sample's label set must be exactly by's keys, each with the
// value given, or any value where by gives "". Two series (two instances
// of one job) are ambiguous, not summed; a sample with another label set
// is not the aggregate asked for (Codex review 369 #1: a sum without
// identity counts every exporter of the metric).
func (v *Vector) AggregateOf(k value.Kind, by map[string]string) value.Value {
	if len(by) == 0 {
		panic("source: AggregateOf without the labels it aggregates by")
	}
	x := v.scalar(k)
	if !x.Known() {
		return x
	}
	if len(v.samples[0].labels) != len(by) || !v.carries(0, by) {
		v.extra = append(v.extra, Problem{Read: v.Read, Kind: Mismatch})
		return value.Unread(k, value.Conflict)
	}
	return x
}

// carries reports whether sample i has each label of want, with its value
// where want gives one.
func (v *Vector) carries(i int, want map[string]string) bool {
	for name, w := range want {
		got, ok := v.label(i, name)
		if !ok || (w != "" && got != w) {
			return false
		}
	}
	return true
}

// Families is a decoded Prometheus exposition (/metrics text).
type Families struct {
	Read string
	fam  map[string]*dto.MetricFamily
	// texts is each family's sample values as the exporter wrote them, in
	// the parser's order: the parser hands out floats, and a count is read
	// from its text (phase 1ma)
	texts map[string][]string
	extra []Problem
}

// Problems of an exposition: a metric a recipe needs that is not in it, or
// one whose samples are not the ones asked for.
func (fs *Families) Problems() []Problem {
	if fs == nil {
		return nil
	}
	return fs.extra
}

func (fs *Families) count() int {
	if fs == nil {
		return 0
	}
	return len(fs.extra)
}

func (fs *Families) bad(k ProblemKind) {
	p := Problem{Read: fs.Read, Kind: k}
	for _, x := range fs.extra {
		if x == p {
			return
		}
	}
	fs.extra = append(fs.extra, p)
}

// Text reads a /metrics path and decodes it with the Prometheus text
// parser, so a sample's timestamp is never taken for its value.
func (f *Fetcher) Text(read, path string) (*Families, *Problem) {
	out, p := f.raw(read, path)
	if p != nil {
		return nil, p
	}
	fam, err := parseText(out)
	if err != nil {
		f.logf("%s: exposition does not parse: %v", read, err)
		return nil, f.failed(&Problem{Read: read, Kind: NotJSON})
	}
	// Every exporter exposes its own metrics: an empty exposition is no
	// answer, not one in which nothing is exposed.
	if len(fam) == 0 {
		return nil, f.failed(&Problem{Read: read, Kind: Empty})
	}
	// A series (name and label set) exposed twice is ambiguous: summing
	// both would double it (e2#40, e4#41).
	for name, mf := range fam {
		seen := map[string]bool{}
		for _, m := range mf.Metric {
			k := seriesKey(m)
			if seen[k] {
				f.logf("%s: series %s exposed twice", read, name)
				return nil, f.failed(&Problem{Read: read, Kind: Ambiguous})
			}
			seen[k] = true
		}
	}
	fs := &Families{Read: read, fam: fam, texts: sampleTexts(out)}
	f.track(fs)
	return fs, nil
}

// sampleTexts is each metric's sample values as written, in order: the
// first field after the name and its label set. The parser has accepted the
// body, so only where a label set ends is found here.
func sampleTexts(b []byte) map[string][]string {
	out := map[string][]string{}
	for _, l := range strings.Split(string(b), "\n") {
		l = strings.TrimSpace(l)
		if l == "" || l[0] == '#' {
			continue
		}
		end := strings.IndexAny(l, "{ \t")
		if end < 0 {
			continue
		}
		name, rest := l[:end], l[end:]
		if rest = strings.TrimSpace(rest); strings.HasPrefix(rest, "{") {
			quoted, i := false, 1
			for ; i < len(rest) && (quoted || rest[i] != '}'); i++ {
				switch {
				case quoted && rest[i] == '\\':
					i++
				case rest[i] == '"':
					quoted = !quoted
				}
			}
			rest = rest[min(i+1, len(rest)):]
		}
		if fields := strings.Fields(rest); len(fields) > 0 {
			out[name] = append(out[name], fields[0])
		}
	}
	return out
}

// parseText runs the exposition parser, which can panic on malformed
// input (prometheus/common v0.66.1 on a body of "{}"): a panic is a parse
// error like any other.
func parseText(b []byte) (fam map[string]*dto.MetricFamily, err error) {
	defer func() {
		if r := recover(); r != nil {
			fam, err = nil, fmt.Errorf("exposition parser panicked: %v", r)
		}
	}()
	parser := expfmt.NewTextParser(model.UTF8Validation)
	return parser.TextToMetricFamilies(bytes.NewReader(b))
}

func seriesKey(m *dto.Metric) string {
	var parts []string
	for _, l := range m.Label {
		parts = append(parts, l.GetName()+"\x00"+l.GetValue())
	}
	sort.Strings(parts)
	return strings.Join(parts, "\x01")
}

func sampleValue(m *dto.Metric) (float64, bool) {
	switch {
	case m.Gauge != nil:
		return m.Gauge.GetValue(), true
	case m.Counter != nil:
		return m.Counter.GetValue(), true
	case m.Untyped != nil:
		return m.Untyped.GetValue(), true
	}
	return 0, false
}

// Sum adds every sample of the metric whose by label holds match (every
// sample when match is empty), as kind k. Each sample must be told from the
// others by that one label and carry no other: an exposition that splits
// the metric another way is not the one the recipe knows. With by empty the
// metric is one sample without labels.
//
// The recipe asks for metrics the store always exposes, so a metric that is
// absent, or of which no sample matches, is not "none": it is not read, and
// the read says so (phase 1ma: a renamed metric read as nothing to count).
//
// need names the label values the exporter always writes: a total without
// one of them is a part (Codex review 591/3 #2).
func (fs *Families) Sum(name, by, match string, k value.Kind, need ...string) value.Value {
	if fs == nil {
		return value.Unread(k, value.ReadFailed)
	}
	mf, ok := fs.fam[name]
	if !ok {
		fs.bad(Missing)
		return value.Unread(k, value.NotExposed)
	}
	texts := fs.texts[name]
	total, n, seen := new(big.Rat), 0, map[string]bool{}
	for i, m := range mf.Metric {
		if by == "" && len(m.Label) != 0 || by != "" && (len(m.Label) != 1 || m.Label[0].GetName() != by) {
			fs.bad(Mismatch)
			return value.Unread(k, value.Conflict)
		}
		if by != "" && !strings.Contains(m.Label[0].GetValue(), match) {
			continue
		}
		if by != "" {
			seen[m.Label[0].GetValue()] = true
		}
		// from the exporter's text, exactly: a float sum rounds
		_, plain := sampleValue(m)
		if !plain || len(texts) != len(mf.Metric) {
			fs.bad(Shape)
			return value.Unread(k, value.Missing)
		}
		x, ok := exactNumber(texts[i])
		if !ok {
			fs.bad(Shape)
			return value.Unread(k, value.Missing)
		}
		total.Add(total, x)
		n++
	}
	if n == 0 || by == "" && n != 1 {
		fs.bad(Missing)
		return value.Unread(k, value.NotExposed)
	}
	for _, l := range need {
		if !seen[l] {
			fs.bad(Missing)
			return value.Unread(k, value.Partial)
		}
	}
	f, kept := value.Keeps(total)
	if (k == value.Count || k == value.Bytes) && !kept {
		fs.bad(Shape)
		return value.Unread(k, value.Missing)
	}
	return value.Of(k, f)
}

// SumOrNone is Sum of a metric the exporter writes only when there is
// something to say: without it, not applicable.
func (fs *Families) SumOrNone(name, by string, k value.Kind) value.Value {
	if fs != nil && fs.fam[name] == nil {
		return value.NA(k, value.Empty)
	}
	return fs.Sum(name, by, "", k)
}

// Label is the value of label key on the one sample of name whose labels
// include match; ok is false when there is not exactly one.
func (fs *Families) label(name string, match map[string]string, key string) (string, bool) {
	if fs == nil {
		return "", false
	}
	mf, ok := fs.fam[name]
	if !ok {
		return "", false
	}
	// exactly one matching sample, and it carries the label (e2#41)
	var hits []*dto.Metric
	for _, m := range mf.Metric {
		if labelsMatch(m, match) {
			hits = append(hits, m)
		}
	}
	if len(hits) != 1 {
		return "", false
	}
	for _, l := range hits[0].Label {
		if l.GetName() == key {
			return l.GetValue(), true
		}
	}
	return "", false
}

func labelsMatch(m *dto.Metric, match map[string]string) bool {
	have := map[string]string{}
	for _, l := range m.Label {
		have[l.GetName()] = l.GetValue()
	}
	for k, v := range match {
		if strings.HasSuffix(k, "~") {
			if !strings.Contains(have[strings.TrimSuffix(k, "~")], v) {
				return false
			}
			continue
		}
		if have[k] != v {
			return false
		}
	}
	return true
}

// Names lists the metric names in the exposition, sorted (for tests).
func (fs *Families) Names() []string {
	var out []string
	for n := range fs.fam {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}
