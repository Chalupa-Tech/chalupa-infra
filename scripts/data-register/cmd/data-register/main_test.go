package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/inventory"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/measure"
)

func TestVanished(t *testing.T) {
	old := &measure.Measured{Streams: []measure.Stream{{Name: "A"}, {Name: "B"}},
		Relations: []measure.Relation{{Name: "public.x"}, {Name: "public.y"}}}
	cur := &measure.Measured{Streams: []measure.Stream{{Name: "A"}}, Relations: []measure.Relation{{Name: "public.x"}}}
	if got, want := vanished(old, cur, nil), []string{"stream B", "relation public.y"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	if got := vanished(old, cur, []string{"B", "public.y"}); len(got) != 0 {
		t.Fatalf("retired names still reported: %v", got)
	}
}

func TestRetireMustNameSomething(t *testing.T) {
	old := &measure.Measured{Streams: []measure.Stream{{Name: "A"}}, Relations: []measure.Relation{{Name: "public.x"}}}
	if err := unknownRetired(old, []string{"A", "public.x"}); err != nil {
		t.Fatal(err)
	}
	if err := unknownRetired(old, []string{"A", "tpyo"}); err == nil || !strings.Contains(err.Error(), "tpyo") {
		t.Fatalf("got %v", err)
	}
}

func TestMeasuredProblemsListsErrorsAndWarnings(t *testing.T) {
	m := &measure.Measured{Warnings: []string{"w1"}, Datasets: map[string]*measure.Dataset{
		"b": {Errors: []string{"e2"}}, "a": {Errors: []string{"e1"}}, "c": {}, "d": nil}}
	want := []string{"dataset a: e1", "dataset b: e2", "warning: w1"}
	if got := measuredProblems(m); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v", got)
	}
	if got := measuredProblems(&measure.Measured{}); len(got) != 0 {
		t.Fatalf("clean run has problems: %v", got)
	}
}

// root writes a minimal repository whose only contract-less state is a
// measured.json with the given Measured.
func root(t *testing.T, m *measure.Measured) string {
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
	put(inventory.CatalogFile, `{"source":"s","timescaledb":"x","relations":[{"name":"public.x","kind":"table"}]}`)
	for _, f := range inventory.AlertRuleSources {
		put(f, `expr: x{stream_name="A"}`)
	}
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	put("data-contracts/measured.json", string(b))
	return r
}

func TestBuildFlagsRecordedErrorsUnlessAllowed(t *testing.T) {
	m := &measure.Measured{Streams: []measure.Stream{{Name: "A"}}, Relations: []measure.Relation{{Name: "public.x"}},
		Warnings: []string{"volumes: not collected"}, Datasets: map[string]*measure.Dataset{"a": {Errors: []string{"boom"}}}}
	s, err := build(root(t, m))
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(s.problems, "\n"); !strings.Contains(got, "dataset a: boom") || !strings.Contains(got, "volumes: not collected") {
		t.Fatalf("problems %q", got)
	}
	m.AllowedErrors = true
	s, err = build(root(t, m))
	if err != nil {
		t.Fatal(err)
	}
	// The fixture's stream has no contract, so Seal flags it; that is a
	// different problem from the recorded errors this test is about.
	if got := strings.Join(s.problems, "\n"); strings.Contains(got, "boom") || strings.Contains(got, "volumes: not collected") {
		t.Fatalf("allowed errors still problems: %v", s.problems)
	}
}

func TestReportFailsOnProblems(t *testing.T) {
	m := &measure.Measured{Datasets: map[string]*measure.Dataset{}} // no streams: a problem
	r := root(t, m)
	if err := writeReport(r); err == nil {
		t.Fatal("report exited zero with problems")
	}
	if _, err := os.Stat(filepath.Join(r, "data-contracts", "REPORT.md")); err != nil {
		t.Fatalf("REPORT.md not written before failing: %v", err)
	}
}

const sentinel = "ACCT-9999-SECRET"

func leaks(s string) bool {
	l := strings.ToLower(s)
	return strings.Contains(l, "acct-9999") || strings.Contains(l, "9999-secret")
}

// sentinelCluster answers every call the collector makes with a well-formed
// response whose every string value is the sentinel, except where a contract
// or the call itself needs a real name to be found.
type sentinelCluster struct{}

func (sentinelCluster) Kubectl(args ...string) ([]byte, error) {
	j := strings.Join(args, " ")
	S := sentinel
	rows := func(r ...string) []byte { return []byte(strings.Join(r, "\n") + "\n") }
	f := func(a ...string) string { return strings.Join(a, "\x1f") }
	vm := func(labels string) []byte {
		return []byte(`{"status":"success","data":{"result":[{"metric":{` + labels + `},"value":[0,"5"]}]}}`)
	}
	switch {
	case strings.Contains(j, "cnpg.io/instanceRole=primary"):
		return []byte(`{"items":[{"metadata":{"name":"timescaledb-1"},"status":{"containerStatuses":[{"name":"` + S + `","restartCount":0}]}}]}`), nil
	case strings.Contains(j, " exec "):
		switch {
		case strings.Contains(j, "lock table") && strings.Contains(j, "interval '7 days'"):
			return rows("1", f("5", S, S)), nil
		case strings.Contains(j, "lock table"):
			return rows("1", "5"), nil
		case strings.Contains(j, "pg_class"):
			return rows(f("public.t", "hypertable", "8192", "5", "f"), f(S+".x", S, "8192", "5", S)), nil
		case strings.Contains(j, "timescaledb_information.jobs j"):
			return rows(f("1", "policy_retention", "public.t", "1 day", `{"drop_after": "`+S+`"}`, S, S, "0", "_timescaledb_functions", "t", "f"),
				f("2", S, S, S, S, S, S, "1", S, S, S)), nil
		case strings.Contains(j, "materialization_hypertable_schema ||"):
			return rows(f(S, S)), nil
		case strings.Contains(j, "hypertable_compression_stats"):
			return rows(f("public.t", "4", "3", "1000", "100")), nil
		}
		return nil, nil
	case strings.Contains(j, "/jsz"):
		return []byte(`{"server_id":"` + S + `","account_details":[{"stream_detail":[
 {"name":"EVENTS","config":{"subjects":["events.>","` + S + `"],"retention":"` + S + `","max_age":1,"max_bytes":1000,"discard":"` + S + `","num_replicas":1},
  "state":{"messages":1,"bytes":1,"first_ts":"` + S + `"},
  "consumer_detail":[{"name":"` + S + `","config":{"durable_name":"` + S + `","filter_subject":"` + S + `"},"num_pending":1,"num_ack_pending":1,"delivered":{"last_active":"` + S + `"}}]},
 {"name":"` + S + `","config":{"subjects":["` + S + `"]},"state":{}}]}]}`), nil
	case strings.Contains(j, "/api/v1/query?"):
		if strings.Contains(j, "kubelet_volume_stats_used_bytes") {
			return vm(`"namespace":"ns","persistentvolumeclaim":"data-0","x":"` + S + `"`), nil
		}
		return vm(`"name":"` + S + `","value":"` + S + `","node":"` + S + `"`), nil
	case strings.Contains(j, "/api/v1/status/tsdb"):
		return []byte(`{"status":"success","data":{"totalSeries":10,"seriesCountByMetricName":[{"name":"` + S + `","value":5}]}}`), nil
	case strings.Contains(j, "select/logsql/query"):
		return []byte(`{"namespace":"` + S + `","container":"` + S + `","rows":"5"}`), nil
	case strings.Contains(j, "/metrics"):
		return []byte("process_start_time_seconds 1.7e9\nvt_data_size_bytes{path=\"" + S + "\"} 100\nflag{name=\"retentionPeriod\", value=\"" + S + "\"} 1\n"), nil
	case strings.Contains(j, "get pods -A"):
		return []byte(`{"items":[{"metadata":{"namespace":"ns","name":"app-0","ownerReferences":[{"kind":"` + S + `","name":"` + S + `"}]},"status":{"phase":"Running"},` +
			`"spec":{"containers":[{"name":"` + S + `"}],"volumes":[{"persistentVolumeClaim":{"claimName":"data-0"}}]}}]}`), nil
	case strings.Contains(j, "get pvc -A"):
		return []byte(`{"items":[{"metadata":{"namespace":"ns","name":"data-0","creationTimestamp":"` + S + `"},"spec":{"storageClassName":"` + S + `"},"status":{"phase":"` + S + `","capacity":{"storage":"1Gi"}}},` +
			`{"metadata":{"namespace":"` + S + `","name":"` + S + `","creationTimestamp":"` + S + `"},"spec":{"storageClassName":"` + S + `"},"status":{"capacity":{"storage":"1Gi"}}}]}`), nil
	case strings.Contains(j, "volumes.longhorn.io"):
		return []byte(`{"items":[{"metadata":{"name":"pv"},"spec":{"numberOfReplicas":3},"status":{"actualSize":5,"robustness":"` + S + `","state":"` + S + `","kubernetesStatus":{"namespace":"ns","pvcName":"data-0"}}}]}`), nil
	case strings.Contains(j, "get nodes"):
		return []byte(`{"items":[{"metadata":{"name":"` + S + `"},"status":{"conditions":[{"type":"Ready","status":"` + S + `"}],"addresses":[{"type":"InternalIP","address":"` + S + `"}]}}]}`), nil
	case strings.Contains(j, "scheduledbackups"):
		return []byte(`{"items":[]}`), nil
	case strings.Contains(j, "backups.postgresql.cnpg.io"):
		return []byte(`{"items":[{"spec":{"cluster":{"name":"timescaledb"}},"status":{"phase":"completed","stoppedAt":"` + S + `"}}]}`), nil
	case strings.Contains(j, "clusters.postgresql.cnpg.io"):
		return []byte(`{"status":{"firstRecoverabilityPoint":"` + S + `","lastFailedBackup":"` + S + `","conditions":[{"type":"ContinuousArchiving","status":"` + S + `"}]}}`), nil
	case strings.Contains(j, "get cronjob"):
		return []byte(`{"spec":{"schedule":"` + S + `"},"status":{"lastScheduleTime":"` + S + `","lastSuccessfulTime":"` + S + `"}}`), nil
	case strings.Contains(j, "etcdsnapshotfiles"):
		return []byte(`{"items":[{"spec":{"location":"` + S + `"},"status":{"size":"10","creationTime":"` + S + `","readyToUse":true}}]}`), nil
	}
	return []byte(`{"items":[]}`), nil
}

type failingCluster struct{}

func (failingCluster) Kubectl(args ...string) ([]byte, error) {
	return nil, fmt.Errorf("Error from server: %s", sentinel)
}

func sentinelContracts(t *testing.T) []*contract.Contract {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "events.yaml")
	if err := os.WriteFile(path, []byte("subjects: events.>\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	k := func(id, kind, target, tc string) *contract.Contract {
		ms := map[string]any{"kind": kind, "target": target}
		if tc != "" {
			ms["timeColumn"] = tc
		}
		c := &contract.Contract{ID: id, Custom: []contract.Prop{{Property: "measure", Value: ms}}}
		if strings.HasPrefix(kind, "hypertable") {
			c.Schema = []contract.Object{{Name: target, PhysicalName: target}}
		}
		return c
	}
	ev := k("nats.EVENTS", "nats-stream", "EVENTS", "")
	ev.Path = path
	return []*contract.Contract{ev, k("tsdb.public.t", "hypertable", "public.t", "time"),
		k("vm", "victoriametrics", "observability/vmsingle-vmstack", ""),
		k("vl", "victorialogs", "observability/victoria-logs-victoria-logs-single-server", ""),
		k("vt", "victoriatraces", "observability/victoria-traces-vt-single-server", ""),
		k("pvc", "pvc", "ns/data-0", ""), k("bk", "cnpg-backup", "ns/timescaledb", ""),
		k("cj", "cronjob", "ns/nightly", ""), k("etcd", "etcd-snapshots", "x", "")}
}

// TestSentinelNeverReachesReport runs the collector over a cluster whose
// every string value is the sentinel, writes measured.json, and renders the
// report through the path check uses: the sentinel is in neither.
func TestSentinelNeverReachesReport(t *testing.T) {
	cs := sentinelContracts(t)
	c := &measure.Collector{R: sentinelCluster{}, Cfg: measure.DefaultConfig, Contracts: cs,
		Now: func() time.Time { return time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC) }}
	m, err := c.Collect()
	if err != nil {
		t.Fatal(err)
	}
	if len(m.Datasets) != len(cs) {
		t.Fatalf("%d datasets", len(m.Datasets))
	}
	r := root(t, m)
	b, err := os.ReadFile(filepath.Join(r, "data-contracts", "measured.json"))
	if err != nil || leaks(string(b)) {
		t.Fatalf("measured.json holds the sentinel (read error %v)", err)
	}
	// The collector's own output is sealed: loaded again and checked against
	// the contracts it was collected for, nothing changes.
	again, err := loadMeasured(filepath.Join(r, "data-contracts", "measured.json"))
	if err != nil {
		t.Fatal(err)
	}
	if n := measure.Seal(again, measure.AllowedFrom(cs)); n != 0 {
		t.Fatalf("collect output was not sealed: %d values change", n)
	}
	s, err := build(r)
	if err != nil {
		t.Fatal(err)
	}
	s.contracts = cs
	if out := s.render() + strings.Join(s.problems, "\n"); leaks(out) {
		i := strings.Index(strings.ToLower(out), "acct-9999")
		t.Fatalf("the sentinel reached the report near: %s", out[max(0, i-100):min(len(out), i+60)])
	}
}

// TestSentinelErrorsNeverReachReport: every call fails with an error that
// quotes the sentinel; what collect returns, and what main would print, does not.
func TestSentinelErrorsNeverReachReport(t *testing.T) {
	c := &measure.Collector{R: failingCluster{}, Cfg: measure.DefaultConfig, Contracts: sentinelContracts(t)}
	if _, err := c.Collect(); err == nil || leaks(err.Error()) {
		t.Fatalf("error %v", err)
	}
}

// TestBuildSealsAHandEditedSnapshot: a measured.json edited by hand, or left
// by an older collector, is sealed before rendering, and check says so.
func TestBuildSealsAHandEditedSnapshot(t *testing.T) {
	m := &measure.Measured{CollectedAt: sentinel,
		Streams:   []measure.Stream{{Name: sentinel, Retention: sentinel, FirstTime: sentinel, Subjects: []string{sentinel}, Consumers: []measure.Consumer{{Name: sentinel}}}},
		Relations: []measure.Relation{{Name: sentinel + ".t", Kind: sentinel}, {Name: "public.x", Kind: "table"}},
		Jobs:      []measure.Job{{Proc: sentinel, Schedule: sentinel, Config: `{"token":"` + sentinel + `"}`}},
		Volumes:   []measure.Volume{{Namespace: sentinel, Name: sentinel, Owner: sentinel, StorageClass: sentinel, Created: sentinel}},
		Nodes:     []measure.Node{{Name: sentinel}},
		Datasets:  map[string]*measure.Dataset{}}
	s, err := build(root(t, m))
	if err != nil {
		t.Fatal(err)
	}
	got := strings.Join(s.problems, "\n")
	if !strings.Contains(got, "values that failed the checks: run collect") {
		t.Fatalf("problems %q", got)
	}
	if out := s.render() + got; leaks(out) {
		t.Fatalf("the sentinel reached the report: %s", out)
	}
	if got := measure.Seal(s.measured, measure.AllowedFrom(s.contracts)); got != 0 {
		t.Fatalf("sealed snapshot changed again: %d", got)
	}
}
