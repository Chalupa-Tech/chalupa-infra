package collect

import (
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	names "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/inventory"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// world is a healthy fake cluster: every read the collector makes has an
// answer shaped like the real one, with values that exercise every recipe.
// Tests change one answer (fault injection, sentinels, acceptance cases)
// through edit, keyed by the route the call takes.
type world struct {
	edit  func(route string, body []byte) ([]byte, error)
	calls []string
	// asked is each call's arguments, joined, by route
	asked map[string][]string
	// restarts and pods are the database pod's successive restart counts
	// and names (before and after the collection).
	restarts []int64
	pods     []string
	uids     []string
	// started is the database server's successive start times, one per
	// SQL read; tokens edits a SQL answer after its bracket is added.
	started []string
	tokens  func(route string, body []byte) ([]byte, error)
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
	case strings.Contains(j, "/jsz"), strings.Contains(j, "/varz"):
		for _, s := range []string{"nats-0", "nats-1", "nats-2"} {
			if strings.Contains(j, " exec "+s+" ") {
				if strings.Contains(j, "/varz") {
					return "varz " + s
				}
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
		case strings.Contains(j, " as hop_rows,"):
			return "sql hop " + guardTarget(j)
		}
	case strings.Contains(j, "/api/v1/query?nocache=1&query="):
		u, _ := url.Parse(j[strings.Index(j, "/api/v1/query"):])
		if q := u.Query().Get("query"); !strings.HasPrefix(q, "{__name__=~") {
			return "promql " + q
		}
		return "vt-store"
	case strings.Contains(j, "/api/v1/status/tsdb"):
		return "vm-tsdb"
	case strings.Contains(j, "/select/logsql/query"):
		return "logsql"
	case strings.Contains(j, "get endpointslices.discovery.k8s.io -l kubernetes.io/service-name="):
		_, n, _ := strings.Cut(j, "service-name=")
		n, _, _ = strings.Cut(n, " ")
		return "endpoint " + n
	case strings.HasPrefix(j, "-n observability get pods "):
		n, _, _ := strings.Cut(strings.TrimPrefix(j, "-n observability get pods "), " ")
		return "pod " + n
	case strings.HasPrefix(j, "get pods "):
		return "pods"
	case strings.HasPrefix(j, "get persistentvolumeclaims "):
		return "pvcs"
	case strings.HasPrefix(j, "get persistentvolumes "):
		return "pvs"
	case strings.HasPrefix(j, "get replicasets.apps "):
		return "replicasets"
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
	case strings.Contains(j, "get cronjobs.batch"):
		return "cronjob"
	case strings.Contains(j, "get jobs.batch"):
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
	if w.asked == nil {
		w.asked = map[string][]string{}
	}
	w.asked[r] = append(w.asked[r], strings.Join(args, " "))
	body, err := w.answer(r)
	if err != nil {
		return nil, err
	}
	body = complete(r, args, body)
	if w.edit != nil {
		if body, err = w.edit(r, body); err != nil {
			return body, err
		}
		body = complete(r, args, body) // objects an edit added

	}
	if strings.HasPrefix(r, "sql ") {
		// psql prints the bracket token, the rows, the token again
		tok := w.token(r)
		body = []byte(tok + "\n" + string(body) + "\n" + tok + "\n")
		if w.tokens != nil {
			return w.tokens(r, body)
		}
	}
	return body, nil
}

// token is the bracket token the database prints around a read: the
// server's start time and the database's oid, and for a guarded scan the
// target's oid as the catalog gives it.
func (w *world) token(r string) string {
	t := obj{"started": next(&w.started, "2026-12-01T00:00:00.000000Z"), "db": "16384"}
	if strings.HasPrefix(r, "sql count ") || strings.HasPrefix(r, "sql time-range ") || strings.HasPrefix(r, "sql hop ") {
		target := r[strings.LastIndex(r, " ")+1:]
		t["rel"], t["parts"], t["guard"] = oidOf(target), arr{oidOf(target)}, true
	}
	return string(js(t))
}

// oidOf is a relation's oid in the world's catalog.
func oidOf(name string) string {
	var rows []obj
	_ = json.Unmarshal(fixed["sql catalog"], &rows)
	for i, r := range rows {
		if r["name"] == name {
			return fmt.Sprint(20000 + i)
		}
	}
	return "0"
}

// complete gives the world's Kubernetes objects what the API server
// writes on every object (kind, uid, namespace, controller references
// with uids) and serves what is derived from them (PersistentVolumes,
// ReplicaSets, a NATS server's /varz), so the fixtures stay short.
func complete(r string, args []string, body []byte) []byte {
	kinds := map[string]string{"pods": "Pod", "pvcs": "PersistentVolumeClaim", "pvs": "PersistentVolume", "replicasets": "ReplicaSet",
		"longhorn-volumes": "Volume", "longhorn-engines": "Engine", "longhorn-nodes": "Node", "nodes": "Node",
		"backups": "Backup", "scheduled-backups": "ScheduledBackup", "cnpg-cluster": "Cluster", "cronjob": "CronJob", "jobs": "Job",
		"etcd": "ETCDSnapshotFile", "db-primary": "Pod"}
	kind, ok := kinds[r]
	if strings.HasPrefix(r, "pod ") {
		kind, ok = "Pod", true
	}
	if !ok {
		return body
	}
	apiVersions := map[string]string{"replicasets": "apps/v1", "longhorn-volumes": "longhorn.io/v1beta2", "longhorn-engines": "longhorn.io/v1beta2",
		"longhorn-nodes": "longhorn.io/v1beta2", "backups": "postgresql.cnpg.io/v1", "scheduled-backups": "postgresql.cnpg.io/v1",
		"cnpg-cluster": "postgresql.cnpg.io/v1", "cronjob": "batch/v1", "jobs": "batch/v1", "etcd": "k3s.cattle.io/v1"}
	apiVersion := apiVersions[r]
	if apiVersion == "" {
		apiVersion = "v1"
	}
	cluster := r == "pvs" || r == "nodes" || r == "etcd"
	ns := ""
	for i, a := range args {
		if a == "-n" && i+1 < len(args) {
			ns = args[i+1]
		}
	}
	var v obj
	if json.Unmarshal(body, &v) != nil {
		return body
	}
	fill := func(i int, o obj) {
		if _, ok := o["kind"]; !ok {
			o["kind"] = kind
		}
		if _, ok := o["apiVersion"]; !ok {
			o["apiVersion"] = apiVersion
		}
		md, _ := o["metadata"].(obj)
		if md == nil {
			md = obj{}
			o["metadata"] = md
		}
		if _, ok := md["name"]; !ok {
			md["name"] = fmt.Sprintf("%s-%d", strings.ToLower(kind), i)
		}
		if _, ok := md["namespace"]; !ok && !cluster {
			md["namespace"] = ns
		}
		if _, ok := md["uid"]; !ok {
			md["uid"] = uidOf(kind, fmt.Sprint(md["namespace"]), fmt.Sprint(md["name"]))
		}
		if _, ok := md["labels"]; !ok && r == "db-primary" {
			md["labels"] = obj{"cnpg.io/cluster": "timescaledb", "cnpg.io/instanceRole": "primary"}
		}
		refs, _ := md["ownerReferences"].([]any)
		for _, x := range refs {
			ref := x.(obj)
			if _, ok := ref["controller"]; !ok {
				ref["controller"] = true
			}
			if _, ok := ref["uid"]; !ok {
				ref["uid"] = uidOf(fmt.Sprint(ref["kind"]), fmt.Sprint(md["namespace"]), fmt.Sprint(ref["name"]))
			}
		}
	}
	if items, ok := v["items"].([]any); ok {
		// kubectl's envelope: one whole list
		if _, ok := v["kind"]; !ok {
			v["kind"], v["apiVersion"] = "List", "v1"
		}
		if _, ok := v["metadata"]; !ok {
			v["metadata"] = obj{"resourceVersion": ""}
		}
		for i, x := range items {
			if o, ok := x.(obj); ok {
				fill(i, o)
			}
		}
	} else {
		fill(0, v)
	}
	return js(v)
}

func uidOf(kind, ns, name string) string { return "uid-" + kind + "-" + ns + "-" + name }

// derived answers the reads the fixtures imply: a PersistentVolume for
// every bound claim (a Longhorn CSI volume when a Longhorn volume's
// kubernetesStatus names the claim, a host path otherwise), and the
// ReplicaSet behind every pod a ReplicaSet owns, controlled by its
// Deployment.
func derived(r string) ([]byte, bool) {
	switch r {
	case "pvs":
		var pvcs, lh obj
		_ = json.Unmarshal(fixed["pvcs"], &pvcs)
		_ = json.Unmarshal(fixed["longhorn-volumes"], &lh)
		handle := map[string]string{}
		for _, x := range lh["items"].([]any) {
			v := x.(obj)
			if ks, ok := v["status"].(obj)["kubernetesStatus"].(obj); ok {
				handle[fmt.Sprint(ks["namespace"])+"/"+fmt.Sprint(ks["pvcName"])] = v["metadata"].(obj)["name"].(string)
			}
		}
		items := arr{}
		for _, x := range pvcs["items"].([]any) {
			c := x.(obj)
			md := c["metadata"].(obj)
			ns, name := md["namespace"].(string), md["name"].(string)
			pv := obj{"metadata": obj{"name": pvName(ns, name)}, "spec": obj{"claimRef": obj{"namespace": ns, "name": name, "uid": uidOf("PersistentVolumeClaim", ns, name)}}}
			if h, ok := handle[ns+"/"+name]; ok {
				pv["spec"].(obj)["csi"] = obj{"driver": "driver.longhorn.io", "volumeHandle": h}
			} else {
				pv["spec"].(obj)["hostPath"] = obj{"path": "/var/lib/rancher/k3s/storage/" + name}
			}
			items = append(items, pv)
		}
		return js(obj{"items": items}), true
	case "replicasets":
		var pods obj
		_ = json.Unmarshal(fixed["pods"], &pods)
		items := arr{}
		for _, x := range pods["items"].([]any) {
			md := x.(obj)["metadata"].(obj)
			refs, _ := md["ownerReferences"].([]any)
			for _, y := range refs {
				ref := y.(obj)
				if ref["kind"] != "ReplicaSet" {
					continue
				}
				n := ref["name"].(string)
				dep := n[:strings.LastIndex(n, "-")]
				items = append(items, obj{"metadata": obj{"name": n, "namespace": md["namespace"],
					"ownerReferences": arr{obj{"kind": "Deployment", "name": dep}}}})
			}
		}
		return js(obj{"items": items}), true
	}
	return nil, false
}

func pvName(ns, name string) string { return "pv-" + ns + "-" + name }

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

// The labels a store's "sum by (job, instance)" answer carries.
var (
	vmStore = []string{"job", "vmsingle-vmstack", "instance", "10.42.5.93:8428"}
	vlStore = []string{"job", "victoria-logs-victoria-logs-single-server", "instance", "10.42.7.167:9428"}
)

// natsRateLabels are the labels increase() keeps of the exporter's
// nats_stream_last_seq series, on the server named.
func natsRateLabels(stream, server string) []string {
	return []string{"account", "$G", "account_id", "$G", "cluster", "nats", "job", "nats/nats", "pod", server,
		"server_name", server, "server_id", "SRV" + server, "stream_name", stream, "stream_leader", server, "is_stream_leader", "true"}
}

// leaderSeries is the selector of a stream's own series on its leader.
func leaderSeries(stream, server string) string {
	return fmt.Sprintf(`nats_stream_last_seq{stream_name=%q,account="$G",server_name=%q,server_id=%q,is_stream_leader="true"}`, stream, server, "SRV"+server)
}

// usedOn is a kubelet's reading of a claim's volume, rootOn a node
// exporter's of its root filesystem, diskOn a Longhorn manager's of a disk.
func usedOn(v, ns, claim string) obj {
	return sample(v, "job", "kubelet", "metrics_path", "/metrics", "instance", "10.0.0.1:10250", "node", "dpi1", "namespace", ns, "persistentvolumeclaim", claim)
}

func rootOn(v, instance string) obj {
	return sample(v, "job", "node-exporter", "instance", instance, "device", "/dev/nvme0n1p2", "fstype", "ext4", "mountpoint", "/")
}

func diskOn(v, node, disk string) obj {
	return sample(v, "job", "longhorn-backend", "node", node, "disk", disk)
}

// promAnswers maps a query substring to its answer; the first match wins.
var promAnswers = []struct {
	match string
	body  []byte
}{
	// the quote hop, its day ending 10 minutes before now: 78,802 published
	// over the day, 200 in the two minutes around its end and 172 around its
	// start (each read at its own instant, so a wrong one finds no answer)
	// one producer series over the day, present in each minute around both ends
	{fmt.Sprintf(`count_over_time(schwab_feed_nats_publishes_total{namespace="schwab-ddowell",type="quote"}[1d] @ %d)`, now.Unix()-600), vector(sample("1", "type", "quote"))},
	{fmt.Sprintf(`type="quote"}[2m] @ %d)`, now.Unix()-600+60), vector(sample("200", "type", "quote"))},
	{fmt.Sprintf(`type="quote"}[2m] @ %d)`, now.Unix()-600-86400+60), vector(sample("172", "type", "quote"))},
	{fmt.Sprintf(`type="quote"}[1d] @ %d)`, now.Unix()-600), vector(sample("78802", "type", "quote"))},
	// used and available: less than the claims' sizes, by the filesystems' own tables
	{`kubelet_volume_stats_used_bytes{job="kubelet"} + kubelet_volume_stats_available_bytes{job="kubelet"}`, vector(
		usedOn("8300000000", "schwab-ddowell", "timescaledb-1"),
		usedOn("20600000000", "observability", "vmsingle-vmstack"),
		usedOn("10000000000", "observability", "server-volume-victoria-logs-victoria-logs-single-server-0"),
		usedOn("8200000000", "observability", "server-volume-victoria-traces-vt-single-server-0"),
		usedOn("140000000000", "openbao", "data-openbao-0"))},
	{`kubelet_volume_stats_used_bytes{job="kubelet"} offset 30d`, vector(
		usedOn("1000000000", "schwab-ddowell", "timescaledb-1"),
		usedOn("4000000000", "observability", "vmsingle-vmstack"),
		usedOn("1000000000", "observability", "server-volume-victoria-logs-victoria-logs-single-server-0"),
		usedOn("100000000", "observability", "server-volume-victoria-traces-vt-single-server-0"))},
	{`kubelet_volume_stats_used_bytes{job="kubelet"} offset 7d`, vector(
		usedOn("2000000000", "schwab-ddowell", "timescaledb-1"),
		usedOn("4500000000", "observability", "vmsingle-vmstack"),
		usedOn("1500000000", "observability", "server-volume-victoria-logs-victoria-logs-single-server-0"),
		usedOn("150000000", "observability", "server-volume-victoria-traces-vt-single-server-0"))},
	{`kubelet_volume_stats_used_bytes{job="kubelet"}`, vector(
		usedOn("2700000000", "schwab-ddowell", "timescaledb-1"),
		usedOn("4600000000", "observability", "vmsingle-vmstack"),
		usedOn("2000000000", "observability", "server-volume-victoria-logs-victoria-logs-single-server-0"),
		usedOn("200000000", "observability", "server-volume-victoria-traces-vt-single-server-0"),
		usedOn("50000000000", "openbao", "data-openbao-0"))},
	{`node_filesystem_size_bytes`, vector(rootOn("250000000000", "10.0.0.1:9100"), rootOn("250000000000", "10.0.0.2:9100"))},
	{`node_filesystem_avail_bytes`, vector(rootOn("100000000000", "10.0.0.1:9100"), rootOn("90000000000", "10.0.0.2:9100"))},
	{`longhorn_disk_capacity_bytes`, vector(diskOn("200000000000", "tpi1", "disk-a"), diskOn("150000000000", "dpi1", "disk-a"), diskOn("50000000000", "dpi1", "disk-b"))},
	{`longhorn_disk_usage_bytes`, vector(diskOn("50000000000", "tpi1", "disk-a"), diskOn("40000000000", "dpi1", "disk-a"), diskOn("20000000000", "dpi1", "disk-b"))},
	// the store holds the kubelet's scrapes of 7 and 30 days back
	{`up{job="kubelet"} offset`, vector(sample("4", "job", "kubelet"))},
	{`(count by (job) (up{job="vmsingle-vmstack"}))[1d:1h] @`, vector(sample("24", "job", "vmsingle-vmstack"))},
	{`up{job="vmsingle-vmstack"} offset`, vector(sample("1", "job", "vmsingle-vmstack"))},
	{`process_start_time_seconds{job="vmsingle-vmstack"}`, vector(sample(fmt.Sprint(now.Add(-5*day).Unix()), vmStore...))},
	{`process_start_time_seconds{job="victoria-logs-victoria-logs-single-server"}`, vector(sample(fmt.Sprint(now.Add(-5*day).Unix()), vlStore...))},
	{`count by (job, instance) (count_over_time(vm_`, vector(sample("1", vmStore...))},
	{`count by (job, instance) (count_over_time(vl_`, vector(sample("1", vlStore...))},
	{`count by (job, instance) (vm_`, vector(sample("1", vmStore...))},
	{`count by (job, instance) (vl_`, vector(sample("1", vlStore...))},
	{`cnpg_pg_database_size_bytes{datname="market",namespace="schwab-ddowell",pod="timescaledb-1"} offset 7d`, vector(sample("2000000000", dbLabels...))},
	{`cnpg_pg_database_size_bytes`, vector(sample("2600000000", dbLabels...))},
	// each stream's leader's own series (jszStreams below names the
	// leaders): what it counted over the day, and its sequence number at
	// the day's two ends
	{"increase(" + leaderSeries("EVENTS", "nats-0"), vector(sample("2000", natsRateLabels("EVENTS", "nats-0")...))},
	{"increase(" + leaderSeries("SCHWAB_MARKET", "nats-2"), vector(sample("500000", natsRateLabels("SCHWAB_MARKET", "nats-2")...))},
	{"increase(" + leaderSeries("SCHWAB_TOKENS", "nats-1"), vector(sample("3", natsRateLabels("SCHWAB_TOKENS", "nats-1")...))},
	{leaderSeries("EVENTS", "nats-0") + " offset 1d", vector(sample("98000", natsRateLabels("EVENTS", "nats-0")...))},
	{leaderSeries("SCHWAB_MARKET", "nats-2") + " offset 1d", vector(sample("8500000", natsRateLabels("SCHWAB_MARKET", "nats-2")...))},
	{leaderSeries("SCHWAB_TOKENS", "nats-1") + " offset 1d", vector(sample("37", natsRateLabels("SCHWAB_TOKENS", "nats-1")...))},
	{leaderSeries("EVENTS", "nats-0"), vector(sample("100000", natsRateLabels("EVENTS", "nats-0")...))},
	{leaderSeries("SCHWAB_MARKET", "nats-2"), vector(sample("9000000", natsRateLabels("SCHWAB_MARKET", "nats-2")...))},
	{leaderSeries("SCHWAB_TOKENS", "nats-1"), vector(sample("40", natsRateLabels("SCHWAB_TOKENS", "nats-1")...))},
	{`vm_data_size_bytes`, vector(sample("4000000000", vmStore...))},
	{`vm_rows_added_to_storage_total`, vector(sample("90000000", vmStore...))},
	{`flag{name="retentionPeriod",job="vmsingle-vmstack"}`, vector(sample("1", "name", "retentionPeriod", "job", "vmsingle-vmstack", "instance", "10.42.5.93:8428", "value", "30d"))},
	{`flag{name="retentionPeriod",job="victoria-logs-victoria-logs-single-server"}`, vector(sample("1", "name", "retentionPeriod", "job", "victoria-logs-victoria-logs-single-server", "instance", "10.42.7.167:9428", "value", "14d"))},
	{`vl_data_size_bytes`, vector(sample("1900000000", vlStore...))},
	{`vl_rows_ingested_total`, vector(sample("2500000", vlStore...))},
	{`vl_bytes_ingested_total`, vector(sample("900000000", vlStore...))},
	{`vl_rows_dropped_total`, vector(sample("0", vlStore...))},
	{`vl_storage_log_min_timestamp_seconds`, vector(sample(fmt.Sprint(now.Add(-14*day).Unix()), vlStore...))},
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
	case strings.HasPrefix(r, "pod "):
		var pods obj
		_ = json.Unmarshal(fixed["pods"], &pods)
		for _, x := range pods["items"].([]any) {
			if x.(obj)["metadata"].(obj)["name"] == strings.TrimPrefix(r, "pod ") {
				return js(x), nil
			}
		}
		return nil, fmt.Errorf("no pod %s", r)
	case strings.HasPrefix(r, "endpoint "):
		return endpointSlice(strings.TrimPrefix(r, "endpoint ")), nil
	case strings.HasPrefix(r, "varz "):
		s := strings.TrimPrefix(r, "varz ")
		return js(obj{"server_name": s, "server_id": "SRV" + s}), nil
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
	if b, ok := derived(r); ok {
		return b, nil
	}
	switch {
	case strings.HasPrefix(r, "sql count "):
		return js(arr{obj{"n": 1200}}), nil
	case strings.HasPrefix(r, "sql hop "):
		// the rows the quotes table holds of the day the producer counted,
		// each under its own identity
		return js(arr{obj{"hop_rows": 78790, "hop_keys": 78790, "hop_distinct": 78790}}), nil
	case strings.HasPrefix(r, "sql time-range public.orders"):
		// a young table: its oldest row is 2 days old
		return js(arr{obj{"last7": 400, "oldest": ago(2 * day), "newest": ago(time.Hour)}}), nil
	case strings.HasPrefix(r, "sql time-range "):
		return js(arr{obj{"last7": 7000000, "oldest": ago(400 * day), "newest": ago(time.Minute)}}), nil
	}
	return nil, fmt.Errorf("no answer for %s", r)
}

func jszStream(server, name, leader string, subjects []string, msgs, bytes, maxBytes int64, consumers arr) obj {
	reps := arr{}
	for _, s := range []string{"nats-0", "nats-1", "nats-2"} {
		if s != leader {
			reps = append(reps, obj{"name": s, "current": true, "offline": false, "lag": 0})
		}
	}
	// NATS writes Go's zero time as an empty stream's first_ts (seen live,
	// session 466)
	first := ago(3 * day)
	if name == "SCHWAB_MARKET" {
		first = ago(2 * day) // it fills before its oldest message is a week old
	}
	if msgs == 0 {
		first = "0001-01-01T00:00:00Z"
	}
	return obj{"name": name, "created": ago(40 * day),
		"config":          obj{"subjects": subjects, "retention": "limits", "max_age": int64(168 * time.Hour), "max_bytes": maxBytes, "max_msgs": -1, "max_msgs_per_subject": -1, "allow_msg_ttl": false, "allow_rollup_hdrs": false, "discard": "old", "num_replicas": 3},
		"state":           obj{"messages": msgs, "bytes": bytes, "first_ts": first, "consumer_count": len(consumers)},
		"cluster":         obj{"leader": leader, "replicas": reps},
		"consumer_detail": consumers}
}

func jszConsumer(stream, name, leader string, filters []string, pending int64) obj {
	return obj{"stream_name": stream, "name": name, "created": ago(39 * day), "config": obj{"durable_name": name, "filter_subjects": filters},
		"num_pending": pending, "num_ack_pending": 0, "delivered": obj{"last_active": ago(time.Minute)},
		"cluster": obj{"leader": leader}}
}

func jsz(server string) obj {
	return obj{"server_id": "SRV" + server, "accounts": 1, "streams": 3, "account_details": arr{obj{"name": "$G", "stream_detail": arr{
		jszStream(server, "EVENTS", "nats-0", []string{"events.>"}, 10000, 134000000, 134217728,
			arr{jszConsumer("EVENTS", "market-store-events", "nats-0", []string{"events.>"}, 0)}),
		jszStream(server, "SCHWAB_MARKET", "nats-2", []string{"market.quote.>", "market.option.>"}, 900000, 290000000, 1073741824,
			arr{jszConsumer("SCHWAB_MARKET", "market-store", "nats-2", []string{"market.quote.>"}, 5), jszConsumer("SCHWAB_MARKET", "market-store-options", "nats-1", []string{"market.option.>"}, 0)}),
		jszStream(server, "SCHWAB_TOKENS", "nats-1", []string{"tokens.>"}, 0, 0, -1,
			arr{jszConsumer("SCHWAB_TOKENS", "go-notify", "nats-1", []string{"tokens.>"}, 0)}),
	}}}}
}

// dbLabels are the labels of the primary's database size series.
var dbLabels = []string{"datname", "market", "namespace", "schwab-ddowell", "pod", "timescaledb-1"}

// relOIDs are the oids of the world's relations that have jobs.
var relOIDs = map[string]any{"public.quotes": "20005", "public.candles_1h": "20002"}

// relTargets are the oids of the hypertables a policy on each acts on.
var relTargets = map[string]any{"public.quotes": "20005", "public.candles_1h": "20105"}

// tsJob is a row of the jobs query; every job here has run, so it has stats.
func tsJob(id int, proc, policy string, hypertable any, every int, paused, lastSuccess, lastStatus any, failures int, settings any) obj {
	return obj{"id": id, "proc": proc, "policy": policy, "hypertable": hypertable, "oid": relOIDs[fmt.Sprint(hypertable)], "target": relTargets[fmt.Sprint(hypertable)], "every": every, "every_months": false, "paused": paused,
		"last_success": lastSuccess, "last_status": lastStatus, "failures": failures, "has_run": true, "settings": settings}
}

// setting is a policy's setting as the jobs query gives it: its JSON type,
// and PostgreSQL's text of the interval.
func setting(k string, s any) obj {
	t := "string"
	if s == nil {
		t = "null"
	}
	return obj{"k": k, "t": t, "s": s}
}

func pvc(ns, name, sc, capacity string, created time.Duration) obj {
	return obj{"metadata": obj{"namespace": ns, "name": name, "creationTimestamp": ago(created)},
		"spec": obj{"storageClassName": sc, "volumeName": pvName(ns, name)}, "status": obj{"phase": "Bound", "capacity": obj{"storage": capacity}}}
}

func lhVolume(name, ns, pvc, state string, replicas int) obj {
	return obj{"metadata": obj{"name": name}, "spec": obj{"numberOfReplicas": replicas},
		"status": obj{"actualSize": 3000000000, "robustness": "healthy", "state": state,
			"kubernetesStatus": obj{"namespace": ns, "pvcName": pvc}}}
}

func engine(vol string, modes obj) obj {
	// Longhorn marks no controller among an engine's owners
	return obj{"metadata": obj{"name": vol + "-e-0", "ownerReferences": arr{obj{"kind": "Volume", "name": vol, "controller": false, "uid": uidOf("Volume", "longhorn-system", vol)}}},
		"spec": obj{"volumeName": vol, "active": true}, "status": obj{"replicaModeMap": modes}}
}

func node(name, ip string) obj {
	return obj{"metadata": obj{"name": name, "creationTimestamp": ago(200 * day)}, "status": obj{
		"conditions": arr{obj{"type": "MemoryPressure", "status": "False"}, obj{"type": "Ready", "status": "True"}},
		"addresses":  arr{obj{"type": "InternalIP", "address": ip}, obj{"type": "Hostname", "address": name}},
		"images": arr{obj{"names": arr{"docker.io/library/a@sha256:1", "docker.io/library/a:1"}, "sizeBytes": 100000000},
			obj{"names": arr{"docker.io/library/b@sha256:2"}, "sizeBytes": 50000000}}}}
}

func pod(ns, name, phase, owner string, containers []string, claims ...string) obj {
	cs, st := arr{}, arr{}
	state := obj{"running": obj{"startedAt": ago(day)}}
	if phase != "Running" {
		state = obj{"terminated": obj{"exitCode": 0}}
	}
	for _, c := range containers {
		cs = append(cs, obj{"name": c})
		st = append(st, obj{"name": c, "ready": phase == "Running", "state": state})
	}
	vols := arr{obj{"name": "tmp", "emptyDir": obj{}}}
	for _, c := range claims {
		vols = append(vols, obj{"name": "data", "persistentVolumeClaim": obj{"claimName": c}})
	}
	md := obj{"namespace": ns, "name": name, "creationTimestamp": ago(5 * day)}
	if owner != "" {
		k, n, _ := strings.Cut(owner, "/")
		md["ownerReferences"] = arr{obj{"kind": k, "name": n}}
	}
	return obj{"metadata": md, "status": obj{"phase": phase, "podIP": podIP(name), "containerStatuses": st}, "spec": obj{"nodeName": "dpi1", "containers": cs, "volumes": vols}}
}

// podIP is a pod's address: the two stores' are the instances of their own
// metrics (vmStore, vlStore).
func podIP(name string) string {
	switch {
	case strings.HasPrefix(name, "vmsingle-vmstack-"):
		return "10.42.5.93"
	case strings.HasPrefix(name, "victoria-logs-"):
		return "10.42.7.167"
	}
	n := 0
	for _, b := range []byte(name) {
		n = (n*31 + int(b)) % 250
	}
	return fmt.Sprintf("10.42.9.%d", n+1)
}

// lhNode is a node Longhorn manages, with its disks.
func lhNode(name string, disks ...string) obj {
	ds := obj{}
	for _, d := range disks {
		ds[d] = obj{"path": "/var/lib/longhorn", "allowScheduling": true}
	}
	return obj{"metadata": obj{"name": name}, "spec": obj{"disks": ds}}
}

func backup(cluster, phase string, stopped time.Duration) obj {
	st := obj{"phase": phase}
	if phase == "completed" {
		st["stoppedAt"], st["startedAt"], st["backupId"] = ago(stopped), ago(stopped+30*time.Minute), "id-"+cluster+"-"+ago(stopped)
	}
	return obj{"metadata": obj{"creationTimestamp": ago(stopped + time.Hour)}, "spec": obj{"cluster": obj{"name": cluster}}, "status": st}
}

func snap(node, loc string, size string, created time.Duration, ready bool) obj {
	name := node + "-" + strings.NewReplacer("://", "-", "/", "-").Replace(loc[len(loc)-min(len(loc), 12):])
	return obj{"metadata": obj{"name": name}, "spec": obj{"location": loc, "nodeName": node},
		"status": obj{"size": size, "creationTime": ago(created), "readyToUse": ready}}
}

// endpoints are the stores' Services: the pod behind each, and its port.
var endpoints = map[string]struct {
	pod  string
	port int
}{
	"vmsingle-vmstack":                          {"vmsingle-vmstack-5c4-xyz", 8428},
	"victoria-logs-victoria-logs-single-server": {"victoria-logs-victoria-logs-single-server-0", 9428},
}

// endpointSlice is the list of a Service's endpoints as the API server
// gives it, asked for by the Service's name.
func endpointSlice(service string) []byte {
	e, ok := endpoints[service]
	if !ok {
		return js(obj{"kind": "List", "apiVersion": "v1", "metadata": obj{"resourceVersion": ""}, "items": arr{}})
	}
	return js(obj{"kind": "List", "apiVersion": "v1", "metadata": obj{"resourceVersion": ""}, "items": arr{obj{
		"kind": "EndpointSlice", "apiVersion": "discovery.k8s.io/v1",
		"metadata": obj{"name": service + "-tbtww", "namespace": "observability", "uid": uidOf("EndpointSlice", "observability", service),
			"resourceVersion": "158579647", "labels": obj{"kubernetes.io/service-name": service}},
		"endpoints": arr{obj{"addresses": arr{podIP(e.pod)},
			"targetRef": obj{"kind": "Pod", "namespace": "observability", "name": e.pod, "uid": uidOf("Pod", "observability", e.pod)}}},
		"ports": arr{obj{"name": "http", "port": e.port}}}}})
}

// vtSeriesLine is one line of the traces store's own /metrics.
var vtSeriesLine = regexp.MustCompile(`^([a-z_]+)(?:\{(.*)\})? (\S+)$`)

// scrapedVT is text, the traces store's own /metrics, as the metrics store
// answers for it: each series under the labels the scrape adds.
func scrapedVT(text string) []byte {
	var out []obj
	for _, l := range strings.Split(text, "\n") {
		m := vtSeriesLine.FindStringSubmatch(l)
		if m == nil {
			continue
		}
		labels := []string{"__name__", m[1], "job", "victoria-traces-vt-single-server", "namespace", "observability",
			"service", "victoria-traces-vt-single-server", "pod", "victoria-traces-vt-single-server-0", "container", "vtraces", "endpoint", "http",
			"prometheus", "observability/vmstack", "instance", podIP("victoria-traces-vt-single-server-0") + ":10428"}
		for _, p := range regexp.MustCompile(`([a-z_]+)="([^"]*)"`).FindAllStringSubmatch(m[2], -1) {
			labels = append(labels, p[1], p[2])
		}
		out = append(out, sample(m[3], labels...))
	}
	return vector(out...)
}

// vtText is what the traces store exposes.
var vtText = fmt.Sprintf(vtMetrics, now.Add(-10*day).Unix())

const vtMetrics = `# HELP vt_data_size_bytes size
# TYPE vt_data_size_bytes gauge
vt_data_size_bytes{type="indexdb"} 1000000
vt_data_size_bytes{type="storage"} 200000000
# TYPE vt_compressed_data_size_bytes gauge
vt_compressed_data_size_bytes{type="storage/inmemory"} 20000000
vt_compressed_data_size_bytes{type="storage/small"} 80000000
vt_compressed_data_size_bytes{type="storage/big"} 100000000
# TYPE vt_max_disk_space_usage_bytes gauge
vt_max_disk_space_usage_bytes{path="/storage"} 5368709120
# TYPE vt_rows_ingested_total counter
vt_rows_ingested_total{type="internalinsert_index"} 5000
vt_rows_ingested_total{type="opentelemetry_traces_otlphttp_protobuf"} 9000000
# TYPE vt_bytes_ingested_total counter
vt_bytes_ingested_total{type="opentelemetry_traces_otlphttp_protobuf"} 7000000000
# TYPE vt_rows_dropped_total counter
vt_rows_dropped_total{reason="debug"} 0
vt_rows_dropped_total{reason="too_many_fields"} 2
vt_rows_dropped_total{reason="too_big_timestamp"} 0
vt_rows_dropped_total{reason="too_small_timestamp"} 0
# TYPE process_start_time_seconds gauge
process_start_time_seconds %d
# TYPE flag gauge
flag{name="retention.maxDiskSpaceUsageBytes", value="5GiB", is_set="true"} 1
flag{name="retention.maxDiskUsagePercent", value="0", is_set="false"} 1
flag{name="retentionPeriod", value="3d", is_set="true"} 1
`

var fixed = map[string][]byte{
	"sql catalog": js(arr{
		obj{"name": "migrations.schema_migrations", "oid": "20000", "kind": "table", "bytes": 16384, "rows": 9, "not_analyzed": false, "rls": false},
		obj{"name": "public.account_ledger", "oid": "20001", "kind": "table", "bytes": 81920, "rows": 30, "not_analyzed": false, "rls": true},
		obj{"name": "public.candles_1h", "oid": "20002", "target": "20105", "kind": "cagg", "bytes": 50000000, "rows": nil, "not_analyzed": false, "rls": false},
		obj{"name": "public.events_current", "oid": "20003", "kind": "view", "bytes": 0, "rows": nil, "not_analyzed": false, "rls": false},
		obj{"name": "public.orders", "oid": "20004", "kind": "table", "bytes": 245760, "rows": nil, "not_analyzed": true, "rls": false},
		obj{"name": "public.quotes", "oid": "20005", "target": "20005", "kind": "hypertable", "bytes": 2000000000, "rows": 150000000, "not_analyzed": false, "rls": false},
	}),
	"sql jobs": js(arr{
		tsJob(1, "policy_telemetry", "other", nil, 86400, nil, ago(day), "Success", 22, arr{}),
		tsJob(1001, "policy_compression", "compression", "public.quotes", 43200, nil, ago(6*time.Hour), "Success", 0, arr{setting("compress_after", "7 days")}),
		tsJob(1002, "policy_retention", "retention", "public.quotes", 86400, "not scheduled", nil, nil, 0, arr{setting("drop_after", "1 day 12:00:00")}),
		tsJob(1004, "policy_refresh_continuous_aggregate", "refresh", "public.candles_1h", 300, nil, ago(5*time.Minute), "Success", 1,
			arr{setting("end_offset", "00:05:00"), setting("start_offset", "1 day")}),
		tsJob(1005, "merge_quote_candles", "other", nil, 3600, nil, ago(time.Hour), "Failed", 3, nil),
	}),
	"sql caggs":       js(arr{obj{"view": "public.candles_1h", "oid": "20002", "mat": "_timescaledb_internal._materialized_hypertable_5"}}),
	"sql compression": js(arr{obj{"ht": "public.quotes", "oid": "20005", "enabled": true, "chunks": 60, "compressed": 58, "before": 9000000000, "after": 1800000000}}),
	"sql chunk-span":  js(arr{obj{"ht": "public.quotes", "oid": "20005", "bytes": 1800000000, "days": 406}}),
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
	"longhorn-nodes": js(obj{"items": arr{lhNode("dpi1", "disk-a", "disk-b"), lhNode("tpi1", "disk-a")}}),
	"backups": js(obj{"items": arr{
		backup("timescaledb", "completed", 2*day), backup("timescaledb", "completed", day), backup("timescaledb", "failed", 3*day),
		backup("other", "completed", time.Hour),
	}}),
	"cnpg-cluster": js(obj{"metadata": obj{"name": "timescaledb", "namespace": "schwab-ddowell", "uid": "cl-1", "creationTimestamp": ago(30 * day)}, "status": obj{"firstRecoverabilityPoint": ago(14 * day), "lastSuccessfulBackup": ago(day),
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
	"logsql": []byte(`{"rows":"874366","namespace":"schwab-ddowell","pod":"go-paper-trader-7d9f-abcde","container":"go-paper-trader"}
{"rows":"92708","namespace":"observability","pod":"vector-x2x4z","container":"vector"}
`),
	"vt-store": scrapedVT(vtText),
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
	return &Collector{R: source.Answering(w.Kubectl), Cfg: DefaultConfig, Contracts: contracts(), Site: site(), Now: func() time.Time { return now.Add(time.Minute) }}
}

// site is the repository's declared names.
func site() map[value.NameKind]map[string]bool {
	n, err := names.LoadNames("../../../..")
	if err != nil {
		panic(err)
	}
	return n
}
