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
	"os"
	"path/filepath"
	"regexp"
	"regexp/syntax"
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
	Table     string `json:"table"`
	Policy    string `json:"policy"` // retention or compression
	Interval  string `json:"interval"`
	Seconds   *int64 `json:"seconds"` // PostgreSQL's extract(epoch); null when not an interval
	Scheduled bool   `json:"scheduled"`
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
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	var c Catalog
	if err := dec.Decode(&c); err != nil {
		return nil, fmt.Errorf("%s: %w", CatalogFile, err)
	}
	if len(c.Relations) == 0 {
		return nil, fmt.Errorf("%s: no relations", CatalogFile)
	}
	for _, r := range c.Relations {
		if r.Name == "" || !kinds[r.Kind] {
			return nil, fmt.Errorf("%s: malformed relation %q (%q)", CatalogFile, r.Name, r.Kind)
		}
	}
	for _, p := range c.Policies {
		if p.Table == "" || (p.Policy != "retention" && p.Policy != "compression") {
			return nil, fmt.Errorf("%s: malformed policy %q (%q)", CatalogFile, p.Table, p.Policy)
		}
	}
	return &c, nil
}

// Policy is a retention or compression policy the chart leaves scheduled.
type Policy struct {
	Table    string // schema.name
	Kind     string // retention or compression
	Interval string
	Seconds  *int64
}

// Policies returns the catalog's scheduled policies; a paused one drops
// and compresses nothing, so it is not declared.
func (c *Catalog) ScheduledPolicies() []Policy {
	var out []Policy
	for _, p := range c.Policies {
		if p.Scheduled {
			out = append(out, Policy{Table: p.Table, Kind: p.Policy, Interval: p.Interval, Seconds: p.Seconds})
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

// directive is one Helm template action on one line; the rule files use
// them only in annotations, never in an expression.
var directive = regexp.MustCompile(`\{\{.*?\}\}`)

type vmrule struct {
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
		var doc vmrule
		// The escapes that print braces come first: their own text holds "}}".
		b = bytes.ReplaceAll(bytes.ReplaceAll(b, []byte(`{{ "{{" }}`), []byte("X")), []byte(`{{ "}}" }}`), []byte("X"))
		if err := yaml.Unmarshal(directive.ReplaceAll(b, []byte("X")), &doc); err != nil {
			return nil, fmt.Errorf("%s: %w", f, err)
		}
		n := 0
		for _, g := range doc.Spec.Groups {
			for _, r := range g.Rules {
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

// literalAlternation reads a regular expression that is names joined by |,
// optionally in one group: "A|B", "(A|B)".
func literalAlternation(re string) ([]string, bool) {
	if _, err := syntax.Parse(re, syntax.Perl); err != nil {
		return nil, false
	}
	s := re
	if strings.HasPrefix(s, "(") && strings.HasSuffix(s, ")") {
		s = s[1 : len(s)-1]
	}
	var out []string
	for _, a := range strings.Split(s, "|") {
		if !literalName.MatchString(a) {
			return nil, false
		}
		out = append(out, a)
	}
	return out, true
}
