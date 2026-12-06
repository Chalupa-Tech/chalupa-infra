package measure

import (
	"fmt"
	"io"
	"os"
	"reflect"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
)

// Seal is the one checkpoint between what the cluster said and what is
// committed. It walks every string field of Measured and its nested types and
// replaces a value that does not pass the rule for that field's kind with a
// fixed placeholder. A field with no rule is replaced too, so a string field
// added to a type without a rule fails closed (and TestSealCoversEveryStringField
// fails the build).
//
// Rules, by kind of field:
//   - times: RFC 3339 or empty, else "(unreadable time)".
//   - enums (relation kind, rows basis, stream retention and discard, volume
//     robustness and state, job last status and paused reason): a fixed set,
//     else "(unrecognised)".
//   - PostgreSQL relation names: schema.name in lowercase identifier shape, or
//     named by a contract, else "(unreviewed relation N)".
//   - Kubernetes names (volume, node, namespace, storage class, server):
//     DNS-1123 shape, else "(unreviewed name N)"; owners are Kind/name.
//   - NATS stream names: declared by a contract, else
//     "(stream not in any contract N)"; consumer names, subjects and filters:
//     appear whole in a contract file, else "(consumer not in any contract N)"
//     or "(subject not in any contract N)".
//   - TimescaleDB job fields: procedure in a fixed set, schedule in
//     PostgreSQL interval output shape, config only what policySettings
//     projects (typed keys, interval-shaped values), else dropped.
//   - Composed text (Details, Errors, Warnings, Notes, Limit, Compression,
//     Jobs): built by the collector from fixed words, numbers and values that
//     passed the rules above, never copied from a response. Seal does not
//     rewrite it; the collector's producers and the sentinel tests guard it.
//
// Accepted residual: a value that matches a name shape (a lowercase
// identifier, a DNS name) passes. Those come from our own code's schema and
// resource names, not from data, and a shape check cannot tell a name from a
// secret written in the same alphabet.
//
// N numbers the distinct unknown values of one kind in one run, in sorted
// order, so two runs over the same input give the same text. A placeholder is
// itself a valid value, so Seal over sealed data changes nothing.
func Seal(m *Measured, allow Allowed) (changed int) { return SealLogged(m, allow, nil) }

// SealLogged is Seal that also writes each replacement, original value
// included, to log: the collector's local log, which is not committed.
func SealLogged(m *Measured, allow Allowed, log io.Writer) (changed int) {
	s := &sealer{a: &allow, log: log, bad: map[string]map[string]int{}}
	s.pass = 1
	s.walk(reflect.ValueOf(m), "")
	for _, vals := range s.bad {
		keys := make([]string, 0, len(vals))
		for v := range vals {
			keys = append(keys, v)
		}
		sort.Strings(keys)
		for i, v := range keys {
			vals[v] = i + 1
		}
	}
	s.pass = 2
	s.walk(reflect.ValueOf(m), "")
	return s.changed
}

// Allowed holds what the contracts declare.
type Allowed struct {
	Text      string          // the text of every contract file
	IDs       map[string]bool // contract ids (dataset keys)
	Streams   map[string]bool // NATS stream names (measure targets)
	Relations map[string]bool // schema.name of every covered relation
	Targets   map[string]bool // every measure target
}

// AllowedFrom reads what the contracts declare. A contract file that cannot
// be read adds no text, so what only it named is sealed.
func AllowedFrom(cs []*contract.Contract) Allowed {
	a := Allowed{IDs: map[string]bool{}, Streams: map[string]bool{}, Relations: map[string]bool{}, Targets: map[string]bool{}}
	var b strings.Builder
	for _, k := range cs {
		a.IDs[k.ID] = true
		ms := k.Measure()
		a.Targets[ms.Target] = true
		if ms.Kind == "nats-stream" {
			a.Streams[ms.Target] = true
		}
		switch ms.Kind {
		case "hypertable", "table", "cagg", "view":
			a.Relations[ms.Target] = true
		}
		for _, r := range k.Relations() {
			a.Relations[r] = true
		}
		if k.Path != "" {
			if t, err := os.ReadFile(k.Path); err == nil {
				b.Write(t)
				b.WriteByte('\n')
			}
		}
	}
	a.Text = b.String()
	return a
}

type rule struct {
	ok     func(s string, a *Allowed) bool
	fixed  string // the replacement when it is a fixed word
	prefix string // the numbered replacement "(prefix N)"; also its bucket
	empty  bool   // an empty value is valid
	legacy []string
}

const (
	unrecognised = "(unrecognised)"
	unreadable   = "(unreadable time)"
)

var (
	reDNS      = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)
	reRelation = regexp.MustCompile(`^[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_$]*$`)
	reMetric   = regexp.MustCompile(`^[a-zA-Z_:][a-zA-Z0-9_:]*$`)
	reOwner    = regexp.MustCompile(`^[A-Z][A-Za-z]*/[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)
	reID       = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]*$`)
	reDBName   = regexp.MustCompile(`^[a-z_][a-z0-9_$]*$`)
	reSelector = regexp.MustCompile(`^[a-z0-9-]+\|[A-Za-z0-9_.,/: *>-]*\|[A-Za-z0-9_.]*$`)
	reInterval = regexp.MustCompile(`^(-?[0-9]+ (years?|mons?|days?|hours?|mins?|secs?)|[+-]?[0-9]+:[0-9]{2}:[0-9]{2}(\.[0-9]+)?)( (-?[0-9]+ (years?|mons?|days?|hours?|mins?|secs?)|[+-]?[0-9]+:[0-9]{2}:[0-9]{2}(\.[0-9]+)?))*$`)
	// Five numeric cron fields or a named schedule; month and weekday names
	// and anything else read as unrecognised.
	reCron = regexp.MustCompile(`^(@(yearly|annually|monthly|weekly|daily|midnight|hourly)|[0-9*/,?-]+( [0-9*/,?-]+){4})$`)
)

func dnsName(s string) bool { return len(s) <= 253 && reDNS.MatchString(s) }

// readableTime is s if it is empty or RFC 3339, else the placeholder.
func readableTime(s string) string {
	if s == "" || s == unreadable {
		return s
	}
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return unreadable
	}
	if t.Year() <= 1 {
		return "" // Go's and NATS's zero time: no time at all (an empty stream)
	}
	return s
}

// metricName is a Prometheus metric name, else a placeholder.
func metricName(s string) string {
	if len(s) > 200 || !reMetric.MatchString(s) {
		return "(unrecognised metric)"
	}
	return s
}

// intervalText is s if it has PostgreSQL interval output shape.
func intervalText(s string) string {
	if len(s) > 80 || !reInterval.MatchString(s) {
		return unrecognised
	}
	return s
}

func enumRule(empty bool, words ...string) rule {
	set := map[string]bool{}
	for _, w := range words {
		set[w] = true
	}
	return rule{fixed: unrecognised, empty: empty, ok: func(s string, _ *Allowed) bool { return set[s] }}
}

// timescaleProcs are the procedure names of TimescaleDB's own jobs.
var timescaleProcs = []string{"policy_retention", "policy_compression", "policy_refresh_continuous_aggregate",
	"policy_job_stat_history_retention", "policy_reorder", "policy_recompression", "policy_telemetry",
	"policy_job_error_retention", "policy_columnstore"}

func procSet() map[string]bool {
	set := map[string]bool{}
	for _, p := range timescaleProcs {
		set[p] = true
	}
	for p := range builtinPolicy {
		set[p] = true
	}
	return set
}

var rules = map[string]rule{
	"time":     {fixed: unreadable, empty: true, ok: func(s string, _ *Allowed) bool { return readableTime(s) == s }},
	"composed": {ok: func(string, *Allowed) bool { return true }},
	"relKind":  enumRule(false, "hypertable", "table", "cagg", "view", "matview", "foreign"),
	"basis":    enumRule(true, "estimate", "not analyzed"),
	"retain":   enumRule(false, "limits", "interest", "workqueue"),
	"discard":  enumRule(false, "old", "new"),
	"robust":   enumRule(true, "healthy", "degraded", "faulted", "unknown"),
	"lhstate":  enumRule(true, "attached", "detached", "attaching", "detaching", "creating", "deleting", "unknown"),
	"status":   enumRule(true, "Success", "Failed", "Started", "Scheduled"),
	"paused":   enumRule(true, "not scheduled", "next start infinity"),
	"relation": {prefix: "unreviewed relation", ok: func(s string, a *Allowed) bool {
		return a.Relations[s] || (len(s) <= 253 && reRelation.MatchString(s))
	}},
	"hypertable": {prefix: "unreviewed relation", empty: true, ok: func(s string, a *Allowed) bool {
		return a.Relations[s] || (len(s) <= 253 && reRelation.MatchString(s))
	}},
	"name":   {prefix: "unreviewed name", ok: func(s string, _ *Allowed) bool { return dnsName(s) }},
	"owner":  {prefix: "unreviewed name", empty: true, ok: func(s string, _ *Allowed) bool { return len(s) <= 253 && reOwner.MatchString(s) }},
	"server": {prefix: "unreviewed name", empty: true, legacy: []string{"a replica (leader not read)"}, ok: func(s string, _ *Allowed) bool { return dnsName(s) }},
	"dbname": {prefix: "unreviewed name", ok: func(s string, _ *Allowed) bool { return len(s) <= 63 && reDBName.MatchString(s) }},
	"dbvolume": {prefix: "unreviewed name", ok: func(s string, _ *Allowed) bool {
		ns, p, ok := strings.Cut(s, "/")
		return ok && dnsName(ns) && dnsName(p)
	}},
	"selector": {prefix: "unreviewed name", ok: func(s string, _ *Allowed) bool { return len(s) <= 400 && reSelector.MatchString(s) }},
	"id":       {prefix: "unreviewed name", ok: func(s string, a *Allowed) bool { return a.IDs[s] || (len(s) <= 200 && reID.MatchString(s)) }},
	"stream":   {prefix: "stream not in any contract", ok: func(s string, a *Allowed) bool { return a.Streams[s] }},
	"consumer": {prefix: "consumer not in any contract", legacy: []string{"<unreviewed>"}, ok: func(s string, a *Allowed) bool { return tokenIn(a.Text, s) }},
	"subject":  {prefix: "subject not in any contract", legacy: []string{"<unreviewed>"}, ok: func(s string, a *Allowed) bool { return tokenIn(a.Text, s) }},
	// A job's procedure: TimescaleDB's own, or one our migrations define
	// (merge_quote_candles), which has an identifier's shape.
	"proc":     {fixed: unrecognised, ok: func(s string, _ *Allowed) bool { return procSet()[s] || reDBName.MatchString(s) }},
	"interval": {fixed: unrecognised, ok: func(s string, _ *Allowed) bool { return len(s) <= 80 && reInterval.MatchString(s) }},
	"config":   {fixed: "", empty: true, ok: func(s string, _ *Allowed) bool { return policySettings(s) == s }},
}

// fieldRules says which rule each string field of each type takes. Key is
// "Type.Field"; a map key is "Type.Field#key".
var fieldRules = map[string]string{
	"Measured.CollectedAt":  "time",
	"Measured.Datasets#key": "id",
	"Measured.Warnings":     "composed",
	"Dataset.Selector":      "selector",
	"Dataset.Oldest":        "time",
	"Dataset.Newest":        "time",
	"Dataset.Compression":   "composed",
	"Dataset.Limit":         "composed",
	"Dataset.Jobs":          "composed",
	"Dataset.LastSuccess":   "time",
	"Dataset.Details":       "composed",
	"Dataset.Errors":        "composed",
	"Stream.Name":           "stream",
	"Stream.Subjects":       "subject",
	"Stream.Retention":      "retain",
	"Stream.Discard":        "discard",
	"Stream.FirstTime":      "time",
	"Stream.StateFrom":      "server",
	"Consumer.Name":         "consumer",
	"Consumer.Filters":      "subject",
	"Consumer.LastActive":   "time",
	"Consumer.StateFrom":    "server",
	"Relation.Name":         "relation",
	"Relation.Kind":         "relKind",
	"Relation.RowsBasis":    "basis",
	"Job.Proc":              "proc",
	"Job.Hypertable":        "hypertable",
	"Job.Schedule":          "interval",
	"Job.Config":            "config",
	"Job.LastSuccess":       "time",
	"Job.LastStatus":        "status",
	"Job.Paused":            "paused",
	"Volume.Namespace":      "name",
	"Volume.Name":           "name",
	"Volume.Owner":          "owner",
	"Volume.StorageClass":   "name",
	"Volume.Created":        "time",
	"Volume.Robustness":     "robust",
	"Volume.State":          "lhstate",
	"Volume.Note":           "composed",
	"Node.Name":             "name",
	"Node.Note":             "composed",
	"Node.NotRead":          "composed",
	"Database.Name":         "dbname",
	"Database.Volume":       "dbvolume",
}

type sealer struct {
	a       *Allowed
	log     io.Writer
	pass    int
	bad     map[string]map[string]int // bucket -> distinct bad value -> number
	changed int
}

// apply returns the value to keep for cur under the named rule.
func (s *sealer) apply(field, rname, cur string) string {
	r, ok := rules[rname]
	if !ok {
		r = rule{fixed: "(unclassified)", ok: func(string, *Allowed) bool { return false }}
	}
	if r.empty && cur == "" {
		return cur
	}
	if r.fixed != "" && cur == r.fixed {
		return cur
	}
	for _, l := range r.legacy {
		if cur == l {
			return cur
		}
	}
	if r.prefix != "" && placeholder(r.prefix).MatchString(cur) {
		return cur
	}
	if r.ok(cur, s.a) {
		return cur
	}
	var repl string
	switch {
	case r.prefix != "":
		if s.pass == 1 {
			if s.bad[r.prefix] == nil {
				s.bad[r.prefix] = map[string]int{}
			}
			s.bad[r.prefix][cur] = 0
			return cur
		}
		repl = fmt.Sprintf("(%s %d)", r.prefix, s.bad[r.prefix][cur])
	default:
		repl = r.fixed
	}
	if s.pass == 2 {
		s.changed++
		if s.log != nil {
			fmt.Fprintf(s.log, "sealed %s: %q -> %q\n", field, cur, repl)
		}
	}
	return repl
}

var placeholders = map[string]*regexp.Regexp{}

func placeholder(prefix string) *regexp.Regexp {
	if re, ok := placeholders[prefix]; ok {
		return re
	}
	re := regexp.MustCompile(`^\(` + regexp.QuoteMeta(prefix) + ` [0-9]+\)$`)
	placeholders[prefix] = re
	return re
}

func (s *sealer) walk(v reflect.Value, tname string) {
	for v.Kind() == reflect.Ptr || v.Kind() == reflect.Interface {
		if v.IsNil() {
			return
		}
		v = v.Elem()
	}
	switch v.Kind() {
	case reflect.Struct:
		t := v.Type()
		name := t.Name()
		for i := 0; i < t.NumField(); i++ {
			f := t.Field(i)
			if !f.IsExported() {
				continue
			}
			key := name + "." + f.Name
			fv := v.Field(i)
			switch fv.Kind() {
			case reflect.String:
				cur := fv.String()
				if nv := s.apply(key, fieldRules[key], cur); nv != cur && s.pass == 2 {
					fv.SetString(nv)
				}
			case reflect.Slice:
				if fv.Type().Elem().Kind() == reflect.String {
					for j := 0; j < fv.Len(); j++ {
						cur := fv.Index(j).String()
						if nv := s.apply(key, fieldRules[key], cur); nv != cur && s.pass == 2 {
							fv.Index(j).SetString(nv)
						}
					}
				} else {
					for j := 0; j < fv.Len(); j++ {
						s.walk(fv.Index(j), key)
					}
				}
			case reflect.Map:
				s.walkMap(fv, key)
			default:
				s.walk(fv, key)
			}
		}
	}
}

func (s *sealer) walkMap(mv reflect.Value, key string) {
	if mv.IsNil() {
		return
	}
	stringKeys := mv.Type().Key().Kind() == reflect.String
	type kv struct{ k, v reflect.Value }
	var rebuilt []kv
	renamed := false
	for _, k := range mv.MapKeys() {
		val := mv.MapIndex(k)
		nk := k
		if stringKeys {
			cur := k.String()
			rname := fieldRules[key+"#key"]
			if nv := s.apply(key+"#key", rname, cur); nv != cur && s.pass == 2 {
				nk = reflect.ValueOf(nv).Convert(k.Type())
				renamed = true
			}
		}
		if val.Kind() == reflect.Ptr || val.Kind() == reflect.Struct {
			if val.Kind() == reflect.Ptr {
				s.walk(val, key)
			} else {
				cp := reflect.New(val.Type()).Elem()
				cp.Set(val)
				s.walk(cp, key)
				val = cp
				mv.SetMapIndex(k, val)
			}
		}
		rebuilt = append(rebuilt, kv{nk, val})
	}
	if renamed {
		for _, k := range mv.MapKeys() {
			mv.SetMapIndex(k, reflect.Value{})
		}
		for _, e := range rebuilt {
			mv.SetMapIndex(e.k, e.v)
		}
	}
}

// tokenIn reports whether s appears whole in text: not inside a longer name.
func tokenIn(text, s string) bool {
	if s == "" {
		return false
	}
	for i := 0; ; {
		k := strings.Index(text[i:], s)
		if k < 0 {
			return false
		}
		a, b := i+k, i+k+len(s)
		if (a == 0 || !nameByte(text[a-1])) && (b == len(text) || !nameByte(text[b])) {
			return true
		}
		i = a + 1
	}
}
