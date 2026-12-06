package source

import (
	"bytes"
	"math"
	"sort"
	"strconv"
	"strings"

	dto "github.com/prometheus/client_model/go"
	"github.com/prometheus/common/expfmt"
	"github.com/prometheus/common/model"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Sample is one PromQL result series.
type Sample struct {
	Labels map[string]string
	V      float64
}

// Vector is a decoded instant-query result. Every sample decoded, or the
// whole read is a problem: a partly readable answer is not taken as whole.
type Vector struct {
	Read    string
	Samples []Sample
	extra   []Problem
}

func decodeVector(f *Fetcher, read string, d *Doc) (*Vector, *Problem) {
	st, ok := d.Str("status")
	if ok && st != "success" {
		return nil, f.failed(&Problem{Read: read, Kind: Status})
	}
	if rt, ok := d.Str("data.resultType"); ok && rt != "vector" {
		d.fail("data.resultType", "not a vector")
	}
	v := &Vector{Read: read}
	for _, r := range d.Items("data.result") {
		labels, _ := r.StrMap("metric")
		pair := r.Items("value")
		if len(pair) != 2 {
			r.fail(r.path+".value", "not a pair")
			continue
		}
		if _, isNum := number(pair[0].v); !isNum { // the evaluation time: a number, not used
			pair[0].fail(pair[0].path, "not a number")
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
		v.Samples = append(v.Samples, Sample{Labels: labels, V: x})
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

// Problems of a vector: a scalar read that found more than one sample.
func (v *Vector) Problems() []Problem {
	if v == nil {
		return nil
	}
	return v.extra
}

// Scalar is the one sample's value as kind k: no sample is not read, more
// than one is ambiguous (a problem, and not read).
func (v *Vector) Scalar(k value.Kind) value.Value {
	if v == nil {
		return value.Unread(k, value.ReadFailed)
	}
	switch len(v.Samples) {
	case 0:
		return value.Unread(k, value.NoSample)
	case 1:
		return value.Of(k, v.Samples[0].V)
	}
	v.extra = append(v.extra, Problem{Read: v.Read, Kind: Ambiguous})
	return value.Unread(k, value.Missing)
}

// By is each sample's value as kind k, keyed by the label; samples with an
// empty or repeated key make the read ambiguous.
func (v *Vector) By(label string, k value.Kind) map[string]value.Value {
	out := map[string]value.Value{}
	if v == nil {
		return out
	}
	for _, s := range v.Samples {
		key := s.Labels[label]
		if _, dup := out[key]; dup || key == "" {
			v.extra = append(v.extra, Problem{Read: v.Read, Kind: Ambiguous})
			continue
		}
		out[key] = value.Of(k, s.V)
	}
	return out
}

// Families is a decoded Prometheus exposition (/metrics text).
type Families struct {
	Read string
	fam  map[string]*dto.MetricFamily
}

// Text reads a /metrics path and decodes it with the Prometheus text
// parser, so a sample's timestamp is never taken for its value.
func (f *Fetcher) Text(read, path string) (*Families, *Problem) {
	out, p := f.Raw(read, path)
	if p != nil {
		return nil, p
	}
	parser := expfmt.NewTextParser(model.UTF8Validation)
	fam, err := parser.TextToMetricFamilies(bytes.NewReader(out))
	if err != nil {
		f.logf("%s: exposition does not parse: %v", read, err)
		return nil, f.failed(&Problem{Read: read, Kind: NotJSON})
	}
	return &Families{Read: read, fam: fam}, nil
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

// Sum adds every sample of the metric whose labels include match, as kind
// k. A metric absent from the exposition is not exposed (not applicable).
func (fs *Families) Sum(name string, match map[string]string, k value.Kind) value.Value {
	if fs == nil {
		return value.Unread(k, value.ReadFailed)
	}
	mf, ok := fs.fam[name]
	if !ok {
		return value.NA(k, value.NotExposed)
	}
	total, n := 0.0, 0
	for _, m := range mf.Metric {
		if !labelsMatch(m, match) {
			continue
		}
		v, ok := sampleValue(m)
		if !ok || math.IsNaN(v) || math.IsInf(v, 0) {
			return value.Unread(k, value.Missing)
		}
		total += v
		n++
	}
	if n == 0 {
		return value.NA(k, value.NotExposed)
	}
	return value.Of(k, total)
}

// Count is the number of samples of the metric whose labels include match.
func (fs *Families) Count(name string, match map[string]string) int {
	if fs == nil {
		return 0
	}
	n := 0
	if mf, ok := fs.fam[name]; ok {
		for _, m := range mf.Metric {
			if labelsMatch(m, match) {
				n++
			}
		}
	}
	return n
}

// Label is the value of label key on the one sample of name whose labels
// include match; ok is false when there is not exactly one.
func (fs *Families) Label(name string, match map[string]string, key string) (string, bool) {
	if fs == nil {
		return "", false
	}
	mf, ok := fs.fam[name]
	if !ok {
		return "", false
	}
	var found []string
	for _, m := range mf.Metric {
		if labelsMatch(m, match) {
			for _, l := range m.Label {
				if l.GetName() == key {
					found = append(found, l.GetValue())
				}
			}
		}
	}
	if len(found) != 1 {
		return "", false
	}
	return found[0], true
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
