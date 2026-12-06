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
	restarts []int64 // successive restart counts for the database pod
	calls    []string
}

type answer struct{ match, out string }

func (f *fake) Kubectl(args ...string) ([]byte, error) {
	j := strings.Join(args, " ")
	f.calls = append(f.calls, j)
	if strings.Contains(j, "cnpg.io/instanceRole=primary") {
		n := f.restarts[0]
		if len(f.restarts) > 1 {
			f.restarts = f.restarts[1:]
		}
		return []byte(fmt.Sprintf(`{"items":[{"metadata":{"name":"timescaledb-1"},"status":{"containerStatuses":[{"name":"postgres","restartCount":%d}]}}]}`, n)), nil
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
			return []byte("1\n0\x1f\x1f\n"), nil
		}
		if strings.Contains(j, "pg_class") {
			return []byte("public.t\x1ftable\x1f8192\x1f1\x1ff\npublic.ledger\x1ftable\x1f8192\x1f0\x1ft\n"), nil
		}
		return []byte(""), nil
	}
	if strings.Contains(j, "/jsz") {
		return []byte(`{"account_details":[{"stream_detail":[{"name":"S","config":{},"state":{}}]}]}`), nil
	}
	return []byte(`{"items":[]}`), nil
}

func vm(value string, labels string) string {
	return `{"status":"success","data":{"result":[{"metric":{` + labels + `},"value":[0,"` + value + `"]}]}}`
}

const jszAtCap = `{"account_details":[{"stream_detail":[{"name":"EVENTS",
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
	f := &fake{restarts: []int64{5}, answers: []answer{{"/jsz", `{"account_details":[]}`}}}
	if _, err := collector(f).Collect(); err == nil || !strings.Contains(err.Error(), "nothing written") {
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
		{"nats-1:8222", `{"account_details":[{"stream_detail":[{"name":"ONLY_ON_1","config":{},"state":{}}]}]}`},
	}}
	m, err := collector(f).Collect()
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
	for in, want := range map[string]int64{"1Gi": 1 << 30, "500M": 500e6, "12345": 12345} {
		if got := quantity(in); got != want {
			t.Errorf("quantity(%q) = %d, want %d", in, got, want)
		}
	}
}

func TestLogLabelsOnlyForRunningWorkloads(t *testing.T) {
	pods := `{"items":[{"metadata":{"namespace":"schwab-ddowell","name":"p"},"status":{"phase":"Running"},"spec":{"containers":[{"name":"go-paper-trader"}]}}]}`
	vl := `{"namespace":"schwab-ddowell","container":"go-paper-trader","rows":"874"}
{"namespace":"12345678","container":"acct","rows":"5"}
{"namespace":"x","container":"y","rows":"not-a-number"}`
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
	follower := `{"account_details":[{"stream_detail":[{"name":"S","config":{"num_replicas":3},"state":{"messages":1},"cluster":{"leader":"nats-1"},
 "consumer_detail":[{"name":"c","num_pending":0,"cluster":{"leader":"nats-1"}}]}]}]}`
	leader := `{"account_details":[{"stream_detail":[{"name":"S","config":{"num_replicas":3},"state":{"messages":1200},"cluster":{"leader":"nats-1"},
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
	j := `{"account_details":[{"stream_detail":[{"name":"S","config":{"num_replicas":3},"state":{},
 "cluster":{"leader":"nats-0","replicas":[{"name":"nats-1","current":true,"lag":0},{"name":"nats-2","current":false,"offline":true,"lag":9}]},
 "consumer_detail":[
  {"name":"d1","config":{"durable_name":"d1"},"paused":true,"cluster":{"leader":"nats-0"}},
  {"name":"e1","config":{},"cluster":{"leader":"nats-0"}}]}]}]}`
	f := &fake{restarts: []int64{5}, answers: []answer{{"nats-0:8222", j}, {"/jsz", `{"account_details":[]}`}, {"nats_stream_last_seq", vm("0", "")}}}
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
	owners := c.pvcOwners()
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
	if m.Volumes[0].Note != "" || m.Volumes[1].Note != "PVC phase Pending" || m.Volumes[2].Note != "PVC phase unknown" {
		t.Fatalf("%+v", m.Volumes)
	}
}
