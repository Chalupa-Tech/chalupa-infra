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
	"math"
	"os"
	"path/filepath"
	"regexp"
	"regexp/syntax"
	"slices"
	"sort"
	"strings"

	"github.com/VictoriaMetrics/metricsql"
	"gopkg.in/yaml.v3"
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

// PolicyEntry is one TimescaleDB retention or compression job the chart creates.
type PolicyEntry struct {
	Table   string `json:"table"`
	Policy  string `json:"policy"` // retention or compression
	Setting string `json:"setting"`
	// the config key that defines the policy: data age (drop_after,
	// compress_after) or creation age (drop_created_before,
	// compress_created_before)
	Interval string `json:"interval"`
	// PostgreSQL's extract(epoch), unrounded, as live collection reads it;
	// an explicit null when the setting is not an interval. It must be
	// present: a missing field is not that null.
	Seconds json.RawMessage `json:"seconds"`
	// explicit: a policy whose schedule is not stated is not known paused
	Scheduled *bool `json:"scheduled"`
}

// catalogKeys are the catalog's keys, spelled exactly: Go's decoder
// matches field names without regard to case, so "Seconds" beside
// "seconds" would be two keys to oneDocument and one to the decoder.
var catalogKeys = map[string]bool{"source": true, "timescaledb": true, "relations": true, "policies": true,
	"name": true, "kind": true, "table": true, "policy": true, "setting": true, "interval": true, "seconds": true, "scheduled": true}

// settings are the keys that can define each policy.
var settings = map[string][]string{
	"retention":   {"drop_after", "drop_created_before"},
	"compression": {"compress_after", "compress_created_before"},
}

// Settings are the keys that can define policy.
func Settings(policy string) []string { return settings[policy] }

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
		if len(p.Seconds) == 0 {
			return nil, fmt.Errorf("%s: %s %s: no seconds (null when the setting is not an interval)", CatalogFile, p.Table, p.Policy)
		}
		if _, err := p.seconds(); err != nil {
			return nil, fmt.Errorf("%s: %s %s: seconds: %w", CatalogFile, p.Table, p.Policy, err)
		}
		// two jobs of one policy on one table: which is the baseline is
		// not known
		k := p.Table + " " + p.Policy
		if pols[k] {
			return nil, fmt.Errorf("%s: %s has two %s policies", CatalogFile, p.Table, p.Policy)
		}
		pols[k] = true
	}
	return &c, nil
}

func (p PolicyEntry) seconds() (*float64, error) {
	if string(p.Seconds) == "null" {
		return nil, nil
	}
	var f float64
	if err := json.Unmarshal(p.Seconds, &f); err != nil {
		return nil, err
	}
	if math.IsNaN(f) || math.IsInf(f, 0) || f < 0 {
		return nil, fmt.Errorf("%v is not a duration", f)
	}
	return &f, nil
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

// Policy is a retention or compression policy the chart leaves scheduled.
type Policy struct {
	Table    string // schema.name
	Kind     string // retention or compression
	Setting  string // the config key that defines it
	Interval string
	Seconds  *float64 // nil when the setting is not an interval
}

// Policies returns the catalog's scheduled policies; a paused one drops
// and compresses nothing, so it is not declared.
func (c *Catalog) ScheduledPolicies() []Policy {
	var out []Policy
	for _, p := range c.Policies {
		if *p.Scheduled {
			sec, _ := p.seconds() // LoadCatalog checked it
			out = append(out, Policy{Table: p.Table, Kind: p.Policy, Setting: p.Setting, Interval: p.Interval, Seconds: sec})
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

// AlertRuleSources are the VMRule templates whose expressions name streams.
var AlertRuleSources = []string{
	"k8s/platform/observability/templates/alert-rules.yaml",
}

// directive is one Helm template action on one line. It is replaced by
// helmAction before the YAML is read, and an expression that then holds
// helmAction is refused: what Helm would render there is not known, so the
// expression checked would not be the one deployed. The rule files use
// actions only in annotations.
var directive = regexp.MustCompile(`\{\{.*?\}\}`)

const helmAction = "HELM_ACTION_NOT_RENDERED"

// rawAction is an action that prints a raw string literal on one line,
// whose text may itself hold braces.
var rawAction = regexp.MustCompile("\\{\\{-?[ \\t]*`[^`\\n]*`[ \\t]*-?\\}\\}")

// valueAction is the one other action allowed: a plain value reference,
// optionally quoted. Control actions (if, with, range, include, ...) can
// add or remove rules wherever they stand, so they are refused anywhere
// (Codex review 369 entry 4 #1).
// It must be quoted (a value holding a newline, ": " or "#" would
// change the structure) and may not trim the whitespace around it (a
// trim joins the next line into the value).
var valueAction = regexp.MustCompile(`^\{\{[ \t]*\.[A-Za-z0-9_.]+[ \t]*\|[ \t]*quote[ \t]*\}\}$`)

// rawPlaceholder stands for a raw-string action: helmAction, so every
// check for an action sees it, marked so its place can be checked too.
const rawPlaceholder = helmAction + "_RAW"

// commentLine is a line whose text from some point on is a YAML comment.
var commentLine = regexp.MustCompile(`(^|[ \t])#`)

type vmrule struct {
	Kind string `yaml:"kind"`
	Spec struct {
		Groups []struct {
			Rules []struct {
				Alert  string `yaml:"alert"`
				Record string `yaml:"record"`
				Expr   string `yaml:"expr"`
			} `yaml:"rules"`
		} `yaml:"groups"`
	} `yaml:"spec"`
}

// Streams returns stream name -> the first rule file naming it, read by
// parsing every rule's expression with MetricsQL's own parser and taking
// each stream_name matcher: equal and not-equal name one stream; a regular
// expression must be literal names joined by |, and one that is not is an
// error, since the streams it covers cannot be listed. It is a cross-check:
// the stream list itself comes from the live snapshot. A rule file that
// names no stream is an error, so a changed matcher form cannot empty the
// list silently.
func Streams(root string) (map[string]string, error) {
	out := map[string]string{}
	for _, f := range AlertRuleSources {
		b, err := os.ReadFile(filepath.Join(root, f))
		if err != nil {
			return nil, err
		}
		// The escapes that print braces come first: their own text holds
		// "}}". Every action, escapes included, becomes helmAction, and an
		// action left open at the end of its line is refused: what it
		// renders spans lines the reader cannot see.
		b = rawAction.ReplaceAll(b, []byte(rawPlaceholder))
		b = bytes.ReplaceAll(bytes.ReplaceAll(b, []byte(`{{ "{{" }}`), []byte(helmAction)), []byte(`{{ "}}" }}`), []byte(helmAction))
		for i, line := range bytes.Split(b, []byte("\n")) {
			for _, a := range directive.FindAll(line, -1) {
				if !valueAction.Match(a) {
					return nil, fmt.Errorf("%s:%d: a Helm action that is not a plain value reference: what it renders cannot be read", f, i+1)
				}
			}
			// an action in a comment is rendered all the same, and the
			// comment hides it from the parse
			if loc := commentLine.FindIndex(line); loc != nil && (bytes.Contains(line[loc[0]:], []byte("{{")) || bytes.Contains(line[loc[0]:], []byte(helmAction))) {
				return nil, fmt.Errorf("%s:%d: a Helm action in a comment: what it renders cannot be read", f, i+1)
			}
		}
		b = directive.ReplaceAll(b, []byte(helmAction))
		for i, line := range bytes.Split(b, []byte("\n")) {
			if bytes.Contains(line, []byte("{{")) || bytes.Contains(line, []byte("}}")) {
				return nil, fmt.Errorf("%s:%d: a Helm action that does not close on its line: what it renders cannot be read", f, i+1)
			}
		}
		// every document of the file, to its end: a second VMRule is as
		// deployed as the first
		dec := yaml.NewDecoder(bytes.NewReader(b))
		n := 0
		for i := 0; ; i++ {
			var node yaml.Node
			err := dec.Decode(&node)
			if err == io.EOF {
				break
			}
			if err != nil {
				return nil, fmt.Errorf("%s: document %d: %w", f, i+1, err)
			}
			// an action may stand only inside an annotation or label value:
			// anywhere else (a key, an expression, the rules' structure) the
			// rendered document is not the one read
			if where := actionOutsideText(&node, ""); where != "" {
				return nil, fmt.Errorf("%s: document %d: a Helm action at %s: the rules deployed are not the ones checked", f, i+1, where)
			}
			var doc vmrule
			if err := node.Decode(&doc); err != nil {
				return nil, fmt.Errorf("%s: document %d: %w", f, i+1, err)
			}
			if doc.Kind != "VMRule" {
				return nil, fmt.Errorf("%s: document %d is a %q, not a VMRule: its rules cannot be read", f, i+1, doc.Kind)
			}
			for _, g := range doc.Spec.Groups {
				for _, r := range g.Rules {
					if strings.TrimSpace(r.Expr) == "" || (r.Alert == "") == (r.Record == "") {
						return nil, fmt.Errorf("%s: a rule %s%s without one expression and one alert or record name", f, r.Alert, r.Record)
					}
					if strings.Contains(r.Expr, helmAction) {
						return nil, fmt.Errorf("%s: rule %s%s: a Helm action in the expression: the expression deployed is not the one checked", f, r.Alert, r.Record)
					}
					names, err := streamMatchers(r.Expr)
					if err != nil {
						return nil, fmt.Errorf("%s: rule %s%s: %w", f, r.Alert, r.Record, err)
					}
					for _, s := range names {
						n++
						if _, ok := out[s]; !ok {
							out[s] = f
						}
					}
				}
			}
		}
		if n == 0 {
			return nil, errors.New(f + ": no stream_name matcher found")
		}
	}
	return out, nil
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

// ruleLevel is the path of one rule: spec.groups[i].rules[j].
var ruleLevel = regexp.MustCompile(`^\[\d+\]/spec/groups\[\d+\]/rules\[\d+\]$`)

// actionOutsideText is the path of the first helmAction that is not
// inside the value of an annotations or labels entry, or "".
func actionOutsideText(n *yaml.Node, path string) string {
	// plain YAML only: an anchor, alias, explicit tag or merge key makes
	// what the operator reads depend on resolution this walk does not
	// repeat (entry 4 sweep)
	if n.Kind == yaml.AliasNode || n.Anchor != "" || n.Style&yaml.TaggedStyle != 0 {
		return path + " (an anchor, alias or tag)"
	}
	switch n.Kind {
	case yaml.DocumentNode, yaml.SequenceNode:
		for i, c := range n.Content {
			if w := actionOutsideText(c, fmt.Sprintf("%s[%d]", path, i)); w != "" {
				return w
			}
		}
	case yaml.MappingNode:
		for i := 0; i+1 < len(n.Content); i += 2 {
			k, v := n.Content[i], n.Content[i+1]
			if strings.Contains(k.Value, helmAction) || k.Value == "<<" || k.Kind != yaml.ScalarNode {
				return path + "/" + k.Value
			}
			// a rule's own annotations and labels only: metadata.labels
			// decide which VMAlert selects the rules
			if (k.Value == "annotations" || k.Value == "labels") && v.Kind == yaml.MappingNode && ruleLevel.MatchString(path) {
				// keys stay plain text; values may be templated, and a
				// raw action only inside a block scalar, where its text
				// cannot reach the structure
				for j := 0; j+1 < len(v.Content); j += 2 {
					vk, vv := v.Content[j], v.Content[j+1]
					if w := actionOutsideText(vk, path+"/"+k.Value); w != "" {
						return w
					}
					if strings.Contains(vk.Value, helmAction) || vv.Kind != yaml.ScalarNode || vv.Anchor != "" || vv.Style&yaml.TaggedStyle != 0 {
						return path + "/" + k.Value + "/" + vk.Value
					}
					if strings.Contains(vv.Value, rawPlaceholder) && vv.Style&(yaml.LiteralStyle|yaml.FoldedStyle) == 0 {
						return path + "/" + k.Value + "/" + vk.Value + " (a raw action outside a block scalar)"
					}
				}
				continue
			}
			if w := actionOutsideText(v, path+"/"+k.Value); w != "" {
				return w
			}
		}
	case yaml.ScalarNode:
		if strings.Contains(n.Value, helmAction) {
			return path
		}
	}
	return ""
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
