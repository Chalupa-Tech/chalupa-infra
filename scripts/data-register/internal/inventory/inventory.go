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
	"sort"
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
	Scheduled bool   `json:"scheduled"`
}

var kinds = map[string]bool{"table": true, "hypertable": true, "view": true, "matview": true, "cagg": true, "foreign": true}

// LoadCatalog reads CatalogFile. A missing, malformed or empty catalog is
// an error: coverage cannot be judged without it.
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
}

// Policies returns the catalog's scheduled policies; a paused one drops
// and compresses nothing, so it is not declared.
func (c *Catalog) ScheduledPolicies() []Policy {
	var out []Policy
	for _, p := range c.Policies {
		if p.Scheduled {
			out = append(out, Policy{Table: p.Table, Kind: p.Policy, Interval: p.Interval})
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

// AlertRuleSources name streams through `stream_name="..."` matchers.
var AlertRuleSources = []string{
	"k8s/platform/observability/templates/alert-rules.yaml",
}

var streamName = regexp.MustCompile(`stream_name\s*=\s*"([A-Za-z0-9_-]+)"`)

// Streams returns stream name -> the first rule file naming it. It is a
// cross-check: the stream list itself comes from the live snapshot. A rule
// file that names no stream is an error, so a changed matcher form cannot
// empty the list silently.
func Streams(root string) (map[string]string, error) {
	out := map[string]string{}
	for _, f := range AlertRuleSources {
		b, err := os.ReadFile(filepath.Join(root, f))
		if err != nil {
			return nil, err
		}
		ms := streamName.FindAllStringSubmatch(string(b), -1)
		if len(ms) == 0 {
			return nil, errors.New(f + ": no stream_name matcher found")
		}
		for _, m := range ms {
			if _, ok := out[m[1]]; !ok {
				out[m[1]] = f
			}
		}
	}
	return out, nil
}
