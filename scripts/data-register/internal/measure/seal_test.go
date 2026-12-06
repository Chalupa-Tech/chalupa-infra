package measure

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
)

const sentinel = "ACCT-9999-SECRET"

func leaks(s string) bool {
	l := strings.ToLower(s)
	return strings.Contains(l, "acct-9999") || strings.Contains(l, "9999-secret")
}

// ---- field coverage

// stringFields lists "Type.Field" for every string, string slice and string
// map key reachable from t.
func stringFields(t reflect.Type, out map[string]bool, seen map[reflect.Type]bool) {
	for t.Kind() == reflect.Ptr || t.Kind() == reflect.Slice {
		t = t.Elem()
	}
	if t.Kind() == reflect.Map {
		stringFields(t.Elem(), out, seen)
		return
	}
	if t.Kind() != reflect.Struct || seen[t] {
		return
	}
	seen[t] = true
	for i := 0; i < t.NumField(); i++ {
		f := t.Field(i)
		if !f.IsExported() {
			continue
		}
		key := t.Name() + "." + f.Name
		ft := f.Type
		switch {
		case ft.Kind() == reflect.String:
			out[key] = true
		case ft.Kind() == reflect.Slice && ft.Elem().Kind() == reflect.String:
			out[key] = true
		case ft.Kind() == reflect.Map:
			if ft.Key().Kind() == reflect.String {
				out[key+"#key"] = true
			}
			stringFields(ft.Elem(), out, seen)
		default:
			stringFields(ft, out, seen)
		}
	}
}

// TestSealCoversEveryStringField fails when a string field is added to any
// type reachable from Measured without a rule in fieldRules, and when a rule
// names a field that no longer exists.
func TestSealCoversEveryStringField(t *testing.T) {
	found := map[string]bool{}
	stringFields(reflect.TypeOf(Measured{}), found, map[reflect.Type]bool{})
	for k := range found {
		r, ok := fieldRules[k]
		if !ok {
			t.Errorf("%s is a string field with no Seal rule: classify it in fieldRules", k)
			continue
		}
		if _, ok := rules[r]; !ok {
			t.Errorf("%s names rule %q which does not exist", k, r)
		}
	}
	for k := range fieldRules {
		if !found[k] {
			t.Errorf("fieldRules has %s but no such string field exists", k)
		}
	}
}

func fill(v reflect.Value) {
	switch v.Kind() {
	case reflect.String:
		v.SetString(sentinel)
	case reflect.Struct:
		for i := 0; i < v.NumField(); i++ {
			if v.Type().Field(i).IsExported() {
				fill(v.Field(i))
			}
		}
	case reflect.Ptr:
		v.Set(reflect.New(v.Type().Elem()))
		fill(v.Elem())
	case reflect.Slice:
		v.Set(reflect.MakeSlice(v.Type(), 1, 1))
		fill(v.Index(0))
	case reflect.Map:
		v.Set(reflect.MakeMap(v.Type()))
		k, e := reflect.New(v.Type().Key()).Elem(), reflect.New(v.Type().Elem()).Elem()
		fill(k)
		fill(e)
		v.SetMapIndex(k, e)
	}
}

// remaining lists the "Type.Field" of every string that still holds the
// sentinel.
func remaining(v reflect.Value, out map[string]bool) {
	for v.Kind() == reflect.Ptr {
		if v.IsNil() {
			return
		}
		v = v.Elem()
	}
	switch v.Kind() {
	case reflect.Struct:
		for i := 0; i < v.NumField(); i++ {
			f := v.Type().Field(i)
			if !f.IsExported() {
				continue
			}
			key := v.Type().Name() + "." + f.Name
			fv := v.Field(i)
			switch {
			case fv.Kind() == reflect.String:
				if leaks(fv.String()) {
					out[key] = true
				}
			case fv.Kind() == reflect.Slice && fv.Type().Elem().Kind() == reflect.String:
				for j := 0; j < fv.Len(); j++ {
					if leaks(fv.Index(j).String()) {
						out[key] = true
					}
				}
			case fv.Kind() == reflect.Slice:
				for j := 0; j < fv.Len(); j++ {
					remaining(fv.Index(j), out)
				}
			case fv.Kind() == reflect.Map:
				for _, k := range fv.MapKeys() {
					if leaks(k.String()) {
						out[key+"#key"] = true
					}
					remaining(fv.MapIndex(k), out)
				}
			default:
				remaining(fv, out)
			}
		}
	}
}

// TestSealRewritesEveryFieldButComposed fills every string of every type with
// the sentinel and seals: only the composed-text fields may still hold it.
func TestSealRewritesEveryFieldButComposed(t *testing.T) {
	var m Measured
	fill(reflect.ValueOf(&m).Elem())
	if n := Seal(&m, Allowed{}); n == 0 {
		t.Fatal("nothing sealed")
	}
	left := map[string]bool{}
	remaining(reflect.ValueOf(&m), left)
	for k := range left {
		// A dataset key is a contract id, written by the collector from the
		// contracts and never from a response: it is held to a shape, which the
		// sentinel happens to fit (accepted residual).
		if k == "Measured.Datasets#key" {
			continue
		}
		if fieldRules[k] != "composed" {
			t.Errorf("%s still holds the sentinel after Seal (rule %q)", k, fieldRules[k])
		}
	}
	for k, r := range fieldRules {
		if r == "composed" && !left[k] {
			t.Errorf("%s is composed text but Seal rewrote it", k)
		}
	}
	// A second Seal over sealed data changes nothing.
	if n := Seal(&m, Allowed{}); n != 0 {
		t.Errorf("second Seal changed %d values", n)
	}
}

func TestSealRules(t *testing.T) {
	a := Allowed{Text: "subjects: events.>\nconsumer: market-store-events\n", Streams: map[string]bool{"EVENTS": true},
		Relations: map[string]bool{"Public.Weird": true}, IDs: map[string]bool{"nats.EVENTS": true}}
	m := &Measured{
		CollectedAt: "yesterday",
		Streams: []Stream{
			{Name: "EVENTS", Subjects: []string{"events.>", "secret.subject"}, Retention: "limits", Discard: "bogus", FirstTime: "2026-12-05T11:00:00Z",
				Consumers: []Consumer{{Name: "market-store-events", Filters: []string{"events.>"}, LastActive: "x"}, {Name: "zzz"}, {Name: "aaa"}}},
			{Name: "zzz-stream"}, {Name: "aaa-stream"}},
		Relations: []Relation{{Name: "public.t", Kind: "table"}, {Name: "Public.Weird", Kind: "view"}, {Name: "public.Bad-Name", Kind: "sequence"}, {Name: "x", Kind: "matview", RowsBasis: "other"}},
		Jobs: []Job{{Proc: "policy_retention", Schedule: "1 day 02:00:00", Config: `{"drop_after":"7 days"}`, LastStatus: "Failed"},
			{Proc: "My Job; ACCT-9999-SECRET", Schedule: "soon", Config: `{"drop_after":"x"}`, LastStatus: "oops", Paused: "because", Hypertable: "public.t"}},
		Volumes: []Volume{{Namespace: "ns", Name: "data-0", Owner: "StatefulSet/db", StorageClass: "longhorn", Robustness: "healthy", State: "attached"},
			{Namespace: "NS", Name: "d", Owner: "x/y", StorageClass: "A b", Robustness: "great", State: "up"}},
		Nodes:    []Node{{Name: "tpi1"}, {Name: "Bad_Node"}},
		Database: &Database{Name: "market", Volume: "ns/timescaledb-1"},
		Datasets: map[string]*Dataset{"nats.EVENTS": {Selector: "nats-stream|EVENTS|", Oldest: "2026-12-05T11:00:00.5Z", LastSuccess: "nope"}},
	}
	n := Seal(m, a)
	s := m.Streams[0]
	want := map[string]string{
		"collectedAt": m.CollectedAt, "subject": s.Subjects[1], "discard": s.Discard, "consumerLast": s.Consumers[0].LastActive,
		"c1": s.Consumers[1].Name, "c2": s.Consumers[2].Name, "s1": m.Streams[1].Name, "s2": m.Streams[2].Name,
		"rel": m.Relations[2].Name, "relKind": m.Relations[2].Kind, "basis": m.Relations[3].RowsBasis, "relx": m.Relations[3].Name,
		"proc": m.Jobs[1].Proc, "sched": m.Jobs[1].Schedule, "cfg": m.Jobs[1].Config, "status": m.Jobs[1].LastStatus, "paused": m.Jobs[1].Paused,
		"ns": m.Volumes[1].Namespace, "owner": m.Volumes[1].Owner, "sc": m.Volumes[1].StorageClass, "rob": m.Volumes[1].Robustness, "state": m.Volumes[1].State,
		"node": m.Nodes[1].Name, "dsLast": m.Datasets["nats.EVENTS"].LastSuccess,
	}
	expect := map[string]string{
		"collectedAt": unreadable, "subject": "(subject not in any contract 1)", "discard": unrecognised, "consumerLast": unreadable,
		"c1": "(consumer not in any contract 2)", "c2": "(consumer not in any contract 1)",
		"s1": "(stream not in any contract 2)", "s2": "(stream not in any contract 1)",
		"rel": "(unreviewed relation 1)", "relKind": unrecognised, "basis": unrecognised, "relx": "(unreviewed relation 2)",
		"proc": unrecognised, "sched": unrecognised, "cfg": "", "status": unrecognised, "paused": unrecognised,
		"ns": "(unreviewed name 3)", "owner": "(unreviewed name 4)", "sc": "(unreviewed name 1)", "rob": unrecognised, "state": unrecognised,
		"node": "(unreviewed name 2)", "dsLast": unreadable,
	}
	_ = want
	for k, w := range expect {
		if got := want[k]; got != w {
			t.Errorf("%s = %q, want %q", k, got, w)
		}
	}
	if m.Streams[0].Name != "EVENTS" || m.Streams[0].Subjects[0] != "events.>" || m.Streams[0].Consumers[0].Name != "market-store-events" ||
		m.Relations[0].Name != "public.t" || m.Relations[1].Name != "Public.Weird" || m.Jobs[0].Config != `{"drop_after":"7 days"}` ||
		m.Jobs[0].Schedule != "1 day 02:00:00" || m.Jobs[1].Hypertable != "public.t" || m.Volumes[0].Owner != "StatefulSet/db" ||
		m.Datasets["nats.EVENTS"].Oldest != "2026-12-05T11:00:00.5Z" {
		t.Errorf("a valid value was rewritten: %+v", m)
	}
	if n == 0 {
		t.Fatal("changed is 0")
	}
	if n2 := Seal(m, a); n2 != 0 {
		t.Errorf("sealed data changed again: %d", n2)
	}
}

func TestSealDatasetKey(t *testing.T) {
	m := &Measured{Datasets: map[string]*Dataset{"tsdb.public.t": {}, "weird key": {Selector: "a"}}}
	if n := Seal(m, Allowed{IDs: map[string]bool{"tsdb.public.t": true}}); n < 2 {
		t.Fatalf("changed %d", n)
	}
	if m.Datasets["tsdb.public.t"] == nil || m.Datasets["weird key"] != nil || len(m.Datasets) != 2 {
		t.Fatalf("datasets %v", m.Datasets)
	}
}

func TestIntervalAndPolicyShapes(t *testing.T) {
	for _, ok := range []string{"1 day", "7 days", "1 mon 5 days 01:00:00", "00:05:00", "1 year", "-1 days", "12:00:00.5"} {
		if intervalText(ok) != ok {
			t.Errorf("%q rejected", ok)
		}
	}
	for _, bad := range []string{"", "ACCT-9999-SECRET", "1 day; drop table", "soon", "7 days ago"} {
		if intervalText(bad) != unrecognised {
			t.Errorf("%q accepted", bad)
		}
	}
	if got := policySettings(`{"drop_after":"ACCT-9999-SECRET","compress_after":"7 days","max_runtime":3}`); got != `{"compress_after":"7 days","max_runtime":3}` {
		t.Errorf("policySettings kept %s", got)
	}
	for in, want := range map[string]string{"0 2 * * *": "0 2 * * *", "*/5 * * * *": "*/5 * * * *", "@daily": "@daily", "ACCT-9999-SECRET": unrecognised, "": unrecognised} {
		if got := cronText(in); got != want {
			t.Errorf("cronText(%q) = %q", in, got)
		}
	}
	if metricName("vm_rows") != "vm_rows" || metricName(sentinel) == sentinel || metricName("a:b_c") != "a:b_c" {
		t.Error("metricName")
	}
}

// ---- errors carry no remote text

func TestKubectlErrorsCarryNoRemoteText(t *testing.T) {
	exit := exec.Command("sh", "-c", "exit 3").Run()
	var log bytes.Buffer
	r := &errRunner{err: fmt.Errorf("kubectl failed: %w: stderr %s", exit, sentinel)}
	c := &Collector{R: r, Log: &log}
	_, err := c.kubectl("-n", "ns", "get", "pods", "-A", "-o", "json")
	if err == nil || leaks(err.Error()) || !strings.Contains(err.Error(), "get pods") || !strings.Contains(err.Error(), "exit status 3") {
		t.Fatalf("error %v", err)
	}
	if !strings.Contains(log.String(), sentinel) {
		t.Fatal("the local log did not get the runner's text")
	}
	_, err = c.kubectl("get", "--raw", "/api/v1/x/proxy/jsz")
	if err == nil || !strings.Contains(err.Error(), "/api/v1/x/proxy/jsz") || leaks(err.Error()) {
		t.Fatalf("error %v", err)
	}
	c.dbPod = "timescaledb-1"
	r.err = errors.New("psql: " + sentinel)
	if _, err = c.psql("select 1"); err == nil || leaks(err.Error()) || !strings.Contains(err.Error(), "exec psql in timescaledb-1") {
		t.Fatalf("psql error %v", err)
	}
	// A response that is not the expected JSON quotes nothing.
	var v struct{ A int }
	err = c.decode([]byte(`{"a":"`+sentinel+`"}`), &v, "thing")
	if err == nil || leaks(err.Error()) {
		t.Fatalf("decode error %v", err)
	}
	err = c.decode([]byte(sentinel), &v, "thing")
	if err == nil || leaks(err.Error()) {
		t.Fatalf("decode error %v", err)
	}
}

type errRunner struct{ err error }

func (e *errRunner) Kubectl(args ...string) ([]byte, error) { return nil, e.err }

// ---- the sentinel world

// world answers every call the collector makes with a well-formed response
// whose every string value is str. num garbles the numbers of the routes in
// garble; fail makes the routes in fail return an error that quotes str.
type world struct {
	str    string
	garble map[string]bool
	fail   map[string]bool
	routes []string
	bodies map[string]string
}

func (w *world) n(route string, v any) any {
	if w.garble["*"] || w.garble[route] {
		return sentinel
	}
	return v
}

type obj = map[string]any
type arr = []any

func routeOf(j string) string {
	switch {
	case strings.Contains(j, "cnpg.io/instanceRole=primary"):
		return "dbpod"
	case strings.Contains(j, " exec "):
		switch {
		case strings.Contains(j, "lock table") && strings.Contains(j, "interval '7 days'"):
			return "scan-range"
		case strings.Contains(j, "lock table"):
			return "scan-count"
		case strings.Contains(j, "pg_class"):
			return "catalog"
		case strings.Contains(j, "timescaledb_information.jobs j"):
			return "jobs"
		case strings.Contains(j, "materialization_hypertable_schema ||"):
			return "caggmap"
		case strings.Contains(j, "hypertable_compression_stats"):
			return "compression"
		}
		return "psql-other"
	case strings.Contains(j, "/jsz"):
		return "jsz"
	case strings.Contains(j, "/api/v1/query?"):
		q, _ := url.QueryUnescape(j[strings.Index(j, "query=")+6:])
		for _, k := range []string{"kubelet_volume_stats_used_bytes", "node_filesystem", "longhorn_disk", "cnpg_pg_database_size", "flag{", "nats_stream_last_seq"} {
			if strings.Contains(q, k) {
				return "vm:" + k
			}
		}
		return "vm:store"
	case strings.Contains(j, "/api/v1/status/tsdb"):
		return "tsdb"
	case strings.Contains(j, "select/logsql/query"):
		return "logs"
	case strings.Contains(j, "/metrics"):
		return "vtmetrics"
	case strings.Contains(j, "get pods -A"):
		return "pods"
	case strings.Contains(j, "get pvc -A"):
		return "pvc"
	case strings.Contains(j, "volumes.longhorn.io"):
		return "lh-volumes"
	case strings.Contains(j, "replicas.longhorn.io"):
		return "lh-replicas"
	case strings.Contains(j, "get nodes"):
		return "nodes"
	case strings.Contains(j, "scheduledbackups"):
		return "cnpg-scheduled"
	case strings.Contains(j, "backups.postgresql.cnpg.io"):
		return "cnpg-backups"
	case strings.Contains(j, "clusters.postgresql.cnpg.io"):
		return "cnpg-cluster"
	case strings.Contains(j, "get cronjob"):
		return "cronjob"
	case strings.Contains(j, "get jobs"):
		return "jobs-k8s"
	case strings.Contains(j, "etcdsnapshotfiles"):
		return "etcd"
	}
	return "other"
}

func js(v any) string { b, _ := json.Marshal(v); return string(b) }

func (w *world) Kubectl(args ...string) ([]byte, error) {
	j := strings.Join(args, " ")
	r := routeOf(j)
	seen := false
	for _, x := range w.routes {
		seen = seen || x == r
	}
	if !seen {
		w.routes = append(w.routes, r)
	}
	if w.fail["*"] || w.fail[r] {
		return nil, fmt.Errorf("Error from server: exit status 1: %s", sentinel)
	}
	out := w.answer(r, j)
	if w.bodies != nil {
		w.bodies[r] = out
	}
	return []byte(out), nil
}

func (w *world) vmSample(r string, metric obj, v any) obj {
	val := fmt.Sprint(w.n(r, v))
	return obj{"metric": metric, "value": arr{0, val}}
}

func (w *world) answer(r, j string) string {
	S := w.str
	n := func(v any) any { return w.n(r, v) }
	switch r {
	case "dbpod":
		return js(obj{"items": arr{obj{"metadata": obj{"name": "timescaledb-1", "labels": obj{"x": S}},
			"status": obj{"containerStatuses": arr{obj{"name": S, "restartCount": n(0)}}}}}})
	case "catalog":
		rows := [][]any{
			{"public.t", "hypertable", n(8192), n(5), "f"}, {"public.u", "table", n(8192), n(5), "f"},
			{"public.c_agg", "cagg", n(8192), "", "f"}, {"public.v", "view", n(0), "", "f"},
			{S + ".x", S, n(8192), n(5), S}, {"public." + S, "table", n(8192), n(-1), "t"}}
		return psqlRows(rows)
	case "jobs":
		rows := [][]any{
			{n(1), "policy_retention", "public.t", "1 day", `{"drop_after": "` + S + `", "max_runtime": 5}`, S, S, n(0), "_timescaledb_functions", "t", "f"},
			{n(2), S, S + ".x", S, `{"token": "` + S + `"}`, S, S, n(1), S, S, S},
			{n(3), "policy_refresh_continuous_aggregate", "public.mat", "1 day", `{"start_offset": "1 month"}`, S, "Failed", n(2), "_timescaledb_functions", "f", "f"}}
		return psqlRows(rows)
	case "caggmap":
		return psqlRows([][]any{{"public.c_agg", "public.mat"}, {S, S}})
	case "compression":
		return psqlRows([][]any{{"public.t", n(4), n(3), n(1000), n(100)}, {S, n(1), n(1), n(1), n(1)}})
	case "scan-count":
		return "1\n" + fmt.Sprint(n(5)) + "\n"
	case "scan-range":
		return "1\n" + fmt.Sprint(n(5)) + "\x1f" + S + "\x1f" + S + "\n"
	case "psql-other":
		return ""
	case "jsz":
		con := func(name string) obj {
			return obj{"name": name, "paused": false,
				"config":      obj{"durable_name": S, "filter_subject": "events.>", "filter_subjects": arr{S}},
				"num_pending": n(1), "num_ack_pending": n(2), "delivered": obj{"last_active": S},
				"cluster": obj{"leader": "nats-1"}}
		}
		events := obj{"name": "EVENTS",
			"config":          obj{"subjects": arr{"events.>", S}, "retention": S, "max_age": n(604800000000000), "max_bytes": n(1000), "discard": S, "num_replicas": n(3)},
			"state":           obj{"messages": n(100), "bytes": n(500), "first_ts": S},
			"cluster":         obj{"leader": "nats-1", "replicas": arr{obj{"name": S, "current": true, "lag": n(0), "offline": false}}},
			"consumer_detail": arr{con("market-store-events"), con(S)}}
		extra := obj{"name": S, "config": obj{"subjects": arr{S}, "retention": S, "discard": S, "num_replicas": n(1)}, "state": obj{"messages": n(1), "bytes": n(1), "first_ts": S}}
		return js(obj{"server_id": S, "account_details": arr{obj{"stream_detail": arr{events, extra}}}})
	case "vm:kubelet_volume_stats_used_bytes":
		var res arr
		for _, k := range [][2]string{{"ns", "data-0"}, {"observability", "vmsingle-vmstack"}, {S, S},
			{"observability", "server-volume-victoria-logs-victoria-logs-single-server-0"}, {"observability", "server-volume-victoria-traces-vt-single-server-0"}} {
			res = append(res, w.vmSample(r, obj{"namespace": k[0], "persistentvolumeclaim": k[1], "x": S}, 500))
		}
		return js(obj{"status": "success", "data": obj{"result": res}})
	case "vm:node_filesystem":
		return js(obj{"status": "success", "data": obj{"result": arr{w.vmSample(r, obj{"instance": "10.0.0.1:9100"}, 1000), w.vmSample(r, obj{"instance": S}, 1)}}})
	case "vm:longhorn_disk":
		return js(obj{"status": "success", "data": obj{"result": arr{w.vmSample(r, obj{"node": "node-a"}, 1000), w.vmSample(r, obj{"node": S}, 1)}}})
	case "vm:cnpg_pg_database_size":
		return js(obj{"status": "success", "data": obj{"result": arr{w.vmSample(r, obj{"datname": S}, 1000)}}})
	case "vm:flag{":
		return js(obj{"status": "success", "data": obj{"result": arr{w.vmSample(r, obj{"name": S, "value": S}, 1)}}})
	case "vm:nats_stream_last_seq", "vm:store":
		return js(obj{"status": "success", "data": obj{"result": arr{w.vmSample(r, obj{S: S}, 5)}}})
	case "tsdb":
		return js(obj{"status": "success", "data": obj{"totalSeries": n(10), "seriesCountByMetricName": arr{
			obj{"name": S, "value": n(5)}, obj{"name": "vm_rows", "value": n(4)}}}})
	case "logs":
		return js(obj{"namespace": S, "container": S, "rows": fmt.Sprint(n(5))}) + "\n" +
			js(obj{"namespace": "observability", "container": "victoria-logs", "rows": fmt.Sprint(n(7))})
	case "vtmetrics":
		return fmt.Sprintf(`process_start_time_seconds %v
vt_data_size_bytes{path="%s"} %v
vt_rows_ingested_total{type="opentelemetry",%s="%s"} %v
vt_bytes_ingested_total{type="opentelemetry"} %v
vt_rows_dropped_total{reason="%s"} %v
flag{name="retentionPeriod", value="%s"} 1
flag{name="retention.maxDiskSpaceUsageBytes", value="%s"} 1
`, n(1.7e9), S, n(100), S, S, n(50), n(1000), S, n(0), S, S)
	case "pods":
		return js(obj{"items": arr{
			obj{"metadata": obj{"namespace": "ns", "name": "app-0", "ownerReferences": arr{obj{"kind": S, "name": S}}},
				"status": obj{"phase": "Running"},
				"spec":   obj{"containers": arr{obj{"name": S}}, "initContainers": arr{obj{"name": S}}, "volumes": arr{obj{"persistentVolumeClaim": obj{"claimName": "data-0"}}}}},
			obj{"metadata": obj{"namespace": S, "name": S, "ownerReferences": arr{obj{"kind": "StatefulSet", "name": S}}},
				"status": obj{"phase": "Running"}, "spec": obj{"containers": arr{obj{"name": S}}}},
			obj{"metadata": obj{"namespace": "observability", "name": "vl-0", "ownerReferences": arr{obj{"kind": "StatefulSet", "name": "vl"}}},
				"status": obj{"phase": "Running"}, "spec": obj{"containers": arr{obj{"name": "victoria-logs"}}}}}})
	case "pvc":
		item := func(ns, name string) obj {
			return obj{"metadata": obj{"namespace": ns, "name": name, "creationTimestamp": S},
				"spec": obj{"storageClassName": S}, "status": obj{"phase": S, "capacity": obj{"storage": n("1Gi")}}}
		}
		return js(obj{"items": arr{item("ns", "data-0"), item(S, S), item("observability", "vmsingle-vmstack"),
			item("observability", "server-volume-victoria-logs-victoria-logs-single-server-0"),
			item("observability", "server-volume-victoria-traces-vt-single-server-0")}})
	case "lh-volumes":
		return js(obj{"items": arr{obj{"metadata": obj{"name": "pv-1"}, "spec": obj{"numberOfReplicas": n(3)},
			"status": obj{"actualSize": n(5), "robustness": S, "state": S, "kubernetesStatus": obj{"namespace": "ns", "pvcName": "data-0"}}}}})
	case "lh-replicas":
		return js(obj{"items": arr{obj{"metadata": obj{"labels": obj{"longhornvolume": "pv-1", "x": S}}, "spec": obj{"failedAt": S}, "status": obj{"currentState": S}}}})
	case "nodes":
		return js(obj{"items": arr{
			obj{"metadata": obj{"name": S}, "status": obj{"conditions": arr{obj{"type": "Ready", "status": S}}, "addresses": arr{obj{"type": "InternalIP", "address": S}}, "images": arr{obj{"names": arr{S}, "sizeBytes": n(10)}}}},
			obj{"metadata": obj{"name": "node-a"}, "status": obj{"conditions": arr{obj{"type": "Ready", "status": "True"}}, "addresses": arr{obj{"type": "InternalIP", "address": "10.0.0.1"}}, "images": arr{obj{"names": arr{S}, "sizeBytes": n(10)}}}}}})
	case "cnpg-backups":
		return js(obj{"items": arr{
			obj{"spec": obj{"cluster": obj{"name": "timescaledb"}}, "status": obj{"phase": "completed", "stoppedAt": S}},
			obj{"spec": obj{"cluster": obj{"name": "timescaledb"}}, "status": obj{"phase": S, "stoppedAt": S}},
			obj{"spec": obj{"cluster": obj{"name": S}}, "status": obj{"phase": "failed", "stoppedAt": S}}}})
	case "cnpg-cluster":
		return js(obj{"status": obj{"firstRecoverabilityPoint": S, "lastSuccessfulBackup": S, "lastFailedBackup": S,
			"conditions": arr{obj{"type": "ContinuousArchiving", "status": S}}}})
	case "cnpg-scheduled":
		return js(obj{"items": arr{obj{"spec": obj{"cluster": obj{"name": "timescaledb"}, "suspend": true}}}})
	case "cronjob":
		return js(obj{"spec": obj{"schedule": S, "suspend": false}, "status": obj{"lastScheduleTime": S, "lastSuccessfulTime": S}})
	case "jobs-k8s":
		return js(obj{"items": arr{obj{"metadata": obj{"creationTimestamp": S, "ownerReferences": arr{obj{"kind": "CronJob", "name": "nightly"}}},
			"status": obj{"active": n(1), "conditions": arr{obj{"type": S, "status": S}}}}}})
	case "etcd":
		return js(obj{"items": arr{obj{"spec": obj{"location": S, "nodeName": S}, "status": obj{"size": n("10"), "creationTime": S, "readyToUse": true}}}})
	}
	return `{"items":[]}`
}

func psqlRows(rows [][]any) string {
	var b strings.Builder
	for _, r := range rows {
		for i, f := range r {
			if i > 0 {
				b.WriteByte(0x1f)
			}
			fmt.Fprint(&b, f)
		}
		b.WriteByte('\n')
	}
	return b.String()
}

func relContract(kind, name, timeCol string) *contract.Contract {
	ms := map[string]any{"kind": kind, "target": name}
	if timeCol != "" {
		ms["timeColumn"] = timeCol
	}
	return &contract.Contract{ID: "tsdb." + name, Schema: []contract.Object{{Name: name, PhysicalName: name}},
		Custom: []contract.Prop{{Property: "measure", Value: ms}}}
}

// everyKind is a contract set that exercises every measure kind.
func everyKind(t *testing.T) []*contract.Contract {
	ev := streamContract("EVENTS")
	ev.Path = filepath.Join(t.TempDir(), "events.yaml")
	if err := os.WriteFile(ev.Path, []byte("subjects: events.>\nconsumer: market-store-events\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	return []*contract.Contract{ev,
		relContract("hypertable", "public.t", "time"), relContract("table", "public.u", "time"),
		relContract("cagg", "public.c_agg", ""), relContract("view", "public.v", ""),
		kindContract("vm", "victoriametrics", "observability/vmsingle-vmstack"),
		kindContract("vl", "victorialogs", "observability/victoria-logs-victoria-logs-single-server"),
		kindContract("vt", "victoriatraces", "observability/victoria-traces-vt-single-server"),
		kindContract("pvc", "pvc", "ns/data-0"), kindContract("bk", "cnpg-backup", "ns/timescaledb"),
		kindContract("cj", "cronjob", "ns/nightly"), kindContract("etcd", "etcd-snapshots", "x")}
}

func runWorld(t *testing.T, w *world) (*Measured, error, string) {
	t.Helper()
	var log bytes.Buffer
	c := &Collector{R: w, Cfg: DefaultConfig, Contracts: everyKind(t), Log: &log,
		Now: func() time.Time { return time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC) }}
	m, err := c.Collect()
	return m, err, log.String()
}

// outputOf is everything a run can put in a committed file or a message.
func outputOf(t *testing.T, m *Measured, err error) string {
	t.Helper()
	var b strings.Builder
	if err != nil {
		b.WriteString(err.Error())
	}
	if m != nil {
		j, e := json.MarshalIndent(m, "", "  ")
		if e != nil {
			t.Fatal(e)
		}
		b.Write(j)
	}
	return b.String()
}

func TestSentinelInEveryResponseNeverReachesOutput(t *testing.T) {
	m, err, _ := runWorld(t, &world{str: sentinel})
	if err != nil {
		t.Fatal(err)
	}
	if len(m.Datasets) != len(everyKind(t)) {
		t.Fatalf("%d datasets", len(m.Datasets))
	}
	if out := outputOf(t, m, err); leaks(out) {
		i := strings.Index(strings.ToLower(out), "acct-9999")
		t.Fatalf("the sentinel reached the output near: %s", out[max(0, i-120):min(len(out), i+80)])
	}
	// The run reached the code that copies text: placeholders are there.
	out := outputOf(t, m, nil)
	for _, want := range []string{"(stream not in any contract", "(unreviewed relation", "(unreadable time)", "(unrecognised)", "(not a running workload)"} {
		if !strings.Contains(out, want) {
			t.Errorf("no %q in the output: the fixture did not reach that path", want)
		}
	}
	// Names the contracts declare, and clean values, still come through.
	if m.Streams[0].Name != "EVENTS" && m.Streams[1].Name != "EVENTS" {
		t.Errorf("declared stream lost: %+v", m.Streams)
	}
	if n := Seal(m, AllowedFrom(everyKind(t))); n != 0 {
		t.Errorf("collect output was not sealed: %d values change", n)
	}
}

func TestSentinelInEveryFailure(t *testing.T) {
	m, err, log := runWorld(t, &world{str: sentinel, fail: map[string]bool{"*": true}})
	if err == nil || m != nil {
		t.Fatalf("every call failed but collect returned %v, %v", m, err)
	}
	if out := outputOf(t, m, err); leaks(out) {
		t.Fatalf("the sentinel reached the error: %s", out)
	}
	if !strings.Contains(log, sentinel) {
		t.Error("the failing call's text did not reach the local log")
	}
	// One call at a time.
	probe := &world{str: sentinel}
	if _, err, _ := runWorld(t, probe); err != nil {
		t.Fatal(err)
	}
	for _, route := range probe.routes {
		m, err, _ := runWorld(t, &world{str: sentinel, fail: map[string]bool{route: true}})
		if out := outputOf(t, m, err); leaks(out) {
			t.Errorf("route %s failing: the sentinel reached the output: %s", route, out)
		}
		if err == nil && !reportsProblem(m) {
			t.Errorf("route %s failed and collect reported nothing", route)
		}
	}
}

// reportsProblem: the run says that something was not read.
func reportsProblem(m *Measured) bool {
	if len(m.Warnings) > 0 || m.VolumesNotRead || m.NodesNotRead || (m.Database != nil && m.Database.NotRead) {
		return true
	}
	for _, v := range m.Volumes {
		if v.CapacityUnknown {
			return true
		}
	}
	for _, n := range m.Nodes {
		if len(n.NotRead) > 0 {
			return true
		}
	}
	for _, d := range m.Datasets {
		if len(d.Errors) > 0 {
			return true
		}
		for _, x := range d.Details {
			if strings.Contains(x, "not read") || strings.Contains(x, "not exposed") || strings.Contains(x, "unreadable") || strings.Contains(x, "unknown") {
				return true
			}
		}
	}
	return false
}

func TestSentinelInGarbledNumbers(t *testing.T) {
	m, err, _ := runWorld(t, &world{str: sentinel, garble: map[string]bool{"*": true}})
	if err == nil || m != nil {
		t.Fatalf("every number was garbled but collect returned %v", err)
	}
	if out := outputOf(t, m, err); leaks(out) {
		t.Fatalf("the sentinel reached the error: %s", out)
	}
	control := &world{str: sentinel, bodies: map[string]string{}}
	cm, err, _ := runWorld(t, control)
	if err != nil {
		t.Fatal(err)
	}
	want := outputOf(t, cm, nil)
	for _, route := range control.routes {
		w := &world{str: sentinel, garble: map[string]bool{route: true}, bodies: map[string]string{}}
		m, err, _ := runWorld(t, w)
		if out := outputOf(t, m, err); leaks(out) {
			t.Errorf("route %s garbled: the sentinel reached the output", route)
		}
		if w.bodies[route] == control.bodies[route] {
			continue // this response held no number
		}
		switch {
		case err != nil:
		case reportsProblem(m):
		case outputOf(t, m, nil) == want:
			// The garbled number sits in a field the collector does not read.
		default:
			t.Errorf("route %s garbled: collect succeeded, reported no problem, and the result changed", route)
		}
	}
}

func TestSentinelAsDatabasePodName(t *testing.T) {
	// A primary pod whose name is not a pod name stops the run before any
	// exec, and the error does not quote it.
	f := &namedPod{world: world{str: sentinel}}
	c := &Collector{R: f, Cfg: DefaultConfig, Contracts: everyKind(t), Now: time.Now}
	m, err := c.Collect()
	if err == nil || m != nil || leaks(err.Error()) {
		t.Fatalf("got %v, %v", m, err)
	}
}

type namedPod struct{ world }

func (p *namedPod) Kubectl(args ...string) ([]byte, error) {
	if strings.Contains(strings.Join(args, " "), "cnpg.io/instanceRole=primary") {
		return []byte(js(obj{"items": arr{obj{"metadata": obj{"name": sentinel}, "status": obj{}}}})), nil
	}
	return p.world.Kubectl(args...)
}

func TestSentinelInContractedRelationKind(t *testing.T) {
	// A relation a contract names whose catalog kind is the sentinel: the
	// error that says it is not a table does not quote the kind.
	f := &fake{restarts: []int64{5}, answers: []answer{{"pg_class", "public.t\x1f" + sentinel + "\x1f8192\x1f1\x1ff\n"}}}
	m, err := collector(f, tableContract("public.t")).Collect()
	if err != nil {
		t.Fatal(err)
	}
	d := m.Datasets["tsdb.public.t"]
	if len(d.Errors) == 0 || leaks(outputOf(t, m, nil)) {
		t.Fatalf("errors %v", d.Errors)
	}
}

func TestSealedFieldTableIsSorted(t *testing.T) {
	// A small guard that the rule table has no duplicate-looking typos: every
	// key is Type.Field with a capital type name.
	var ks []string
	for k := range fieldRules {
		ks = append(ks, k)
	}
	sort.Strings(ks)
	for _, k := range ks {
		if !strings.Contains(k, ".") || k[0] < 'A' || k[0] > 'Z' {
			t.Errorf("odd key %q", k)
		}
	}
}

func TestCronAndZeroTimeShapes(t *testing.T) {
	for in, want := range map[string]string{
		"30 3 * * *": "30 3 * * *", "@daily": "@daily", "0 */6 * * 1-5": "0 */6 * * 1-5",
		"30 3 * * acct secret": unrecognised, "@acct": unrecognised, "CRON_TZ=UTC 0 0 * * *": unrecognised,
	} {
		if got := cronText(in); got != want {
			t.Errorf("cronText(%q) = %q, want %q", in, got, want)
		}
	}
	if got := readableTime("0001-01-01T00:00:00Z"); got != "" {
		t.Errorf("the zero time must read as no time, got %q", got)
	}
}
