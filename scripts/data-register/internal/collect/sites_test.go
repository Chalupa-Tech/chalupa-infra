package collect

import (
	"bytes"
	"errors"
	"fmt"
	"io"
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
		only := clone(jszConsumer("EVENTS", "market-store", "nats-1", []string{"events.>"}, 4))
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
	if d := run(t, none).Datasets["obs.vl"]; hasProblem(d, "logsql:workloads", "empty") || !hasProblem(d, "kube:pods", "not-found") {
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

// A direct read goes through the store's Service, and its answer is used
// only while the Service is proven to lead to the pod that holds the
// store's claim: a Service's path alone goes wherever the API server last
// looked (591/3 #4).
func TestDirectReadsReachTheStoresPod(t *testing.T) {
	stores := map[string]struct {
		pod, service, route string
		reads               func(d *snapshot.Dataset) bool
	}{
		"obs.vm": {"vmsingle-vmstack-5c4-xyz", "vmsingle-vmstack", "vm-tsdb", func(d *snapshot.Dataset) bool { return d.Rows.Known() }},
		"obs.vl": {"victoria-logs-victoria-logs-single-server-0", "victoria-logs-victoria-logs-single-server", "logsql", func(d *snapshot.Dataset) bool { return len(factsOf(d, "log.other")) > 0 }},
	}
	well := &world{}
	s := run(t, well)
	for id, st := range stores {
		if !st.reads(s.Datasets[id]) {
			t.Fatalf("%s: healthy, and not read: %v", id, s.Datasets[id].Problems)
		}
		if a := well.asked[st.route]; len(a) != 1 || !strings.Contains(a[0], "/services/"+st.service+":") {
			t.Errorf("%s: asked of %v", id, a)
		}
		again := rewrite("pod "+st.pod, func(v any) any { v.(map[string]any)["metadata"].(map[string]any)["uid"] = "uid-again"; return v })
		gone := func(r string, b []byte) ([]byte, error) {
			if r == "pod "+st.pod {
				return nil, errors.New("not found")
			}
			return b, nil
		}
		if id == "obs.vm" {
			// it also answered every PromQL read: nothing of the run stands
			for what, edit := range map[string]func(string, []byte) ([]byte, error){"made again": again, "gone": gone} {
				if _, err := collector(&world{edit: edit}).Collect(); err == nil || !strings.Contains(err.Error(), "kube:metrics-pod") {
					t.Errorf("the metrics store's pod %s: %v", what, err)
				}
			}
			continue
		}
		if d := run(t, &world{edit: again}).Datasets[id]; st.reads(d) || !hasProblem(d, "kube:store-pod", "mismatch") {
			t.Errorf("%s: a pod made again under the name: read all the same, problems %v", id, d.Problems)
		}
		if d := run(t, &world{edit: gone}).Datasets[id]; st.reads(d) {
			t.Errorf("%s: the pod is gone after the read, and it is used", id)
		}
	}
	// a session is refused every pod's proxy, and a read through one would
	// make a collection the operator's to run again (phase 3zu)
	for r, as := range well.asked {
		for _, a := range as {
			if strings.Contains(a, "/pods/") {
				t.Errorf("%s: read through a pod's proxy: %s", r, a)
			}
		}
	}
}

// A Service that leads elsewhere, to two pods, or that changed while it was
// read through, says nothing of the store's pod (phase 3zu).
func TestServiceLeadsToTheStoresPod(t *testing.T) {
	const logs, metrics = "endpoint victoria-logs-victoria-logs-single-server", "endpoint vmsingle-vmstack"
	edit := func(f func(set map[string]any)) func(any) any {
		return func(v any) any { f(v.(map[string]any)["subsets"].([]any)[0].(map[string]any)); return v }
	}
	first := func(m map[string]any, list string) map[string]any { return m[list].([]any)[0].(map[string]any) }
	wrong := map[string]func(any) any{
		"another pod": edit(func(m map[string]any) {
			first(m, "addresses")["targetRef"].(map[string]any)["uid"] = "uid-other"
		}),
		"another address": edit(func(m map[string]any) { first(m, "addresses")["ip"] = "10.42.9.9" }),
		"another port":    edit(func(m map[string]any) { first(m, "ports")["port"] = 8429 }),
		"a second pod": edit(func(m map[string]any) {
			m["addresses"] = append(m["addresses"].([]any), map[string]any{"ip": "10.42.9.9", "targetRef": map[string]any{"kind": "Pod", "uid": "uid-other"}})
		}),
		"no ready pod": func(v any) any { delete(v.(map[string]any), "subsets"); return v },
	}
	for what, f := range wrong {
		if d := run(t, &world{edit: rewrite(logs, f)}).Datasets["obs.vl"]; len(factsOf(d, "log.other")) > 0 || !hasProblem(d, "kube:store-endpoint", "mismatch") {
			t.Errorf("the logs store's Service leads to %s: %v", what, d.Problems)
		}
		if _, err := collector(&world{edit: rewrite(metrics, f)}).Collect(); err == nil || !strings.Contains(err.Error(), "kube:metrics-endpoint") {
			t.Errorf("the metrics store's Service leads to %s: %v", what, err)
		}
	}
	// the same pod at the end, after the list said something else between:
	// the version moved
	moved := func(route string, after int) *world {
		n := 0
		return &world{edit: func(r string, b []byte) ([]byte, error) {
			if r == route {
				if n++; n > after {
					return bytes.ReplaceAll(b, []byte("158579647"), []byte("158579648")), nil
				}
			}
			return b, nil
		}}
	}
	if d := run(t, moved(logs, 1)).Datasets["obs.vl"]; len(factsOf(d, "log.other")) > 0 || !hasProblem(d, "kube:store-endpoint", "moved") {
		t.Errorf("the logs store's Service changed during the read: %v", d.Problems)
	}
	if _, err := collector(moved(metrics, 1)).Collect(); err == nil || !strings.Contains(err.Error(), "kube:metrics-endpoint") {
		t.Errorf("the metrics store's Service changed during the run: %v", err)
	}
}

// The traces store is read from the metrics store's scrape of the pod that
// holds its claim: another instance's or job's series are not its own, and
// a store nobody scrapes is not one with nothing in it (phase 3zu).
func TestTracesAreTheScrapeOfTheirPod(t *testing.T) {
	own := podIP("victoria-traces-vt-single-server-0") + ":10428"
	for what, w := range map[string]*world{
		"another instance": vtAnswers(func() []byte {
			return bytes.ReplaceAll(scrapedVT(vtText), []byte(own), []byte("10.42.9.9:10428"))
		}),
		"another job": vtAnswers(func() []byte {
			return bytes.ReplaceAll(scrapedVT(vtText), []byte(`"job":"victoria-traces-vt-single-server"`), []byte(`"job":"other"`))
		}),
	} {
		if d := run(t, w).Datasets["obs.vt"]; d.Bytes.Known() || !hasProblem(d, "promql:vt-store", "mismatch") {
			t.Errorf("%s: %v, %v", what, d.Bytes, d.Problems)
		}
	}
	// the address and the pod's name are its predecessor's too: the process
	// is not (Codex review 650/4 #2)
	old := vtAnswers(func() []byte {
		return scrapedVT(regexp.MustCompile(`(?m)^process_start_time_seconds .*$`).ReplaceAllString(vtText, fmt.Sprintf("process_start_time_seconds %d", now.Add(-300*day).Unix())))
	})
	if d := run(t, old).Datasets["obs.vt"]; d.Bytes.Known() || d.RowsPerDay.Known() || !hasProblem(d, "promql:vt-store", "mismatch") {
		t.Errorf("the pod before this one: %v, %v", d.Bytes, d.Problems)
	}
	// a start that is no time, or later than the reading (650/11 #5), or so
	// late that a sample may be of the process before (650/18 #1), is said
	for start, kind := range map[int64]string{0: "shape", now.Add(day).Unix(): "mismatch", now.Add(-90 * time.Second).Unix(): "mismatch"} {
		w := vtAnswers(func() []byte {
			return scrapedVT(regexp.MustCompile(`(?m)^process_start_time_seconds .*$`).ReplaceAllString(vtText, fmt.Sprintf("process_start_time_seconds %d", start)))
		})
		if d := run(t, w).Datasets["obs.vt"]; d.Bytes.Known() || !hasProblem(d, "promql:vt-store", kind) {
			t.Errorf("a start of %d: %v, %v", start, d.Bytes, d.Problems)
		}
	}
	// nor is a size with no process to hold against the pod the store's
	none := vtAnswers(func() []byte {
		return scrapedVT(regexp.MustCompile(`(?m)^process_start_time_seconds .*\n`).ReplaceAllString(vtText, ""))
	})
	if d := run(t, none).Datasets["obs.vt"]; d.Bytes.Known() || d.RowsPerDay.Known() || len(d.Problems) == 0 {
		t.Errorf("no process start: %v, %v", d.Bytes, d.Problems)
	}
	// a flag that is not there once, with a value, is said (Codex 650/4 #5)
	flag := regexp.MustCompile(`(?m)^flag\{name="retentionPeriod".*\n`)
	line := flag.FindString(vtText)
	for what, with := range map[string]string{"no flag": "", "two flags": line + strings.Replace(line, `value="`, `value="9`, 1), "a flag of no name": line + strings.Replace(line, `name="retentionPeriod", `, "", 1)} {
		w := vtAnswers(func() []byte { return scrapedVT(strings.Replace(vtText, line, with, 1)) })
		if d := run(t, w).Datasets["obs.vt"]; line == "" || !d.Bytes.Known() || !hasProblem(d, "promql:vt-store", "shape") {
			t.Errorf("%s: %q, %v, %v", what, line, d.Bytes, d.Problems)
		}
	}
	if d := run(t, vtAnswers(func() []byte { return vector() })).Datasets["obs.vt"]; d.Bytes.Known() || !hasProblem(d, "promql:vt-store", "empty") {
		t.Errorf("not scraped: %v, %v", d.Bytes, d.Problems)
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
	if d := with(made("completed", 40*day)); d.Rows.F() != healthy.Rows.F()+1 || !d.LastSuccess.Known() || d.LastSuccess.Text == healthy.LastSuccess.Text {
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
	for _, one := range []string{"s3.lan", "https://S3.lan:443", "s3.lan.", "s3.lan/", "http://s3.lan", "http://s3.lan:80"} {
		if v := with(s3(one)); v.F() != healthy.F()+1 {
			t.Errorf("one snapshot in the store as %q: %v, healthy %v", one, v, healthy)
		}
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
	if v, err := setting("string", nil); err == nil || !strings.Contains(err.Error(), "sql:jobs: a field") {
		t.Errorf("text that is no interval: %v %v", v, err)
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
		c := clone(jszConsumer("EVENTS", "market-store", "nats-0", []string{filter}, 4))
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
		if !strings.Contains(err.Error(), "sql:jobs: a field") {
			t.Fatal(err)
		}
		return // the read's fault stops the run
	}
	seen := false
	for _, j := range s.Jobs {
		seen = seen || j.Policy.Text == "retention"
		if v := j.Settings["drop_after"]; j.Policy.Text == "retention" && v.State != value.NotRead {
			t.Errorf("a retention with no age: %v", v)
		}
	}
	if !seen {
		t.Error("no retention job")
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
		if !strings.Contains(err.Error(), "sql:compression") {
			t.Fatal(err)
		}
		return
	}
	seen := false
	for id, d := range s.Datasets {
		for _, f := range factsOf(d, "compression.chunks") {
			seen = true
			if b := f.Args["before"]; b.State != value.NotRead {
				t.Errorf("%s: 58 compressed chunks were %v before", id, b)
			}
		}
	}
	if !seen {
		t.Error("no table has compressed chunks")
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
	// and by its materialization, as other versions do: that very table
	oid := "20105"
	w := &world{edit: rewrite("sql jobs", func(v any) any {
		for _, x := range v.([]any) {
			if m := x.(map[string]any); m["hypertable"] == "public.candles_1h" {
				m["hypertable"], m["oid"] = "_timescaledb_internal._materialized_hypertable_5", oid
			}
		}
		return v
	})}
	if fs := factsOf(run(t, w).Datasets["db.candles_1h"], "job"); len(fs) != 1 {
		t.Errorf("by its materialization: %v", fs)
	}
	oid = "777"
	if s, err := collector(w).Collect(); s != nil || err == nil || !strings.Contains(err.Error(), "not the materialization") {
		t.Errorf("a table made again under the materialization's name: %v", err)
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

// A store's counter is its process's: of one that started in the day, or
// with a series that began in it, the increase is a part of the day.
func TestStoreRateIsAWholeDays(t *testing.T) {
	if s := run(t, &world{}); !s.Datasets["obs.vm"].RowsPerDay.Known() || !s.Datasets["obs.vl"].RowsPerDay.Known() {
		t.Fatalf("healthy: %v, %v", s.Datasets["obs.vm"].RowsPerDay, s.Datasets["obs.vl"].RowsPerDay)
	}
	when := func(match, not string, v string) *world {
		return &world{edit: func(r string, b []byte) ([]byte, error) {
			if !strings.HasPrefix(r, "promql ") || !strings.Contains(r, match) || not != "" && strings.Contains(r, not) {
				return b, nil
			}
			if v == "" {
				return vector(), nil
			}
			return regexp.MustCompile(`"value":\[([0-9]+),"[^"]*"\]`).ReplaceAll(b, []byte(`"value":[$1,"`+v+`"]`)), nil
		}}
	}
	for what, w := range map[string]*world{
		"a container started again six hours ago, in a pod of five days": when("process_start_time_seconds", "", fmt.Sprint(now.Add(-6*time.Hour).Unix())),
		"no process start":                        when("process_start_time_seconds", "", ""),
		"no series a day ago":                     when(" offset 1d)", "up{", ""),
		"one more series than then":               when("count by (job, instance) (v", " offset 1d", "2"),
		"one series fewer than then":              when(" offset 1d)", "up{", "2"),
		"a series under other labels for a while": when("count by (job, instance) (count_over_time(v", "", "2"),
	} {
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
	// 80 MB of 100, 5 MB a day, seven days' age: it settles at 35 MB, and
	// first fills in four days if nothing expires before
	fills := func(bytes, age time.Duration) (*snapshot.Dataset, value.Value) {
		d := run(t, editStreamOn(nil, "SCHWAB_MARKET", func(sd map[string]any) {
			st := sd["state"].(map[string]any)
			// 500,000 messages a day of 10 bytes
			st["bytes"], st["messages"], st["first_ts"] = int64(bytes), int64(bytes)/10, ago(age)
			sd["config"].(map[string]any)["max_bytes"] = 100000000
		})).Datasets["nats.market"]
		return d, d.Limit.DaysTo
	}
	if d, to := fills(80000000, 2*day); !to.Known() || to.F() != 4 || len(factsOf(d, "stream.settles")) != 0 {
		t.Errorf("a stream that fills before its oldest message expires: %v", to)
	}
	if d, to := fills(80000000, 5*day); to.State != value.NotRead || to.Why != value.Expires || len(factsOf(d, "stream.settles")) != 1 {
		t.Errorf("a stream that expires before it would fill: %v", to)
	}
	if d, to := fills(30000000, 7*day); to.State != value.NotApplicable || to.Why != value.NoGrowth || len(factsOf(d, "stream.settles")) != 1 {
		t.Errorf("a stream that cannot fill in a whole age limit: %v", to)
	}
	// a bucket keeps one value a key, and a stream may bound its messages
	for k, v := range map[string]any{"max_msgs_per_subject": 1, "max_msgs": 1000, "allow_msg_ttl": true, "allow_rollup_hdrs": true, "allow_msg_schedules": true} {
		if d := run(t, conf("SCHWAB_MARKET", k, v)).Datasets["nats.market"].Limit.DaysTo; d.State != value.NotRead || d.Why != value.Replaces {
			t.Errorf("%s: %v days", k, d)
		}
	}
	// the copies disagree: which holds is not known
	for k, v := range map[string]any{"retention": "interest", "max_age": int64(time.Hour), "max_msgs": 1000, "allow_msg_ttl": true} {
		w := editStreamOn([]string{"nats-0"}, "SCHWAB_MARKET", func(sd map[string]any) { sd["config"].(map[string]any)[k] = v })
		if d := run(t, w).Datasets["nats.market"].Limit.DaysTo; d.State != value.NotRead {
			t.Errorf("%s not known: %v days", k, d)
		}
	}
}

func TestSeveralClaimsAreWhole(t *testing.T) {
	two := func(w *world) *snapshot.Limit {
		c := collector(w)
		if _, err := c.Collect(); err != nil {
			t.Fatal(err)
		}
		for _, k := range c.Contracts {
			if k.Measure().Kind != "pvc" {
				continue
			}
			both := *k
			both.Custom = append([]contract.Prop{}, k.Custom...)
			for i := range both.Custom {
				if both.Custom[i].Property == "measure" {
					both.Custom[i].Value = map[string]any{"kind": "pvc", "target": "observability/vmsingle-vmstack,schwab-ddowell/timescaledb-1"}
				}
			}
			d := snapshot.NewDataset(k.ID)
			c.pvc(d, &both)
			if d.Limit == nil {
				t.Fatal("two claims have no limit")
			}
			return d.Limit
		}
		t.Fatal("no contract measures a claim")
		return nil
	}
	claim := func(f func(m map[string]any)) *world {
		return &world{edit: rewrite("pvcs", each(func(m map[string]any) {
			if m["metadata"].(map[string]any)["name"] == "timescaledb-1" {
				f(m)
			}
		}))}
	}
	if l := two(&world{}); !l.DaysTo.Known() || l.Bytes.F() != 8.3e9+20.6e9 || !l.Used.Known() {
		t.Fatalf("two claims read whole: %+v", l)
	}
	// the young claim's days to full are not known, and the other's are not the two's
	if l := two(claim(func(m map[string]any) { m["metadata"].(map[string]any)["creationTimestamp"] = ago(2 * day) })); l.DaysTo.State != value.NotRead || !l.Used.Known() {
		t.Errorf("two claims, one of them two days old: %+v", l)
	}
	if l := two(claim(func(m map[string]any) { m["status"] = obj{"phase": "Pending"} })); l.Bytes.Known() || l.Used.Known() || l.DaysTo.Known() {
		t.Errorf("two claims, one of them pending: %+v", l)
	}
}

// A full volume is one with nothing available, whatever part of the claim's
// size its filesystem holds.
func TestFullVolumeIsAtItsCap(t *testing.T) {
	w := answering(`kubelet_volume_stats_available_bytes`, func(string) []byte {
		return vector(usedOn("4600000000", "observability", "vmsingle-vmstack"), usedOn("8300000000", "schwab-ddowell", "timescaledb-1"))
	})
	s := run(t, w)
	if l := s.Datasets["obs.vm"].Limit; l == nil || !l.AtCap.True() {
		t.Errorf("a volume with nothing available: %+v", l)
	}
	if v := volumeOf(t, s, "observability/server-volume-victoria-logs-victoria-logs-single-server-0"); v.Usable.State != value.NotRead || v.DaysToFull.Known() {
		t.Errorf("available bytes not reported: %v, %v days", v.Usable, v.DaysToFull)
	}
}

// A job's row before its first run says nothing of a run.
func TestStatusOfAJobThatNeverRan(t *testing.T) {
	s := run(t, &world{edit: rewrite("sql jobs", func(v any) any {
		for _, j := range v.([]any) {
			jm := j.(map[string]any)
			jm["has_run"], jm["last_status"], jm["failures"], jm["last_success"] = false, "Failed", 0, nil
		}
		return v
	})})
	if len(s.Jobs) == 0 {
		t.Fatal("no jobs")
	}
	for _, j := range s.Jobs {
		if j.LastStatus.State != value.NotApplicable {
			t.Errorf("a job that never ran: last run %v", j.LastStatus)
		}
	}
}

// The leader keeps a consumer's last delivery in memory: none given is not never.
func TestNoLastDeliveryIsNotNever(t *testing.T) {
	seen := false
	d := run(t, editStreamOn(nil, "SCHWAB_MARKET", func(sd map[string]any) {
		cs, _ := sd["consumer_detail"].([]any)
		for _, c := range cs {
			delete(c.(map[string]any)["delivered"].(map[string]any), "last_active")
		}
	})).Datasets["nats.market"]
	for _, f := range factsOf(d, "consumer") {
		seen = true
		if v := f.Args["lastActive"]; v.State != value.NotRead {
			t.Errorf("no last delivery given: %v", v)
		}
	}
	if !seen {
		t.Error("no consumer")
	}
}

// Copies made at two times are of two streams.
func TestCopiesOfTwoStreams(t *testing.T) {
	// the same second is not the same time
	later := func(m map[string]any) { m["created"] = strings.Replace(m["created"].(string), "Z", ".5Z", 1) }
	for what, f := range map[string]func(sd map[string]any){
		"a minute ago":      func(sd map[string]any) { sd["created"] = ago(time.Minute) },
		"in the one second": later,
	} {
		d := run(t, editStreamOn([]string{"nats-0"}, "SCHWAB_MARKET", f)).Datasets["nats.market"]
		if d.Rows.Known() || d.Bytes.Known() {
			t.Errorf("a stream made again %s, between the reads: %v rows, %v", what, d.Rows, d.Bytes)
		}
	}
	s := run(t, editStreamOn([]string{"nats-0"}, "SCHWAB_MARKET", func(sd map[string]any) {
		for _, c := range sd["consumer_detail"].([]any) {
			later(c.(map[string]any))
		}
	}))
	fs := factsOf(s.Datasets["nats.market"], "consumer")
	if len(fs) == 0 {
		t.Fatal("no consumer")
	}
	for _, f := range fs {
		// one consumer, whose servers do not agree when it was made: a server
		// restarted before an update of it keeps a time of its own (live, 591)
		if !f.Args["pending"].Known() || !f.Args["filters"].Known() {
			t.Errorf("a consumer with two created times: %v pending, filters %v", f.Args["pending"], f.Args["filters"])
		}
	}
}

// The store keeps a float to so many digits: a size it gives back a millionth
// of a byte off is that size (live, 591).
func TestSizesTheStoreRounds(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "promql ") && !strings.Contains(r, "round(") {
			switch {
			case strings.Contains(r, "cnpg_pg_database_size_bytes"), strings.HasPrefix(r, `promql kubelet_volume_stats_used_bytes{job="kubelet"}`) && !strings.Contains(r, "available"):
				return regexp.MustCompile(`"(\d{6,})"`).ReplaceAll(b, []byte(`"$1.000001"`)), nil
			}
		}
		return b, nil
	}}
	s := run(t, w)
	if !s.Database.Bytes.Known() || !s.Database.Growth7d.Known() {
		t.Errorf("the database: %v bytes, %v in 7 days", s.Database.Bytes, s.Database.Growth7d)
	}
	if v := volumeOf(t, s, "schwab-ddowell/timescaledb-1"); !v.Used.Known() || !v.Growth7d.Known() {
		t.Errorf("its volume: %v used, %v in 7 days", v.Used, v.Growth7d)
	}
}

// What the checks read from the primary stands only while it is the primary.
func TestPrimaryIsStillThePrimary(t *testing.T) {
	moved := false
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if !moved {
			return b, nil
		}
		return rewrite("db-primary", each(func(m map[string]any) { m["metadata"].(map[string]any)["uid"] = "uid-again" }))(r, b)
	}}
	c := collector(w)
	db, still, err := Primary(c.R, c.Cfg, io.Discard)
	if err != nil || db.Pod == "" {
		t.Fatalf("%v %v", db, err)
	}
	if err := still(); err != nil {
		t.Fatalf("the same primary: %v", err)
	}
	if moved = true; still() == nil {
		t.Error("another primary, and the reads stand")
	}
}

// A producer started again inside the day lost what it had not been scraped for.
func TestHopNeedsOneProcess(t *testing.T) {
	hop := func(w *world) value.Fact {
		fs := factsOf(run(t, w).Datasets["db.quotes"], "hop.day")
		if len(fs) != 1 {
			t.Fatalf("%d hop facts", len(fs))
		}
		return fs[0]
	}
	if f := hop(&world{}); !f.Args["covered"].True() || !f.Args["agrees"].Known() {
		t.Fatalf("a producer up all day: %+v", f)
	}
	if f := hop(answering("process_start_time_seconds{namespace=", func(string) []byte { return vector() })); f.Args["covered"].True() || f.Args["agrees"].Known() || f.Args["published"].Known() || f.Args["slack"].Known() {
		t.Errorf("a producer started inside the day: %+v", f)
	}
}

// Longhorn's samples may be of the machine that had the node's name before.
func TestDisksOfANewNode(t *testing.T) {
	s := run(t, &world{edit: rewrite("nodes", each(func(m map[string]any) {
		m["metadata"].(map[string]any)["creationTimestamp"] = ago(time.Minute)
	}))})
	if len(s.Nodes) == 0 {
		t.Fatal("no nodes")
	}
	for _, n := range s.Nodes {
		if n.LonghornCap.Known() || n.LonghornUsage.Known() {
			t.Errorf("a node a minute old: Longhorn %v of %v", n.LonghornUsage, n.LonghornCap)
		}
	}
}

// Followers that cannot be counted are said, not left out.
func TestReplicasNotReadAreSaid(t *testing.T) {
	d := run(t, editStreamOn(nil, "SCHWAB_MARKET", func(sd map[string]any) {
		if cl, ok := sd["cluster"].(map[string]any); ok {
			delete(cl, "replicas")
		}
	})).Datasets["nats.market"]
	if len(factsOf(d, "stream.replicas")) != 1 {
		t.Error("a leader that lists no follower of a replicated stream, and nothing said")
	}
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
	// an old claim whose store was emptied and has a part of the day again
	emptied := &world{edit: func(r string, b []byte) ([]byte, error) {
		switch {
		case strings.HasPrefix(r, `promql count by (job) (up{job="vmsingle-vmstack"}`):
			return vector(), nil
		case strings.Contains(r, "vl_storage_log_min_timestamp_seconds"):
			return vector(sample(fmt.Sprint(now.Add(-3*time.Hour).Unix()), vlStore...)), nil
		}
		return b, nil
	}}
	s := run(t, emptied)
	if d := s.Datasets["obs.vm"]; d.Rows.State != value.NotRead || d.Rows.Why != value.UnderADay {
		t.Errorf("yesterday's series of a store emptied since: %v", d.Rows)
	}
	if d := s.Datasets["obs.vl"]; len(factsOf(d, "log.workload")) != 0 || !hasProblem(d, "logsql:workloads", "partial") {
		t.Errorf("a day's lines of a store emptied since: %v", d.Problems)
	}
	// a store down, or behind, in the day's last hours
	behind := answering("[1d:1h]", func(string) []byte { return vector(sample("21", "job", "vmsingle-vmstack")) })
	if d := run(t, behind).Datasets["obs.vm"]; d.Rows.State != value.NotRead || d.Rows.Why != value.UnderADay {
		t.Errorf("a day's series of a store that held 21 hours of it: %v", d.Rows)
	}
	// an old line sent late to a store emptied six hours ago
	late := answering("process_start_time_seconds{job=\"victoria-logs", func(string) []byte { return vector(sample(fmt.Sprint(now.Add(-6*time.Hour).Unix()), vlStore...)) })
	if d := run(t, late).Datasets["obs.vl"]; len(factsOf(d, "log.workload")) != 0 || !hasProblem(d, "logsql:workloads", "partial") {
		t.Errorf("a day's lines of a process six hours old: %v", d.Problems)
	}
	w := &world{edit: rewrite("sql time-range public.orders", func(v any) any {
		v.([]any)[0].(map[string]any)["oldest"] = ago(3 * time.Hour)
		return v
	})}
	if d := run(t, w).Datasets["db.orders"]; d.RowsPerDay.State != value.NotRead || d.RowsPerDay.Why != value.UnderADay {
		t.Errorf("rows a day of a table three hours old: %v", d.RowsPerDay)
	}
	up := &world{edit: func(r string, b []byte) ([]byte, error) {
		if r != "vt-store" {
			return b, nil
		}
		return scrapedVT(regexp.MustCompile(`(?m)^process_start_time_seconds .*$`).ReplaceAllString(vtText, fmt.Sprintf("process_start_time_seconds %d", now.Add(-3*time.Hour).Unix()))), nil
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
	// the metrics store is read, and the database's claim is not held
	s = run(t, &world{edit: rewrite("pods", each(func(m map[string]any) {
		if m["metadata"].(map[string]any)["name"] == "timescaledb-1" {
			m["spec"].(map[string]any)["volumes"] = []any{}
		}
	}))})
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

// vtAnswers is the world whose read of the traces store's metrics gets f's.
func vtAnswers(f func() []byte) *world {
	return &world{edit: func(r string, b []byte) ([]byte, error) {
		if r == "vt-store" {
			return f(), nil
		}
		return b, nil
	}}
}

// vtWith is the world whose traces store exposes with for old, and so on
// for each further pair.
func vtWith(pairs ...string) *world {
	return &world{edit: func(r string, b []byte) ([]byte, error) {
		if r == "vt-store" {
			return scrapedVT(strings.NewReplacer(pairs...).Replace(vtText)), nil
		}
		return b, nil
	}}
}

// The traces store writes each of these series always: without one, the
// rest is no total (591/3 #2).
func TestTracesTotalsAreWhole(t *testing.T) {
	for _, l := range []string{`vt_data_size_bytes{type="indexdb"} 1000000`, `vt_data_size_bytes{type="storage"} 200000000`} {
		if d := run(t, vtWith(l+"\n", "")).Datasets["obs.vt"]; d.Bytes.Known() || !hasProblem(d, "promql:vt-store", "not-found") {
			t.Errorf("without %s: %v, %v", l, d.Bytes, d.Problems)
		}
	}
	for _, r := range []string{"debug", "too_many_fields", "too_big_timestamp", "too_small_timestamp"} {
		d := run(t, vtWith(`vt_rows_dropped_total{reason="`+r+`"}`, `other{reason="x"}`)).Datasets["obs.vt"]
		if fs := factsOf(d, "store.dropped-start"); len(fs) != 1 || fs[0].Args["rows"].Known() {
			t.Errorf("dropped rows without %s: %v", r, fs)
		}
	}
}

// The store's worker holds its cap against what is on disk: parts still in
// memory are not (591/3 #7).
func TestTracesCapIsHeldAgainstTheDisk(t *testing.T) {
	// without the store's own cap, the limit is the volume's
	capped := func(d *snapshot.Dataset) bool {
		return d.Limit == nil || value.Is(d.Limit.Kind, "store-disk-cap").True()
	}
	d := run(t, vtWith(`{type="storage"} 200000000`, `{type="storage"} 9000000000`)).Datasets["obs.vt"]
	if d.Limit == nil || d.Limit.Used.F() > 0.04 || !value.Not(d.Limit.AtCap).True() {
		t.Errorf("8.8 GB in memory: %+v", d.Limit)
	}
	if d := run(t, vtWith("80000000", "5300000000")).Datasets["obs.vt"]; !d.Limit.AtCap.True() {
		t.Errorf("5.4 GB on disk of 5 GiB: %+v", d.Limit)
	}
	if d := run(t, vtWith(`vt_compressed_data_size_bytes{type="storage/big"}`, `other{type="x"}`)).Datasets["obs.vt"]; d.Limit.Used.Known() {
		t.Errorf("no big parts' size: %+v", d.Limit)
	}
	const gauge = `vt_max_disk_space_usage_bytes{path="/storage"}`
	if d := run(t, vtWith(gauge, "other")).Datasets["obs.vt"]; capped(d) || len(factsOf(d, "store.cap-unset")) != 0 || !hasProblem(d, "promql:vt-store", "shape") {
		t.Errorf("a flag sets a cap and no metric gives it: %+v %v", d.Limit, d.Problems)
	}
	if d := run(t, vtWith(gauge, "other", `value="5GiB"`, `value="0"`)).Datasets["obs.vt"]; capped(d) || len(factsOf(d, "store.cap-unset")) != 1 {
		t.Errorf("no cap: %+v", d.Limit)
	}
}

// Compression is on or off as the hypertable says; the statistics have no
// row for one with no chunk yet (591/3 #1).
func TestCompressionIsTheHypertablesWord(t *testing.T) {
	row := func(on any) *world {
		return &world{edit: rewrite("sql compression", func(v any) any {
			m := v.([]any)[0].(map[string]any)
			m["enabled"], m["chunks"], m["compressed"], m["before"], m["after"] = on, nil, nil, nil, nil
			return v
		})}
	}
	for fact, w := range map[string]*world{"compression.none-yet": row(true), "compression.off": row(false)} {
		d := run(t, w).Datasets["db.quotes"]
		if len(factsOf(d, fact)) != 1 || len(factsOf(d, "compression.none-yet"))+len(factsOf(d, "compression.off")) != 1 {
			t.Errorf("%s: %v", fact, d.Facts)
		}
	}
	none := &world{edit: rewrite("sql compression", func(any) any { return []any{} })}
	if d := run(t, none).Datasets["db.quotes"]; len(factsOf(d, "compression.off")) != 0 || !hasProblem(d, "sql:compression", "not-found") {
		t.Errorf("no row for the hypertable: %v", d.Problems)
	}
}

// A name is not the object: another stream's consumer, and an engine and a
// claim made again (591/3 #5).
func TestNamesOfAnEarlierObject(t *testing.T) {
	for k, v := range map[string]any{"stream_name": "OTHER"} {
		w := editStreamOn([]string{"nats-1"}, "EVENTS", func(sd map[string]any) {
			sd["consumer_detail"].([]any)[0].(map[string]any)[k] = v
		})
		st, _ := run(t, w).Stream("EVENTS")
		if st == nil || len(st.Consumers) != 1 || st.Consumers[0].Pending.State != value.NotRead || st.Consumers[0].Filters.State != value.NotRead {
			t.Errorf("copies that differ in %s: %+v", k, st)
		}
	}
	s := run(t, &world{edit: rewrite("longhorn-engines", each(func(m map[string]any) {
		m["metadata"].(map[string]any)["ownerReferences"].([]any)[0].(map[string]any)["uid"] = "uid-earlier"
	}))})
	if v := volumeOf(t, s, "schwab-ddowell/timescaledb-1"); v.Healthy.State != value.NotRead || !v.Replicas.Known() {
		t.Errorf("an earlier volume's engine: healthy %v of %v", v.Healthy, v.Replicas)
	}
	// a pod's own volume: the claim named after it is its own, or is not
	for uid, known := range map[string]bool{uidOf("Pod", "openbao", "openbao-0"): true, "uid-earlier": false} {
		w := &world{edit: func(r string, b []byte) ([]byte, error) {
			switch r {
			case "pods":
				return rewrite(r, each(func(m map[string]any) {
					if m["metadata"].(map[string]any)["name"] == "openbao-0" {
						m["spec"].(map[string]any)["volumes"] = []any{map[string]any{"name": "data", "ephemeral": map[string]any{}}}
					}
				}))(r, b)
			case "pvcs":
				return rewrite(r, each(func(m map[string]any) {
					if md := m["metadata"].(map[string]any); md["name"] == "data-openbao-0" {
						md["name"] = "openbao-0-data"
						md["ownerReferences"] = []any{map[string]any{"apiVersion": "v1", "kind": "Pod", "name": "openbao-0", "controller": true, "uid": uid}}
					}
				}))(r, b)
			}
			return b, nil
		}}
		found := false
		for _, v := range run(t, w).Volumes {
			if value.Is(v.StorageClass, "local-path").True() {
				found = true
				if v.Owner.Known() != known {
					t.Errorf("a claim controlled by %s: owner %v", uid, v.Owner)
				}
			}
		}
		if !found {
			t.Error("the claim is missing")
		}
	}
}

// The database holds rows of any day: prices of 1969, and a period the SEC
// has as 6016. The first is read, and the second is said to be in the
// future whether or not the oldest row's time was read.
func TestRowsOfAnyDay(t *testing.T) {
	orders := func(col string, v any) *snapshot.Dataset {
		w := &world{edit: rewrite("sql time-range public.orders", func(x any) any {
			x.([]any)[0].(map[string]any)[col] = v
			return x
		})}
		return run(t, w).Datasets["db.orders"]
	}
	d := orders("oldest", "1969-12-31T00:00:00Z")
	if d.Oldest.Text != "1969-12-31T00:00:00Z" || !d.RowsPerDay.Known() || len(d.Problems) != 0 || len(factsOf(d, "time.future")) != 0 {
		t.Errorf("a row of 1969: oldest %v, %v a day, problems %v", d.Oldest, d.RowsPerDay, d.Problems)
	}
	if d := orders("newest", "6016-06-30T00:00:00Z"); len(factsOf(d, "time.future")) != 1 {
		t.Errorf("a newest row of 6016: facts %v", d.Facts)
	}
	w := &world{edit: rewrite("sql time-range public.orders", func(x any) any {
		m := x.([]any)[0].(map[string]any)
		m["oldest"], m["newest"] = "no time", "6016-06-30T00:00:00Z"
		return x
	})}
	if d := run(t, w).Datasets["db.orders"]; d.Oldest.Known() || !hasProblem(d, "sql:time-range", "shape") || len(factsOf(d, "time.future")) != 1 {
		t.Errorf("a newest row of 6016 beside an unread oldest: oldest %v, facts %v, problems %v", d.Oldest, d.Facts, d.Problems)
	}
}

// Both ends of a table are read or neither is there, and a table with rows
// of this week has them (Codex review 650/4 #4).
func TestRowBoundsAgree(t *testing.T) {
	ends := func(last7 int, oldest, newest any) *snapshot.Dataset {
		w := &world{edit: rewrite("sql time-range public.orders", func(x any) any {
			m := x.([]any)[0].(map[string]any)
			m["last7"], m["oldest"], m["newest"] = last7, oldest, newest
			return x
		})}
		return run(t, w).Datasets["db.orders"]
	}
	day1 := ago(20 * day)
	for name, d := range map[string]*snapshot.Dataset{
		"no oldest":          ends(4, nil, day1),
		"no newest":          ends(4, day1, nil),
		"rows and no ends":   ends(4, nil, nil),
		"an infinite oldest": ends(4, "-infinity", day1),
		"an infinite newest": ends(4, day1, "infinity"),
		"an oldest BC":       ends(4, "2026-12-23 00:00:00+00 BC", day1),
	} {
		if !hasProblem(d, "sql:time-range", "shape") || name != "an infinite newest" && d.RowsPerDay.Known() {
			t.Errorf("%s: %v a day, problems %v", name, d.RowsPerDay, d.Problems)
		}
	}
	// to_char has null for an infinite time and drops the era of a year
	// before 1, so the query keeps their text
	w := &world{}
	run(t, w)
	asked := strings.Join(w.asked["sql time-range public.orders"], " ")
	for _, end := range []string{"min", "max"} {
		if col := end + `("created_at")`; !strings.Contains(asked, "case when isfinite("+col+") and extract(year from "+col+") > 0 then to_char("+col) || !strings.Contains(asked, "else "+col+"::text end") {
			t.Errorf("the %s of an infinite time is not kept: %s", end, asked)
		}
	}
	if d := ends(0, nil, nil); len(d.Problems) != 0 || d.Oldest.State != value.NotApplicable {
		t.Errorf("an empty table: %v, %v", d.Oldest, d.Problems)
	}
}
