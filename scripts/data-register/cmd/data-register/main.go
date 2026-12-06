// Command data-register collects, reports and checks the dataset register
// in data-contracts/ (see data-contracts/README.md).
package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/inventory"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/measure"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/report"
)

const usage = `usage: data-register [-root DIR] [-retire NAME]... [-allow-errors] collect|report|check

  collect  read the cluster (read-only) and write data-contracts/measured.json;
           refuses if any dataset has errors or there are warnings, unless -allow-errors
  report   write data-contracts/REPORT.md from the contracts and measured.json
  check    fail on a missing or invalid contract, or a stale REPORT.md`

func main() {
	root := flag.String("root", "", "repository root (default: found from the working directory)")
	flag.Var(&retire, "retire", "collect: a stream or relation (schema.name) gone on purpose; repeat for each")
	flag.BoolVar(&allowErrors, "allow-errors", false, "collect: write measured.json even though datasets have errors or the run has warnings (check then passes them)")
	flag.Usage = func() { fmt.Fprintln(os.Stderr, usage) }
	flag.Parse()
	if flag.NArg() != 1 {
		flag.Usage()
		os.Exit(2)
	}
	r := *root
	if r == "" {
		var err error
		if r, err = findRoot(); err != nil {
			fatal(err)
		}
	}
	var err error
	switch flag.Arg(0) {
	case "collect":
		err = collect(r, allowErrors)
	case "report":
		err = writeReport(r)
	case "check":
		err = check(r)
	default:
		flag.Usage()
		os.Exit(2)
	}
	if err != nil {
		fatal(err)
	}
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}

func findRoot() (string, error) {
	d, err := os.Getwd()
	if err != nil {
		return "", err
	}
	for {
		if st, err := os.Stat(filepath.Join(d, "data-contracts")); err == nil && st.IsDir() {
			return d, nil
		}
		p := filepath.Dir(d)
		if p == d {
			return "", errors.New("no data-contracts/ above the working directory; pass -root")
		}
		d = p
	}
}

func paths(root string) (dir, measured, rep string) {
	dir = filepath.Join(root, "data-contracts")
	return dir, filepath.Join(dir, "measured.json"), filepath.Join(dir, "REPORT.md")
}

func collect(root string, allow bool) error {
	dir, mpath, _ := paths(root)
	cs, err := contract.LoadAll(dir)
	if err != nil {
		return err
	}
	c := &measure.Collector{R: measure.Kubectl{Log: os.Stderr}, Cfg: measure.DefaultConfig, Contracts: cs, Log: os.Stderr}
	m, err := c.Collect()
	if err != nil {
		return err
	}
	old, err := loadMeasured(mpath)
	if err != nil {
		return err
	}
	if err := unknownRetired(old, retire); err != nil {
		return err
	}
	if probs := measuredProblems(m); len(probs) > 0 {
		if !allow {
			return fmt.Errorf("%d problems in what was read; nothing written (pass -allow-errors to write them anyway):\n  %s", len(probs), strings.Join(probs, "\n  "))
		}
		m.AllowedErrors = true
		for _, p := range probs {
			fmt.Fprintln(os.Stderr, "allowed:", p)
		}
	}
	if gone := vanished(old, m, retire); len(gone) > 0 {
		return fmt.Errorf("in the last snapshot but not read now: %s; nothing written (if they are gone on purpose, pass -retire for each)", strings.Join(gone, ", "))
	}
	b, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(mpath, append(b, '\n'), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "wrote %s (%d datasets, %d warnings)\n", mpath, len(m.Datasets), len(m.Warnings))
	return nil
}

type names []string

func (n *names) String() string     { return strings.Join(*n, ",") }
func (n *names) Set(v string) error { *n = append(*n, v); return nil }

var retire names

// sqlKinds are the measure kinds of database contracts.
var sqlKinds = map[string]bool{"table": true, "hypertable": true, "view": true, "cagg": true}

var allowErrors bool

// unknownRetired is an error for a -retire name that is neither a stream nor
// a relation in the previous snapshot: it would retire nothing.
func unknownRetired(old *measure.Measured, retired []string) error {
	known := map[string]bool{}
	for _, s := range old.Streams {
		known[s.Name] = true
	}
	for _, r := range old.Relations {
		known[r.Name] = true
	}
	var bad []string
	for _, r := range retired {
		if !known[r] {
			bad = append(bad, r)
		}
	}
	if len(bad) > 0 {
		return fmt.Errorf("-retire names nothing in the last snapshot: %s; nothing written", strings.Join(bad, ", "))
	}
	return nil
}

// measuredProblems lists every dataset error and every run warning.
func measuredProblems(m *measure.Measured) []string {
	var out []string
	ids := make([]string, 0, len(m.Datasets))
	for id := range m.Datasets {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		if d := m.Datasets[id]; d != nil {
			for _, e := range d.Errors {
				out = append(out, "dataset "+id+": "+e)
			}
		}
	}
	for _, w := range m.Warnings {
		out = append(out, "warning: "+w)
	}
	return out
}

// vanished lists streams and relations the previous snapshot had that the
// new one lacks and were not retired, so a partial read cannot quietly
// drop a dataset still awaiting a contract.
func vanished(old, cur *measure.Measured, retired []string) []string {
	ok := map[string]bool{}
	for _, r := range retired {
		ok[r] = true
	}
	for _, s := range cur.Streams {
		ok[s.Name] = true
	}
	for _, r := range cur.Relations {
		ok[r.Name] = true
	}
	var out []string
	for _, s := range old.Streams {
		// A placeholder stands for a value that was not written: it names nothing to retire.
		if !ok[s.Name] && !strings.HasPrefix(s.Name, "(") {
			out = append(out, "stream "+s.Name)
		}
	}
	for _, r := range old.Relations {
		if !ok[r.Name] && !strings.HasPrefix(r.Name, "(") {
			out = append(out, "relation "+r.Name)
		}
	}
	return out
}

func loadMeasured(path string) (*measure.Measured, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return &measure.Measured{}, nil
	}
	if err != nil {
		return nil, err
	}
	var m measure.Measured
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	return &m, nil
}

type state struct {
	contracts []*contract.Contract
	measured  *measure.Measured
	problems  []string
	uncovered []string
	declared  []report.Declared
}

func build(root string) (*state, error) {
	dir, mpath, _ := paths(root)
	s := &state{}
	cs, err := contract.LoadAll(dir)
	if err != nil {
		s.problems = append(s.problems, err.Error())
	}
	s.contracts = cs
	if s.measured, err = loadMeasured(mpath); err != nil {
		return nil, err
	}
	// A hand-edited or old snapshot is sealed before anything reads it, so
	// nothing that failed the checks reaches the report.
	if n := measure.Seal(s.measured, measure.AllowedFrom(cs)); n > 0 {
		s.problems = append(s.problems, fmt.Sprintf("data-contracts/measured.json holds %d values that failed the checks: run collect", n))
	}
	// Service-created tables and every stream are known only from the
	// snapshot, so check cannot pass without one.
	if len(s.measured.Streams) == 0 || len(s.measured.Relations) == 0 {
		s.problems = append(s.problems, "data-contracts/measured.json has no streams or no relations: run collect")
	}
	if !s.measured.AllowedErrors {
		for _, p := range measuredProblems(s.measured) {
			s.problems = append(s.problems, "data-contracts/measured.json: "+p+": run collect")
		}
	}
	ids := map[string]string{}
	covered := map[string]bool{}
	streams := map[string]bool{}
	for _, c := range cs {
		r, _ := filepath.Rel(root, c.Path)
		for _, p := range contract.Validate(c) {
			s.problems = append(s.problems, r+": "+p)
		}
		if d, ok := s.measured.Datasets[c.ID]; !ok || d == nil {
			s.problems = append(s.problems, fmt.Sprintf("%s: id %s has no entry in measured.json: run collect", r, c.ID))
		} else if d.Selector != c.Measure().Selector() {
			s.problems = append(s.problems, fmt.Sprintf("%s: measured for %q, contract now says %q: run collect", r, d.Selector, c.Measure().Selector()))
		}
		if prev, ok := ids[c.ID]; ok {
			s.problems = append(s.problems, fmt.Sprintf("%s: id %s also used by %s", r, c.ID, prev))
		}
		ids[c.ID] = r
		// Only a database contract covers a relation: another contract's
		// physical names (a metric prefix, a volume) name something else.
		if sqlKinds[c.Measure().Kind] {
			for _, x := range c.Relations() {
				covered[x] = true
			}
		}
		if m := c.Measure(); m.Kind == "nats-stream" {
			streams[m.Target] = true
		}
	}

	need := map[string]string{}
	cat, err := inventory.LoadCatalog(root)
	if err != nil {
		return nil, err
	}
	for _, r := range cat.Relations {
		need[r.Name] = "the chart creates it: " + inventory.CatalogFile
	}
	for _, x := range s.measured.Relations {
		if _, ok := need[x.Name]; !ok {
			need[x.Name] = "live " + x.Kind + " in measured.json"
		}
	}
	for n, why := range need {
		if !covered[n] {
			s.uncovered = append(s.uncovered, fmt.Sprintf("table or view %s (%s)", n, why))
		}
	}
	needS := map[string]string{}
	alertStreams, err := inventory.Streams(root)
	if err != nil {
		return nil, err
	}
	for n, f := range alertStreams {
		needS[n] = "named in " + f
	}
	for _, x := range s.measured.Streams {
		if _, ok := needS[x.Name]; !ok {
			needS[x.Name] = "live in measured.json"
		}
	}
	for n, why := range needS {
		if !streams[n] {
			s.uncovered = append(s.uncovered, fmt.Sprintf("stream %s (%s)", n, why))
		}
	}
	sort.Strings(s.uncovered)

	for _, p := range cat.ScheduledPolicies() {
		s.declared = append(s.declared, report.Declared{Table: p.Table, Policy: p.Kind, Interval: p.Interval, File: inventory.CatalogFile})
	}
	return s, nil
}

func (s *state) render() string {
	return report.Render(report.Input{Contracts: s.contracts, Measured: s.measured, Declared: s.declared, Uncovered: s.uncovered})
}

func writeReport(root string) error {
	_, _, rpath := paths(root)
	s, err := build(root)
	if err != nil {
		return err
	}
	if err := os.WriteFile(rpath, []byte(s.render()), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "wrote %s (%d contracts)\n", rpath, len(s.contracts))
	for _, p := range s.problems {
		fmt.Fprintln(os.Stderr, "problem:", p)
	}
	if len(s.problems) > 0 {
		return fmt.Errorf("data-register report: %d problems (REPORT.md written)", len(s.problems))
	}
	return nil
}

func check(root string) error {
	_, _, rpath := paths(root)
	s, err := build(root)
	if err != nil {
		return err
	}
	probs := s.problems
	for _, u := range s.uncovered {
		probs = append(probs, "no contract: "+u)
	}
	got, err := os.ReadFile(rpath)
	if err != nil {
		probs = append(probs, "REPORT.md: "+err.Error())
	} else if string(got) != s.render() {
		probs = append(probs, "data-contracts/REPORT.md is stale: run `go run ./cmd/data-register report` in scripts/data-register")
	}
	if len(probs) > 0 {
		return fmt.Errorf("data-register check: %d problems\n  %s", len(probs), strings.Join(probs, "\n  "))
	}
	fmt.Printf("data-register check: %d contracts, every stream and table covered, report current\n", len(s.contracts))
	return nil
}
