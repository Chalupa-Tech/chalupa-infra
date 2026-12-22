// Package inventory finds the datasets this repository itself declares:
// the relations and policies the TimescaleDB chart produces, read from the
// catalog its CI database test commits, and the NATS streams named by the
// alert rules. The CI check requires a contract for each.
package inventory

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"regexp/syntax"
	"slices"
	"sort"
	"strings"

	"github.com/VictoriaMetrics/metricsql"
	"gopkg.in/yaml.v3"
	"helm.sh/helm/v3/pkg/chart/loader"
	"helm.sh/helm/v3/pkg/chartutil"
	"helm.sh/helm/v3/pkg/engine"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// CatalogFile is the catalog scripts/ci-tests/timescaledb-migrations-db-test.sh
// takes from a fresh database after the chart's bootstrap SQL and every
// migration ran, and keeps current: PostgreSQL, not a scanner, says what
// the SQL creates.
const CatalogFile = "data-contracts/schema-catalog.json"

// Catalog is CatalogFile's content.
type Catalog struct {
	Source      string        `json:"source"`
	TimescaleDB string        `json:"timescaledb"`
	Relations   []Relation    `json:"relations"`
	Policies    []PolicyEntry `json:"policies"`
}

// Relation is one table, view or hypertable the chart creates.
type Relation struct {
	Name string `json:"name"` // schema.name
	Kind string `json:"kind"`
}

// PolicyEntry is one setting of a TimescaleDB retention, compression or
// refresh job the chart creates; a refresh job has two.
type PolicyEntry struct {
	Table   string `json:"table"`
	Policy  string `json:"policy"` // retention, compression or refresh
	Setting string `json:"setting"`
	// the config key that defines the policy: data age (drop_after,
	// compress_after) or creation age (drop_created_before,
	// compress_created_before)
	// PostgreSQL's canonical text of the interval, as live collection reads
	// it; an explicit null when the setting is not an interval. It must be
	// present: a missing field is not that null.
	Interval json.RawMessage `json:"interval"`
	// explicit: a policy whose schedule is not stated is not known paused
	Scheduled *bool `json:"scheduled"`
}

// catalogKeys are the catalog's keys, spelled exactly: Go's decoder
// matches field names without regard to case, so "Interval" beside
// "interval" would be two keys to oneDocument and one to the decoder.
var catalogKeys = map[string]bool{"source": true, "timescaledb": true, "relations": true, "policies": true,
	"name": true, "kind": true, "table": true, "policy": true, "setting": true, "interval": true, "scheduled": true}

// settings are the keys that can define each policy.
var settings = map[string][]string{
	"retention":   {"drop_after", "drop_created_before"},
	"compression": {"compress_after", "compress_created_before"},
	"refresh":     {"start_offset", "end_offset"},
}

// Settings are the keys of which exactly one defines policy; a refresh
// policy has both of its own, so neither stands in for the other.
func Settings(policy string) []string {
	if policy == "refresh" {
		return nil
	}
	return settings[policy]
}

var kinds = map[string]bool{"table": true, "hypertable": true, "view": true, "matview": true, "cagg": true, "foreign": true}

// LoadCatalog reads CatalogFile. A missing, malformed or empty catalog is
// an error: coverage cannot be judged without it.
// Names lists the catalog's relations.
func (c *Catalog) Names() []string {
	var out []string
	for _, r := range c.Relations {
		out = append(out, r.Name)
	}
	return out
}

func LoadCatalog(root string) (*Catalog, error) {
	b, err := os.ReadFile(filepath.Join(root, CatalogFile))
	if err != nil {
		return nil, fmt.Errorf("%s: %w (the TimescaleDB migrations DB test writes it: OUT=%s scripts/ci-tests/timescaledb-migrations-db-test.sh)", CatalogFile, err, CatalogFile)
	}
	// one document whose every object has unique keys: Go's decoder keeps
	// the last of two keys and stops after the first value
	if err := oneDocument(b, catalogKeys); err != nil {
		return nil, fmt.Errorf("%s: %w", CatalogFile, err)
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	var c Catalog
	if err := dec.Decode(&c); err != nil {
		return nil, fmt.Errorf("%s: %w", CatalogFile, err)
	}
	if len(c.Relations) == 0 {
		return nil, fmt.Errorf("%s: no relations", CatalogFile)
	}
	rels := map[string]bool{}
	for _, r := range c.Relations {
		if r.Name == "" || !kinds[r.Kind] {
			return nil, fmt.Errorf("%s: malformed relation %q (%q)", CatalogFile, r.Name, r.Kind)
		}
		if rels[r.Name] {
			return nil, fmt.Errorf("%s: relation %q listed twice", CatalogFile, r.Name)
		}
		rels[r.Name] = true
	}
	pols := map[string]bool{}
	for _, p := range c.Policies {
		if p.Table == "" || settings[p.Policy] == nil {
			return nil, fmt.Errorf("%s: malformed policy %q (%q)", CatalogFile, p.Table, p.Policy)
		}
		if !slices.Contains(settings[p.Policy], p.Setting) {
			return nil, fmt.Errorf("%s: %s %s: setting %q does not define a %s policy", CatalogFile, p.Table, p.Policy, p.Setting, p.Policy)
		}
		if p.Scheduled == nil {
			return nil, fmt.Errorf("%s: %s %s: scheduled is not stated", CatalogFile, p.Table, p.Policy)
		}
		if len(p.Interval) == 0 {
			return nil, fmt.Errorf("%s: %s %s: no interval (null when the setting is not one)", CatalogFile, p.Table, p.Policy)
		}
		if _, err := p.interval(); err != nil {
			return nil, fmt.Errorf("%s: %s %s: interval: %w", CatalogFile, p.Table, p.Policy, err)
		}
		// two jobs of one policy on one table: which is the baseline is
		// not known
		k := p.Table + " " + p.Policy
		if p.Policy == "refresh" {
			k += " " + p.Setting
		}
		if pols[k] {
			return nil, fmt.Errorf("%s: %s has two %s policies", CatalogFile, p.Table, p.Policy)
		}
		pols[k] = true
	}
	return &c, nil
}

// interval is the policy's interval as a word value: not applicable when
// the catalog says the setting is none.
func (p PolicyEntry) interval() (value.Value, error) {
	if string(p.Interval) == "null" {
		return value.NAWord("interval"), nil
	}
	var s string
	if err := json.Unmarshal(p.Interval, &s); err != nil {
		return value.Value{}, err
	}
	if !value.InSet("interval", s) {
		return value.Value{}, fmt.Errorf("%q is not an interval as PostgreSQL writes it", s)
	}
	return value.W("interval", s), nil
}

// oneDocument requires b to hold exactly one JSON value in which no
// object repeats a key.
func oneDocument(b []byte, keys map[string]bool) error {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.UseNumber()
	var value func() error
	value = func() error {
		t, err := dec.Token()
		if err != nil {
			return err
		}
		switch t {
		case json.Delim('{'):
			seen := map[string]bool{}
			for dec.More() {
				k, err := dec.Token()
				if err != nil {
					return err
				}
				ks := k.(string)
				if !keys[ks] {
					return fmt.Errorf("key %q is not one of the catalog's keys, spelled exactly", ks)
				}
				if seen[ks] {
					return fmt.Errorf("key %q repeated in one object", ks)
				}
				seen[ks] = true
				if err := value(); err != nil {
					return err
				}
			}
			_, err = dec.Token()
			return err
		case json.Delim('['):
			for dec.More() {
				if err := value(); err != nil {
					return err
				}
			}
			_, err = dec.Token()
			return err
		}
		return nil
	}
	if err := value(); err != nil {
		return err
	}
	if _, err := dec.Token(); err != io.EOF {
		return errors.New("more than one JSON value")
	}
	return nil
}

// Policy is one setting of a policy the chart leaves scheduled.
type Policy struct {
	Table    string      // schema.name
	Kind     string      // retention, compression or refresh
	Setting  string      // the config key that defines it
	Interval value.Value // not applicable when the setting is not an interval
}

// Policies returns the catalog's scheduled policies; a paused one drops
// and compresses nothing, so it is not declared.
func (c *Catalog) ScheduledPolicies() []Policy {
	var out []Policy
	for _, p := range c.Policies {
		if *p.Scheduled {
			iv, _ := p.interval() // LoadCatalog checked it
			out = append(out, Policy{Table: p.Table, Kind: p.Policy, Setting: p.Setting, Interval: iv})
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Table != out[j].Table {
			return out[i].Table < out[j].Table
		}
		return out[i].Kind > out[j].Kind
	})
	return out
}

// RuleChart is a chart whose rendered VMRules name streams, with the
// release ArgoCD renders it as (k8s/bootstrap/core-apps-appset.yaml: the
// application's name and namespace, no value overrides).
type RuleChart struct {
	Dir, Release, Namespace string
}

// AlertRuleCharts are the charts whose VMRules are read. Every file under
// k8s/ that names a rule kind must lie in one of them, so a rule file added
// elsewhere is an error, not a stream left out.
var AlertRuleCharts = []RuleChart{
	{Dir: "k8s/platform/observability", Release: "observability", Namespace: "observability"},
}

// ruleKinds are the kinds whose rules VictoriaMetrics evaluates: the
// operator converts a PrometheusRule into a VMRule.
var ruleKinds = []string{"VMRule", "PrometheusRule"}

type vmrule struct {
	APIVersion string `yaml:"apiVersion"`
	Kind       string `yaml:"kind"`
	Spec       struct {
		Groups []struct {
			Rules []struct {
				Alert  string `yaml:"alert"`
				Record string `yaml:"record"`
				Expr   string `yaml:"expr"`
			} `yaml:"rules"`
		} `yaml:"groups"`
	} `yaml:"spec"`
}

// manifest is one rendered document: a rule, or a List of objects, which
// Argo CD expands into its items before it applies them (Codex review 466
// #3), so a VMRule inside one is deployed like any other.
type manifest struct {
	vmrule `yaml:",inline"`
	Items  []vmrule `yaml:"items"`
}

// vmruleAPI is the API group and version of a VMRule.
const vmruleAPI = "operator.victoriametrics.com/v1beta1"

// Streams returns stream name -> the first rendered rule file naming it,
// read from the VMRules Helm renders for each chart in AlertRuleCharts, as
// ArgoCD renders them: what is deployed, not the template (Codex review 369
// entry 10 #1: every static reading of a template missed a placement Helm
// renders differently). Each rule's expression is parsed with MetricsQL's
// own parser and each stream_name matcher taken: equal and not-equal name
// one stream; a regular expression must be literal names joined by |, and
// one that is not is an error, since the streams it covers cannot be
// listed. It is a cross-check: the stream list itself comes from the live
// snapshot. A chart that names no stream is an error, so a changed matcher
// form cannot empty the list silently.
func Streams(root string) (map[string]string, error) {
	if err := ruleFilesInCharts(root); err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, rc := range AlertRuleCharts {
		files, err := RenderChart(root, rc)
		if err != nil {
			return nil, err
		}
		n := 0
		for _, f := range slices.Sorted(maps.Keys(files)) {
			names, err := renderedStreams(f, files[f])
			if err != nil {
				return nil, err
			}
			for _, s := range names {
				n++
				if _, ok := out[s]; !ok {
					out[s] = f
				}
			}
		}
		if n == 0 {
			return nil, errors.New(rc.Dir + ": no stream_name matcher found in the rendered rules")
		}
	}
	return out, nil
}

// RenderChart renders a chart's own templates with its values.yaml as
// release rc.Release in rc.Namespace, with Helm's own engine, and returns
// rendered file (repository path) -> text. The chart's dependencies are not
// vendored and are left out: their values and templates cannot reach the
// chart's own templates, and a template that includes a subchart's helper
// fails to render rather than render something else.
func RenderChart(root string, rc RuleChart) (map[string]string, error) {
	c, err := loader.LoadDir(filepath.Join(root, rc.Dir))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", rc.Dir, err)
	}
	c.Metadata.Dependencies = nil
	c.SetDependencies()
	// Argo CD renders with the destination's API versions, where the rule
	// CRDs are installed: a template gated on one of them renders there, so
	// it renders here (Codex review 466 #3). The rule kinds' APIs are added
	// to Helm's defaults; a rule kind rendered by them is then read or
	// refused like any other.
	caps := chartutil.DefaultCapabilities.Copy()
	caps.APIVersions = append(caps.APIVersions, vmruleAPI, vmruleAPI+"/VMRule", "monitoring.coreos.com/v1", "monitoring.coreos.com/v1/PrometheusRule")
	vals, err := chartutil.ToRenderValues(c, map[string]interface{}{}, chartutil.ReleaseOptions{
		Name: rc.Release, Namespace: rc.Namespace, Revision: 1, IsInstall: true,
	}, caps)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", rc.Dir, err)
	}
	rendered, err := engine.Render(c, vals)
	if err != nil {
		return nil, fmt.Errorf("%s: helm cannot render it: %w", rc.Dir, err)
	}
	out := map[string]string{}
	prefix := c.Name() + "/"
	for name, text := range rendered {
		if strings.HasSuffix(name, "NOTES.txt") || !strings.HasPrefix(name, prefix) {
			continue
		}
		out[rc.Dir+"/"+strings.TrimPrefix(name, prefix)] = text
	}
	return out, nil
}

// renderedStreams reads every YAML document of one rendered file, to its
// end, and returns the stream names its rule documents match.
func renderedStreams(f, text string) ([]string, error) {
	dec := yaml.NewDecoder(strings.NewReader(text))
	var names []string
	for i := 0; ; i++ {
		var m manifest
		err := dec.Decode(&m)
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("%s: document %d: %w", f, i+1, err)
		}
		// a list as Argo CD's unstructured objects read one: any object
		// with an items array, whatever its kind (Codex review 466 entry
		// 10 #8)
		docs := []vmrule{m.vmrule}
		if m.Items != nil || strings.HasSuffix(m.Kind, "List") {
			docs = m.Items
		}
		for _, doc := range docs {
			s, err := ruleStreams(f, i, doc)
			if err != nil {
				return nil, err
			}
			names = append(names, s...)
		}
	}
	return names, nil
}

// ruleStreams is the streams one rendered object's rules name: none for an
// object that is not a rule kind.
func ruleStreams(f string, i int, doc vmrule) ([]string, error) {
	var names []string
	if strings.HasSuffix(doc.Kind, "List") {
		return nil, fmt.Errorf("%s: document %d holds a List inside a List", f, i+1)
	}
	if !slices.Contains(ruleKinds, doc.Kind) {
		return nil, nil
	}
	// a kind is read with its API group: a VMRule of another group is
	// not the one the operator evaluates
	if doc.Kind != "VMRule" || doc.APIVersion != vmruleAPI {
		return nil, fmt.Errorf("%s: document %d is a %s of %q, not a %s VMRule: its rules cannot be read", f, i+1, doc.Kind, doc.APIVersion, vmruleAPI)
	}
	for _, g := range doc.Spec.Groups {
		for _, r := range g.Rules {
			if strings.TrimSpace(r.Expr) == "" || (r.Alert == "") == (r.Record == "") {
				return nil, fmt.Errorf("%s: a rule %s%s without one expression and one alert or record name", f, r.Alert, r.Record)
			}
			s, err := streamMatchers(r.Expr)
			if err != nil {
				return nil, fmt.Errorf("%s: rule %s%s: %w", f, r.Alert, r.Record, err)
			}
			names = append(names, s...)
		}
	}
	return names, nil
}

// ruleFilesInCharts refuses a file under k8s/ that names a rule kind
// outside every chart in AlertRuleCharts: its rules would not be read.
func ruleFilesInCharts(root string) error {
	return filepath.WalkDir(filepath.Join(root, "k8s"), func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return err
		}
		rel = filepath.ToSlash(rel)
		for _, rc := range AlertRuleCharts {
			if strings.HasPrefix(rel, rc.Dir+"/") {
				return nil
			}
		}
		b, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		for _, k := range ruleKinds {
			if bytes.Contains(b, []byte(k)) {
				return fmt.Errorf("%s names %s outside the charts whose rules are read (inventory.AlertRuleCharts)", rel, k)
			}
		}
		return nil
	})
}

var literalName = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)

func streamMatchers(expr string) ([]string, error) {
	if strings.TrimSpace(expr) == "" {
		return nil, nil
	}
	e, err := metricsql.Parse(expr)
	if err != nil {
		return nil, err
	}
	var names []string
	var bad error
	metricsql.VisitAll(e, func(x metricsql.Expr) {
		me, ok := x.(*metricsql.MetricExpr)
		if !ok {
			return
		}
		for _, lfs := range me.LabelFilterss {
			for _, lf := range lfs {
				if lf.Label != "stream_name" {
					continue
				}
				if !lf.IsRegexp {
					names = append(names, lf.Value)
					continue
				}
				alts, ok := literalAlternation(lf.Value)
				if !ok {
					bad = fmt.Errorf("stream_name=~%q is not a list of names: the streams it covers cannot be listed", lf.Value)
					return
				}
				names = append(names, alts...)
			}
		}
	})
	return names, bad
}

// maxNames bounds the names one matcher may stand for.
const maxNames = 64

// literalAlternation lists the names a regular expression matches, read
// from its parse tree: literals, alternations, concatenations, groups and
// small character classes, which together match a finite set. Anything
// else (a repeat, any character, case folding) matches names that cannot
// be listed. MetricsQL anchors the expression at both ends.
func literalAlternation(re string) ([]string, bool) {
	t, err := syntax.Parse(re, syntax.Perl)
	if err != nil {
		return nil, false
	}
	names, ok := finite(t.Simplify())
	if !ok {
		return nil, false
	}
	for _, n := range names {
		if !literalName.MatchString(n) {
			return nil, false
		}
	}
	sort.Strings(names)
	return slices.Compact(names), true
}

func finite(t *syntax.Regexp) ([]string, bool) {
	if t.Flags&syntax.FoldCase != 0 && t.Op != syntax.OpConcat && t.Op != syntax.OpAlternate && t.Op != syntax.OpCapture {
		return nil, false
	}
	switch t.Op {
	case syntax.OpLiteral:
		return []string{string(t.Rune)}, true
	case syntax.OpEmptyMatch:
		return []string{""}, true
	case syntax.OpCapture:
		return finite(t.Sub[0])
	case syntax.OpCharClass:
		var out []string
		for i := 0; i+1 < len(t.Rune); i += 2 {
			for r := t.Rune[i]; r <= t.Rune[i+1]; r++ {
				if len(out) >= maxNames {
					return nil, false
				}
				out = append(out, string(r))
			}
		}
		return out, true
	case syntax.OpAlternate:
		var out []string
		for _, s := range t.Sub {
			n, ok := finite(s)
			if !ok || len(out)+len(n) > maxNames {
				return nil, false
			}
			out = append(out, n...)
		}
		return out, true
	case syntax.OpConcat:
		out := []string{""}
		for _, s := range t.Sub {
			n, ok := finite(s)
			if !ok || len(out)*len(n) > maxNames {
				return nil, false
			}
			var next []string
			for _, a := range out {
				for _, b := range n {
					next = append(next, a+b)
				}
			}
			out = next
		}
		return out, true
	}
	return nil, false
}
