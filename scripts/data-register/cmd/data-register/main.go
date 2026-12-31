// Command data-register collects, reports and checks the dataset register
// in data-contracts/ (see data-contracts/README.md).
package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/checks"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/collect"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/inventory"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/report"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/wanted"
)

const usage = `usage: data-register [-root DIR] [-retire NAME]... [-allow-errors] collect|checks|report|check

  collect  read the cluster (read-only) and write data-contracts/measured.json;
           refuses if any dataset has errors or there are warnings, unless -allow-errors
  checks   run the model's data checks on the market database (read-only) and write data-contracts/checks.json
  report   write data-contracts/REPORT.md from the contracts and measured.json, and data-contracts/INVENTORY.md
           from them, the table comments (docs/schema/market/schema.json) and checks.json
  check    fail on a missing or invalid contract, or a stale REPORT.md or INVENTORY.md`

func main() {
	// Helm logs a warning for each value a chart overrides with another shape;
	// nothing here logs through this package
	log.SetOutput(io.Discard)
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
		err = runCollect(r, allowErrors)
	case "checks":
		err = runChecks(r)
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

func runCollect(root string, allow bool) error {
	dir, mpath, _ := paths(root)
	cs, err := contract.LoadAll(dir)
	if err != nil {
		return err
	}
	cat, err := inventory.LoadCatalog(root)
	if err != nil {
		return err
	}
	site, err := inventory.LoadNames(root)
	if err != nil {
		return err
	}
	c := &collect.Collector{R: source.Cluster(os.Stderr), Cfg: collect.DefaultConfig, Contracts: cs, Catalog: cat.Names(), Site: site, Now: time.Now, Log: os.Stderr}
	m, err := c.Collect()
	if err != nil {
		return err
	}
	old, err := priorNames(mpath)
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
	if gone := vanished(old, m, c.Holds, retire); len(gone) > 0 {
		return fmt.Errorf("in the last snapshot but not read now: %s; nothing written (if they are gone on purpose, pass -retire for each)", strings.Join(gone, ", "))
	}
	b, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(mpath, append(b, '\n'), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "wrote %s (%d datasets, %d warnings, %d kubectl calls)\n", mpath, len(m.Datasets), len(m.Warnings), len(c.Calls()))
	return nil
}

// runChecks writes what the model's data checks find. A check that could
// not run is written as failed, and the command then exits with an error.
func runChecks(root string) error {
	db, still, err := collect.Primary(source.Cluster(os.Stderr), collect.DefaultConfig, os.Stderr)
	if err != nil {
		return err
	}
	out := checks.Run(&source.Fetcher{R: source.Cluster(os.Stderr), Log: os.Stderr, At: source.EvalAt(time.Now()).Unix()}, db, time.Now(), os.Stderr)
	if err := still(); err != nil {
		return err
	}
	b, err := json.MarshalIndent(out, "", "  ")
	if err != nil {
		return err
	}
	path := filepath.Join(root, checks.Path)
	if err := os.WriteFile(path, append(b, '\n'), 0o644); err != nil {
		return err
	}
	failed := 0
	for _, r := range out.Results {
		if r.Failed != "" {
			failed++
		}
	}
	fmt.Fprintf(os.Stderr, "wrote %s (%d checks)\n", path, len(out.Results))
	if failed > 0 {
		return fmt.Errorf("%d checks could not be read; they are written as failed", failed)
	}
	return nil
}

type names []string

func (n *names) String() string     { return strings.Join(*n, ",") }
func (n *names) Set(v string) error { *n = append(*n, v); return nil }

var retire names

var allowErrors bool

// prior is the stream and relation names of the last snapshot.
type prior struct{ streams, relations []string }

// priorNames reads the names in the last measured.json, in this collector's
// shape or phase 1's (a name was a plain string then), for the vanished
// check alone: they are compared, never written.
func priorNames(path string) (prior, error) {
	var p prior
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return p, nil
	}
	if err != nil {
		return p, err
	}
	var raw struct {
		Streams   []struct{ Name json.RawMessage } `json:"streams"`
		Relations []struct{ Name json.RawMessage } `json:"relations"`
	}
	if err := json.Unmarshal(b, &raw); err != nil {
		return p, fmt.Errorf("%s: %w", path, err)
	}
	name := func(r json.RawMessage) string {
		var s string
		if json.Unmarshal(r, &s) == nil {
			return s
		}
		var v value.Value
		if json.Unmarshal(r, &v) == nil && v.State == value.Measured {
			return v.Text
		}
		return "" // withheld or unreadable: names nothing
	}
	for _, s := range raw.Streams {
		if n := name(s.Name); n != "" {
			p.streams = append(p.streams, n)
		}
	}
	for _, r := range raw.Relations {
		if n := name(r.Name); n != "" {
			p.relations = append(p.relations, n)
		}
	}
	return p, nil
}

// unknownRetired is an error for a -retire name that is neither a stream nor
// a relation in the previous snapshot: it would retire nothing.
func unknownRetired(old prior, retired []string) error {
	known := map[string]bool{}
	for _, s := range append(append([]string{}, old.streams...), old.relations...) {
		known[s] = true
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

// measuredProblems lists every dataset problem and every run warning.
func measuredProblems(m *snapshot.Snapshot) []string {
	var out []string
	ids := make([]string, 0, len(m.Datasets))
	for id := range m.Datasets {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		if d := m.Datasets[id]; d != nil {
			for _, p := range d.Problems {
				out = append(out, "dataset "+id+": "+p.Words())
			}
		}
	}
	for _, w := range m.Warnings {
		out = append(out, "warning: "+w.Words())
	}
	return out
}

// vanished lists streams and relations the previous snapshot had that the
// new one lacks and were not retired, so a partial read cannot quietly
// drop a dataset still awaiting a contract. A name the new snapshot
// withholds (no contract declares it) is still there when the run read that
// very name (holds): a count of withheld names says only that some other
// one is (e2#67).
func vanished(old prior, cur *snapshot.Snapshot, holds func(value.NameKind, string) bool, retired []string) []string {
	ok := map[string]bool{}
	for _, r := range retired {
		ok[r] = true
	}
	for _, s := range cur.Streams {
		ok[s.Name.Text] = true
	}
	for _, r := range cur.Relations {
		ok[r.Name.Text] = true
	}
	var out []string
	for _, s := range old.streams {
		if !ok[s] && !holds(value.NStream, s) {
			out = append(out, "stream "+s)
		}
	}
	for _, r := range old.relations {
		if !ok[r] && !holds(value.NRelation, r) {
			out = append(out, "relation "+r)
		}
	}
	return out
}

func loadSnapshot(path string) (*snapshot.Snapshot, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return &snapshot.Snapshot{}, nil
	}
	if err != nil {
		return nil, err
	}
	var s snapshot.Snapshot
	if err := json.Unmarshal(b, &s); err != nil {
		return nil, fmt.Errorf("%s is not a snapshot of this collector (%v): run collect", path, err)
	}
	return &s, nil
}

type state struct {
	contracts []*contract.Contract
	wanted    []*wanted.Entry
	measured  *snapshot.Snapshot
	problems  []string
	uncovered []string
	declared  []report.Declared
	// blockers are the problems that make a report misstate the register: a
	// contract or entry that did not load or validate, a duplicate, a subject
	// that cannot be matched, a wanted entry whose dataset now exists. A
	// report is not written while any stands; they are in problems too.
	blockers []string
	// purposes is each documented table's "Used for" line; checked is the
	// last run of the model's data checks.
	purposes map[string]string
	checked  checks.File
}

func (s *state) block(msgs ...string) {
	s.problems = append(s.problems, msgs...)
	s.blockers = append(s.blockers, msgs...)
}

func build(root string) (*state, error) {
	dir, mpath, _ := paths(root)
	s := &state{}
	cs, err := contract.LoadAll(dir)
	if err != nil {
		s.block(err.Error())
	}
	s.contracts = cs
	if s.wanted, err = wanted.LoadAll(dir); err != nil {
		s.block(err.Error())
	}
	if s.measured, err = loadSnapshot(mpath); err != nil {
		s.problems = append(s.problems, err.Error())
		s.measured = &snapshot.Snapshot{}
	}
	if s.purposes, err = checks.Purposes(root); err != nil {
		s.block(err.Error())
	}
	if s.checked, err = checks.Load(root); err != nil {
		s.block(err.Error())
	}
	cat, err := inventory.LoadCatalog(root)
	if err != nil {
		return nil, err
	}
	site, err := inventory.LoadNames(root)
	if err != nil {
		return nil, err
	}
	// A hand-edited or old snapshot is sealed before anything reads it, so
	// nothing that failed the checks reaches the report.
	if n := snapshot.Seal(s.measured, collect.Declared(cs, cat.Names(), site), io.Discard); n > 0 {
		s.problems = append(s.problems, fmt.Sprintf("data-contracts/measured.json holds %d values that failed the checks: run collect", n))
	}
	if n := collect.Private(s.measured, cs); n > 0 {
		s.problems = append(s.problems, fmt.Sprintf("data-contracts/measured.json holds %d values of personal financial tables that are not published: run collect", n))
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
	catKind := map[string]string{}
	for _, r := range cat.Relations {
		catKind[r.Name] = r.Kind
	}
	liveKind := map[string]string{}
	liveEntries := map[string]int{}
	for _, r := range s.measured.Relations {
		if r.Name.State == value.Measured && r.Kind.Known() {
			liveKind[r.Name.Text] = r.Kind.Text
			liveEntries[r.Name.Text]++
		}
	}
	ids := map[string]string{}
	covered := map[string]bool{}
	streams := map[string]bool{}
	s.problems = append(s.problems, contract.CheckReplay(cs)...)
	for _, c := range cs {
		r, _ := filepath.Rel(root, c.Path)
		for _, p := range contract.Validate(c) {
			s.problems = append(s.problems, r+": "+p)
		}
		ms := c.Measure()
		if ms.Kind == "nats-stream" && !c.Proposed() && offersReplay(c) {
			for _, p := range replayUnproven(c, s.measured) {
				s.problems = append(s.problems, r+": replay rests on "+p)
			}
		}
		// A relation the same change turns into another kind: the last collection
		// saw the old one, so neither its kind nor its measurement can match yet.
		// Once a collection sees the new kind the word has to go.
		changing := ms.ChangingFrom != "" && liveKind[ms.Target] == ms.ChangingFrom && liveEntries[ms.Target] == 1
		if ms.ChangingFrom != "" && !changing {
			live := liveKind[ms.Target]
			if live == "" {
				live = "relation it does not name"
			} else if liveEntries[ms.Target] > 1 {
				live = "relation it names more than once,"
			}
			s.problems = append(s.problems, fmt.Sprintf("%s: measure changingFrom %s, but the live database has %s a %s: remove changingFrom", r, ms.ChangingFrom, ms.Target, live))
		}
		if d, ok := s.measured.Datasets[c.ID]; c.Proposed() {
			// Written ahead of its dataset: nothing to measure until it is
			// deployed. Once a collection sees it live the status has to move on,
			// so a forgotten proposal cannot hide a dataset for long.
			if ms.Kind != "nats-stream" && !collect.SQLKinds[ms.Kind] {
				s.problems = append(s.problems, fmt.Sprintf("%s: status proposed is for a stream or a database object; measure kind %q has no live check to end it", r, ms.Kind))
			}
			if live := liveTargets(s.measured, c); len(live) > 0 {
				s.problems = append(s.problems, fmt.Sprintf("%s: proposed, but %s now live in measured.json: set status active and run collect", r, strings.Join(live, ", ")))
			}
		} else if !ok || d == nil {
			s.problems = append(s.problems, fmt.Sprintf("%s: id %s has no entry in measured.json: run collect", r, c.ID))
		} else if d.Selector != ms.Selector() && !(changing && wasSelector(d.Selector, ms)) {
			s.problems = append(s.problems, fmt.Sprintf("%s: measured for %q, contract now says %q: run collect", r, d.Selector, ms.Selector()))
		}
		if prev, ok := ids[c.ID]; ok {
			s.problems = append(s.problems, fmt.Sprintf("%s: id %s also used by %s", r, c.ID, prev))
		}
		ids[c.ID] = r
		// Only a database contract covers a relation: another contract's
		// physical names (a metric prefix, a volume) name something else.
		if collect.SQLKinds[ms.Kind] {
			for _, x := range c.Relations() {
				covered[x] = true
			}
			// Acceptance case 6: the measure kind is the kind the catalog
			// and the live database give the target.
			for from, kinds := range map[string]map[string]string{inventory.CatalogFile: catKind, "the live database": liveKind} {
				if k, ok := kinds[ms.Target]; ok && k != ms.Kind && !(changing && from == "the live database") {
					s.problems = append(s.problems, fmt.Sprintf("%s: measure kind %s, but %s has %s a %s", r, ms.Kind, from, ms.Target, k))
				}
			}
		}
		if ms.Kind == "nats-stream" {
			streams[ms.Target] = true
		}
	}
	sort.Strings(s.problems)

	need := map[string]string{}
	for _, r := range cat.Relations {
		need[r.Name] = "the chart creates it: " + inventory.CatalogFile
	}
	withheldR := 0
	for _, x := range s.measured.Relations {
		if x.Name.State != value.Measured {
			withheldR++ // a live relation nothing declares: uncovered, its name not written
			continue
		}
		if _, ok := need[x.Name.Text]; !ok {
			need[x.Name.Text] = "live " + value.Format(x.Kind) + " in measured.json"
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
	withheld := 0
	for _, x := range s.measured.Streams {
		if x.Name.State != value.Measured {
			withheld++ // a live stream no contract declares: its name is not written
			continue
		}
		if _, ok := needS[x.Name.Text]; !ok {
			needS[x.Name.Text] = "live in measured.json"
		}
	}
	for n, why := range needS {
		if !streams[n] {
			s.uncovered = append(s.uncovered, fmt.Sprintf("stream %s (%s)", n, why))
		}
	}
	if withheld > 0 {
		s.uncovered = append(s.uncovered, fmt.Sprintf("%d live streams no contract declares (names withheld; the collect log has them)", withheld))
	}
	if withheldR > 0 {
		s.uncovered = append(s.uncovered, fmt.Sprintf("%d live tables or views no contract or %s declares (names withheld)", withheldR, inventory.CatalogFile))
	}
	sort.Strings(s.uncovered)

	// Wanted entries: valid on their own, and none of them already held.
	for _, e := range s.wanted {
		for _, p := range wanted.Validate(e) {
			s.block(e.RelPath + ": " + p)
		}
	}
	s.block(wanted.Duplicates(s.wanted)...)
	ex := wanted.Existing{Streams: map[string]string{}, Tables: map[string]string{}, Subjects: map[string]string{}, Names: map[string]string{}}
	for n := range streams {
		ex.Streams[n] = "a collected contract measures it"
	}
	for n, f := range alertStreams {
		ex.Streams[n] = "named in " + f
	}
	for _, x := range s.measured.Streams {
		if x.Name.State == value.Measured {
			ex.Streams[x.Name.Text] = "live in measured.json"
		}
	}
	for _, r := range cat.Relations {
		ex.Tables[r.Name] = "the chart creates it: " + inventory.CatalogFile
	}
	for _, x := range s.measured.Relations {
		if x.Name.State == value.Measured {
			ex.Tables[x.Name.Text] = "live in measured.json"
		}
	}
	for _, c := range cs {
		r, _ := filepath.Rel(root, c.Path)
		// Only a database contract names tables, and only a stream's schema names
		// subjects: another contract's physical names (a metric prefix, a table
		// called like a subject) name something else.
		ms := c.Measure()
		if collect.SQLKinds[ms.Kind] {
			for _, x := range c.TableNames() {
				ex.Tables[x] = "a collected contract covers it: " + r
			}
		}
		if ms.Kind == "nats-stream" {
			for _, o := range c.Schema {
				if o.PhysicalName == "" || o.PhysicalType != "subject" {
					continue
				}
				if err := wanted.ValidSubjectPattern(o.PhysicalName); err != nil {
					s.block(fmt.Sprintf("%s: schema subject %q is not a valid subject: %v", r, o.PhysicalName, err))
					continue
				}
				ex.Subjects[o.PhysicalName] = r
			}
		}
		ex.Names[strings.ToLower(c.Name)] = r
		ex.Names[strings.ToLower(c.ID)] = r
	}
	s.block(wanted.Promoted(s.wanted, ex)...)
	sort.Strings(s.problems)

	for _, p := range cat.DeclaredPolicies() {
		s.declared = append(s.declared, report.Declared{Table: p.Table, Policy: p.Kind, Setting: p.Setting, Others: inventory.Settings(p.Kind), Interval: p.Interval, Paused: p.Paused, File: inventory.CatalogFile})
	}
	return s, nil
}

func (s *state) render() string {
	return report.Render(report.Input{Contracts: s.contracts, Wanted: s.wanted, Snapshot: s.measured, Declared: s.declared, Uncovered: s.uncovered})
}

func (s *state) inventory() string {
	return checks.Inventory(checks.In{Contracts: s.contracts, Wanted: s.wanted, Snapshot: s.measured, Purposes: s.purposes, Checked: s.checked})
}

func writeReport(root string) error {
	_, _, rpath := paths(root)
	s, err := build(root)
	if err != nil {
		return err
	}
	// A report built from inputs that did not load or validate would omit a held
	// dataset, or list one as unheld and unmeasured: keep the last one.
	if len(s.blockers) > 0 {
		return fmt.Errorf("data-register report: %d problems that would make it misstate the register; REPORT.md not written:\n  %s", len(s.blockers), strings.Join(s.blockers, "\n  "))
	}
	if err := os.WriteFile(rpath, []byte(s.render()), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "wrote %s (%d contracts, %d wanted)\n", rpath, len(s.contracts), len(s.wanted))
	ipath := filepath.Join(root, checks.InventoryPath)
	if err := os.WriteFile(ipath, []byte(s.inventory()), 0o644); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "wrote %s\n", ipath)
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
	if got, err := os.ReadFile(filepath.Join(root, checks.InventoryPath)); err != nil {
		probs = append(probs, "INVENTORY.md: "+err.Error())
	} else if string(got) != s.inventory() {
		probs = append(probs, "data-contracts/INVENTORY.md is stale: run `go run ./cmd/data-register report` in scripts/data-register")
	}
	if len(probs) > 0 {
		return fmt.Errorf("data-register check: %d problems\n  %s", len(probs), strings.Join(probs, "\n  "))
	}
	fmt.Printf("data-register check: %d contracts and %d wanted entries, every stream and table covered, report current\n", len(s.contracts), len(s.wanted))
	return nil
}

// liveTargets names what a contract describes that the last collection found.
func liveTargets(m *snapshot.Snapshot, c *contract.Contract) []string {
	var out []string
	ms := c.Measure()
	if ms.Kind == "nats-stream" {
		for _, x := range m.Streams {
			if x.Name.State == value.Measured && x.Name.Text == ms.Target {
				out = append(out, "stream "+ms.Target)
			}
		}
	}
	if collect.SQLKinds[ms.Kind] {
		for _, want := range c.Relations() {
			for _, x := range m.Relations {
				if x.Name.State == value.Measured && x.Name.Text == want {
					out = append(out, "relation "+want)
				}
			}
		}
	}
	return out
}

// offersReplay: the stream's contract states a window, so its claims are the
// proof of it.
func offersReplay(c *contract.Contract) bool {
	v, _ := c.Label("replay")
	return strings.HasPrefix(contract.Text(v), "window ")
}

// replayUnproven is what the collection does not show of a stream that offers a
// window. No claim may be contradicted, a consumer's filter included, since a
// writer replays only what its durable accepts. Retention, max age, subjects
// and filters must also have been read: copies that disagree are not proof.
// The stream's own entry in the snapshot must say the same as the dataset's
// facts.
func replayUnproven(c *contract.Contract, m *snapshot.Snapshot) []string {
	d := m.Datasets[c.ID]
	if d == nil {
		return []string{"a stream the collection has not read"}
	}
	var out []string
	var age float64
	for _, x := range report.CheckClaims(c, d) {
		need := false
		switch x.Claim.Measure {
		case "stream.config.maxAge":
			age, _, _ = contract.Seconds(contract.Text(x.Claim.Equals))
			need = true
		case "stream.config.retention", "stream.subjects.subjects", "consumer.filters":
			need = true
		}
		if need && x.Verdict != report.Matches || x.Verdict == report.Differs {
			out = append(out, "a claim the collection does not confirm: "+x.Says())
		}
	}
	for _, st := range m.Streams {
		if st.Name.Text != c.Measure().Target {
			continue
		}
		if st.Retention.State != value.Measured || st.Retention.Text != "limits" || st.MaxAge.State != value.Measured || st.MaxAge.Num == nil || *st.MaxAge.Num != age {
			out = append(out, "limits the collection's stream list does not confirm")
		}
		return out
	}
	return append(out, "a stream the collection's stream list does not hold")
}

// wasSelector says whether a measurement is the changing relation's own, taken
// while it still had its old kind: the same target, with no time column (a
// plain table needs none) or the one the contract names.
func wasSelector(measured string, m contract.Measure) bool {
	was := contract.Measure{Kind: m.ChangingFrom, Target: m.Target}
	if measured == was.Selector() {
		return true
	}
	was.TimeColumn = m.TimeColumn
	return measured == was.Selector()
}
