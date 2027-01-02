package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/checks"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/inventory"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

func nm(kind value.NameKind, s string) value.Value {
	return value.Value{State: value.Measured, Kind: value.Name, Set: string(kind), Text: s}
}

func stream(n string) snapshot.Stream { return snapshot.Stream{Name: nm(value.NStream, n)} }
func relation(n, kind string) snapshot.Relation {
	return snapshot.Relation{Name: nm(value.NRelation, n), Kind: value.W("relation.kind", kind)}
}

func TestVanished(t *testing.T) {
	old := prior{streams: []string{"A", "B"}, relations: []string{"public.x", "public.y"}}
	cur := &snapshot.Snapshot{Streams: []snapshot.Stream{stream("A")}, Relations: []snapshot.Relation{relation("public.x", "table")}}
	none := func(value.NameKind, string) bool { return false }
	if got := vanished(old, cur, none, nil); strings.Join(got, ",") != "stream B,relation public.y" {
		t.Fatalf("vanished = %v", got)
	}
	if got := vanished(old, cur, none, []string{"B", "public.y"}); len(got) != 0 {
		t.Fatalf("retired still vanished: %v", got)
	}
	// A stream whose contract was removed is still read, under a withheld
	// name: it has not vanished.
	cur.Streams = append(cur.Streams, snapshot.Stream{Name: value.Value{State: value.Withheld, Kind: value.Name, Set: "stream", Why: value.Unreviewed}})
	live := func(names ...string) func(value.NameKind, string) bool {
		return func(_ value.NameKind, n string) bool { return slices.Contains(names, n) }
	}
	if got := vanished(old, cur, live("B", "public.y"), nil); len(got) != 0 {
		t.Fatalf("a withheld name counted as vanished: %v", got)
	}
	// e2#67: the withheld stream is another one, and B is gone
	if got := vanished(old, cur, live("C"), []string{"public.y"}); strings.Join(got, ",") != "stream B" {
		t.Fatalf("an unrelated withheld stream hides a vanished one: %v", got)
	}
}

func TestPriorNamesReadsBothShapes(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "m.json")
	os.WriteFile(p, []byte(`{"streams":[{"name":"OLD"}],"relations":[{"name":"public.a"}]}`), 0o644)
	got, err := priorNames(p)
	if err != nil || strings.Join(got.streams, ",") != "OLD" || strings.Join(got.relations, ",") != "public.a" {
		t.Fatalf("phase 1 shape: %v %v", got, err)
	}
	b, _ := json.Marshal(&snapshot.Snapshot{Streams: []snapshot.Stream{stream("NEW"), {Name: value.Value{State: value.Withheld, Kind: value.Name, Set: "stream"}}}})
	os.WriteFile(p, b, 0o644)
	got, err = priorNames(p)
	if err != nil || strings.Join(got.streams, ",") != "NEW" {
		t.Fatalf("snapshot shape: %v %v", got, err)
	}
}

func TestRetireMustNameSomething(t *testing.T) {
	old := prior{streams: []string{"A"}, relations: []string{"public.x"}}
	if err := unknownRetired(old, []string{"A", "public.x"}); err != nil {
		t.Fatal(err)
	}
	if err := unknownRetired(old, []string{"typo"}); err == nil {
		t.Fatal("a -retire naming nothing must fail")
	}
}

func TestMeasuredProblemsListsErrorsAndWarnings(t *testing.T) {
	d := snapshot.NewDataset("x")
	d.Problems = []source.Problem{{Read: "kube:pvcs", Kind: source.Shape}}
	m := &snapshot.Snapshot{Warnings: []source.Problem{{Read: "promql:root-size", Kind: source.Failed}}, Datasets: map[string]*snapshot.Dataset{"a": d}}
	got := strings.Join(measuredProblems(m), "\n")
	if !strings.Contains(got, "dataset a: kube:pvcs") || !strings.Contains(got, "warning: promql:root-size") {
		t.Fatalf("problems %q", got)
	}
	if got := measuredProblems(&snapshot.Snapshot{}); len(got) != 0 {
		t.Fatalf("empty snapshot has problems: %v", got)
	}
}

const rulesFile = "apiVersion: operator.victoriametrics.com/v1beta1\nkind: VMRule\nmetadata:\n  name: r\nspec:\n  groups:\n    - name: g\n      rules:\n        - alert: A\n          expr: x{stream_name=\"A\"} > 0\n"

func root(t *testing.T, m *snapshot.Snapshot, contracts map[string]string) string {
	t.Helper()
	r := t.TempDir()
	put := func(rel, body string) {
		p := filepath.Join(r, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	put(inventory.CatalogFile+"/catalog.json", `{"source":"s","timescaledb":"x","relations":[{"name":"public.x","kind":"table"}]}`)
	names, err := os.ReadFile("../../../../" + inventory.NamesFile)
	if err != nil {
		t.Fatal(err)
	}
	put(inventory.NamesFile, string(names))
	put(checks.PagesDir+"/public.x.md", "# public.x\n\n## Description\n\nUsed for: a test.\n")
	put(inventory.KubeVersionFile, "k3s_version: \"v1.34.5+k3s1\"\n")
	put(inventory.BootstrapDir+"/apps.yaml", "kind: Application\nmetadata: {name: rules}\nspec: {source: {repoURL: "+inventory.RepoURL+", targetRevision: HEAD, path: k8s/platform/rules}, destination: {server: "+inventory.ThisCluster+", namespace: rules}}\n")
	put("k8s/platform/rules/Chart.yaml", "apiVersion: v2\nname: wrapper\nversion: 0.1.0\n")
	put("k8s/platform/rules/templates/alert-rules.yaml", rulesFile)
	for f, body := range contracts {
		put("data-contracts/"+f, body)
	}
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	put("data-contracts/measured.json", string(b))
	return r
}

func TestBuildFlagsRecordedErrorsUnlessAllowed(t *testing.T) {
	d := snapshot.NewDataset("x")
	d.Problems = []source.Problem{{Read: "kube:pvcs", Kind: source.Shape}}
	m := &snapshot.Snapshot{CollectedAt: "2026-12-05T12:00:00Z", Streams: []snapshot.Stream{stream("A")}, Relations: []snapshot.Relation{relation("public.x", "table")},
		Warnings: []source.Problem{{Read: "kube:nodes", Kind: source.Failed}}, Datasets: map[string]*snapshot.Dataset{"a": d}}
	s, err := build(root(t, m, nil))
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(s.problems, "\n"); !strings.Contains(got, "dataset a: kube:pvcs") || !strings.Contains(got, "warning: kube:nodes") {
		t.Fatalf("problems %q", got)
	}
	m.AllowedErrors = true
	if s, err = build(root(t, m, nil)); err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(s.problems, "\n"); strings.Contains(got, "kube:pvcs") || strings.Contains(got, "kube:nodes") {
		t.Fatalf("allowed errors still problems: %v", s.problems)
	}
}

func TestReportFailsOnProblems(t *testing.T) {
	r := root(t, &snapshot.Snapshot{}, nil) // no streams: a problem
	if err := writeReport(r); err == nil {
		t.Fatal("report exited zero with problems")
	}
	if _, err := os.Stat(filepath.Join(r, "data-contracts", "REPORT.md")); err != nil {
		t.Fatalf("REPORT.md not written before failing: %v", err)
	}
	if _, err := os.Stat(filepath.Join(r, checks.InventoryPath)); err != nil {
		t.Fatalf("INVENTORY.md not written before failing: %v", err)
	}
}

const sentinel = "ACCT-9999-SECRET"

// A hand-edited snapshot is sealed before it is rendered: the sentinel in
// every string a snapshot holds never reaches the report, and check says
// the file failed the checks.
func TestBuildSealsAHandEditedSnapshot(t *testing.T) {
	bad := value.Value{State: value.Measured, Kind: value.Name, Set: "stream", Text: sentinel}
	word := value.Value{State: value.Measured, Kind: value.Word, Set: "stream.retention", Text: sentinel}
	d := snapshot.NewDataset(sentinel)
	d.Facts = []value.Fact{{Key: "consumer", Args: map[string]value.Value{"consumer": bad}}, {Key: value.Key(sentinel)}}
	d.Problems = []source.Problem{{Read: sentinel, Kind: source.Shape}}
	m := &snapshot.Snapshot{CollectedAt: sentinel,
		Streams:   []snapshot.Stream{{Name: bad, Retention: word, Subjects: value.ListOf(bad)}},
		Relations: []snapshot.Relation{relation("public.x", "table"), {Name: nm(value.NRelation, "public.x"), Kind: value.Value{State: value.Measured, Kind: value.Word, Set: "relation.kind", Text: sentinel}}},
		Jobs:      []snapshot.Job{{Proc: value.Value{State: value.Measured, Kind: value.Name, Set: "proc", Text: "a b " + sentinel}, Settings: map[string]value.Value{sentinel: value.W("interval", "1 day")}}},
		Datasets:  map[string]*snapshot.Dataset{sentinel + " id": d, "a": d}}
	r := root(t, m, nil)
	s, err := build(r)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.Join(s.problems, "\n"), "values that failed the checks") {
		t.Fatalf("problems %v", s.problems)
	}
	if out := s.render(); strings.Contains(strings.ToUpper(out), "9999") {
		i := strings.Index(strings.ToUpper(out), "9999")
		t.Fatalf("the sentinel reached the report: %q", out[max(0, i-80):i+20])
	}
}

const tableContract = `apiVersion: v3.0.2
kind: DataContract
id: db.x
name: x
version: 1.0.0
status: active
domain: d
description: { purpose: p }
schema: [ { name: x, physicalName: public.x } ]
slaProperties: [ { property: retention, value: unlimited } ]
customProperties:
  - { property: replaceability, value: derived }
  - { property: producer, value: p }
  - { property: transport, value: t }
  - { property: readers, value: [ r ] }
  - { property: clock, value: c }
  - { property: policy, value: none }
  - { property: aging, value: a }
  - { property: quality, value: q }
  - { property: backup, value: b }
  - { property: lossSignal, value: { signal: s, alert: a } }
  - { property: alerts, value: a }
  - { property: sensitivity, value: s }
  - { property: measure, value: { kind: KIND, target: public.x } }
`

// Acceptance case 6: a measure kind that is not the kind the catalog and
// the live database give the target is a problem; phase 1 checked only
// that the kind was one the collector knew.
func TestMeasureKindAgainstCatalog(t *testing.T) {
	m := &snapshot.Snapshot{Streams: []snapshot.Stream{stream("A")}, Relations: []snapshot.Relation{relation("public.x", "hypertable")}}
	s, err := build(root(t, m, map[string]string{"timescaledb/x.yaml": strings.Replace(tableContract, "KIND", "view", 1)}))
	if err != nil {
		t.Fatal(err)
	}
	got := strings.Join(s.problems, "\n")
	if !strings.Contains(got, "measure kind view, but "+inventory.CatalogFile+" has public.x a table") ||
		!strings.Contains(got, "measure kind view, but the live database has public.x a hypertable") {
		t.Fatalf("problems:\n%s", got)
	}
	s, _ = build(root(t, &snapshot.Snapshot{Streams: m.Streams, Relations: []snapshot.Relation{relation("public.x", "table")}},
		map[string]string{"timescaledb/x.yaml": strings.Replace(tableContract, "KIND", "table", 1)}))
	if got := strings.Join(s.problems, "\n"); strings.Contains(got, "measure kind") {
		t.Fatalf("a matching kind flagged:\n%s", got)
	}
}

// A table the same change makes a hypertable: with changingFrom the last
// collection may still show the old kind, and only that kind, and the word is
// refused once a collection shows the new one.
func TestMeasureKindThatIsChanging(t *testing.T) {
	measured := "table|public.x|"
	problems := func(measure string, live ...string) string {
		t.Helper()
		m := &snapshot.Snapshot{Streams: []snapshot.Stream{stream("A")}, Datasets: map[string]*snapshot.Dataset{"i": {Selector: measured}}}
		for _, kind := range live {
			m.Relations = append(m.Relations, relation("public.x", kind))
		}
		c := strings.Replace(tableContract, "kind: KIND, target: public.x", measure, 1)
		c = regexp.MustCompile(`(?m)^id: .*$`).ReplaceAllString(c, "id: i")
		s, err := build(root(t, m, map[string]string{"timescaledb/x.yaml": c}))
		if err != nil {
			t.Fatal(err)
		}
		return strings.Join(s.problems, "\n")
	}
	const hyper = "kind: hypertable, target: public.x, timeColumn: t"
	if got := problems(hyper, "table"); !strings.Contains(got, "but the live database has public.x a table") || !strings.Contains(got, "contract now says") {
		t.Errorf("without changingFrom:\n%s", got)
	}
	got := problems(hyper+", changingFrom: table", "table")
	if strings.Contains(got, "the live database") || strings.Contains(got, "contract now says") {
		t.Errorf("a declared change is flagged:\n%s", got)
	}
	// Only this table's own earlier measurement is let through.
	for sel, ok := range map[string]bool{"table|public.x|t": true, "table|public.y|": false, "table|public.x|other": false, "view|public.x|": false} {
		measured = sel
		if got := problems(hyper+", changingFrom: table", "table"); strings.Contains(got, "contract now says") == ok {
			t.Errorf("measured for %s:\n%s", sel, got)
		}
	}
	measured = "table|public.x|"
	// The chart has to give the new kind already (the test's chart has a table).
	if !strings.Contains(got, "but "+inventory.CatalogFile+" has public.x a table") {
		t.Errorf("a change the chart does not make is taken:\n%s", got)
	}
	for _, live := range []string{"hypertable", "view"} {
		if got := problems(hyper+", changingFrom: table", live); !strings.Contains(got, "remove changingFrom") {
			t.Errorf("live %s:\n%s", live, got)
		}
	}
	// Two entries for the table say nothing certain, in either order.
	for _, live := range [][]string{{"hypertable", "table"}, {"table", "hypertable"}} {
		if got := problems(hyper+", changingFrom: table", live...); !strings.Contains(got, "remove changingFrom") || !strings.Contains(got, "contract now says") {
			t.Errorf("live %v:\n%s", live, got)
		}
	}
	if got := problems("kind: table, target: public.x, changingFrom: table", "table"); !strings.Contains(got, "must be another relation kind") {
		t.Errorf("a change from the same kind:\n%s", got)
	}
}

// Review #18: a name is checked in every state that carries text, not
// only when measured.
func TestSealChecksNamesInEveryState(t *testing.T) {
	for _, st := range []value.State{value.Provisional, value.Estimate} {
		m := &snapshot.Snapshot{CollectedAt: "2026-12-05T12:00:00Z", Streams: []snapshot.Stream{stream("A")}, Relations: []snapshot.Relation{relation("public.x", "table")},
			Nodes: []snapshot.Node{{Name: value.Value{State: st, Kind: value.Name, Set: "relation", Text: "public." + strings.ToLower(strings.ReplaceAll(sentinel, "-", "_")), Why: value.Follower}}}}
		s, err := build(root(t, m, nil))
		if err != nil {
			t.Fatal(err)
		}
		if out := s.render(); strings.Contains(strings.ToUpper(out), "9999") {
			t.Errorf("%s: an undeclared name reached the report", st)
		}
	}
}

// Review round 2 #1, #12: a live relation whose name is withheld because
// nothing declares it is still uncovered.
func TestWithheldRelationIsUncovered(t *testing.T) {
	m := &snapshot.Snapshot{CollectedAt: "2026-12-05T12:00:00Z", Streams: []snapshot.Stream{stream("A")},
		Relations: []snapshot.Relation{relation("public.x", "table"), {Name: value.Value{State: value.Withheld, Kind: value.Name, Set: "relation", Why: value.Unreviewed}}}}
	s, err := build(root(t, m, map[string]string{"timescaledb/x.yaml": strings.Replace(tableContract, "KIND", "table", 1)}))
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(s.uncovered, "\n"); !strings.Contains(got, "1 live tables or views") {
		t.Fatalf("uncovered:\n%s", got)
	}
}

// A contract written ahead of its dataset (status proposed) needs no
// measured.json entry; once active it does, and the check says so.
func TestProposedContractNeedsNoMeasuredEntry(t *testing.T) {
	m := &snapshot.Snapshot{Streams: []snapshot.Stream{stream("A")}}
	c := strings.Replace(tableContract, "KIND", "table", 1)
	for status, want := range map[string]bool{"proposed": false, "active": true} {
		s, err := build(root(t, m, map[string]string{"timescaledb/x.yaml": strings.Replace(c, "status: active", "status: "+status, 1)}))
		if err != nil {
			t.Fatal(err)
		}
		got := strings.Contains(strings.Join(s.problems, "\n"), "has no entry in measured.json")
		if got != want {
			t.Errorf("status %s: missing-entry problem %v, want %v\n%v", status, got, want, s.problems)
		}
	}
}

// A proposed contract whose table a collection has since found is overdue.
func TestProposedContractOverdueOnceLive(t *testing.T) {
	c := strings.Replace(strings.Replace(tableContract, "KIND", "table", 1), "status: active", "status: proposed", 1)
	for name, rels := range map[string][]snapshot.Relation{"absent": nil, "live": {relation("public.x", "table")}} {
		s, err := build(root(t, &snapshot.Snapshot{Streams: []snapshot.Stream{stream("A")}, Relations: rels}, map[string]string{"timescaledb/x.yaml": c}))
		if err != nil {
			t.Fatal(err)
		}
		got := strings.Contains(strings.Join(s.problems, "\n"), "proposed, but relation public.x now live")
		if got != (name == "live") {
			t.Errorf("%s: overdue flagged %v\n%v", name, got, s.problems)
		}
	}
}

// Only a kind the live inventory can see may be proposed.
func TestProposedNeedsAKindThatCanBeSeenLive(t *testing.T) {
	c := strings.Replace(strings.Replace(tableContract, "KIND", "prometheus-metric", 1), "status: active", "status: proposed", 1)
	s, err := build(root(t, &snapshot.Snapshot{Streams: []snapshot.Stream{stream("A")}}, map[string]string{"timescaledb/x.yaml": c}))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.Join(s.problems, "\n"), "has no live check to end it") {
		t.Fatalf("problems %v", s.problems)
	}
}
