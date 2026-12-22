package collect

import (
	"bytes"
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Phase 1ma item 2: the sites session 466's sweeps found and left open, one
// test per class. restore_table_test.go puts each defect back.

// answering is a world where the PromQL queries holding sub are answered by
// body, given the query.
func answering(sub string, body func(q string) []byte) *world {
	return &world{edit: func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "promql ") && strings.Contains(r, sub) {
			return body(r), nil
		}
		return b, nil
	}}
}

func nodeNamed(t *testing.T, s *snapshot.Snapshot, name string) snapshot.Node {
	t.Helper()
	for _, n := range s.Nodes {
		if n.Name.Text == name {
			return n
		}
	}
	t.Fatalf("no node %s", name)
	return snapshot.Node{}
}

func volumeOf(t *testing.T, s *snapshot.Snapshot, name string) *snapshot.Volume {
	t.Helper()
	v, l := s.Volume(name)
	if l != value.Found {
		t.Fatalf("no volume %s", name)
	}
	return v
}

// each edits every item of a list answer.
func each(f func(m map[string]any)) func(any) any {
	return func(v any) any {
		for _, x := range v.(map[string]any)["items"].([]any) {
			f(x.(map[string]any))
		}
		return v
	}
}

func plus(items ...any) func(any) any {
	return func(v any) any {
		m := v.(map[string]any)
		for _, x := range items {
			m["items"] = append(m["items"].([]any), clone(x))
		}
		return v
	}
}

func logLine(ns, pod, ct string, rows int) string {
	return fmt.Sprintf(`{"rows":"%d","namespace":%q,"pod":%q,"container":%q}`+"\n", rows, ns, pod, ct)
}

func logWorld(body string) *world {
	return &world{edit: func(r string, b []byte) ([]byte, error) {
		if r == "logsql" {
			return []byte(body), nil
		}
		return b, nil
	}}
}

// ---- ranking: a top-N or a maximum is not the whole

func TestTwoKubeletsForOneClaim(t *testing.T) {
	w := answering("kubelet_volume_stats_used_bytes", func(q string) []byte {
		a, b := usedOn("5000000000", "schwab-ddowell", "timescaledb-1"), usedOn("6000000000", "schwab-ddowell", "timescaledb-1")
		b["m"].(obj)["instance"] = "10.0.0.2:10250"
		if strings.Contains(q, "max by") {
			return vector(sample("6000000000", "job", "kubelet", "namespace", "schwab-ddowell", "persistentvolumeclaim", "timescaledb-1"))
		}
		return vector(a, b)
	})
	if v := volumeOf(t, run(t, w), "schwab-ddowell/timescaledb-1"); v.Used.Known() {
		t.Errorf("two kubelets report the claim, and it uses %v", v.Used)
	}
}

func TestLonghornDisksAreTheNodesOwn(t *testing.T) {
	disk := func(metric string, samples ...obj) *world {
		return answering(metric, func(string) []byte { return vector(samples...) })
	}
	const capQ = "longhorn_disk_capacity_bytes"
	a, b, tpi := diskOn("150", "dpi1", "disk-a"), diskOn("50", "dpi1", "disk-b"), diskOn("7", "tpi1", "disk-a")
	if n := nodeNamed(t, run(t, disk(capQ, a, b, tpi)), "dpi1"); n.LonghornCap.F() != 200 {
		t.Fatalf("both disks: %v", n.LonghornCap)
	}
	again := diskOn("150", "dpi1", "disk-a")
	again["m"].(obj)["instance"] = "10.42.0.9:9500"
	// fw1 is no Longhorn node, unless the sample whose node is not named is
	// its disk's
	nodeless := diskOn("9", "x", "disk-a")
	delete(nodeless["m"].(obj), "node")
	if n := nodeNamed(t, run(t, disk(capQ, a, b, tpi, nodeless)), "fw1"); n.LonghornCap.State != value.NotRead {
		t.Errorf("a disk of no named node: fw1's capacity %v", n.LonghornCap)
	}
	for name, w := range map[string]*world{
		"a disk with no sample":                disk(capQ, a, tpi),
		"a disk the node does not list":        disk(capQ, a, b, diskOn("9", "dpi1", "disk-z"), tpi),
		"one disk reported by two managers":    disk(capQ, a, again, b, tpi),
		"another job's series under that name": disk(capQ, sample("150", "job", "x", "node", "dpi1", "disk", "disk-a"), b, tpi),
	} {
		if n := nodeNamed(t, run(t, w), "dpi1"); n.LonghornCap.Known() {
			t.Errorf("%s: capacity %v", name, n.LonghornCap)
		}
	}
}

func TestImageListAtTheKubeletsCap(t *testing.T) {
	images := func(n int) value.Value {
		s := run(t, &world{edit: rewrite("nodes", each(func(m map[string]any) {
			var l []any
			for i := 0; i < n; i++ {
				l = append(l, map[string]any{"names": []any{fmt.Sprintf("img-%d", i)}, "sizeBytes": 10})
			}
			m["status"].(map[string]any)["images"] = l
		}))})
		nd := nodeNamed(t, s, "dpi1")
		if nd.ImageCount.Known() != nd.ImageBytes.Known() {
			t.Errorf("%d images: count %v, bytes %v", n, nd.ImageCount, nd.ImageBytes)
		}
		return nd.ImageCount
	}
	if v := images(49); v.F() != 49 {
		t.Errorf("49 images: %v", v)
	}
	if v := images(50); v.Known() {
		t.Errorf("a list at the kubelet's cap read as every image: %v", v)
	}
}

func TestStreamListIsTheServersWhole(t *testing.T) {
	w := &world{edit: rewrite("jsz nats-1", func(v any) any {
		ad := v.(map[string]any)["account_details"].([]any)[0].(map[string]any)
		ad["stream_detail"] = ad["stream_detail"].([]any)[1:] // the server still says 3
		return v
	})}
	if _, err := collector(w).Collect(); err == nil {
		t.Error("a list one stream short of the server's own count was read as whole")
	}
}

func TestConsumerOnOneFollower(t *testing.T) {
	w := editStreamOn([]string{"nats-1"}, "EVENTS", func(sd map[string]any) {
		only := clone(jszConsumer("market-store", "nats-1", []string{"events.>"}, 4))
		sd["consumer_detail"] = append(sd["consumer_detail"].([]any), only)
	})
	st, _ := run(t, w).Stream("EVENTS")
	if st == nil || len(st.Consumers) != 2 {
		t.Fatalf("a consumer only nats-1 holds is missing: %v", st)
	}
}

func TestSubjectsAbsentIsNotNone(t *testing.T) {
	for name, c := range map[string]struct {
		edit func(cfg map[string]any)
		none bool
	}{
		"absent":           {func(cfg map[string]any) { delete(cfg, "subjects") }, false},
		"absent, a mirror": {func(cfg map[string]any) { delete(cfg, "subjects"); cfg["mirror"] = map[string]any{"name": "X"} }, true},
		"absent, sourced":  {func(cfg map[string]any) { delete(cfg, "subjects"); cfg["sources"] = []any{map[string]any{"name": "X"}} }, true},
	} {
		w := editStream("EVENTS", func(sd map[string]any) { c.edit(sd["config"].(map[string]any)) })
		st, _ := run(t, w).Stream("EVENTS")
		if st.Subjects.Known() != c.none || c.none && len(st.Subjects.Items) != 0 {
			t.Errorf("%s: subjects %v", name, st.Subjects)
		}
	}
}

// ---- log scope: a line is a pod's

func TestLogTotalIsOfEveryPod(t *testing.T) {
	c := collector(&world{})
	if _, err := c.Collect(); err != nil {
		t.Fatal(err)
	}
	for _, call := range c.Calls() {
		if routeOf(call.Args) == "logsql" {
			if q, _ := url.QueryUnescape(strings.Join(call.Args, " ")); !strings.Contains(q, "by (namespace, pod, container)") || strings.Contains(q, "limit 10") || !strings.Contains(q, fmt.Sprintf("limit %d", maxLogRows+1)) {
				t.Errorf("the log query ranks, or drops the pod: %s", q)
			}
		}
	}
	var b strings.Builder
	for i := 0; i <= maxLogRows; i++ {
		if i == maxLogRows {
			// as many as the bound, and no more: the answer was not cut
			if d := run(t, logWorld(b.String())).Datasets["obs.vl"]; len(factsOf(d, "log.other")) != 1 {
				t.Errorf("an answer at its bound is whole: %v", d.Problems)
			}
		}
		b.WriteString(logLine("schwab-ddowell", fmt.Sprintf("p-%d", i), "x", 1))
	}
	if d := run(t, logWorld(b.String())).Datasets["obs.vl"]; len(factsOf(d, "log.other")) != 0 || !hasProblem(d, "logsql:workloads", "partial") {
		t.Errorf("an answer cut at its bound gives a total: %v, problems %v", factsOf(d, "log.other"), d.Problems)
	}
}

func TestLogLineOfAPodThatIsGone(t *testing.T) {
	d := run(t, logWorld(logLine("schwab-ddowell", "go-paper-trader-7d9f-abcde", "go-paper-trader", 10)+
		logLine("schwab-ddowell", "go-paper-trader-old-1", "go-paper-trader", 500))).Datasets["obs.vl"]
	w, o := factsOf(d, "log.workload"), factsOf(d, "log.other")
	if len(w) != 1 || w[0].Args["lines"].F() != 10 || len(o) != 1 || o[0].Args["lines"].F() != 500 {
		t.Errorf("a gone pod's lines named by the container that has its name now: %v %v", w, o)
	}
}

func TestEmptyLogAnswerWithPodsRunning(t *testing.T) {
	if d := run(t, logWorld("")).Datasets["obs.vl"]; !hasProblem(d, "logsql:workloads", "empty") {
		t.Errorf("a day without a line, with containers running: %v", d.Problems)
	}
	none := &world{edit: func(r string, b []byte) ([]byte, error) {
		switch r {
		case "logsql":
			return nil, nil
		case "pods":
			return rewrite("pods", each(func(m map[string]any) {
				m["status"].(map[string]any)["phase"] = "Succeeded"
				for _, s := range m["status"].(map[string]any)["containerStatuses"].([]any) {
					s.(map[string]any)["state"] = map[string]any{"terminated": map[string]any{"exitCode": 0}}
				}
			}))(r, b)
		}
		return b, nil
	}}
	if d := run(t, none).Datasets["obs.vl"]; hasProblem(d, "logsql:workloads", "empty") || !hasProblem(d, "kube:store-endpoints", "not-found") {
		t.Errorf("the store does not run, and its answer is judged: %v", d.Problems)
	}
}

// ---- readiness: whether a container runs is its state's own word

func TestContainerRunsByItsState(t *testing.T) {
	running := map[string]any{"running": map[string]any{"startedAt": ago(day)}}
	status := func(name string, ready bool, state any) map[string]any {
		return map[string]any{"name": name, "ready": ready, "state": state}
	}
	const ct = "go-paper-trader"
	second := func(phase string, edit func(spec, st map[string]any)) *snapshot.Dataset {
		p := clone(pod("schwab-ddowell", "other-1", phase, "StatefulSet/other", []string{"main"})).(map[string]any)
		edit(p["spec"].(map[string]any), p["status"].(map[string]any))
		return run(t, &world{edit: rewrite("pods", plus(p))}).Datasets["obs.vl"]
	}
	named := func(d *snapshot.Dataset) bool { return len(factsOf(d, "log.workload")) == 1 }
	if !named(second("Running", func(_, _ map[string]any) {})) {
		t.Fatal("a second pod without the container: the name is lost")
	}
	list := func(name string) []any { return []any{map[string]any{"name": name}} }
	for name, f := range map[string]func(spec, st map[string]any){
		"an init container": func(spec, st map[string]any) {
			spec["initContainers"], st["initContainerStatuses"] = list(ct), []any{status(ct, true, running)}
		},
		"an ephemeral container": func(spec, st map[string]any) {
			spec["ephemeralContainers"], st["ephemeralContainerStatuses"] = list(ct), []any{status(ct, false, running)}
		},
		"a container not ready": func(spec, st map[string]any) {
			spec["containers"], st["containerStatuses"] = list(ct), []any{status(ct, false, running)}
		},
		"a container with no state": func(spec, st map[string]any) {
			spec["containers"], st["containerStatuses"] = list(ct), []any{map[string]any{"name": ct, "ready": false}}
		},
		"a container with two states": func(spec, st map[string]any) {
			spec["containers"], st["containerStatuses"] = list(ct), []any{status(ct, false, map[string]any{"waiting": map[string]any{}, "terminated": map[string]any{}})}
		},
	} {
		if named(second("Running", f)) {
			t.Errorf("%s of a second owner runs under the name, and it is given to the first", name)
		}
	}
	if named(second("Pending", func(spec, st map[string]any) {
		spec["initContainers"], st["initContainerStatuses"] = list(ct), []any{status(ct, false, running)}
	})) {
		t.Error("a Pending pod's running init container is not seen")
	}
	if !named(second("Pending", func(spec, st map[string]any) {
		delete(spec, "nodeName")
		delete(st, "containerStatuses")
		spec["containers"] = list(ct)
	})) {
		t.Error("a pod no node has taken counts as running")
	}
	// the workload itself, running and failing its readiness probe
	d := run(t, &world{edit: rewrite("pods", each(func(m map[string]any) {
		if m["metadata"].(map[string]any)["name"] == "go-paper-trader-7d9f-abcde" {
			m["status"].(map[string]any)["containerStatuses"].([]any)[0].(map[string]any)["ready"] = false
		}
	}))}).Datasets["obs.vl"]
	if !named(d) {
		t.Error("a container that runs and is not ready is not named")
	}
}

// ---- attribution: a reading is of the object it is written beside

func TestDatabaseGrowthIsThisVolumes(t *testing.T) {
	if g := run(t, &world{}).Database.Growth7d; !g.Known() {
		t.Fatalf("healthy: %v", g)
	}
	w := &world{edit: rewrite("pvcs", each(func(m map[string]any) {
		if md := m["metadata"].(map[string]any); md["name"] == "timescaledb-1" {
			md["creationTimestamp"] = ago(2 * day)
		}
	}))}
	if g := run(t, w).Database.Growth7d; g.Known() || g.Why != value.Young {
		t.Errorf("a 2-day-old volume's database has 7 days of growth: %v", g)
	}
}

func TestNoVolumeSampleIsNotNoHistory(t *testing.T) {
	w := answering(`kubelet_volume_stats_used_bytes{job="kubelet"} offset 30d`, func(string) []byte { return vector() })
	if v := volumeOf(t, run(t, w), "schwab-ddowell/timescaledb-1"); v.Growth30d.State != value.NotRead {
		t.Errorf("the store holds that day and no volume's sample was read: growth %v", v.Growth30d)
	}
	w = answering(`} offset 30d`, func(string) []byte { return vector() })
	if v := volumeOf(t, run(t, w), "schwab-ddowell/timescaledb-1"); v.Growth30d.State != value.NotApplicable {
		t.Errorf("the store does not reach back 30 days: growth %v", v.Growth30d)
	}
}

func TestRootFilesystemIsOne(t *testing.T) {
	other := func(label, v string) *world {
		return answering("node_filesystem_avail_bytes", func(string) []byte {
			s := rootOn("100", "10.0.0.1:9100")
			s["m"].(obj)[label] = v
			return vector(s)
		})
	}
	for name, w := range map[string]*world{"another device": other("device", "tmpfs"), "another mount point": other("mountpoint", "/boot")} {
		if n := nodeNamed(t, run(t, w), "dpi1"); n.RootAvail.Known() {
			t.Errorf("%s's free space read as the root filesystem's: %v", name, n.RootAvail)
		}
	}
}

func TestDirectReadsReachTheStoresPod(t *testing.T) {
	stores := map[string]struct {
		service string
		reads   func(d *snapshot.Dataset) bool
	}{
		"obs.vm": {"vmsingle-vmstack", func(d *snapshot.Dataset) bool { return d.Rows.Known() }},
		"obs.vl": {"victoria-logs-victoria-logs-single-server", func(d *snapshot.Dataset) bool { return len(factsOf(d, "log.other")) > 0 }},
		"obs.vt": {"victoria-traces-vt-single-server", func(d *snapshot.Dataset) bool { return d.Bytes.Known() }},
	}
	subset := func(f func(set, addr map[string]any)) func(any) any {
		return func(b any) any {
			set := b.(map[string]any)["subsets"].([]any)[0].(map[string]any)
			f(set, set["addresses"].([]any)[0].(map[string]any))
			return b
		}
	}
	for id, st := range stores {
		if d := run(t, &world{}).Datasets[id]; !st.reads(d) {
			t.Fatalf("%s: healthy, and not read: %v", id, d.Problems)
		}
		for name, f := range map[string]func(any) any{
			"a second address": subset(func(set, addr map[string]any) {
				x := clone(addr).(map[string]any)
				x["ip"], x["targetRef"].(map[string]any)["uid"] = "10.42.9.250", "uid-x"
				set["addresses"] = []any{x, addr}
			}),
			"another pod":     subset(func(_, addr map[string]any) { addr["targetRef"].(map[string]any)["uid"] = "uid-x" }),
			"another address": subset(func(_, addr map[string]any) { addr["ip"] = "10.42.9.250" }),
			"an address not ready": subset(func(set, addr map[string]any) {
				set["notReadyAddresses"], set["addresses"] = []any{addr}, nil
			}),
			"no address": func(b any) any { b.(map[string]any)["subsets"] = nil; return b },
		} {
			d := run(t, &world{edit: rewrite("endpoints "+st.service, f)}).Datasets[id]
			if st.reads(d) || !hasProblem(d, "kube:store-endpoints", "mismatch") {
				t.Errorf("%s: %s: read all the same, problems %v", id, name, d.Problems)
			}
		}
	}
}

// Every metric read of the store agrees on one instance, and it is not the
// pod that holds the store's volume.
func TestStoreMetricsAreTheClaimsPods(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "promql ") {
			return []byte(strings.ReplaceAll(string(b), `"10.42.5.93:8428"`, `"10.42.5.94:8428"`)), nil
		}
		return b, nil
	}}
	if d := run(t, w).Datasets["obs.vm"]; d.Bytes.Known() || d.RowsPerDay.Known() {
		t.Errorf("another instance's size: %v rate %v", d.Bytes, d.RowsPerDay)
	}
}

func TestStreamRateIsAWholeDays(t *testing.T) {
	sel := leaderSeries("EVENTS", "nats-0")
	for name, w := range map[string]*world{
		"no series a day ago":                  answering(sel+" offset 1d", func(string) []byte { return vector() }),
		"another stream of its name a day ago": editStreamOn(nil, "EVENTS", func(sd map[string]any) { sd["created"] = ago(6 * time.Hour) }),
		"no series now": {edit: func(r string, b []byte) ([]byte, error) {
			if r == "promql "+sel {
				return vector(), nil
			}
			return b, nil
		}},
	} {
		if v := run(t, w).Datasets["nats.events"].RowsPerDay; v.Known() {
			t.Errorf("%s: a day's rate of %v", name, v)
		}
	}
}

func TestBackupIsOfTheClusterItRanOn(t *testing.T) {
	healthy := run(t, &world{}).Datasets["backups.cnpg"]
	with := func(b obj) *snapshot.Dataset {
		return run(t, &world{edit: rewrite("backups", plus(b))}).Datasets["backups.cnpg"]
	}
	made := func(phase string, created time.Duration) obj {
		b := backup("timescaledb", phase, time.Hour)
		b["metadata"] = obj{"creationTimestamp": ago(created)}
		return b
	}
	if d := with(made("completed", 40*day)); d.Rows.F() != healthy.Rows.F()+1 || d.LastSuccess.Text == healthy.LastSuccess.Text {
		t.Errorf("a Backup made before the Cluster and run on it is left out: %v, last %v", d.Rows, d.LastSuccess)
	}
	if d := with(made("pending", 40*day)); d.Rows.Known() {
		t.Errorf("a Backup made before the Cluster and not yet run: %v", d.Rows)
	}
	again := made("completed", 2*time.Hour)
	again["status"].(obj)["backupId"] = backup("timescaledb", "completed", day)["status"].(obj)["backupId"]
	nameless := made("completed", 2*time.Hour)
	delete(nameless["status"].(obj), "backupId")
	for name, b := range map[string]obj{"one backup listed by two objects": again, "a completed Backup without its id": nameless} {
		if d := with(b); d.Rows.Known() || d.LastSuccess.Known() || !hasProblem(d, "kube:backups", "ambiguous") {
			t.Errorf("%s: rows %v, last %v, problems %v", name, d.Rows, d.LastSuccess, d.Problems)
		}
	}
}

func TestScheduleOfAnEarlierCluster(t *testing.T) {
	sched := func(uid string) *snapshot.Dataset {
		sb := obj{"metadata": obj{}, "spec": obj{"cluster": obj{"name": "timescaledb"}, "suspend": true}}
		if uid != "" {
			sb["metadata"] = obj{"ownerReferences": arr{obj{"kind": "Cluster", "name": "timescaledb", "uid": uid, "controller": true}}}
		}
		return run(t, &world{edit: rewrite("scheduled-backups", plus(sb))}).Datasets["backups.cnpg"]
	}
	if len(factsOf(sched(""), "backup.suspended")) != 1 || len(factsOf(sched("cl-1"), "backup.suspended")) != 1 {
		t.Error("this Cluster's suspended schedule is not reported")
	}
	if f := factsOf(sched("cl-0"), "backup.suspended"); len(f) != 0 {
		t.Errorf("an earlier Cluster's suspended schedule reported as this one's: %v", f)
	}
}

func TestOneSnapshotTwoSpellings(t *testing.T) {
	healthy := run(t, &world{}).Datasets["backups.etcd"].Rows
	with := func(items ...any) value.Value {
		return run(t, &world{edit: rewrite("etcd", plus(items...))}).Datasets["backups.etcd"].Rows
	}
	s3 := func(endpoint string) obj {
		s := snap("dpi2", "s3://bucket/z", "12Mi", time.Hour, true)
		s["metadata"] = obj{"name": "z-" + strings.NewReplacer(":", "-", "/", "-").Replace(endpoint)}
		s["spec"].(obj)["s3"] = obj{"endpoint": endpoint}
		return s
	}
	if v := with(s3("minio.lan:9000"), s3("other.lan:9000")); v.F() != healthy.F()+2 {
		t.Fatalf("one key in two stores: %v, healthy %v", v, healthy)
	}
	if v := with(snap("dpi2", "file:///var/lib/rancher/k3s/server/db/snapshots/x/../a", "12Mi", 12*time.Hour, true)); v.Known() && v.F() != healthy.F() {
		t.Errorf("one file by two paths counted twice: %v, healthy %v", v, healthy)
	}
	for _, two := range [][2]string{{"s3.lan", "https://S3.lan:443"}, {"s3.lan.", "s3.lan/"}, {"http://s3.lan", "http://s3.lan:80"}} {
		if v := with(s3(two[0]), s3(two[1])); v.Known() && v.F() != healthy.F()+1 {
			t.Errorf("one store as %q counted twice: %v, healthy %v", two, v, healthy)
		}
	}
}

// ---- policy and numeric, as collected

func TestPolicySettingKinds(t *testing.T) {
	setting := func(typ string, text any) (value.Value, error) {
		s, err := collector(&world{edit: rewrite("sql jobs", func(v any) any {
			for _, j := range v.([]any) {
				if jm := j.(map[string]any); jm["proc"] == "policy_refresh_continuous_aggregate" {
					jm["settings"] = []any{map[string]any{"k": "end_offset", "t": typ, "s": text}, map[string]any{"k": "start_offset", "t": "string", "s": "1 day"}}
				}
			}
			return v
		})}).Collect()
		if err != nil {
			return value.Value{}, err
		}
		for _, j := range s.Jobs {
			if j.Policy.Text == "refresh" {
				return j.Settings["end_offset"], nil
			}
		}
		t.Fatal("no refresh job")
		return value.Value{}, nil
	}
	if v, err := setting("null", nil); err != nil || v.State != value.NotApplicable || v.Why != value.Unlimited {
		t.Errorf("a null offset is unbounded: %v %v", v, err)
	}
	if v, err := setting("number", nil); err != nil || v.State != value.NotRead {
		t.Errorf("an integer time column's offset is no interval, and not unbounded: %v %v", v, err)
	}
	if v, err := setting("string", nil); err == nil {
		t.Errorf("text that is no interval: %v", v)
	}
}

func TestScheduleInMonthsIsAnEstimate(t *testing.T) {
	s := run(t, &world{edit: rewrite("sql jobs", func(v any) any {
		v.([]any)[0].(map[string]any)["every_months"] = true
		return v
	})})
	if e := s.Jobs[0].Every; e.State != value.Estimate || e.Why != value.Calendar {
		t.Errorf("a schedule in months read as seconds: %v", e)
	}
}

// ---- rows of review 341 that no class above holds

func TestPartitionedParentIsItsPartitions(t *testing.T) {
	w := &world{}
	c := collector(w)
	if _, err := c.Collect(); err != nil {
		t.Fatal(err)
	}
	q := strings.Join(w.asked["sql catalog"], "")
	at, of := strings.Index(q, "when c.relkind = 'p' then (select sum(pg_total_relation_size(t.relid))"), strings.Index(q, "else pg_total_relation_size(c.oid)")
	if at < 0 || of < at || !strings.Contains(q, "from pg_partition_tree(c.oid)") {
		t.Errorf("a partitioned table's size is its empty parent's: %s", q)
	}
}

func TestHoldsNamesTheRunRead(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		srv, isJSZ := strings.CutPrefix(r, "jsz ")
		if !isJSZ {
			return b, nil
		}
		return rewrite(r, func(v any) any {
			m := v.(map[string]any)
			m["streams"] = 4
			ad := m["account_details"].([]any)[0].(map[string]any)
			ad["stream_detail"] = append(ad["stream_detail"].([]any), clone(jszStream(srv, "UNDECLARED", "nats-0", []string{"x.>"}, 1, 1, 100, arr{})))
			return v
		})(r, b)
	}}
	c := collector(w)
	if _, err := c.Collect(); err != nil {
		t.Fatal(err)
	}
	if !c.Holds(value.NStream, "UNDECLARED") || !c.Holds(value.NStream, "EVENTS") || !c.Holds(value.NRelation, "public.quotes") {
		t.Error("a name the run read is not held")
	}
	if c.Holds(value.NStream, "GONE") || c.Holds(value.NRelation, "public.nothing") || c.Holds(value.NServer, "EVENTS") {
		t.Error("a name the run did not read is held")
	}
}

// ---- item 3: found by judging the faults the oracle used to skip

func TestVolumeSaysWhatItIs(t *testing.T) {
	const local = "openbao/data-openbao-0"
	noClass := &world{edit: rewrite("pvcs", each(func(m map[string]any) { delete(m["spec"].(map[string]any), "storageClassName") }))}
	s := run(t, noClass)
	if v := volumeOf(t, s, local); v.Used.Known() || v.Used.Why != value.LocalPath || !v.Nominal.True() {
		t.Errorf("a host directory whose claim names no class: used %v", v.Used)
	}
	if v := volumeOf(t, s, "schwab-ddowell/timescaledb-1"); !v.Used.Known() || !v.Healthy.Known() {
		t.Errorf("a Longhorn volume whose claim names no class: used %v, healthy %v", v.Used, v.Healthy)
	}
	noVolume := &world{edit: rewrite("pvcs", each(func(m map[string]any) { delete(m["spec"].(map[string]any), "volumeName") }))}
	if v := volumeOf(t, run(t, noVolume), "schwab-ddowell/timescaledb-1"); v.Healthy.State != value.NotRead || v.Replicas.State != value.NotRead {
		t.Errorf("a bound claim that names no volume: healthy %v, replicas %v", v.Healthy, v.Replicas)
	}
}

// Codex review 591 #2: each statement reads its own catalog snapshot, so a
// row is of the relation sql:catalog read only when the oids agree.
func TestHypertableMadeAgainBetweenReads(t *testing.T) {
	for _, route := range []string{"sql compression", "sql chunk-span", "sql jobs", "sql caggs"} {
		_, err := collector(&world{edit: rewrite(route, func(v any) any {
			for _, x := range v.([]any) {
				if m := x.(map[string]any); m["oid"] != nil {
					m["oid"] = "99999"
				}
			}
			return v
		})}).Collect()
		if err == nil || !strings.Contains(err.Error(), "not the relation") {
			t.Errorf("%s: another relation's row was taken: %v", route, err)
		}
	}
}

// Codex review 591 #2: an instant query answers with a sample up to the
// lookback old, which for a claim made a minute ago is its predecessor's.
func TestClaimYoungerThanTheLookback(t *testing.T) {
	made := func(d time.Duration) *snapshot.Snapshot {
		return run(t, &world{edit: rewrite("pvcs", each(func(m map[string]any) {
			if md := m["metadata"].(map[string]any); md["name"] == "timescaledb-1" {
				md["creationTimestamp"] = ago(d)
			}
		}))})
	}
	if s := made(time.Hour); !volumeOf(t, s, "schwab-ddowell/timescaledb-1").Used.Known() || !s.Database.Bytes.Known() {
		t.Fatal("an hour-old claim: not read")
	}
	// seven days and a minute: the sample of seven days ago may be from
	// before the claim
	s := made(7*day + time.Minute)
	if g := volumeOf(t, s, "schwab-ddowell/timescaledb-1").Growth7d; g.Known() || g.Why != value.Young {
		t.Errorf("a volume's growth from its predecessor's sample: %v", g)
	}
	if g := s.Database.Growth7d; g.Known() || g.Why != value.Young {
		t.Errorf("a database's growth from its predecessor's sample: %v", g)
	}
	if g := made(7*day + time.Hour).Database.Growth7d; !g.Known() {
		t.Errorf("a claim older than the sample: %v", g)
	}
	s = made(time.Minute)
	if u := volumeOf(t, s, "schwab-ddowell/timescaledb-1").Used; u.Known() {
		t.Errorf("a minute-old claim's use may be its predecessor's: %v", u)
	}
	if b := s.Database.Bytes; b.Known() {
		t.Errorf("a minute-old claim's database size may be its predecessor's: %v", b)
	}
}

// Codex review 591 #7: two followers list a consumer the leader does not,
// and differ about it: neither is the consumer.
func TestConsumerOnTwoFollowers(t *testing.T) {
	filter := "events.a"
	w := editStreamOn([]string{"nats-1", "nats-2"}, "EVENTS", func(sd map[string]any) {
		c := clone(jszConsumer("market-store", "nats-0", []string{filter}, 4))
		filter = "events.b"
		sd["consumer_detail"] = append(sd["consumer_detail"].([]any), c)
	})
	st, _ := run(t, w).Stream("EVENTS")
	if st == nil || len(st.Consumers) != 2 {
		t.Fatalf("the consumer is missing: %v", st)
	}
	seen := false
	for _, c := range st.Consumers {
		if c.Name.Text == "market-store-events" {
			continue
		}
		seen = true // its name is no name of this stream's, and is withheld
		if c.Filters.State != value.NotRead || c.Kind.State != value.NotRead || c.Pending.State != value.NotRead || c.Paused.State != value.NotRead {
			t.Errorf("one follower's copy taken: %+v", c)
		}
	}
	if !seen {
		t.Error("the consumer is missing")
	}
}

// Codex review 591 #5: null is an open end of a refresh window, and no age.
func TestRetentionIsNeverOpen(t *testing.T) {
	s, err := collector(&world{edit: rewrite("sql jobs", func(v any) any {
		for _, j := range v.([]any) {
			if jm := j.(map[string]any); jm["policy"] == "retention" {
				jm["settings"] = []any{map[string]any{"k": "drop_after", "t": "null", "s": nil}}
			}
		}
		return v
	})}).Collect()
	if err != nil {
		return // the read's fault stops the run
	}
	for _, j := range s.Jobs {
		if v := j.Settings["drop_after"]; j.Policy.Text == "retention" && v.State != value.NotRead {
			t.Errorf("a retention with no age: %v", v)
		}
	}
}

// Codex review 591 #5: compressed chunks with no byte total are not zero
// bytes.
func TestCompressedWithoutATotal(t *testing.T) {
	s, err := collector(&world{edit: rewrite("sql compression", func(v any) any {
		v.([]any)[0].(map[string]any)["before"] = nil
		return v
	})}).Collect()
	if err != nil {
		return
	}
	for id, d := range s.Datasets {
		for _, f := range factsOf(d, "compression.chunks") {
			if b := f.Args["before"]; b.State != value.NotRead {
				t.Errorf("%s: 58 compressed chunks were %v before", id, b)
			}
		}
	}
}

// Codex review 591 #5: a Cluster that has written no status has not said
// that no backup ever succeeded.
func TestClusterWithoutStatusIsNotNever(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		switch r {
		case "cnpg-cluster":
			return rewrite(r, func(v any) any { delete(v.(map[string]any), "status"); return v })(r, b)
		case "backups":
			return js(obj{"items": arr{}}), nil
		}
		return b, nil
	}}
	d := run(t, w).Datasets["backups.cnpg"]
	if d.LastSuccess.State != value.NotRead || len(factsOf(d, "last-success.never")) > 0 {
		t.Errorf("no status, and last success is %v", d.LastSuccess)
	}
}

// Session 591's sweep, seen in the committed snapshot: TimescaleDB names an
// aggregate's jobs by its view, and none of them was on its dataset.
func TestAggregateShowsItsJobs(t *testing.T) {
	if fs := factsOf(run(t, &world{}).Datasets["db.candles_1h"], "job"); len(fs) != 1 {
		t.Errorf("the refresh job of candles_1h: %v", fs)
	}
	// and by its materialization, as other versions do
	w := &world{edit: rewrite("sql jobs", func(v any) any {
		for _, x := range v.([]any) {
			if m := x.(map[string]any); m["hypertable"] == "public.candles_1h" {
				m["hypertable"], m["oid"] = "_timescaledb_internal._materialized_hypertable_5", "777"
			}
		}
		return v
	})}
	if fs := factsOf(run(t, w).Datasets["db.candles_1h"], "job"); len(fs) != 1 {
		t.Errorf("by its materialization: %v", fs)
	}
}

// TimescaleDB runs a policy on the hypertable its config names; the
// relation it is listed under is a label.
func TestPolicyActsOnAnotherTable(t *testing.T) {
	for what, set := range map[string]map[string]any{
		"another target":           {"target": "20099"},
		"no target":                {"target": nil},
		"a relation nothing lists": {"hypertable": "public.gone", "oid": nil},
		"no relation":              {"hypertable": nil, "oid": nil},
	} {
		s, err := collector(&world{edit: rewrite("sql jobs", func(v any) any {
			for _, x := range v.([]any) {
				if m := x.(map[string]any); m["policy"] == "retention" {
					for k, val := range set {
						m[k] = val
					}
				}
			}
			return v
		})}).Collect()
		if s != nil || err == nil || !strings.Contains(err.Error(), "sql:jobs: a policy does not act on") && (what != "no target" || !strings.Contains(err.Error(), "sql:jobs")) {
			t.Errorf("%s: %v", what, err)
		}
	}
}

// The API server picks a Service's endpoint again for each call: one that is
// the store's before a read and another's after it proves nothing of the read.
func TestEndpointChangesUnderTheRead(t *testing.T) {
	asked := map[string]int{}
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if !strings.HasPrefix(r, "endpoints ") {
			return b, nil
		}
		if asked[r]++; asked[r] > 1 {
			return bytes.ReplaceAll(b, []byte(`"uid"`), []byte(`"uid":"another","was"`)), nil
		}
		return b, nil
	}}
	s := run(t, w)
	if d := s.Datasets["obs.vm"]; d.Rows.Known() || !hasProblem(d, "kube:store-endpoints", "mismatch") {
		t.Errorf("series %v, %v", d.Rows, d.Problems)
	}
	if d := s.Datasets["obs.vl"]; len(factsOf(d, "log.workload")) != 0 || !hasProblem(d, "kube:store-endpoints", "mismatch") {
		t.Errorf("logs: %v", d.Problems)
	}
	if d := s.Datasets["obs.vt"]; d.Bytes.Known() || !hasProblem(d, "kube:store-endpoints", "mismatch") {
		t.Errorf("traces: %v, %v", d.Bytes, d.Problems)
	}
}

// A store's counter is its process's: of a pod made in the day, or a series
// that began in it, the increase is a part of the day.
func TestStoreRateIsAWholeDays(t *testing.T) {
	if s := run(t, &world{}); !s.Datasets["obs.vm"].RowsPerDay.Known() || !s.Datasets["obs.vl"].RowsPerDay.Known() {
		t.Fatalf("healthy: %v, %v", s.Datasets["obs.vm"].RowsPerDay, s.Datasets["obs.vl"].RowsPerDay)
	}
	young := &world{edit: rewrite("pods", each(func(m map[string]any) {
		m["metadata"].(map[string]any)["creationTimestamp"] = ago(6 * time.Hour)
	}))}
	began := &world{edit: func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "promql sum by") && strings.Contains(r, " offset 1d") {
			return vector(), nil
		}
		return b, nil
	}}
	for what, w := range map[string]*world{"a pod six hours old": young, "no series a day ago": began} {
		s := run(t, w)
		for _, id := range []string{"obs.vm", "obs.vl"} {
			if v := s.Datasets[id].RowsPerDay; v.State != value.NotRead {
				t.Errorf("%s: %s: %v", what, id, v)
			}
		}
	}
}

func TestLimitIsAsSureAsItsFigure(t *testing.T) {
	size := value.As(value.Of(value.Bytes, 99), value.Provisional, value.Follower)
	if l := limit(value.W("limit", "stream-max-bytes"), size, value.Of(value.Bytes, 100), value.NA(value.Days, value.NoGrowth)); !l.AtCap.True() || l.DaysTo.State != value.Provisional {
		t.Errorf("a follower's figure at the cap: %+v", l)
	}
}

func TestNodeYoungerThanTheLookback(t *testing.T) {
	w := &world{edit: rewrite("nodes", each(func(m map[string]any) {
		m["metadata"].(map[string]any)["creationTimestamp"] = ago(time.Minute)
	}))}
	if n := nodeNamed(t, run(t, w), "dpi1"); n.RootSize.Known() || n.RootAvail.Known() {
		t.Errorf("a minute-old node's filesystem may be its predecessor's: %v %v", n.RootSize, n.RootAvail)
	}
}

func TestDatabaseOfNoVolume(t *testing.T) {
	w := &world{edit: rewrite("pvcs", func(v any) any {
		var keep []any
		for _, x := range v.(map[string]any)["items"].([]any) {
			if x.(map[string]any)["metadata"].(map[string]any)["name"] != "timescaledb-1" {
				keep = append(keep, x)
			}
		}
		v.(map[string]any)["items"] = keep
		return v
	})}
	if db := run(t, w).Database; db.Bytes.Known() {
		t.Errorf("the size of a database on no volume read: %v", db.Bytes)
	}
}

// What a stream does at its cap, and whether it is on its way there, is its
// own configuration's to say.
func TestStreamProjection(t *testing.T) {
	conf := func(stream, k string, v any) *world {
		return editStreamOn(nil, stream, func(sd map[string]any) { sd["config"].(map[string]any)[k] = v })
	}
	for _, word := range []string{"old", "new"} {
		fs := factsOf(run(t, conf("EVENTS", "discard", word)).Datasets["nats.events"], "stream.at-cap")
		if len(fs) != 1 || !value.Is(fs[0].Args["discard"], word).True() {
			t.Errorf("discard %s: %v", word, fs)
		}
	}
	if d := run(t, &world{}).Datasets["nats.market"].Limit.DaysTo; !d.Known() {
		t.Fatalf("healthy: %v", d)
	}
	// its oldest message is a day from the age limit, and it needs five to fill
	old := editStreamOn(nil, "SCHWAB_MARKET", func(sd map[string]any) { sd["state"].(map[string]any)["first_ts"] = ago(6 * day) })
	if d := run(t, old).Datasets["nats.market"].Limit.DaysTo; d.State != value.NotRead || d.Why != value.Expires {
		t.Errorf("an expiring backlog: %v days", d)
	}
	if d := run(t, conf("SCHWAB_MARKET", "retention", "workqueue")).Datasets["nats.market"].Limit.DaysTo; d.State != value.NotApplicable || d.Why != value.Drains {
		t.Errorf("a queue: %v days", d)
	}
	// a bucket keeps one value a key, and a stream may bound its messages
	for k, v := range map[string]any{"max_msgs_per_subject": 1, "max_msgs": 1000} {
		if d := run(t, conf("SCHWAB_MARKET", k, v)).Datasets["nats.market"].Limit.DaysTo; d.State != value.NotRead || d.Why != value.Replaces {
			t.Errorf("%s: %v days", k, d)
		}
	}
	// the copies disagree: which holds is not known
	for k, v := range map[string]any{"retention": "interest", "max_age": int64(time.Hour), "max_msgs": 1000} {
		w := editStreamOn([]string{"nats-0"}, "SCHWAB_MARKET", func(sd map[string]any) { sd["config"].(map[string]any)[k] = v })
		if d := run(t, w).Datasets["nats.market"].Limit.DaysTo; d.State != value.NotRead {
			t.Errorf("%s not known: %v days", k, d)
		}
	}
}

func TestSeveralClaimsAreWhole(t *testing.T) {
	c := collector(&world{edit: rewrite("pvcs", each(func(m map[string]any) {
		if md := m["metadata"].(map[string]any); md["name"] == "timescaledb-1" {
			md["creationTimestamp"] = ago(2 * day)
		}
	}))})
	for _, k := range c.Contracts {
		if ms := k.Measure(); ms.Kind == "pvc" {
			s, err := c.Collect()
			if err != nil {
				t.Fatal(err)
			}
			_ = s
			two := *k
			two.Custom = append([]contract.Prop{}, k.Custom...)
			for i := range two.Custom {
				if two.Custom[i].Property == "measure" {
					two.Custom[i].Value = map[string]any{"kind": "pvc", "target": ms.Target + ",schwab-ddowell/timescaledb-1"}
				}
			}
			d := snapshot.NewDataset(k.ID)
			c.pvc(d, &two)
			// the young claim's days to full are not known, and the other's are not the two's
			if d.Limit == nil || d.Limit.DaysTo.State != value.NotRead {
				t.Errorf("two claims, one of them two days old: %+v", d.Limit)
			}
			return
		}
	}
	t.Fatal("no contract measures a claim")
}

// Hours of data are not a day's: a table's, a store's process, or a store
// whose volume is that new.
func TestLessThanADay(t *testing.T) {
	young := func(claim string) *world {
		return &world{edit: rewrite("pvcs", each(func(m map[string]any) {
			if md := m["metadata"].(map[string]any); md["name"] == claim {
				md["creationTimestamp"] = ago(3 * time.Hour)
			}
		}))}
	}
	if d := run(t, young("vmsingle-vmstack")).Datasets["obs.vm"]; d.Rows.State != value.NotRead || d.Rows.Why != value.UnderADay {
		t.Errorf("yesterday's series of a store made today: %v", d.Rows)
	}
	if d := run(t, young("server-volume-victoria-logs-victoria-logs-single-server-0")).Datasets["obs.vl"]; len(factsOf(d, "log.workload")) != 0 || !hasProblem(d, "logsql:workloads", "partial") {
		t.Errorf("a day's lines of a store three hours old: %v", d.Problems)
	}
	w := &world{edit: rewrite("sql time-range public.orders", func(v any) any {
		v.([]any)[0].(map[string]any)["oldest"] = ago(3 * time.Hour)
		return v
	})}
	if d := run(t, w).Datasets["db.orders"]; d.RowsPerDay.State != value.NotRead || d.RowsPerDay.Why != value.UnderADay {
		t.Errorf("rows a day of a table three hours old: %v", d.RowsPerDay)
	}
	up := &world{edit: func(r string, b []byte) ([]byte, error) {
		if r != "vt-metrics" {
			return b, nil
		}
		return regexp.MustCompile(`(?m)^process_start_time_seconds .*$`).ReplaceAll(b, []byte(fmt.Sprintf("process_start_time_seconds %d", now.Add(-3*time.Hour).Unix()))), nil
	}}
	if d := run(t, up).Datasets["obs.vt"]; d.RowsPerDay.State != value.NotRead || d.RowsPerDay.Why != value.UnderADay {
		t.Errorf("rows a day of a store up for three hours: %v", d.RowsPerDay)
	}
}

// A claim is a store's volume when the store's pod is on it, not by the
// name it was given.
func TestVolumeNoPodHolds(t *testing.T) {
	w := &world{edit: rewrite("pods", each(func(m map[string]any) {
		m["spec"].(map[string]any)["volumes"] = []any{}
	}))}
	s := run(t, w)
	for _, id := range []string{"obs.vm", "obs.vl"} {
		if d := s.Datasets[id]; d.Limit != nil || !hasProblem(d, "kube:pods", "not-found") {
			t.Errorf("%s: limit %v, %v", id, d.Limit, d.Problems)
		}
	}
	if s.Database.Bytes.Known() || s.Database.DaysToFull.Known() {
		t.Errorf("the database on a claim no pod holds: %v, %v", s.Database.Bytes, s.Database.DaysToFull)
	}
}

// Kubernetes leaves an empty list out: the kubelet reported no image, which
// is no fault of the answer, and no count of the node's images either.
func TestNodeWithNoImages(t *testing.T) {
	s := run(t, &world{edit: rewrite("nodes", each(func(m map[string]any) {
		if m["metadata"].(map[string]any)["name"] == "dpi1" {
			delete(m["status"].(map[string]any), "images")
		}
	}))})
	if n := nodeNamed(t, s, "dpi1"); s.NodesNotRead || n.ImageCount.State != value.NotRead || !n.RootSize.Known() {
		t.Errorf("not read %v, images %v, root %v", s.NodesNotRead, n.ImageCount, n.RootSize)
	}
}
