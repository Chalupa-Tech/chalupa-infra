package collect

import (
	"encoding/json"
	"fmt"
	"net/url"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
)

// world is a healthy fake cluster: every read the collector makes has an
// answer shaped like the real one, with values that exercise every recipe.
// Tests change one answer (fault injection, sentinels, acceptance cases)
// through edit, keyed by the route the call takes.
type world struct {
	edit  func(route string, body []byte) ([]byte, error)
	calls []string
	// restarts and pods are the database pod's successive restart counts
	// and names (before and after the collection).
	restarts []int64
	pods     []string
	uids     []string
}

// next takes the head of a sequence, keeping the last for later calls.
func next[T any](s *[]T, def T) T {
	if len(*s) == 0 {
		return def
	}
	v := (*s)[0]
	if len(*s) > 1 {
		*s = (*s)[1:]
	}
	return v
}

type obj = map[string]any
type arr = []any

var now = time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC)

func js(v any) []byte { b, _ := json.Marshal(v); return b }

// routeOf names the call: the same route for the same read whatever its
// arguments, so a test can target one read.
func routeOf(args []string) string {
	j := strings.Join(args, " ")
	switch {
	case strings.Contains(j, "cnpg.io/instanceRole=primary"):
		return "db-primary"
	case strings.Contains(j, "/jsz"):
		for _, s := range []string{"nats-0", "nats-1", "nats-2"} {
			if strings.Contains(j, "/pods/"+s+":") {
				return "jsz " + s
			}
		}
	case strings.Contains(j, " exec "):
		switch {
		case strings.Contains(j, "timescaledb_information.jobs j"):
			return "sql jobs"
		case strings.Contains(j, "hypertable_compression_stats"):
			return "sql compression"
		case strings.Contains(j, "chunks_detailed_size"):
			return "sql chunk-span"
		case strings.Contains(j, "as rls"):
			return "sql catalog"
		case strings.Contains(j, "as mat"):
			return "sql caggs"
		case strings.Contains(j, "count(*) as n"):
			return "sql count " + guardTarget(j)
		case strings.Contains(j, "as last7"):
			return "sql time-range " + guardTarget(j)
		}
	case strings.Contains(j, "/api/v1/query?query="):
		u, _ := url.Parse(j[strings.Index(j, "/api/v1/query"):])
		return "promql " + u.Query().Get("query")
	case strings.Contains(j, "/api/v1/status/tsdb"):
		return "vm-tsdb"
	case strings.Contains(j, "/select/logsql/query"):
		return "logsql"
	case strings.Contains(j, "/metrics"):
		return "vt-metrics"
	case strings.HasPrefix(j, "get pods -A"):
		return "pods"
	case strings.HasPrefix(j, "get pvc -A"):
		return "pvcs"
	case strings.Contains(j, "volumes.longhorn.io"):
		return "longhorn-volumes"
	case strings.Contains(j, "engines.longhorn.io"):
		return "longhorn-engines"
	case strings.Contains(j, "nodes.longhorn.io"):
		return "longhorn-nodes"
	case strings.HasPrefix(j, "get nodes"):
		return "nodes"
	case strings.Contains(j, "scheduledbackups.postgresql.cnpg.io"):
		return "scheduled-backups"
	case strings.Contains(j, "backups.postgresql.cnpg.io"):
		return "backups"
	case strings.Contains(j, "clusters.postgresql.cnpg.io"):
		return "cnpg-cluster"
	case strings.Contains(j, "get cronjob"):
		return "cronjob"
	case strings.Contains(j, "get jobs"):
		return "jobs"
	case strings.Contains(j, "etcdsnapshotfiles"):
		return "etcd"
	}
	return "unknown " + j
}

func guardTarget(j string) string {
	i := strings.Index(j, "lock table ")
	if i < 0 {
		return "?"
	}
	rest := j[i+len("lock table "):]
	return strings.ReplaceAll(rest[:strings.Index(rest, " ")], `"`, "")
}

func (w *world) Kubectl(args ...string) ([]byte, error) {
	r := routeOf(args)
	w.calls = append(w.calls, r)
	body, err := w.answer(r)
	if err != nil {
		return nil, err
	}
	if w.edit != nil {
		return w.edit(r, body)
	}
	return body, nil
}

func ts(t time.Time) string      { return t.UTC().Format(time.RFC3339) }
func ago(d time.Duration) string { return ts(now.Add(-d)) }

const day = 24 * time.Hour

func vector(samples ...obj) []byte {
	res := arr{}
	for _, s := range samples {
		res = append(res, obj{"metric": s["m"], "value": arr{json.Number(fmt.Sprint(now.Unix())), s["v"]}})
	}
	return js(obj{"status": "success", "data": obj{"resultType": "vector", "result": res}})
}

func sample(v string, labels ...string) obj {
	m := obj{}
	for i := 0; i+1 < len(labels); i += 2 {
		m[labels[i]] = labels[i+1]
	}
	return obj{"m": m, "v": v}
}

// promAnswers maps a query substring to its answer; the first match wins.
var promAnswers = []struct {
	match string
	body  []byte
}{
	{`kubelet_volume_stats_used_bytes{job="kubelet"} offset 30d`, vector(
		sample("1000000000", "namespace", "schwab-ddowell", "persistentvolumeclaim", "timescaledb-1"),
		sample("4000000000", "namespace", "observability", "persistentvolumeclaim", "vmsingle-vmstack"),
		sample("1000000000", "namespace", "observability", "persistentvolumeclaim", "server-volume-victoria-logs-victoria-logs-single-server-0"),
		sample("100000000", "namespace", "observability", "persistentvolumeclaim", "server-volume-victoria-traces-vt-single-server-0"))},
	{`kubelet_volume_stats_used_bytes{job="kubelet"} offset 7d`, vector(
		sample("2000000000", "namespace", "schwab-ddowell", "persistentvolumeclaim", "timescaledb-1"),
		sample("4500000000", "namespace", "observability", "persistentvolumeclaim", "vmsingle-vmstack"),
		sample("1500000000", "namespace", "observability", "persistentvolumeclaim", "server-volume-victoria-logs-victoria-logs-single-server-0"),
		sample("150000000", "namespace", "observability", "persistentvolumeclaim", "server-volume-victoria-traces-vt-single-server-0"))},
	{`kubelet_volume_stats_used_bytes{job="kubelet"}`, vector(
		sample("2700000000", "namespace", "schwab-ddowell", "persistentvolumeclaim", "timescaledb-1"),
		sample("4600000000", "namespace", "observability", "persistentvolumeclaim", "vmsingle-vmstack"),
		sample("2000000000", "namespace", "observability", "persistentvolumeclaim", "server-volume-victoria-logs-victoria-logs-single-server-0"),
		sample("200000000", "namespace", "observability", "persistentvolumeclaim", "server-volume-victoria-traces-vt-single-server-0"),
		sample("50000000000", "namespace", "openbao", "persistentvolumeclaim", "data-openbao-0"))},
	{`node_filesystem_size_bytes`, vector(sample("250000000000", "instance", "10.0.0.1:9100"), sample("250000000000", "instance", "10.0.0.2:9100"))},
	{`node_filesystem_avail_bytes`, vector(sample("100000000000", "instance", "10.0.0.1:9100"), sample("90000000000", "instance", "10.0.0.2:9100"))},
	{`longhorn_disk_capacity_bytes`, vector(sample("200000000000", "node", "tpi1"), sample("200000000000", "node", "dpi1"))},
	{`longhorn_disk_usage_bytes`, vector(sample("50000000000", "node", "tpi1"), sample("60000000000", "node", "dpi1"))},
	{`cnpg_pg_database_size_bytes{datname="market",namespace="schwab-ddowell"} offset 7d`, vector(sample("2000000000"))},
	{`cnpg_pg_database_size_bytes`, vector(sample("2600000000"))},
	{`nats_stream_last_seq{stream_name="EVENTS"}`, vector(sample("2000"))},
	{`nats_stream_last_seq{stream_name="SCHWAB_MARKET"}`, vector(sample("500000"))},
	{`nats_stream_last_seq{stream_name="SCHWAB_TOKENS"}`, vector(sample("3"))},
	{`vm_data_size_bytes`, vector(sample("4000000000"))},
	{`vm_rows_added_to_storage_total`, vector(sample("90000000"))},
	{`flag{name="retentionPeriod",job="vmsingle-vmstack"}`, vector(sample("1", "name", "retentionPeriod", "value", "30d"))},
	{`flag{name="retentionPeriod",job="victoria-logs-victoria-logs-single-server"}`, vector(sample("1", "name", "retentionPeriod", "value", "14d"))},
	{`vl_data_size_bytes`, vector(sample("1900000000"))},
	{`vl_rows_ingested_total`, vector(sample("2500000"))},
	{`vl_bytes_ingested_total`, vector(sample("900000000"))},
	{`vl_rows_dropped_total`, vector(sample("0"))},
	{`vl_storage_log_min_timestamp_seconds`, vector(sample(fmt.Sprint(now.Add(-14 * day).Unix())))},
}

func (w *world) answer(r string) ([]byte, error) {
	switch {
	case r == "db-primary":
		n, pod, uid := next(&w.restarts, 3), next(&w.pods, "timescaledb-1"), next(&w.uids, "pod-uid-1")
		return js(obj{"items": arr{obj{"metadata": obj{"name": pod, "uid": uid}, "status": obj{"containerStatuses": arr{
			obj{"name": "bootstrap-controller", "restartCount": 0, "ready": true, "containerID": "containerd://b"},
			obj{"name": "postgres", "restartCount": n, "ready": true, "containerID": "containerd://p-" + uid}}}}}}), nil
	case strings.HasPrefix(r, "jsz "):
		return js(jsz(strings.TrimPrefix(r, "jsz "))), nil
	case strings.HasPrefix(r, "promql "):
		q := strings.TrimPrefix(r, "promql ")
		for _, a := range promAnswers {
			if strings.Contains(q, a.match) {
				return a.body, nil
			}
		}
		return vector(), nil
	}
	if b, ok := fixed[r]; ok {
		return b, nil
	}
	switch {
	case strings.HasPrefix(r, "sql count "):
		return guarded(js(arr{obj{"n": 1200}})), nil
	case strings.HasPrefix(r, "sql time-range public.orders"):
		// a young table: its oldest row is 2 days old
		return []byte("1\n" + string(js(arr{obj{"last7": 400, "oldest": ago(2 * day), "newest": ago(time.Hour)}}))), nil
	case strings.HasPrefix(r, "sql time-range "):
		return []byte("1\n" + string(js(arr{obj{"last7": 7000000, "oldest": ago(400 * day), "newest": ago(time.Minute)}}))), nil
	}
	return nil, fmt.Errorf("no answer for %s", r)
}

func guarded(b []byte) []byte { return append([]byte("1\n"), b...) }

func jszStream(server, name, leader string, subjects []string, msgs, bytes, maxBytes int64, consumers arr) obj {
	reps := arr{}
	for _, s := range []string{"nats-0", "nats-1", "nats-2"} {
		if s != leader {
			reps = append(reps, obj{"name": s, "current": true, "offline": false, "lag": 0})
		}
	}
	return obj{"name": name,
		"config":          obj{"subjects": subjects, "retention": "limits", "max_age": int64(168 * time.Hour), "max_bytes": maxBytes, "discard": "old", "num_replicas": 3},
		"state":           obj{"messages": msgs, "bytes": bytes, "first_ts": ago(3 * day)},
		"cluster":         obj{"leader": leader, "replicas": reps},
		"consumer_detail": consumers}
}

func jszConsumer(name, leader string, filters []string, pending int64) obj {
	return obj{"name": name, "config": obj{"durable_name": name, "filter_subjects": filters},
		"num_pending": pending, "num_ack_pending": 0, "delivered": obj{"last_active": ago(time.Minute)},
		"cluster": obj{"leader": leader}}
}

func jsz(server string) obj {
	return obj{"server_id": "SRV" + server, "account_details": arr{obj{"stream_detail": arr{
		jszStream(server, "EVENTS", "nats-0", []string{"events.>"}, 10000, 134000000, 134217728,
			arr{jszConsumer("market-store-events", "nats-0", []string{"events.>"}, 0)}),
		jszStream(server, "SCHWAB_MARKET", "nats-2", []string{"market.quote.>", "market.option.>"}, 900000, 290000000, 1073741824,
			arr{jszConsumer("market-store", "nats-2", []string{"market.quote.>"}, 5), jszConsumer("market-store-options", "nats-1", []string{"market.option.>"}, 0)}),
		jszStream(server, "SCHWAB_TOKENS", "nats-1", []string{"tokens.>"}, 0, 0, -1,
			arr{jszConsumer("go-notify", "nats-1", []string{"tokens.>"}, 0)}),
	}}}}
}

func pvc(ns, name, sc, capacity string, created time.Duration) obj {
	return obj{"metadata": obj{"namespace": ns, "name": name, "creationTimestamp": ago(created)},
		"spec": obj{"storageClassName": sc}, "status": obj{"phase": "Bound", "capacity": obj{"storage": capacity}}}
}

func lhVolume(name, ns, pvc, state string, replicas int) obj {
	return obj{"metadata": obj{"name": name}, "spec": obj{"numberOfReplicas": replicas},
		"status": obj{"actualSize": 3000000000, "robustness": "healthy", "state": state,
			"kubernetesStatus": obj{"namespace": ns, "pvcName": pvc}}}
}

func engine(vol string, modes obj) obj {
	return obj{"spec": obj{"volumeName": vol, "active": true}, "status": obj{"replicaModeMap": modes}}
}

func node(name, ip string) obj {
	return obj{"metadata": obj{"name": name}, "status": obj{
		"conditions": arr{obj{"type": "MemoryPressure", "status": "False"}, obj{"type": "Ready", "status": "True"}},
		"addresses":  arr{obj{"type": "InternalIP", "address": ip}, obj{"type": "Hostname", "address": name}},
		"images":     arr{obj{"sizeBytes": 100000000}, obj{"sizeBytes": 50000000}}}}
}

func pod(ns, name, phase, owner string, containers []string, claims ...string) obj {
	cs := arr{}
	for _, c := range containers {
		cs = append(cs, obj{"name": c})
	}
	vols := arr{obj{"name": "tmp", "emptyDir": obj{}}}
	for _, c := range claims {
		vols = append(vols, obj{"name": "data", "persistentVolumeClaim": obj{"claimName": c}})
	}
	md := obj{"namespace": ns, "name": name}
	if owner != "" {
		k, n, _ := strings.Cut(owner, "/")
		md["ownerReferences"] = arr{obj{"kind": k, "name": n}}
	}
	return obj{"metadata": md, "status": obj{"phase": phase}, "spec": obj{"containers": cs, "volumes": vols}}
}

func backup(cluster, phase string, stopped time.Duration) obj {
	st := obj{"phase": phase}
	if phase == "completed" {
		st["stoppedAt"] = ago(stopped)
	}
	return obj{"spec": obj{"cluster": obj{"name": cluster}}, "status": st}
}

func snap(node, loc string, size string, created time.Duration, ready bool) obj {
	name := node + "-" + strings.NewReplacer("://", "-", "/", "-").Replace(loc[len(loc)-min(len(loc), 12):])
	return obj{"metadata": obj{"name": name}, "spec": obj{"location": loc, "nodeName": node},
		"status": obj{"size": size, "creationTime": ago(created), "readyToUse": ready}}
}

const vtMetrics = `# HELP vt_data_size_bytes size
# TYPE vt_data_size_bytes gauge
vt_data_size_bytes{type="indexdb"} 1000000
vt_data_size_bytes{type="storage"} 200000000
# TYPE vt_rows_ingested_total counter
vt_rows_ingested_total{type="internalinsert_index"} 5000
vt_rows_ingested_total{type="opentelemetry_traces_otlphttp_protobuf"} 9000000
# TYPE vt_bytes_ingested_total counter
vt_bytes_ingested_total{type="opentelemetry_traces_otlphttp_protobuf"} 7000000000
# TYPE vt_rows_dropped_total counter
vt_rows_dropped_total{reason="debug"} 0
vt_rows_dropped_total{reason="too_many_fields"} 2
# TYPE process_start_time_seconds gauge
process_start_time_seconds %d
# TYPE flag gauge
flag{name="retention.maxDiskSpaceUsageBytes", value="5GiB", is_set="true"} 1
flag{name="retentionPeriod", value="3d", is_set="true"} 1
`

var fixed = map[string][]byte{
	"sql catalog": js(arr{
		obj{"name": "migrations.schema_migrations", "kind": "table", "bytes": 16384, "rows": 9, "rls": false},
		obj{"name": "public.account_ledger", "kind": "table", "bytes": 81920, "rows": 30, "rls": true},
		obj{"name": "public.candles_1h", "kind": "cagg", "bytes": 50000000, "rows": nil, "rls": false},
		obj{"name": "public.events_current", "kind": "view", "bytes": 0, "rows": nil, "rls": false},
		obj{"name": "public.orders", "kind": "table", "bytes": 245760, "rows": -1, "rls": false},
		obj{"name": "public.quotes", "kind": "hypertable", "bytes": 2000000000, "rows": 150000000, "rls": false},
	}),
	"sql jobs": js(arr{
		obj{"id": 1, "schema": "_timescaledb_functions", "proc": "policy_telemetry", "hypertable": nil, "every": 86400, "scheduled": true, "never": false,
			"last_success": ago(day), "last_status": "Success", "failures": 22, "settings": obj{}, "setting_keys": arr{}},
		obj{"id": 1001, "schema": "_timescaledb_functions", "proc": "policy_compression", "hypertable": "public.quotes", "every": 43200, "scheduled": true, "never": false,
			"last_success": ago(6 * time.Hour), "last_status": "Success", "failures": 0, "settings": obj{"compress_after": 604800}, "setting_keys": arr{"compress_after"}},
		obj{"id": 1002, "schema": "_timescaledb_functions", "proc": "policy_retention", "hypertable": "public.quotes", "every": 86400, "scheduled": false, "never": false,
			"last_success": nil, "last_status": nil, "failures": 0, "settings": obj{"drop_after": 129600}, "setting_keys": arr{"drop_after"}},
		obj{"id": 1004, "schema": "_timescaledb_functions", "proc": "policy_refresh_continuous_aggregate", "hypertable": "_timescaledb_internal._materialized_hypertable_5", "every": 300, "scheduled": true, "never": false,
			"last_success": ago(5 * time.Minute), "last_status": "Success", "failures": 1, "settings": obj{"start_offset": 86400, "end_offset": 300}, "setting_keys": arr{"end_offset", "start_offset"}},
		obj{"id": 1005, "schema": "public", "proc": "merge_quote_candles", "hypertable": nil, "every": 3600, "scheduled": true, "never": false,
			"last_success": ago(time.Hour), "last_status": "Failed", "failures": 3, "settings": nil, "setting_keys": nil},
	}),
	"sql caggs":       js(arr{obj{"view": "public.candles_1h", "mat": "_timescaledb_internal._materialized_hypertable_5"}}),
	"sql compression": js(arr{obj{"ht": "public.quotes", "chunks": 60, "compressed": 58, "before": 9000000000, "after": 1800000000}}),
	"sql chunk-span":  js(arr{obj{"ht": "public.quotes", "bytes": 1800000000, "days": 406}}),
	"pods": js(obj{"items": arr{
		pod("schwab-ddowell", "timescaledb-1", "Running", "Cluster/timescaledb", []string{"postgres"}, "timescaledb-1"),
		pod("schwab-ddowell", "go-paper-trader-7d9f-abcde", "Running", "ReplicaSet/go-paper-trader-7d9f", []string{"go-paper-trader"}),
		pod("observability", "vmsingle-vmstack-5c4-xyz", "Running", "ReplicaSet/vmsingle-vmstack-5c4", []string{"vmsingle"}, "vmsingle-vmstack"),
		pod("observability", "victoria-logs-victoria-logs-single-server-0", "Running", "StatefulSet/victoria-logs-victoria-logs-single-server", []string{"vlogs"}, "server-volume-victoria-logs-victoria-logs-single-server-0"),
		pod("observability", "victoria-traces-vt-single-server-0", "Running", "StatefulSet/victoria-traces-vt-single-server", []string{"vtraces"}, "server-volume-victoria-traces-vt-single-server-0"),
		pod("openbao", "openbao-0", "Running", "StatefulSet/openbao", []string{"openbao"}, "data-openbao-0"),
		pod("schwab-ddowell", "backfill-29000000-zzz", "Succeeded", "Job/backfill-29000000", []string{"backfill"}),
	}}),
	"pvcs": js(obj{"items": arr{
		pvc("observability", "server-volume-victoria-logs-victoria-logs-single-server-0", "longhorn", "10Gi", 200*day),
		pvc("observability", "server-volume-victoria-traces-vt-single-server-0", "longhorn", "8Gi", 20*day),
		pvc("observability", "vmsingle-vmstack", "longhorn", "20Gi", 250*day),
		pvc("openbao", "data-openbao-0", "local-path", "1Gi", 250*day),
		pvc("schwab-ddowell", "timescaledb-1", "longhorn", "8Gi", 250*day),
	}}),
	"longhorn-volumes": js(obj{"items": arr{
		lhVolume("pvc-1", "schwab-ddowell", "timescaledb-1", "attached", 2),
		lhVolume("pvc-2", "observability", "vmsingle-vmstack", "attached", 2),
		lhVolume("pvc-3", "observability", "server-volume-victoria-logs-victoria-logs-single-server-0", "attached", 2),
		lhVolume("pvc-4", "observability", "server-volume-victoria-traces-vt-single-server-0", "attached", 2),
		obj{"metadata": obj{"name": "pvc-orphan"}, "spec": obj{"numberOfReplicas": 1}, "status": obj{"actualSize": 0, "robustness": "unknown", "state": "detached"}},
	}}),
	"longhorn-engines": js(obj{"items": arr{
		engine("pvc-1", obj{"r1": "RW", "r2": "RW"}), engine("pvc-2", obj{"r3": "RW", "r4": "RW"}),
		engine("pvc-3", obj{"r5": "RW", "r6": "RW"}), engine("pvc-4", obj{"r7": "RW", "r8": "RW"}),
	}}),
	"nodes": js(obj{"items": arr{node("dpi1", "10.0.0.1"), node("tpi1", "10.0.0.2"), node("fw1", "10.0.0.3")}}),
	// fw1 is a node Longhorn does not manage
	"longhorn-nodes": js(obj{"items": arr{obj{"metadata": obj{"name": "dpi1"}}, obj{"metadata": obj{"name": "tpi1"}}}}),
	"backups": js(obj{"items": arr{
		backup("timescaledb", "completed", 2*day), backup("timescaledb", "completed", day), backup("timescaledb", "failed", 3*day),
		backup("other", "completed", time.Hour),
	}}),
	"cnpg-cluster": js(obj{"metadata": obj{"name": "timescaledb", "namespace": "schwab-ddowell", "uid": "cl-1"}, "status": obj{"firstRecoverabilityPoint": ago(14 * day), "lastSuccessfulBackup": ago(day),
		"lastFailedBackup": ago(3 * day), "conditions": arr{obj{"type": "Ready", "status": "True"}, obj{"type": "ContinuousArchiving", "status": "True"}}}}),
	"scheduled-backups": js(obj{"items": arr{obj{"spec": obj{"cluster": obj{"name": "timescaledb"}, "suspend": false}}}}),
	"cronjob": js(obj{"metadata": obj{"name": "openbao-snapshot", "namespace": "openbao", "uid": "cj-1"}, "spec": obj{"schedule": "0 3 * * *", "suspend": false},
		"status": obj{"lastScheduleTime": ago(9 * time.Hour), "lastSuccessfulTime": ago(9 * time.Hour)}}),
	"jobs": js(obj{"items": arr{
		obj{"metadata": obj{"name": "openbao-snapshot-1", "creationTimestamp": ago(33 * time.Hour), "ownerReferences": arr{obj{"kind": "CronJob", "name": "openbao-snapshot", "uid": "cj-1"}}},
			"status": obj{"conditions": arr{obj{"type": "Failed", "status": "True"}}}},
		obj{"metadata": obj{"name": "openbao-snapshot-2", "creationTimestamp": ago(9 * time.Hour), "ownerReferences": arr{obj{"kind": "CronJob", "name": "openbao-snapshot", "uid": "cj-1"}}},
			"status": obj{"succeeded": 1, "conditions": arr{obj{"type": "Complete", "status": "True"}}}},
	}}),
	"etcd": js(obj{"items": arr{
		snap("dpi2", "file:///var/lib/rancher/k3s/server/db/snapshots/a", "12Mi", 12*time.Hour, true),
		snap("dpi2", "file:///var/lib/rancher/k3s/server/db/snapshots/b", "12Mi", 24*time.Hour, true),
		snap("dpi3", "file:///var/lib/rancher/k3s/server/db/snapshots/c", "12Mi", 12*time.Hour, true),
		snap("dpi3", "s3://bucket/c", "12Mi", 12*time.Hour, true),
		snap("dpi3", "file:///var/lib/rancher/k3s/server/db/snapshots/d", "0", 2*time.Hour, false),
	}}),
	"vm-tsdb": js(obj{"status": "success", "data": obj{"totalSeries": 120000,
		"seriesCountByMetricName": arr{obj{"name": "kube_pod_status_phase", "value": 600}, obj{"name": "up", "value": 40}}}}),
	"logsql": []byte(`{"rows":"874366","namespace":"schwab-ddowell","container":"go-paper-trader"}
{"rows":"92708","namespace":"argocd","container":"notifications-controller"}
`),
	"vt-metrics": []byte(fmt.Sprintf(vtMetrics, now.Add(-10*day).Unix())),
}

// contracts is one contract per measure kind, declaring what the world's
// streams carry.
func contracts() []*contract.Contract {
	mk := func(id, kind, target, timeCol string, extra ...contract.Prop) *contract.Contract {
		m := map[string]any{"kind": kind, "target": target}
		if timeCol != "" {
			m["timeColumn"] = timeCol
		}
		c := &contract.Contract{ID: id, Name: id, Path: "", Custom: append([]contract.Prop{{Property: "measure", Value: m}}, extra...)}
		if strings.Contains(target, ".") && !strings.Contains(target, "/") {
			c.Schema = []contract.Object{{Name: target, PhysicalName: target}}
		}
		return c
	}
	consumer := func(stream, name string, filters ...string) map[string]any {
		fs := []any{}
		for _, f := range filters {
			fs = append(fs, f)
		}
		return map[string]any{"measure": "consumer.filters", "subject": name, "equals": fs}
	}
	claims := func(cl ...map[string]any) contract.Prop {
		l := []any{}
		for _, c := range cl {
			l = append(l, c)
		}
		return contract.Prop{Property: "claims", Value: l}
	}
	subjects := func(s ...any) map[string]any {
		return map[string]any{"measure": "stream.subjects.subjects", "equals": s}
	}
	return []*contract.Contract{
		mk("nats.events", "nats-stream", "EVENTS", "", claims(subjects("events.>"), consumer("EVENTS", "market-store-events", "events.>"),
			map[string]any{"measure": "stream.config.maxAge", "equals": "168h"})),
		mk("nats.market", "nats-stream", "SCHWAB_MARKET", "", claims(subjects("market.quote.>", "market.option.>"),
			consumer("SCHWAB_MARKET", "market-store", "market.quote.>"), consumer("SCHWAB_MARKET", "market-store-options", "market.option.>"))),
		mk("nats.tokens", "nats-stream", "SCHWAB_TOKENS", "", claims(subjects("tokens.>"), consumer("SCHWAB_TOKENS", "go-notify", "tokens.>"))),
		mk("db.quotes", "hypertable", "public.quotes", "time"),
		mk("db.orders", "table", "public.orders", "created_at"),
		mk("db.ledger", "table", "public.account_ledger", ""),
		mk("db.migrations", "table", "migrations.schema_migrations", ""),
		mk("db.candles_1h", "cagg", "public.candles_1h", ""),
		mk("db.events_current", "view", "public.events_current", ""),
		mk("obs.vm", "victoriametrics", "observability/vmsingle-vmstack", ""),
		mk("obs.vl", "victorialogs", "observability/victoria-logs-victoria-logs-single-server", ""),
		mk("obs.vt", "victoriatraces", "observability/victoria-traces-vt-single-server", ""),
		mk("platform.openbao", "pvc", "openbao/data-openbao-0", ""),
		mk("backups.cnpg", "cnpg-backup", "schwab-ddowell/timescaledb", ""),
		mk("backups.openbao", "cronjob", "openbao/openbao-snapshot", ""),
		mk("backups.etcd", "etcd-snapshots", "-", ""),
	}
}

func collector(w *world) *Collector {
	return &Collector{R: w, Cfg: DefaultConfig, Contracts: contracts(), Now: func() time.Time { return now }}
}
