package measure

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
)

// fake answers kubectl by the first matching substring of the joined args.
type fake struct {
	answers  []answer
	restarts []int64  // successive restart counts for the database pod
	pods     []string // successive names of the database pod (default timescaledb-1)
	errOn    []string // a call whose args contain one of these fails
	calls    []string
}

type answer struct{ match, out string }

func (f *fake) Kubectl(args ...string) ([]byte, error) {
	j := strings.Join(args, " ")
	f.calls = append(f.calls, j)
	for _, e := range f.errOn {
		if strings.Contains(j, e) {
			return nil, fmt.Errorf("fake failure")
		}
	}
	if strings.Contains(j, "cnpg.io/instanceRole=primary") {
		n := f.restarts[0]
		if len(f.restarts) > 1 {
			f.restarts = f.restarts[1:]
		}
		pod := "timescaledb-1"
		if len(f.pods) > 0 {
			pod = f.pods[0]
			if len(f.pods) > 1 {
				f.pods = f.pods[1:]
			}
		}
		return []byte(fmt.Sprintf(`{"items":[{"metadata":{"name":"%s"},"status":{"containerStatuses":[{"name":"postgres","restartCount":%d}]}}]}`, pod, n)), nil
	}
	for _, a := range f.answers {
		if strings.Contains(j, a.match) {
			return []byte(a.out), nil
		}
	}
	if strings.Contains(j, "/api/v1/query?") {
		return []byte(`{"status":"success","data":{"result":[]}}`), nil
	}
	if strings.Contains(j, " exec ") {
		if strings.Contains(j, "lock table") {
			if strings.Contains(j, "interval '7 days'") {
				return []byte("1\n0\x1f\x1f\n"), nil
			}
			return []byte("1\n0\n"), nil
		}
		if strings.Contains(j, "pg_class") {
			return []byte("public.t\x1ftable\x1f8192\x1f1\x1ff\npublic.ledger\x1ftable\x1f8192\x1f0\x1ft\n"), nil
		}
		return []byte(""), nil
	}
	if strings.Contains(j, "/jsz") {
		return []byte(`{"server_id":"SRV","account_details":[{"stream_detail":[{"name":"S","config":{},"state":{}}]}]}`), nil
	}
	return []byte(`{"items":[]}`), nil
}

func vm(value string, labels string) string {
	return `{"status":"success","data":{"result":[{"metric":{` + labels + `},"value":[0,"` + value + `"]}]}}`
}

const jszAtCap = `{"server_id":"SRV","account_details":[{"stream_detail":[{"name":"EVENTS",
 "config":{"subjects":["events.>"],"retention":"limits","max_age":604800000000000,"max_bytes":1000,"discard":"old","num_replicas":3},
 "state":{"messages":100,"bytes":995,"first_ts":"2026-12-02T12:00:00Z"},
 "consumer_detail":[{"name":"market-store-events","config":{"filter_subjects":["events.>"]},"num_pending":0,"num_ack_pending":0,"delivered":{"last_active":"2026-12-05T11:00:00Z"}}]}]}]}`

func collector(f *fake, cs ...*contract.Contract) *Collector {
	return &Collector{R: f, Cfg: DefaultConfig, Contracts: cs,
		Now: func() time.Time { return time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC) }}
}

func streamContract(name string) *contract.Contract {
	return &contract.Contract{ID: "nats." + name, Custom: []contract.Prop{{Property: "measure",
		Value: map[string]any{"kind": "nats-stream", "target": name}}}}
}

func TestStreamAtCap(t *testing.T) {
	f := &fake{restarts: []int64{5}, answers: []answer{
		{"/jsz", jszAtCap},
		{"nats_stream_last_seq", vm("50", "")},
	}}
	k := streamContract("EVENTS")
	k.Path = filepath.Join(t.TempDir(), "events.yaml")
	if err := os.WriteFile(k.Path, []byte("subjects: events.>\nconsumer: market-store-events\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	m, err := collector(f, k).Collect()
	if err != nil {
		t.Fatal(err)
	}
	d := m.Datasets["nats.EVENTS"]
	if !d.AtLimit || d.DaysToLimit == nil || *d.DaysToLimit != 0 {
		t.Fatalf("not at limit: %+v", d)
	}
	if d.BytesPerDay == nil || *d.BytesPerDay != 50*995.0/100 {
		t.Fatalf("bytes a day %v", d.BytesPerDay)
	}
	if !strings.Contains(strings.Join(d.Details, "|"), "holds 72 h of the configured 168 h") {
		t.Fatalf("details %v", d.Details)
	}
	if len(m.Streams) != 1 || m.Streams[0].Consumers[0].Name != "market-store-events" || m.Streams[0].Subjects[0] != "events.>" {
		t.Fatalf("streams %+v", m.Streams)
	}
}

func TestIncompleteInventoryNotWritten(t *testing.T) {
	f := &fake{restarts: []int64{5}, answers: []answer{{"/jsz", `{"server_id":"SRV","account_details":[]}`}}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "nothing written") || !strings.Contains(err.Error(), "account details") {
		t.Fatalf("want a refusal when /jsz lists no streams, got %v", err)
	}
}

func TestCustomJobConfigDropped(t *testing.T) {
	jobs := "1\x1fpolicy_retention\x1fpublic.t\x1f1 day\x1f{\"drop_after\": \"90 days\"}\x1f\x1fSuccess\x1f0\x1f_timescaledb_functions\x1ft\x1ff\n" +
		"2\x1fmy_job\x1f\x1f1 day\x1f{\"token\": \"secret\"}\x1f\x1fSuccess\x1f0\x1fpublic\x1ft\x1ff\n" +
		"3\x1fpolicy_retention\x1f\x1f1 day\x1f{\"token\": \"secret\"}\x1f\x1fSuccess\x1f0\x1fpublic\x1ft\x1ff\n" +
		"4\x1fpolicy_retention\x1f\x1f1 day\x1f{\"drop_after\": \"1 day\", \"token\": \"secret\"}\x1f\x1fSuccess\x1f0\x1f_timescaledb_functions\x1ft\x1ff\n" +
		"5\x1fpolicy_retention\x1fpublic.t\x1f1 day\x1f{\"drop_after\": \"1 day\"}\x1f\x1fSuccess\x1f0\x1f_timescaledb_functions\x1ff\x1ff\n" +
		"6\x1fpolicy_retention\x1fpublic.t\x1f1 day\x1f{\"drop_after\": \"1 day\"}\x1f\x1fSuccess\x1f0\x1f_timescaledb_functions\x1ft\x1ft\n"
	f := &fake{restarts: []int64{5}, answers: []answer{{"timescaledb_information.jobs j", jobs}}}
	m, err := collector(f).Collect()
	if err != nil {
		t.Fatal(err)
	}
	if m.Jobs[4].Paused != "not scheduled" || m.Jobs[5].Paused != "next start infinity" || m.Jobs[0].Paused != "" ||
		!strings.HasPrefix(jobText(m.Jobs[4]), "PAUSED") {
		t.Fatalf("paused %+v", m.Jobs)
	}
	if len(m.Jobs) != 6 || m.Jobs[0].Config == "" || m.Jobs[1].Config != "" || m.Jobs[2].Config != "" ||
		m.Jobs[3].Config != `{"drop_after":"1 day"}` {
		t.Fatalf("jobs %+v", m.Jobs)
	}
}

func tableContract(name string) *contract.Contract {
	return &contract.Contract{ID: "tsdb." + name, Schema: []contract.Object{{Name: name, PhysicalName: name}},
		Custom: []contract.Prop{{Property: "measure", Value: map[string]any{"kind": "table", "target": name, "timeColumn": "time"}}}}
}

func TestRowSecurityNotAZero(t *testing.T) {
	f := &fake{restarts: []int64{5}}
	m, err := collector(f, tableContract("public.ledger")).Collect()
	if err != nil {
		t.Fatal(err)
	}
	d := m.Datasets["tsdb.public.ledger"]
	if d.Rows != nil || d.RowsPerDay != nil || !strings.Contains(strings.Join(d.Details, "|"), "row-level security") {
		t.Fatalf("row-level security table measured as %+v", d)
	}
}

func TestViewNeverSelectedFrom(t *testing.T) {
	f := &fake{restarts: []int64{5}, answers: []answer{{"pg_class", "public.v\x1fview\x1f0\x1f\x1ff\n"}}}
	m, err := collector(f, tableContract("public.v")).Collect()
	if err != nil {
		t.Fatal(err)
	}
	if len(m.Datasets["tsdb.public.v"].Errors) == 0 {
		t.Fatal("a view under a table contract was measured")
	}
	for _, c := range f.calls {
		if strings.Contains(c, "from public.v") || strings.Contains(c, `from "public"."v"`) {
			t.Fatalf("selected from a view: %s", c)
		}
	}
}

func TestScanGuardedInSameStatement(t *testing.T) {
	f := &fake{restarts: []int64{5}}
	m, err := collector(f, tableContract("public.t")).Collect()
	if err != nil {
		t.Fatal(err)
	}
	if d := m.Datasets["tsdb.public.t"]; len(d.Errors) > 0 || d.Rows == nil {
		t.Fatalf("guarded scan failed: %+v", d)
	}
	n := 0
	for _, c := range f.calls {
		if strings.Contains(c, `count(*) from "public"."t"`) {
			n++
			if !strings.Contains(c, `lock table "public"."t" in access share mode`) {
				t.Fatalf("scan without the lock and guard: %s", c)
			}
		}
	}
	if n == 0 {
		t.Fatal("no scans seen")
	}
}

func TestStreamsFromEveryServer(t *testing.T) {
	f := &fake{restarts: []int64{5}, answers: []answer{
		{"nats-1:8222", `{"server_id":"SRV","account_details":[{"stream_detail":[{"name":"ONLY_ON_1","config":{},"state":{}}]}]}`},
	}}
	// A stream no contract names is written as a placeholder, so the two
	// streams this test looks for are contracted.
	m, err := collector(f, streamContract("S"), streamContract("ONLY_ON_1")).Collect()
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]bool{}
	for _, s := range m.Streams {
		got[s.Name] = true
	}
	if !got["S"] || !got["ONLY_ON_1"] || len(m.Streams) != 2 {
		t.Fatalf("streams %+v", m.Streams)
	}
}

func TestMissingContractedNotWritten(t *testing.T) {
	f := &fake{restarts: []int64{5}}
	if _, err := collector(f, tableContract("public.gone"), streamContract("GONE")).Collect(); err == nil ||
		!strings.Contains(err.Error(), "relation public.gone") || !strings.Contains(err.Error(), "stream GONE") {
		t.Fatalf("want a refusal naming both, got %v", err)
	}
}

func TestMalformedCatalogRowFails(t *testing.T) {
	f := &fake{restarts: []int64{5}, answers: []answer{{"pg_class", "public.t\x1ftable\n"}}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "catalog row") {
		t.Fatalf("want a malformed-row error, got %v", err)
	}
}

func TestRestartStopsCollection(t *testing.T) {
	f := &fake{restarts: []int64{5, 6}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "STOP") {
		t.Fatalf("want a STOP error, got %v", err)
	}
}

func TestReadOnlyDatabaseAccess(t *testing.T) {
	f := &fake{restarts: []int64{5}}
	if _, err := collector(f).Collect(); err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, c := range f.calls {
		if strings.Contains(c, " exec ") {
			n++
			if !strings.Contains(c, "default_transaction_read_only=on") || !strings.Contains(c, "statement_timeout=") {
				t.Fatalf("database call without read-only and timeout: %s", c)
			}
			if !strings.Contains(c, "set role pg_read_all_data; set search_path = pg_catalog; ") {
				t.Fatalf("database call without the read-only role and pinned search path: %s", c)
			}
		}
		for _, verb := range []string{" apply ", " delete ", " patch ", " create ", " edit ", " scale "} {
			if strings.Contains(" "+c+" ", verb) {
				t.Fatalf("collector ran a write verb: %s", c)
			}
		}
	}
	if n == 0 {
		t.Fatal("no database calls seen")
	}
}

func TestLocalPathUsedIgnored(t *testing.T) {
	pvcs := `{"items":[
 {"metadata":{"namespace":"openbao","name":"data-openbao-0","creationTimestamp":"2026-01-01T00:00:00Z"},"spec":{"storageClassName":"local-path"},"status":{"capacity":{"storage":"1Gi"}}},
 {"metadata":{"namespace":"nats","name":"js-0","creationTimestamp":"2026-01-01T00:00:00Z"},"spec":{"storageClassName":"longhorn"},"status":{"capacity":{"storage":"1Gi"}}}]}`
	used := `{"status":"success","data":{"result":[
 {"metric":{"namespace":"openbao","persistentvolumeclaim":"data-openbao-0"},"value":[0,"90000000000"]},
 {"metric":{"namespace":"nats","persistentvolumeclaim":"js-0"},"value":[0,"500000000"]}]}}`
	f := &fake{restarts: []int64{5}, answers: []answer{
		{"get pvc -A", pvcs},
		{"offset", `{"status":"success","data":{"result":[]}}`},
		{"kubelet_volume_stats_used_bytes", used},
	}}
	m, err := collector(f).Collect()
	if err != nil {
		t.Fatal(err)
	}
	for _, v := range m.Volumes {
		switch v.Name {
		case "data-openbao-0":
			if v.Used != nil || !strings.Contains(v.Note, "local-path") {
				t.Fatalf("local-path volume measured: %+v", v)
			}
		case "js-0":
			if v.Used == nil || *v.Used != 500000000 {
				t.Fatalf("longhorn volume not measured: %+v", v)
			}
		}
	}
}

func TestHumanAndQuantity(t *testing.T) {
	for in, want := range map[int64]string{0: "0 B", 1536: "1.5 KiB", 134217728: "128 MiB", -2 << 30: "-2.0 GiB"} {
		if got := human(in); got != want {
			t.Errorf("human(%d) = %q, want %q", in, got, want)
		}
	}
	for in, want := range map[string]int64{"1Gi": 1 << 30, "500M": 500e6, "12345": 12345, "1.5Gi": 3 << 29, "2k": 2000, "1Pi": 1 << 50, "1E": 1e18, "1Ei": 1 << 60} {
		if got, ok := quantity(in); !ok || got != want {
			t.Errorf("quantity(%q) = %d, want %d", in, got, want)
		}
	}
}

func TestLogLabelsOnlyForRunningWorkloads(t *testing.T) {
	pods := `{"items":[{"metadata":{"namespace":"schwab-ddowell","name":"p"},"status":{"phase":"Running"},"spec":{"containers":[{"name":"go-paper-trader"}]}}]}`
	vl := `{"namespace":"schwab-ddowell","container":"go-paper-trader","rows":"874"}
{"namespace":"12345678","container":"acct","rows":"5"}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"get pods -A", pods}, {"select/logsql/query", vl}}}
	c := collector(f, &contract.Contract{ID: "vl", Custom: []contract.Prop{{Property: "measure", Value: map[string]any{"kind": "victorialogs", "target": "observability/victoria-logs-victoria-logs-single-server"}}}})
	m, err := c.Collect()
	if err != nil {
		t.Fatal(err)
	}
	all := strings.Join(m.Datasets["vl"].Details, "|")
	if strings.Contains(all, "12345678") || strings.Contains(all, "acct") || !strings.Contains(all, "schwab-ddowell/go-paper-trader 874") ||
		!strings.Contains(all, "(not a running workload) 5") {
		t.Fatalf("details %s", all)
	}
}

func TestEtcdOnlyReadySnapshots(t *testing.T) {
	snaps := `{"items":[
 {"spec":{"location":"file:///a"},"status":{"size":"10","creationTime":"2026-12-04T00:00:00Z","readyToUse":true}},
 {"spec":{"location":"file:///b"},"status":{"size":"10","creationTime":"2026-12-05T00:00:00Z","readyToUse":false}}]}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"etcdsnapshotfiles", snaps}}}
	m, err := collector(f, &contract.Contract{ID: "e", Custom: []contract.Prop{{Property: "measure", Value: map[string]any{"kind": "etcd-snapshots", "target": "x"}}}}).Collect()
	if err != nil {
		t.Fatal(err)
	}
	d := m.Datasets["e"]
	if d.LastSuccess != "2026-12-04T00:00:00Z" || *d.Rows != 1 || !strings.Contains(strings.Join(d.Details, "|"), "1 snapshot records not ready") {
		t.Fatalf("%+v", d)
	}
}

func TestStoreVolumeFraction(t *testing.T) {
	c := collector(&fake{restarts: []int64{5}})
	c.vols = map[string]*Volume{"ns/v": {Namespace: "ns", Name: "v", Used: ptr(int64(10)), Capacity: 100}}
	d := &Dataset{Bytes: ptr(int64(50))}
	c.storeVolume(d, "ns/v")
	if *d.Bytes != 50 || d.UsedFraction == nil || *d.UsedFraction != 0.1 {
		t.Fatalf("bytes %v fraction %v", *d.Bytes, d.UsedFraction)
	}
}

func TestStreamStateFromLeader(t *testing.T) {
	follower := `{"server_id":"SRV","account_details":[{"stream_detail":[{"name":"S","config":{"num_replicas":3},"state":{"messages":1},"cluster":{"leader":"nats-1"},
 "consumer_detail":[{"name":"c","num_pending":0,"cluster":{"leader":"nats-1"}}]}]}]}`
	leader := `{"server_id":"SRV","account_details":[{"stream_detail":[{"name":"S","config":{"num_replicas":3},"state":{"messages":1200},"cluster":{"leader":"nats-1"},
 "consumer_detail":[{"name":"c","num_pending":1199,"cluster":{"leader":"nats-1"}}]}]}]}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"nats-0:8222", follower}, {"nats-1:8222", leader}, {"nats-2:8222", follower}}}
	m, err := collector(f).Collect()
	if err != nil {
		t.Fatal(err)
	}
	s := m.Streams[0]
	if s.Messages != 1200 || s.StateFrom != "nats-1" || s.Consumers[0].Pending != 1199 || s.Consumers[0].StateFrom != "nats-1" {
		t.Fatalf("%+v", s)
	}
}

func TestSubjectsAllowlisted(t *testing.T) {
	c := &Collector{reviewed: "transport: market.quote.> and market.account (consumer market-store)"}
	got := c.subjects([]string{"market.quote.>", "market.account", "market.account.ddowell", "market.acc", "acct9x7"})
	want := []string{"market.quote.>", "market.account", "<unreviewed>", "<unreviewed>", "<unreviewed>"}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("subjects %v", got)
		}
	}
	if c.safe("market-store") != "market-store" || c.safe("market-store-ddowell") != "<unreviewed>" {
		t.Fatal("safe")
	}
}

func TestFixedTargetMismatchStops(t *testing.T) {
	f := &fake{restarts: []int64{5}}
	k := &contract.Contract{ID: "vm", Custom: []contract.Prop{{Property: "measure", Value: map[string]any{"kind": "victoriametrics", "target": "observability/new-vm"}}}}
	if _, err := collector(f, k).Collect(); err == nil || !strings.Contains(err.Error(), "nothing written") {
		t.Fatalf("want a refusal, got %v", err)
	}
}

func collectOne(t *testing.T, f *fake, cs ...*contract.Contract) *Measured {
	t.Helper()
	m, err := collector(f, cs...).Collect()
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func kindContract(id, kind, target string) *contract.Contract {
	return &contract.Contract{ID: id, Custom: []contract.Prop{{Property: "measure", Value: map[string]any{"kind": kind, "target": target}}}}
}

func TestLonghornHealthyReplicasAndRobustness(t *testing.T) {
	pvcs := `{"items":[{"metadata":{"namespace":"ns","name":"data","creationTimestamp":"2026-01-01T00:00:00Z"},"spec":{"storageClassName":"longhorn"},"status":{"phase":"Bound","capacity":{"storage":"1Gi"}}}]}`
	vols := `{"items":[
 {"metadata":{"name":"pv-old"},"spec":{"numberOfReplicas":2},"status":{"actualSize":5,"robustness":"unknown","state":"detached","kubernetesStatus":{"namespace":"ns","pvcName":"data"}}},
 {"metadata":{"name":"pv-a"},"spec":{"numberOfReplicas":2},"status":{"actualSize":7,"robustness":"degraded","state":"attached","kubernetesStatus":{"namespace":"ns","pvcName":"data"}}},
 {"metadata":{"name":"pv-z"},"spec":{"numberOfReplicas":2},"status":{"actualSize":9,"robustness":"healthy","state":"detached","kubernetesStatus":{"namespace":"ns","pvcName":"data"}}}]}`
	reps := `{"items":[
 {"metadata":{"labels":{"longhornvolume":"pv-a"}},"spec":{"failedAt":""},"status":{"currentState":"running"}},
 {"metadata":{"labels":{"longhornvolume":"pv-a"}},"spec":{"failedAt":"2026-12-05T00:00:00Z"},"status":{"currentState":"stopped"}},
 {"metadata":{"labels":{"longhornvolume":"pv-z"}},"spec":{"failedAt":""},"status":{"currentState":"running"}}]}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"get pvc -A", pvcs}, {"get volumes.longhorn.io", vols}, {"get replicas.longhorn.io", reps}}}
	m := collectOne(t, f)
	v := m.Volumes[0]
	if v.HealthyReplicas == nil || *v.HealthyReplicas != 1 || *v.Replicas != 2 || v.Robustness != "degraded" || v.State != "attached" || *v.LonghornBytes != 7 {
		t.Fatalf("want the attached volume, 1 of 2 healthy: %+v", v)
	}
	n := 0
	for _, c := range f.calls {
		if strings.Contains(c, "replicas.longhorn.io") {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("replicas listed %d times, want once", n)
	}
}

func TestStreamConsumerKindPausedAndReplicas(t *testing.T) {
	j := `{"server_id":"SRV","account_details":[{"stream_detail":[{"name":"S","config":{"num_replicas":3},"state":{},
 "cluster":{"leader":"nats-0","replicas":[{"name":"nats-1","current":true,"lag":0},{"name":"nats-2","current":false,"offline":true,"lag":9}]},
 "consumer_detail":[
  {"name":"d1","config":{"durable_name":"d1"},"paused":true,"cluster":{"leader":"nats-0"}},
  {"name":"e1","config":{},"cluster":{"leader":"nats-0"}}]}]}]}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"nats-0:8222", j}, {"/jsz", `{"server_id":"SRV","account_details":[{"stream_detail":[]}]}`}, {"nats_stream_last_seq", vm("0", "")}}}
	k := streamContract("S")
	k.Path = filepath.Join(t.TempDir(), "s.yaml")
	if err := os.WriteFile(k.Path, []byte("consumers d1 e1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	m := collectOne(t, f, k)
	all := strings.Join(m.Datasets["nats.S"].Details, "|")
	if !strings.Contains(all, "2 of 3 replicas current") || !strings.Contains(all, "durable d1") || !strings.Contains(all, ", paused") ||
		!strings.Contains(all, "ephemeral e1") || strings.Contains(all, "durable e1") {
		t.Fatalf("details %s", all)
	}
}

func TestCNPGArchivingAndSuspendedSchedule(t *testing.T) {
	cl := `{"status":{"conditions":[{"type":"Ready","status":"True"},{"type":"ContinuousArchiving","status":"False"}]}}`
	sb := `{"items":[{"spec":{"cluster":{"name":"db"},"suspend":true}},{"spec":{"cluster":{"name":"other"},"suspend":true}}]}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"get clusters.postgresql.cnpg.io", cl}, {"get scheduledbackups.postgresql.cnpg.io", sb}}}
	m := collectOne(t, f, kindContract("b", "cnpg-backup", "ns/db"))
	all := strings.Join(m.Datasets["b"].Details, "|")
	if !strings.Contains(all, "continuous archiving: not working (point-in-time recovery unavailable)") || !strings.Contains(all, "a scheduled backup is suspended") {
		t.Fatalf("details %s", all)
	}
	cl = `{"status":{"conditions":[{"type":"ContinuousArchiving","status":"True"}]}}`
	sb = `{"items":[{"spec":{"cluster":{"name":"other"},"suspend":true}}]}`
	f = &fake{restarts: []int64{5}, answers: []answer{{"get clusters.postgresql.cnpg.io", cl}, {"get scheduledbackups.postgresql.cnpg.io", sb}}}
	all = strings.Join(collectOne(t, f, kindContract("b", "cnpg-backup", "ns/db")).Datasets["b"].Details, "|")
	if strings.Contains(all, "archiving") || strings.Contains(all, "suspended") {
		t.Fatalf("healthy cluster flagged: %s", all)
	}
}

func TestCronJobLatestRun(t *testing.T) {
	cj := `{"spec":{"schedule":"0 * * * *"},"status":{"lastSuccessfulTime":"2026-12-04T00:00:00Z"}}`
	jobs := func(newestStatus string) string {
		return `{"items":[
 {"metadata":{"name":"a","creationTimestamp":"2026-12-04T00:00:00Z","ownerReferences":[{"kind":"CronJob","name":"cj"}]},"status":{"conditions":[{"type":"Complete","status":"True"}]}},
 {"metadata":{"name":"b","creationTimestamp":"2026-12-05T00:00:00Z","ownerReferences":[{"kind":"CronJob","name":"cj"}]},"status":` + newestStatus + `},
 {"metadata":{"name":"c","creationTimestamp":"2026-12-05T06:00:00Z","ownerReferences":[{"kind":"CronJob","name":"other"}]},"status":{"conditions":[{"type":"Failed","status":"True"}]}}]}`
	}
	run := func(st string) string {
		f := &fake{restarts: []int64{5}, answers: []answer{{"get cronjob", cj}, {"get jobs", jobs(st)}}}
		return strings.Join(collectOne(t, f, kindContract("c", "cronjob", "ns/cj")).Datasets["c"].Details, "|")
	}
	if got := run(`{"conditions":[{"type":"Failed","status":"True"}]}`); !strings.Contains(got, "latest run failed") {
		t.Fatalf("%s", got)
	}
	if got := run(`{"active":1}`); !strings.Contains(got, "latest run in progress") || strings.Contains(got, "failed") {
		t.Fatalf("%s", got)
	}
	if got := run(`{"conditions":[{"type":"Complete","status":"True"}]}`); strings.Contains(got, "latest run") {
		t.Fatalf("%s", got)
	}
}

func TestJobTextLastStatus(t *testing.T) {
	if got := jobText(Job{Proc: "p", Schedule: "1 day", LastStatus: "Failed"}); !strings.Contains(got, "last run Failed") {
		t.Fatal(got)
	}
	if got := jobText(Job{Proc: "p", Schedule: "1 day", LastStatus: "Success"}); strings.Contains(got, "last run") {
		t.Fatal(got)
	}
	if got := jobText(Job{Proc: "p", Schedule: "1 day", LastStatus: "secret text"}); strings.Contains(got, "secret") {
		t.Fatal(got)
	}
}

func TestPodsCountOnlyRunningOrPending(t *testing.T) {
	pods := `{"items":[
 {"metadata":{"namespace":"ns","name":"old"},"status":{"phase":"Failed"},"spec":{"containers":[{"name":"gone"}],"volumes":[{"persistentVolumeClaim":{"claimName":"data"}}]}},
 {"metadata":{"namespace":"ns","name":"new"},"status":{"phase":"Pending"},"spec":{"containers":[{"name":"live"}],"volumes":[{"persistentVolumeClaim":{"claimName":"data"}}]}}]}`
	c := collector(&fake{restarts: []int64{5}, answers: []answer{{"get pods -A", pods}}})
	owners, err := c.pvcOwners()
	if err != nil {
		t.Fatal(err)
	}
	if owners["ns/data"] != "Pod/new" || c.workloads["ns/gone"] || !c.workloads["ns/live"] {
		t.Fatalf("owners %v workloads %v", owners, c.workloads)
	}
}

func TestNodeNotReadyNote(t *testing.T) {
	nodes := `{"items":[
 {"metadata":{"name":"n1"},"status":{"conditions":[{"type":"Ready","status":"True"}]}},
 {"metadata":{"name":"n2"},"status":{"conditions":[{"type":"Ready","status":"False","message":"free text"}]}},
 {"metadata":{"name":"n3"},"status":{"conditions":[{"type":"Ready","status":"Unknown"}]}}]}`
	m := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"get nodes", nodes}}})
	if m.Nodes[0].Note != "" || m.Nodes[1].Note != "not Ready" || !strings.Contains(m.Nodes[2].Note, "unknown") {
		t.Fatalf("%+v", m.Nodes)
	}
}

func TestPVCPhaseNote(t *testing.T) {
	pvcs := `{"items":[
 {"metadata":{"namespace":"ns","name":"a"},"spec":{},"status":{"phase":"Bound"}},
 {"metadata":{"namespace":"ns","name":"b"},"spec":{},"status":{"phase":"Pending"}},
 {"metadata":{"namespace":"ns","name":"c"},"spec":{},"status":{"phase":"free text"}}]}`
	m := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"get pvc -A", pvcs}}})
	if strings.Contains(m.Volumes[0].Note, "PVC phase") || !strings.HasSuffix(m.Volumes[1].Note, "PVC phase Pending") || !strings.HasSuffix(m.Volumes[2].Note, "PVC phase unknown") {
		t.Fatalf("%+v", m.Volumes)
	}
}

// ---- fail-closed tests

func details(d *Dataset) string  { return strings.Join(d.Details, "|") }
func errorsOf(d *Dataset) string { return strings.Join(d.Errors, "|") }

func hyperContract(name string) *contract.Contract {
	k := tableContract(name)
	k.Custom[0].Value.(map[string]any)["kind"] = "hypertable"
	return k
}

func TestPodListFailureIsAnError(t *testing.T) {
	f := &fake{restarts: []int64{5}, errOn: []string{"get pods -A"}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "pods") {
		t.Fatalf("want the pod list failure returned, got %v", err)
	}
}

func TestVictoriaLogsNeedsWorkloads(t *testing.T) {
	c := collector(&fake{restarts: []int64{5}})
	c.m = &Measured{}
	if err := c.vlDataset(&Dataset{}); err == nil || !strings.Contains(err.Error(), "allowlist") {
		t.Fatalf("want an error without the workload allowlist, got %v", err)
	}
}

func vlContract() *contract.Contract {
	return kindContract("vl", "victorialogs", "observability/victoria-logs-victoria-logs-single-server")
}

func TestVictoriaLogsNotReadDetails(t *testing.T) {
	m := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"select/logsql/query", ""}}}, vlContract())
	d := m.Datasets["vl"]
	for _, want := range []string{"rows per day: not read", "ingest per day: not read", "rows dropped: not exposed", "oldest: not read",
		"retentionPeriod flag: not read", "not read (empty response)"} {
		if !strings.Contains(details(d), want) {
			t.Errorf("missing %q in %s", want, details(d))
		}
	}
	if !strings.Contains(errorsOf(d), "vl_data_size_bytes: not read") || !strings.Contains(errorsOf(d), "volume") {
		t.Fatalf("errors %v", d.Errors)
	}
}

func TestVictoriaMetricsPrimaryMetricAndTSDB(t *testing.T) {
	k := kindContract("vm", "victoriametrics", "observability/vmsingle-vmstack")
	m := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"status/tsdb", `{"status":"error"}`}}}, k)
	if e := errorsOf(m.Datasets["vm"]); !strings.Contains(e, "vm_data_size_bytes: not read") || !strings.Contains(e, "tsdb status") {
		t.Fatalf("errors %s", e)
	}
	ok := `{"status":"success","data":{"totalSeries":7,"seriesCountByMetricName":[{"name":"up","value":3}]}}`
	m = collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"status/tsdb", ok}, {"vm_data_size_bytes", vm("5", "")}}}, k)
	if e := errorsOf(m.Datasets["vm"]); strings.Contains(e, "tsdb") || strings.Contains(e, "vm_data_size") {
		t.Fatalf("a good read errored: %s", e)
	}
	if dt := details(m.Datasets["vm"]); strings.Contains(dt, "up") || !strings.Contains(dt, "holds 3 series") {
		t.Fatalf("metric names must not be published: %s", dt)
	}
	m = collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"status/tsdb", `{"status":"success","data":{}}`}, {"vm_data_size_bytes", vm("5", "")}}}, k)
	if e := errorsOf(m.Datasets["vm"]); !strings.Contains(e, "tsdb status") {
		t.Fatalf("a response with no totalSeries passed: %s", e)
	}
	m = collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"status/tsdb", `{"status":"success"}`}, {"vm_data_size_bytes", vm("5", "")}}}, k)
	if e := errorsOf(m.Datasets["vm"]); !strings.Contains(e, "tsdb status") {
		t.Fatalf("a response with no data object passed: %s", e)
	}
}

func TestVictoriaTracesProcessStartLine(t *testing.T) {
	k := kindContract("vt", "victoriatraces", "observability/victoria-traces-vt-single-server")
	run := func(body string) *Dataset {
		return collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"vt-single-server:10428/proxy/metrics", body}}}, k).Datasets["vt"]
	}
	for _, body := range []string{"vt_data_size_bytes 5\n", "process_start_time_seconds 1\nprocess_start_time_seconds 2\nvt_data_size_bytes 5\n"} {
		if e := errorsOf(run(body)); !strings.Contains(e, "process_start_time_seconds") {
			t.Fatalf("want a start-time error for %q, got %q", body, e)
		}
	}
	d := run("process_start_time_seconds 1764000000\nvt_data_size_bytes 5\n")
	if strings.Contains(errorsOf(d), "process_start") || d.Bytes == nil || !strings.Contains(details(d), "rows dropped: not exposed") ||
		!strings.Contains(details(d), "rows per day: not read") {
		t.Fatalf("%+v", d)
	}
	d = run("process_start_time_seconds 1764000000\n")
	if !strings.Contains(errorsOf(d), "vt_data_size_bytes: not read") {
		t.Fatalf("errors %v", d.Errors)
	}
}

func TestNeverAnalyzedRowsAreUnknownAndEstimatesMarked(t *testing.T) {
	big := func(rows string) *Dataset {
		f := &fake{restarts: []int64{5}, answers: []answer{{"with ht as", "public.big\x1ftable\x1f999999999\x1f" + rows + "\x1ff\n"}}}
		return collectOne(t, f, tableContract("public.big")).Datasets["tsdb.public.big"]
	}
	d := big("-1")
	if d.Rows != nil || !strings.Contains(details(d), "row count: not analyzed") {
		t.Fatalf("never-analyzed table: rows %v details %s", d.Rows, details(d))
	}
	d = big("5000")
	if d.Rows == nil || *d.Rows != 5000 || !strings.Contains(details(d), "rows: estimate") {
		t.Fatalf("estimate: rows %v details %s", d.Rows, details(d))
	}
	// A small table is counted exactly and is not marked.
	m := collectOne(t, &fake{restarts: []int64{5}}, tableContract("public.t"))
	if strings.Contains(details(m.Datasets["tsdb.public.t"]), "estimate") {
		t.Fatalf("exact count marked estimate")
	}
}

func TestWrongRowShapesAreErrors(t *testing.T) {
	for name, tc := range map[string]struct{ match, out, want string }{
		"cagg row":    {"select view_schema || '.' || view_name", "a\x1fb\x1fc\n", "continuous aggregate row"},
		"compression": {"hypertable_compression_stats", "public.t\x1f1\n", "compression row"},
		"compr count": {"hypertable_compression_stats", "public.t\x1fx\x1f0\x1f0\x1f0\n", "compression row"},
		"job id":      {"timescaledb_information.jobs j", "x\x1fp\x1f\x1f1 day\x1f{}\x1f\x1fSuccess\x1f0\x1fpublic\x1ft\x1ff\n", "job row"},
	} {
		t.Run(name, func(t *testing.T) {
			f := &fake{restarts: []int64{5}, answers: []answer{{tc.match, tc.out}}}
			if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("want %q, got %v", tc.want, err)
			}
		})
	}
	for name, tc := range map[string]struct{ match, out, want string }{
		"count shape": {"; select count(*) from", "1\n3\x1f4\n", "unexpected shape"},
		"count value": {"; select count(*) from", "1\nxyz\n", "row count"},
		"time shape":  {"interval '7 days'", "1\n1\x1f2\n", "unexpected shape"},
		"time value":  {"interval '7 days'", "1\nq\x1f\x1f\n", "rows in 7 days"},
	} {
		t.Run(name, func(t *testing.T) {
			f := &fake{restarts: []int64{5}, answers: []answer{{tc.match, tc.out}}}
			d := collectOne(t, f, tableContract("public.t")).Datasets["tsdb.public.t"]
			if !strings.Contains(errorsOf(d), tc.want) {
				t.Fatalf("want %q, got %v", tc.want, d.Errors)
			}
		})
	}
}

func TestBadCatalogNumberFails(t *testing.T) {
	f := &fake{restarts: []int64{5}, answers: []answer{{"with ht as", "public.t\x1ftable\x1fabc\x1f1\x1ff\n"}}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "whole number") {
		t.Fatalf("got %v", err)
	}
	if _, err := atoi(""); err == nil {
		t.Fatal("atoi accepted an empty string")
	}
	if n, err := atoi(" 42 "); err != nil || n != 42 {
		t.Fatal(n, err)
	}
}

func TestCaggNeedsMaterialization(t *testing.T) {
	k := tableContract("public.agg")
	k.Custom[0].Value.(map[string]any)["kind"] = "cagg"
	rel := answer{"with ht as", "public.agg\x1fcagg\x1f10\x1f\x1ff\n"}
	d := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{rel}}, k).Datasets["tsdb.public.agg"]
	if !strings.Contains(errorsOf(d), "no materialization hypertable") || len(d.Jobs) != 0 {
		t.Fatalf("%+v", d)
	}
	mat := answer{"select view_schema || '.' || view_name", "public.agg\x1f_timescaledb_internal._mat\n"}
	d = collectOne(t, &fake{restarts: []int64{5}, answers: []answer{mat, rel}}, k).Datasets["tsdb.public.agg"]
	if len(d.Errors) != 0 {
		t.Fatalf("%v", d.Errors)
	}
}

func TestCompressionEnabledVersusNot(t *testing.T) {
	cat := answer{"with ht as", "public.t\x1fhypertable\x1f8192\x1f1\x1ff\n"}
	run := func(stats string) string {
		f := &fake{restarts: []int64{5}, answers: []answer{{"hypertable_compression_stats", stats}, cat}}
		d := collectOne(t, f, hyperContract("public.t")).Datasets["tsdb.public.t"]
		if len(d.Errors) > 0 {
			t.Fatal(d.Errors)
		}
		return d.Compression
	}
	if got := run("public.t\x1f4\x1f0\x1f0\x1f0\n"); got != "enabled, no chunks compressed yet" {
		t.Fatalf("enabled with none compressed: %q", got)
	}
	if got := run("public.t\x1f0\x1f0\x1f0\x1f0\n"); got != "enabled, no chunks compressed yet" {
		t.Fatalf("enabled with no chunks: %q", got)
	}
	if got := run(""); got != "not enabled" {
		t.Fatalf("not enabled: %q", got)
	}
	if got := run("public.t\x1f4\x1f2\x1f100\x1f50\n"); !strings.HasPrefix(got, "2 of 4 chunks compressed") {
		t.Fatalf("compressed: %q", got)
	}
}

func TestVolumesAndNodesNotRead(t *testing.T) {
	f := &fake{restarts: []int64{5}, errOn: []string{"get pvc -A", "get nodes"}}
	m := collectOne(t, f)
	if !m.VolumesNotRead || !m.NodesNotRead || len(m.Warnings) < 2 {
		t.Fatalf("not-read flags: %v %v %v", m.VolumesNotRead, m.NodesNotRead, m.Warnings)
	}
	m = collectOne(t, &fake{restarts: []int64{5}})
	if m.VolumesNotRead || m.NodesNotRead {
		t.Fatal("flags set on a good read")
	}
}

func TestDaysToFullUnknownIsSaid(t *testing.T) {
	pvcs := `{"items":[{"metadata":{"namespace":"ns","name":"a"},"spec":{},"status":{"phase":"Bound","capacity":{"storage":"1Gi"}}}]}`
	m := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"get pvc -A", pvcs}}})
	if v := m.Volumes[0]; v.DaysToFull != nil || !strings.Contains(v.Note, "days to full: unknown (no usage data)") {
		t.Fatalf("%+v", v)
	}
}

func TestStoreVolumeMissingIsAnError(t *testing.T) {
	c := collector(&fake{restarts: []int64{5}})
	c.vols = map[string]*Volume{}
	d := &Dataset{}
	c.storeVolume(d, "ns/none")
	if len(d.Errors) != 1 || d.Errors[0] != "volume ns/none not found" {
		t.Fatalf("%v", d.Errors)
	}
}

func TestStreamWithoutAgeLimit(t *testing.T) {
	j := strings.Replace(strings.Replace(jszAtCap, `"max_age":604800000000000`, `"max_age":0`, 1), `"bytes":995`, `"bytes":500`, 1)
	f := &fake{restarts: []int64{5}, answers: []answer{{"/jsz", j}, {"nats_stream_last_seq", vm("50", "")}}}
	k := streamContract("EVENTS")
	d := collectOne(t, f, k).Datasets["nats.EVENTS"]
	if d.DaysToLimit == nil || *d.DaysToLimit != 2 || !strings.Contains(details(d), "max age unlimited") || strings.Contains(details(d), "settles") {
		t.Fatalf("days %v details %s", d.DaysToLimit, details(d))
	}
}

func TestStreamRateAndAgeNotRead(t *testing.T) {
	// No VM answer: the rate is not read. A bad first_ts: the age is not read.
	j := strings.Replace(jszAtCap, `"first_ts":"2026-12-02T12:00:00Z"`, `"first_ts":"garbage"`, 1)
	d := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"/jsz", j}}}, streamContract("EVENTS")).Datasets["nats.EVENTS"]
	if !strings.Contains(details(d), "rows per day: not read") || !strings.Contains(details(d), "at its byte cap: the oldest") || strings.Contains(details(d), "holds") {
		t.Fatalf("details %s", details(d))
	}
	c := collector(&fake{restarts: []int64{5}})
	if _, ok := c.ageHours("garbage"); ok {
		t.Fatal("ageHours accepted garbage")
	}
	if h, ok := c.ageHours("2026-12-05T10:00:00Z"); !ok || h != 2 {
		t.Fatal(h, ok)
	}
}

func TestContractFileReadErrorReturned(t *testing.T) {
	k := streamContract("S")
	k.Path = filepath.Join(t.TempDir(), "missing.yaml")
	if _, err := collector(&fake{restarts: []int64{5}}, k).Collect(); err == nil || !strings.Contains(err.Error(), "read contract") {
		t.Fatalf("got %v", err)
	}
}

func TestPrimaryChangeStops(t *testing.T) {
	f := &fake{restarts: []int64{5}, pods: []string{"timescaledb-1", "timescaledb-2"}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "STOP") || !strings.Contains(err.Error(), "primary changed") {
		t.Fatalf("got %v", err)
	}
}

func TestQuantityUnreadable(t *testing.T) {
	for _, in := range []string{"", "lots", "1Xi", "-5", "NaN", "Inf", "1Gi5"} {
		if n, ok := quantity(in); ok {
			t.Errorf("quantity(%q) = %d, ok", in, n)
		}
	}
	pvcs := `{"items":[{"metadata":{"namespace":"ns","name":"c"},"spec":{},"status":{"capacity":{"storage":"lots"}}}]}`
	used := `{"status":"success","data":{"result":[{"metric":{"namespace":"ns","persistentvolumeclaim":"c"},"value":[0,"10"]}]}}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"get pvc -A", pvcs}, {"offset", vm("0", "")}, {"kubelet_volume_stats_used_bytes", used}}}
	m := collectOne(t, f, kindContract("p", "pvc", "ns/c"))
	d := m.Datasets["p"]
	if !m.Volumes[0].CapacityUnknown || !strings.Contains(m.Volumes[0].Note, "capacity: unreadable") || d.LimitBytes != nil || d.UsedFraction != nil ||
		!strings.Contains(details(d), "capacity: unreadable for 1 of 1 volumes") {
		t.Fatalf("%+v %+v", m.Volumes[0], d)
	}
	if v := m.Volumes[0]; v.DaysToFull != nil {
		t.Fatalf("days to full computed from an unknown capacity: %v", *v.DaysToFull)
	}
}

func TestLogQueryUnparsedLinesAreErrors(t *testing.T) {
	pods := `{"items":[{"metadata":{"namespace":"ns","name":"p"},"status":{"phase":"Running"},"spec":{"containers":[{"name":"c"}]}}]}`
	run := func(body string) *Dataset {
		return collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"get pods -A", pods}, {"select/logsql/query", body}}}, vlContract()).Datasets["vl"]
	}
	good := `{"namespace":"ns","container":"c","rows":"4"}`
	if e := errorsOf(run(good)); strings.Contains(e, "log query") {
		t.Fatalf("good body errored: %s", e)
	}
	for _, body := range []string{good + "\nnot json", `{"namespace":"ns","container":"c","rows":"x"}`, "garbage"} {
		if e := errorsOf(run(body)); !strings.Contains(e, "log query") {
			t.Fatalf("body %q: errors %q", body, e)
		}
	}
}

func TestJSZNeedsServerIDAndAccounts(t *testing.T) {
	f := &fake{restarts: []int64{5}, answers: []answer{{"nats-1:8222", `{"account_details":[{"stream_detail":[]}]}`}}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "server_id") {
		t.Fatalf("got %v", err)
	}
}

func TestDroppedSamplesCounted(t *testing.T) {
	nan := `{"status":"success","data":{"result":[{"metric":{},"value":[0,"NaN"]},{"metric":{},"value":[0]},{"metric":{},"value":[0,5]}]}}`
	c := collector(&fake{restarts: []int64{5}, answers: []answer{{"/api/v1/query?", nan}}})
	if _, err := c.vmQuery("q"); err == nil || !strings.Contains(err.Error(), "all 3 samples unreadable") {
		t.Fatalf("got %v", err)
	}
	mixed := `{"status":"success","data":{"result":[{"metric":{},"value":[0,"NaN"]},{"metric":{},"value":[0,"2"]}]}}`
	c = collector(&fake{restarts: []int64{5}, answers: []answer{{"/api/v1/query?", mixed}}})
	if s, err := c.vmQuery("q"); err != nil || len(s) != 1 || s[0].Value != 2 {
		t.Fatalf("%v %v", s, err)
	}
}

func TestPartialUsedNotSummed(t *testing.T) {
	pvcs := `{"items":[
 {"metadata":{"namespace":"ns","name":"a"},"spec":{},"status":{"capacity":{"storage":"1Gi"}}},
 {"metadata":{"namespace":"ns","name":"b"},"spec":{},"status":{"capacity":{"storage":"1Gi"}}}]}`
	used := `{"status":"success","data":{"result":[{"metric":{"namespace":"ns","persistentvolumeclaim":"a"},"value":[0,"10"]}]}}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"get pvc -A", pvcs}, {"offset", vm("0", "")}, {"kubelet_volume_stats_used_bytes", used}}}
	d := collectOne(t, f, kindContract("p", "pvc", "ns/a, ns/b")).Datasets["p"]
	if d.Bytes != nil || d.UsedFraction != nil || !strings.Contains(details(d), "used: not read for 1 of 2 volumes") {
		t.Fatalf("%+v", d)
	}
}

func TestNeverSucceededSaid(t *testing.T) {
	cj := `{"spec":{"schedule":"0 * * * *"},"status":{}}`
	for kind, f := range map[string]*fake{
		"cronjob":        {restarts: []int64{5}, answers: []answer{{"get cronjob", cj}}},
		"cnpg-backup":    {restarts: []int64{5}},
		"etcd-snapshots": {restarts: []int64{5}},
	} {
		d := collectOne(t, f, kindContract("k", kind, "ns/x")).Datasets["k"]
		if !strings.Contains(details(d), "last success: never") {
			t.Errorf("%s: %s", kind, details(d))
		}
	}
}

func TestEtcdUnreadableSize(t *testing.T) {
	snaps := `{"items":[{"spec":{"location":"file:///a"},"status":{"size":"big","creationTime":"2026-12-04T00:00:00Z","readyToUse":true}}]}`
	d := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"etcdsnapshotfiles", snaps}}}, kindContract("e", "etcd-snapshots", "x")).Datasets["e"]
	if d.Bytes != nil || !strings.Contains(details(d), "size: unreadable for 1 of 1 snapshots") {
		t.Fatalf("%+v", d)
	}
}

func TestDatabaseAndNodesNotRead(t *testing.T) {
	nodes := `{"items":[{"metadata":{"name":"n1"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}`
	m := collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"get nodes", nodes}}})
	if m.Database == nil || !m.Database.NotRead || m.Database.Bytes != 0 {
		t.Fatalf("database %+v", m.Database)
	}
	for _, w := range m.Warnings {
		if strings.Contains(w, "<nil>") {
			t.Fatalf("warning %q", w)
		}
	}
	if got := strings.Join(m.Nodes[0].NotRead, ","); got != "root filesystem,longhorn disks" {
		t.Fatalf("node not-read %q", got)
	}
	m = collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"cnpg_pg_database_size_bytes", vm("100", "")}}})
	if m.Database.NotRead || m.Database.Bytes != 100 {
		t.Fatalf("%+v", m.Database)
	}
}

func TestVictoriaTracesDiskCapIsTheLimit(t *testing.T) {
	k := kindContract("vt", "victoriatraces", "observability/victoria-traces-vt-single-server")
	run := func(flags string) *Dataset {
		body := "process_start_time_seconds 1764000000\nvt_data_size_bytes 1073741824\n" + flags
		return collectOne(t, &fake{restarts: []int64{5}, answers: []answer{{"vt-single-server:10428/proxy/metrics", body}}}, k).Datasets["vt"]
	}
	d := run(`flag{name="retention.maxDiskSpaceUsageBytes", value="4GiB", is_set="true"} 1` + "\n" + `flag{name="retentionPeriod", value="3d", is_set="true"} 1` + "\n")
	if d.LimitBytes == nil || *d.LimitBytes != 4<<30 || d.UsedFraction == nil || *d.UsedFraction != 0.25 || !strings.Contains(d.Limit, "disk cap") {
		t.Fatalf("the disk cap must be the limit: %+v", d)
	}
	if !strings.Contains(details(d), "retentionPeriod flag 3d") {
		t.Fatalf("details %s", details(d))
	}
	d = run(`flag{name="retentionPeriod", value="3d; ACCT-9999-SECRET", is_set="true"} 1` + "\n")
	if strings.Contains(details(d), "ACCT") || !strings.Contains(details(d), "maxDiskSpaceUsageBytes flag: not read") {
		t.Fatalf("an odd flag value must not be copied, and a missing cap said: %s", details(d))
	}
}
