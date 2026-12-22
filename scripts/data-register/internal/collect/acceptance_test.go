package collect

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// rewrite edits one route's JSON answer.
func rewrite(route string, f func(v any) any) func(string, []byte) ([]byte, error) {
	return func(r string, b []byte) ([]byte, error) {
		if r != route {
			return b, nil
		}
		v, _ := decodeAny(b)
		return json.Marshal(f(v))
	}
}

func run(t *testing.T, w *world) *snapshot.Snapshot {
	t.Helper()
	s, err := collector(w).Collect()
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func factsOf(d *snapshot.Dataset, key string) []value.Fact {
	var out []value.Fact
	for _, f := range d.Facts {
		if string(f.Key) == key {
			out = append(out, f)
		}
	}
	return out
}

// Case 3: a replica in mode WO is rebuilding, not healthy. Phase 1 counted
// every replica object whose state was running (collect.go:1377 at
// 817b179), and a rebuilding replica is running.
func TestCase3RebuildingReplicaIsNotHealthy(t *testing.T) {
	w := &world{edit: rewrite("longhorn-engines", func(v any) any {
		for _, e := range v.(map[string]any)["items"].([]any) {
			em := e.(map[string]any)
			if em["spec"].(map[string]any)["volumeName"] == "pvc-1" {
				em["status"] = map[string]any{"replicaModeMap": map[string]any{"r1": "RW", "r2": "WO"}}
			}
		}
		return v
	})}
	s := run(t, w)
	v, _ := s.Volume("schwab-ddowell/timescaledb-1")
	if v.Healthy.F() != 1 || v.Rebuilding.F() != 1 || v.Replicas.F() != 2 {
		t.Fatalf("healthy %v rebuilding %v of %v", v.Healthy, v.Rebuilding, v.Replicas)
	}
}

// Case 4: when no server reports itself the stream's leader, the counts
// come from a follower and say so. Phase 1 kept the numbers as plain
// numbers and noted "a replica (leader not read)" in a text field.
func TestCase4FollowerCountsAreProvisional(t *testing.T) {
	noLeader := func(v any) any {
		for _, a := range v.(map[string]any)["account_details"].([]any) {
			for _, st := range a.(map[string]any)["stream_detail"].([]any) {
				sm := st.(map[string]any)
				if sm["name"] == "SCHWAB_MARKET" {
					sm["cluster"].(map[string]any)["leader"] = "nats-9"
				}
			}
		}
		return v
	}
	w := &world{}
	w.edit = func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "jsz ") {
			return rewrite(r, noLeader)(r, b)
		}
		return b, nil
	}
	s := run(t, w)
	st, _ := s.Stream("SCHWAB_MARKET")
	if st.Messages.State != value.Provisional || st.Bytes.State != value.Provisional || st.Leader.Known() {
		t.Fatalf("messages %v bytes %v leader %v", st.Messages, st.Bytes, st.Leader)
	}
	d := s.Datasets["nats.market"]
	if d.Rows.State != value.Provisional || !strings.Contains(value.Format(d.Rows), "provisional") {
		t.Fatalf("rows %v reads %q", d.Rows, value.Format(d.Rows))
	}
	if len(factsOf(d, "stream.follower")) != 1 {
		t.Errorf("no follower fact: %v", d.Facts)
	}
}

// Case 5: the Cluster's lastSuccessfulBackup counts when no completed
// Backup object is left. Phase 1 read the field and did not use it, and
// wrote "last success: never" (collect.go:1834-1855 at 817b179).
func TestCase5ClusterLastSuccessCounts(t *testing.T) {
	w := &world{edit: rewrite("backups", func(v any) any {
		return map[string]any{"items": []any{backup("timescaledb", "failed", 0)}}
	})}
	s := run(t, w)
	d := s.Datasets["backups.cnpg"]
	if got, _ := d.LastSuccess.Time(); !got.Equal(now.Add(-day)) {
		t.Fatalf("last success %v", d.LastSuccess)
	}
	if len(factsOf(d, "last-success.never")) != 0 {
		t.Fatal("says never despite the Cluster's last success")
	}
	if len(factsOf(d, "backup.phase")) != 1 {
		t.Errorf("phases: %v", factsOf(d, "backup.phase"))
	}
}

// Deferred from phase 1: rows a day for a table younger than 7 days is
// divided by its age, and says it is an estimate.
func TestYoungTableDivisor(t *testing.T) {
	d := run(t, &world{}).Datasets["db.orders"]
	if d.RowsPerDay.State != value.Estimate || d.RowsPerDay.Why != value.Young || d.RowsPerDay.F() != 200 {
		t.Fatalf("rows a day %v", d.RowsPerDay)
	}
}

// Deferred from phase 1: bytes a day for a compressed hypertable is what a
// day costs once compressed (compressed bytes over their span), not rows a
// day at the uncompressed bytes per row.
func TestBytesPerDayNetOfCompression(t *testing.T) {
	d := run(t, &world{}).Datasets["db.quotes"]
	want := 1800000000.0 / 406
	if d.BytesPerDay.State != value.Estimate || d.BytesPerDay.Why != value.ChunkSpan || d.BytesPerDay.F() != want {
		t.Fatalf("bytes a day %v, want %v", d.BytesPerDay, want)
	}
}

// Deferred from phase 1: etcd snapshots per node count each node's ready
// local copies; an S3 copy and a snapshot not ready are counted apart.
func TestEtcdPerNode(t *testing.T) {
	d := run(t, &world{}).Datasets["backups.etcd"]
	per := map[string]float64{}
	for _, f := range factsOf(d, "etcd.node") {
		per[f.Args["node"].Text] = f.Args["count"].F()
	}
	if per["dpi2"] != 2 || per["dpi3"] != 1 || len(per) != 2 {
		t.Fatalf("per node %v", per)
	}
	if len(factsOf(d, "etcd.not-ready")) != 1 {
		t.Error("the snapshot not ready is not reported")
	}
}

// Deferred from phase 1: VictoriaMetrics' series count is for a whole day,
// yesterday, not the partial day in progress.
func TestVMSeriesForYesterday(t *testing.T) {
	c := collector(&world{})
	if _, err := c.Collect(); err != nil {
		t.Fatal(err)
	}
	for _, call := range c.Calls() {
		if routeOf(call.Args) == "vm-tsdb" {
			if !strings.Contains(strings.Join(call.Args, " "), "date=2026-12-04") {
				t.Fatalf("tsdb status read without yesterday's date: %v", call.Args)
			}
			return
		}
	}
	t.Fatal("no tsdb status read")
}

// The database pod is checked before and after: a restart during the
// collection stops it (the prompt's stop condition).
func TestDatabaseRestartStops(t *testing.T) {
	if _, err := collector(&world{restarts: []int64{3, 4}}).Collect(); err == nil || !strings.Contains(err.Error(), "STOP") {
		t.Fatalf("a restart during collection: %v", err)
	}
	if _, err := collector(&world{pods: []string{"timescaledb-1", "timescaledb-2"}}).Collect(); err == nil || !strings.Contains(err.Error(), "STOP") {
		t.Fatalf("a failover during collection: %v", err)
	}
	// A pod recreated under the same name restarts its count: review #6, #22.
	if _, err := collector(&world{uids: []string{"a", "b"}, restarts: []int64{3, 0}}).Collect(); err == nil || !strings.Contains(err.Error(), "STOP") {
		t.Fatalf("a recreated primary during collection: %v", err)
	}
	// No status for the PostgreSQL container is no reading, not zero restarts.
	w := &world{edit: rewrite("db-primary", func(v any) any {
		p := v.(map[string]any)["items"].([]any)[0].(map[string]any)
		p["status"] = map[string]any{"containerStatuses": []any{}}
		return v
	})}
	if _, err := collector(w).Collect(); err == nil {
		t.Fatal("collected with no status for the database container")
	}
}

// ---- review round 1: a result counts only on its own positive evidence

func jobsWith(items ...any) func(string, []byte) ([]byte, error) {
	return rewrite("jobs", func(any) any { return map[string]any{"items": items} })
}

func job(name string, created time.Duration, uid string, status map[string]any) map[string]any {
	return map[string]any{"metadata": map[string]any{"name": name, "creationTimestamp": ago(created),
		"ownerReferences": []any{map[string]any{"kind": "CronJob", "name": "openbao-snapshot", "uid": uid}}}, "status": status}
}

func latestRun(t *testing.T, w *world) value.Value {
	t.Helper()
	for _, f := range factsOf(run(t, w).Datasets["backups.openbao"], "cron.latest") {
		return f.Args["run"]
	}
	t.Fatal("no latest-run fact")
	return value.Value{}
}

// Review #4, #11, #16: success needs a Complete condition; a Job of an
// earlier CronJob with the same name is not this one's; a tie or both
// conditions is a conflict.
func TestJobOutcomeNeedsEvidence(t *testing.T) {
	cond := func(ty string) map[string]any {
		return map[string]any{"conditions": []any{map[string]any{"type": ty, "status": "True"}}}
	}
	for name, c := range map[string]struct {
		w    *world
		want value.Value
	}{
		"no conditions":   {&world{edit: jobsWith(job("j", time.Hour, "cj-1", map[string]any{}))}, value.W("cron.run", "unfinished")},
		"complete":        {&world{edit: jobsWith(job("j", time.Hour, "cj-1", cond("Complete")))}, value.W("cron.run", "succeeded")},
		"earlier cronjob": {&world{edit: jobsWith(job("j", time.Hour, "cj-0", cond("Complete")))}, value.W("cron.run", "none")},
		"no status":       {&world{edit: jobsWith(map[string]any{"metadata": job("j", time.Hour, "cj-1", nil)["metadata"]})}, value.UnreadWord("cron.run", value.Missing)},
		"complete and failed": {&world{edit: jobsWith(job("j", time.Hour, "cj-1", map[string]any{"conditions": []any{
			map[string]any{"type": "Complete", "status": "True"}, map[string]any{"type": "Failed", "status": "True"}}}))}, value.UnreadWord("cron.run", value.Conflict)},
		"tie": {&world{edit: jobsWith(job("a", time.Hour, "cj-1", cond("Complete")), job("b", time.Hour, "cj-1", cond("Failed")))}, value.UnreadWord("cron.run", value.Conflict)},
	} {
		if got := latestRun(t, c.w); got.State != c.want.State || got.Text != c.want.Text || got.Why != c.want.Why {
			t.Errorf("%s: %+v, want %+v", name, got, c.want)
		}
	}
}

// Review #8: an etcd snapshot that does not say whether it is ready is not
// counted as failed; a repeated object is not counted twice.
func TestEtcdReadinessAndIdentity(t *testing.T) {
	strip := rewrite("etcd", func(v any) any {
		delete(v.(map[string]any)["items"].([]any)[0].(map[string]any)["status"].(map[string]any), "readyToUse")
		return v
	})
	d := run(t, &world{edit: strip}).Datasets["backups.etcd"]
	if d.Rows.Known() || d.LastSuccess.Known() {
		t.Errorf("readiness missing: rows %v, last success %v", d.Rows, d.LastSuccess)
	}
	dup := rewrite("etcd", func(v any) any {
		items := v.(map[string]any)["items"].([]any)
		v.(map[string]any)["items"] = append(items, items[0])
		return v
	})
	d = run(t, &world{edit: dup}).Datasets["backups.etcd"]
	if d.Rows.Known() || d.Rows.Why != value.Conflict {
		t.Errorf("a repeated snapshot: rows %v", d.Rows)
	}
}

// Review #2, #9, #14, #23: two servers both reporting themselves the
// stream's leader is no authority: the counts are not read.
func TestCompetingLeaders(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if !strings.HasPrefix(r, "jsz ") {
			return b, nil
		}
		server := strings.TrimPrefix(r, "jsz ")
		return rewrite(r, func(v any) any {
			for _, a := range v.(map[string]any)["account_details"].([]any) {
				for _, st := range a.(map[string]any)["stream_detail"].([]any) {
					sm := st.(map[string]any)
					if sm["name"] == "SCHWAB_MARKET" {
						sm["cluster"].(map[string]any)["leader"] = server
					}
				}
			}
			return v
		})(r, b)
	}}
	st, _ := run(t, w).Stream("SCHWAB_MARKET")
	if st.Messages.Known() || st.Bytes.Known() || st.Leader.Known() || st.Messages.Why != value.Conflict {
		t.Fatalf("messages %v bytes %v leader %v", st.Messages, st.Bytes, st.Leader)
	}
	for _, k := range st.Consumers {
		if k.Pending.Known() {
			t.Errorf("consumer pending %v under conflicting leaders", k.Pending)
		}
	}
}

// Review #3, #17: an engine that does not say it is active, or a replica
// mode outside Longhorn's three, gives no health count.
func TestLonghornHealthNeedsActiveEngineAndKnownModes(t *testing.T) {
	edit := func(f func(e map[string]any)) *world {
		return &world{edit: rewrite("longhorn-engines", func(v any) any {
			for _, e := range v.(map[string]any)["items"].([]any) {
				em := e.(map[string]any)
				if em["spec"].(map[string]any)["volumeName"] == "pvc-1" {
					f(em)
				}
			}
			return v
		})}
	}
	v, _ := run(t, edit(func(e map[string]any) {
		e["status"] = map[string]any{"replicaModeMap": map[string]any{"r1": "RW", "r2": "XX"}}
	})).
		Volume("schwab-ddowell/timescaledb-1")
	if v.Healthy.Known() || v.Rebuilding.Known() {
		t.Errorf("unknown mode: healthy %v rebuilding %v", v.Healthy, v.Rebuilding)
	}
	v, _ = run(t, edit(func(e map[string]any) { delete(e["spec"].(map[string]any), "active") })).Volume("schwab-ddowell/timescaledb-1")
	if v.Healthy.Known() {
		t.Errorf("engine with no active flag: healthy %v", v.Healthy)
	}
	// two active engines for one volume: which one's modes count is not known
	v, _ = run(t, &world{edit: rewrite("longhorn-engines", func(v any) any {
		m := v.(map[string]any)
		second := engine("pvc-1", map[string]any{"r1": "RW", "r9": "RW", "r2": "RW"})
		second["metadata"].(obj)["name"] = "pvc-1-e-1"
		m["items"] = append(m["items"].([]any), second)
		return v
	})}).Volume("schwab-ddowell/timescaledb-1")
	if v.Healthy.Known() {
		t.Errorf("two active engines: healthy %v", v.Healthy)
	}
}

// Review #5, #10, #15: a named read answered by another object gives none
// of that object's values.
func TestWrongObjectGivesNoValues(t *testing.T) {
	w := &world{edit: rewrite("cnpg-cluster", func(v any) any {
		v.(map[string]any)["metadata"].(map[string]any)["name"] = "another"
		return v
	})}
	s, err := collector(w).Collect()
	if err != nil {
		t.Fatal(err)
	}
	d := s.Datasets["backups.cnpg"]
	if d.Oldest.Known() || len(d.Problems) == 0 {
		t.Fatalf("oldest %v problems %v", d.Oldest, d.Problems)
	}
}

// Review #7, #19: a volume outside the register's namespaces is not read,
// and a relation no contract or catalog declares is withheld.
// (public.account_ledger is declared by a test contract; public.private_feed is not.)
func TestNamesOutsideScope(t *testing.T) {
	w := &world{edit: rewrite("pvcs", func(v any) any {
		m := v.(map[string]any)
		m["items"] = append(m["items"].([]any), pvc("other-tenant", "undeclared-claim-123", "longhorn", "1Gi", day))
		return m
	})}
	w2 := w.edit
	w.edit = func(r string, b []byte) ([]byte, error) {
		b, _ = w2(r, b)
		if r != "sql catalog" {
			return b, nil
		}
		return rewrite(r, func(v any) any {
			return append(v.([]any), map[string]any{"name": "public.private_feed", "oid": "29999", "kind": "table", "bytes": 8192, "rows": 1, "not_analyzed": false, "rls": false})
		})(r, b)
	}
	s := run(t, w)
	if v, _ := s.Volume("other-tenant/undeclared-claim-123"); v != nil {
		t.Error("another tenant's volume is listed")
	}
	b, _ := json.Marshal(s)
	if strings.Contains(string(b), "undeclared-claim-123") || strings.Contains(string(b), "private_feed") {
		t.Error("an undeclared name reached the snapshot")
	}
}

// e2#59, e4#37: a leader's follower list shorter than the configured
// replicas does not give a measured total.
func TestShortReplicaListIsNotATotal(t *testing.T) {
	w := &world{edit: rewrite("jsz nats-0", func(v any) any {
		for _, s := range v.(map[string]any)["account_details"].([]any)[0].(map[string]any)["stream_detail"].([]any) {
			cl := s.(map[string]any)["cluster"].(map[string]any)
			cl["replicas"] = cl["replicas"].([]any)[:1]
		}
		return v
	})}
	st, _ := run(t, w).Stream("EVENTS") // nats-0 leads EVENTS
	if st.ReplicasTotal.Known() || st.ReplicasCurrent.Known() {
		t.Errorf("total %v current %v", st.ReplicasTotal, st.ReplicasCurrent)
	}
}

// e2#58: a table whose oldest row cannot be read has no known rate: its
// age decides the window the rows span.
func TestUnreadOldestGivesNoRate(t *testing.T) {
	w := &world{edit: rewrite("sql time-range public.quotes", func(v any) any {
		v.([]any)[0].(map[string]any)["oldest"] = "not a time"
		return v
	})}
	if d := run(t, w).Datasets["db.quotes"]; d.RowsPerDay.Known() {
		t.Errorf("rows a day %v", d.RowsPerDay)
	}
}

// Codex 345/2 #1: a job that has never run has no statistics, and its
// failures are null: that is not a fault, and the catalog still reads.
func TestNeverRunJobReads(t *testing.T) {
	w := &world{edit: rewrite("sql jobs", func(v any) any {
		r := v.([]any)[0].(map[string]any)
		r["has_run"], r["failures"], r["last_success"], r["last_status"] = false, nil, nil, nil
		return v
	})}
	s := run(t, w)
	if len(s.Warnings) != 0 {
		t.Errorf("warnings %v", s.Warnings)
	}
	if len(s.Jobs) == 0 || s.Jobs[0].TotalFailures.State != value.NotApplicable {
		t.Fatalf("jobs %d, first %+v", len(s.Jobs), s.Jobs)
	}
	for _, j := range s.Jobs[1:] {
		if !j.TotalFailures.Known() {
			t.Errorf("another job's failures %v", j.TotalFailures)
		}
	}
}

// Codex 345/2 #1: a Pending claim has no capacity yet; the other volumes
// still read.
func TestPendingClaimReads(t *testing.T) {
	w := &world{edit: rewrite("pvcs", func(v any) any {
		it := v.(map[string]any)["items"].([]any)[0].(map[string]any)
		it["status"] = map[string]any{"phase": "Pending"}
		return v
	})}
	pending := w.edit // and its PV does not name it yet (pre-binding)
	w.edit = func(r string, b []byte) ([]byte, error) {
		if r == "pvs" {
			b = []byte(strings.Replace(string(b), `"claimRef"`, `"x"`, 1))
		}
		return pending(r, b)
	}
	s := run(t, w)
	known := 0
	for _, v := range s.Volumes {
		if v.Capacity.Known() {
			known++
		}
	}
	if len(s.Volumes) < 2 || known != len(s.Volumes)-1 {
		t.Errorf("%d volumes, %d with a capacity", len(s.Volumes), known)
	}
	if len(s.Warnings) != 0 { // a warning blocks the command's write
		t.Errorf("warnings %v", s.Warnings)
	}
}

// e4#73: a claim's owner is the one every pod holding it agrees on, not the
// owner of whichever pod is listed first.
func TestClaimOwnerNeedsAgreement(t *testing.T) {
	for _, name := range []string{"aaa-other", "zzz-other"} {
		w := &world{edit: rewrite("pods", func(v any) any {
			items := v.(map[string]any)["items"].([]any)
			p := clone(pod("schwab-ddowell", name, "Running", "StatefulSet/other", []string{"x"}, "timescaledb-1"))
			v.(map[string]any)["items"] = append(items, p)
			return v
		})}
		v, _ := run(t, w).Volume("schwab-ddowell/timescaledb-1")
		if v == nil || v.Owner.Known() {
			t.Errorf("%s: two pods with different owners hold the claim, and its owner reads %v", name, v)
		}
	}
}

// e4#19: a recovery location is local or S3 by its scheme; any other text
// is no location, so it is counted under none.
func TestEtcdUnknownLocation(t *testing.T) {
	w := &world{edit: rewrite("etcd", func(v any) any {
		for _, x := range v.(map[string]any)["items"].([]any) {
			spec := x.(map[string]any)["spec"].(map[string]any)
			if spec["location"] == "s3://bucket/c" {
				spec["location"] = "ftp://bucket/c"
			}
			if spec["location"] == "file:///var/lib/rancher/k3s/server/db/snapshots/c" {
				spec["location"] = "nfs://var/lib/rancher/k3s/server/db/snapshots/c"
			}
		}
		return v
	})}
	d := run(t, w).Datasets["backups.etcd"]
	for _, f := range factsOf(d, "etcd.node") {
		if f.Args["node"].Text == "dpi3" && f.Args["count"].Known() && f.Args["count"].F() != 0 {
			t.Errorf("dpi3's only local snapshot moved to an unknown scheme, and it still counts %v", f.Args["count"])
		}
	}
	for _, f := range factsOf(d, "etcd.location") {
		if f.Args["location"].Text == "s3" {
			t.Errorf("the S3 snapshot moved to ftp, and S3 still counts %v", f.Args["count"])
		}
	}
}

// #9, P12 (e4#3, e4#7, e4#11, e4#22, e6#3): the log inventory asks only
// for the register's namespaces, refuses an answer that holds another, and
// names only a declared workload the API server lists as running.
func TestLogScope(t *testing.T) {
	c := collector(&world{})
	s, err := c.Collect()
	if err != nil {
		t.Fatal(err)
	}
	asked := false
	for _, call := range c.Calls() {
		if routeOf(call.Args) == "logsql" {
			q, _ := url.QueryUnescape(strings.Join(call.Args, " "))
			asked = strings.Contains(q, `namespace:in("schwab-ddowell", "nats", "observability", "openbao")`)
		}
	}
	if !asked {
		t.Error("the log query is not filtered to the register's namespaces")
	}
	d := s.Datasets["obs.vl"]
	if len(factsOf(d, "log.workload")) != 1 || len(factsOf(d, "log.other")) != 1 {
		t.Fatalf("healthy: %v", d.Facts)
	}
	logs := func(body string) *snapshot.Dataset {
		return run(t, &world{edit: func(r string, b []byte) ([]byte, error) {
			if r == "logsql" {
				return []byte(body), nil
			}
			return b, nil
		}}).Datasets["obs.vl"]
	}
	d = logs(`{"rows":"10","namespace":"schwab-ddowell","pod":"go-paper-trader-7d9f-abcde","container":"go-paper-trader"}
{"rows":"5","namespace":"argocd","pod":"n-1","container":"notifications-controller"}
`)
	if len(factsOf(d, "log.workload"))+len(factsOf(d, "log.other")) != 0 || !hasProblem(d, "logsql:workloads", "mismatch") {
		t.Errorf("a line from another namespace: facts %v problems %v", d.Facts, d.Problems)
	}
	// a declared workload in scope whose pod is not running: counted, not named
	d = run(t, &world{edit: rewrite("pods", func(v any) any {
		for _, p := range v.(map[string]any)["items"].([]any) {
			pm := p.(map[string]any)
			if pm["metadata"].(map[string]any)["name"] == "go-paper-trader-7d9f-abcde" {
				pm["status"] = map[string]any{"phase": "Pending"}
			}
		}
		return v
	})}).Datasets["obs.vl"]
	if len(factsOf(d, "log.workload")) != 0 || len(factsOf(d, "log.other")) != 1 {
		t.Errorf("a workload not running is named: %v", d.Facts)
	}
	// Codex review 369 #2: a Running pod whose container waits does not
	// run it; a container name two owners share names neither
	edited := func(f func(items []any) []any) *snapshot.Dataset {
		return run(t, &world{edit: rewrite("pods", func(v any) any {
			m := v.(map[string]any)
			m["items"] = f(m["items"].([]any))
			return v
		})}).Datasets["obs.vl"]
	}
	trader := func(items []any) map[string]any {
		for _, p := range items {
			if pm := p.(map[string]any); pm["metadata"].(map[string]any)["name"] == "go-paper-trader-7d9f-abcde" {
				return pm
			}
		}
		t.Fatal("no go-paper-trader pod")
		return nil
	}
	d = edited(func(items []any) []any {
		st := trader(items)["status"].(map[string]any)
		st["containerStatuses"] = []any{map[string]any{"name": "go-paper-trader", "ready": false, "state": map[string]any{"waiting": map[string]any{"reason": "CrashLoopBackOff"}}}}
		return items
	})
	if len(factsOf(d, "log.workload")) != 0 || len(factsOf(d, "log.other")) != 1 {
		t.Errorf("a waiting container in a Running pod is named: %v", d.Facts)
	}
	d = edited(func(items []any) []any {
		return append(items, pod("schwab-ddowell", "other-1", "Running", "StatefulSet/other", []string{"go-paper-trader"}))
	})
	if len(factsOf(d, "log.workload")) != 0 || len(factsOf(d, "log.other")) != 1 {
		t.Errorf("a container name two owners share is named: %v", d.Facts)
	}
	d = logs(`{"rows":"10","namespace":"schwab-ddowell","pod":"go-paper-trader-7d9f-abcde","container":"go-paper-trader"}
{"rows":"5","pod":"n-1","container":"notifications-controller"}
`)
	if len(factsOf(d, "log.workload"))+len(factsOf(d, "log.other")) != 0 || !hasProblem(d, "logsql:workloads", "shape") {
		t.Errorf("a line with no namespace: facts %v problems %v", d.Facts, d.Problems)
	}
}

func hasProblem(d *snapshot.Dataset, read, kind string) bool {
	for _, p := range d.Problems {
		if p.Read == read && string(p.Kind) == kind {
			return true
		}
	}
	return false
}

// Codex review 345 #3: metrics joined or subtracted must describe one
// object at one instant.
func TestMetricAttribution(t *testing.T) {
	c := collector(&world{})
	s, err := c.Collect()
	if err != nil {
		t.Fatal(err)
	}
	for _, call := range c.Calls() {
		if !strings.HasPrefix(routeOf(call.Args), "promql ") {
			continue
		}
		q, _ := url.QueryUnescape(strings.Join(call.Args, " "))
		// one evaluation time for every query: the collection's instant
		if !strings.Contains(q, fmt.Sprintf("&time=%d", now.Unix())) {
			t.Errorf("%s: not pinned to the collection's instant: %s", call.Read, q)
		}
		// the database size is the primary's own series, not a maximum;
		// node filesystems are each series as scraped
		switch call.Read {
		case "promql:database-size", "promql:database-size-7d":
			if strings.Contains(q, "max(") || !strings.Contains(q, `pod="timescaledb-1"`) {
				t.Errorf("%s: not the primary's own series: %s", call.Read, q)
			}
		case "promql:root-size", "promql:root-avail":
			if strings.Contains(q, "max by") {
				t.Errorf("%s: a maximum by address: %s", call.Read, q)
			}
		}
	}
	if g := s.Database.Growth7d; !g.Known() || g.F() != 600000000 {
		t.Errorf("database growth: %v", g)
	}
	// a sample evaluated at another instant is not joined with the rest
	at := func() *world {
		return &world{edit: func(r string, b []byte) ([]byte, error) {
			if !strings.HasPrefix(r, "promql ") || !bytes.Contains(b, []byte("2600000000")) {
				return b, nil
			}
			return bytes.ReplaceAll(b, []byte(fmt.Sprint(now.Unix())), []byte(fmt.Sprint(now.Unix()-60))), nil
		}}
	}
	if b := run(t, at()).Database.Bytes; b.Known() {
		t.Errorf("a size evaluated a minute early: %v", b)
	}
	// two series for the primary: ambiguous, not the larger
	two := &world{edit: func(r string, b []byte) ([]byte, error) {
		if strings.HasPrefix(r, "promql ") && bytes.Contains(b, []byte(`"2600000000"`)) {
			return vector(sample("2600000000", "pod", "timescaledb-1"), sample("9000000000", "pod", "timescaledb-1", "cluster", "other")), nil
		}
		return b, nil
	}}
	if b := run(t, two).Database.Bytes; b.Known() {
		t.Errorf("two series for the primary: %v", b)
	}
	// a claim younger than the window has no growth over it: what the name
	// held before was its predecessor's
	if v, _ := s.Volume("observability/server-volume-victoria-traces-vt-single-server-0"); v == nil || v.Growth30d.Known() || v.Growth30d.Why != value.Young {
		t.Errorf("a 20-day-old claim's 30-day growth: %v", v)
	}
	// two nodes reporting one address: neither is joined to its series
	shared := &world{edit: rewrite("nodes", func(v any) any {
		v.(map[string]any)["items"] = []any{clone(node("dpi1", "10.0.0.1")), clone(node("tpi1", "10.0.0.1")), clone(node("fw1", "10.0.0.3"))}
		return v
	})}
	for _, n := range run(t, shared).Nodes {
		if (n.Name.Text == "dpi1" || n.Name.Text == "tpi1") && n.RootSize.Known() {
			t.Errorf("%s shares its address and reads %v", n.Name.Text, n.RootSize)
		}
	}
}

// Codex review 369 #9: the largest metric's row must say which metric it
// is; a row without its name is a malformed answer, not a count.
func TestLargestMetricNeedsItsName(t *testing.T) {
	d := run(t, &world{edit: rewrite("vm-tsdb", func(v any) any {
		rows := v.(map[string]any)["data"].(map[string]any)["seriesCountByMetricName"].([]any)
		delete(rows[0].(map[string]any), "name")
		return v
	})}).Datasets["obs.vm"]
	if !hasProblem(d, "vm-tsdb", "shape") {
		t.Errorf("no problem for a nameless top metric: %v", d.Problems)
	}
	for _, f := range factsOf(d, "vm.largest-metric") {
		if f.Args["series"].Known() {
			t.Errorf("a nameless row is published as the largest metric: %v", f.Args["series"])
		}
	}
}

// Codex review 369 #6: a policy whose config names both data age and
// creation age is not read as either.
func TestPolicyWithTwoDefiningSettings(t *testing.T) {
	s := run(t, &world{edit: rewrite("sql jobs", func(v any) any {
		for _, j := range v.([]any) {
			jm := j.(map[string]any)
			if jm["proc"] == "policy_compression" {
				jm["settings"] = []any{map[string]any(setting("compress_after", "7 days")), map[string]any(setting("compress_created_before", "1 day"))}
			}
		}
		return v
	})})
	for _, j := range s.Jobs {
		if j.Policy.Text == "compression" {
			for _, k := range []string{"compress_after", "compress_created_before"} {
				if v := j.Settings[k]; v.Known() || v.Why != value.Conflict {
					t.Errorf("%s with both settings present: %v", k, v)
				}
			}
			return
		}
	}
	t.Fatal("no compression job")
}

// e4#48: a Cluster the operator has not reconciled (no status) is no
// answer: its recoverability window is not read, and the read says so.
func TestClusterWithoutStatus(t *testing.T) {
	d := run(t, &world{edit: rewrite("cnpg-cluster", func(v any) any {
		delete(v.(map[string]any), "status")
		return v
	})}).Datasets["backups.cnpg"]
	if !hasProblem(d, "kube:cnpg-cluster", "shape") {
		t.Errorf("no problem for a Cluster without status: %v", d.Problems)
	}
	if d.Oldest.Known() {
		t.Errorf("an unreconciled Cluster's oldest recovery point is known: %v", d.Oldest)
	}
}

// Codex review 369 entry 4 #2: a defining key of another policy, or a
// defining key repeated, leaves the policy's settings not known.
func TestPolicyKeysOneRule(t *testing.T) {
	setJob := func(settings []any) map[string]value.Value {
		s := run(t, &world{edit: rewrite("sql jobs", func(v any) any {
			for _, j := range v.([]any) {
				if jm := j.(map[string]any); jm["proc"] == "policy_compression" {
					jm["settings"] = settings
				}
			}
			return v
		})})
		for _, j := range s.Jobs {
			if j.Policy.Text == "compression" {
				return j.Settings
			}
		}
		t.Fatal("no compression job")
		return nil
	}
	set := func(k, s string) any { return map[string]any(setting(k, s)) }
	got := setJob([]any{set("compress_after", "7 days"), set("drop_after", "1 day")})
	if got["compress_after"].Known() {
		t.Errorf("compression with a retention key: compress_after %v", got["compress_after"])
	}
	if _, published := got["drop_after"]; published {
		t.Errorf("another policy's key is published: %v", got["drop_after"])
	}
	got = setJob([]any{set("compress_after", "7 days"), set("compress_after", "7 days"), set("compress_created_before", "1 day")})
	if got["compress_created_before"].Known() || got["compress_after"].Known() {
		t.Errorf("a repeated defining key beside another: %v", got)
	}
}

// Codex review 369 entry 4 #3 to #5: the log answer's keys, readiness that
// cannot be read, and rankings that contradict themselves.
func TestLogAndRankingEdges(t *testing.T) {
	logs := func(body string) *snapshot.Dataset {
		return run(t, &world{edit: func(r string, b []byte) ([]byte, error) {
			if r == "logsql" {
				return []byte(body), nil
			}
			return b, nil
		}}).Datasets["obs.vl"]
	}
	for name, body := range map[string]string{
		"an empty container":           `{"rows":"10","namespace":"schwab-ddowell","pod":"x-1","container":""}` + "\n",
		"a namespace with a separator": `{"rows":"10","namespace":"schwab-ddowell/other","pod":"x-1","container":"x"}` + "\n",
	} {
		d := logs(body)
		if len(factsOf(d, "log.workload"))+len(factsOf(d, "log.other")) != 0 || !hasProblem(d, "logsql:workloads", "shape") {
			t.Errorf("%s: facts %v problems %v", name, d.Facts, d.Problems)
		}
	}
	d := logs(`{"rows":"15","namespace":"schwab-ddowell","pod":"x-1","container":"x"}
{"rows":"10","namespace":"schwab-ddowell","pod":"x-1","container":"x"}
{"rows":"5","namespace":"schwab-ddowell","pod":"y-1","container":"y"}
`)
	if len(factsOf(d, "log.workload"))+len(factsOf(d, "log.other")) != 0 || !hasProblem(d, "logsql:workloads", "ambiguous") {
		t.Errorf("two counts of one pod's container: facts %v problems %v", d.Facts, d.Problems)
	}
	// readiness that cannot be read is a possible owner
	pods := func(f func(items []any) []any) *snapshot.Dataset {
		return run(t, &world{edit: rewrite("pods", func(v any) any {
			m := v.(map[string]any)
			m["items"] = f(m["items"].([]any))
			return v
		})}).Datasets["obs.vl"]
	}
	for name, st := range map[string]any{
		"conflicting statuses": []any{map[string]any{"name": "go-paper-trader", "ready": true}, map[string]any{"name": "go-paper-trader", "ready": false}},
		"no status list":       nil,
	} {
		st := st
		d := pods(func(items []any) []any {
			p := pod("schwab-ddowell", "other-1", "Running", "StatefulSet/other", []string{"go-paper-trader"})
			if st == nil {
				delete(p["status"].(obj), "containerStatuses")
			} else {
				p["status"].(obj)["containerStatuses"] = st
			}
			return append(items, p)
		})
		if len(factsOf(d, "log.workload")) != 0 {
			t.Errorf("%s in a second owner: the name is published: %v", name, d.Facts)
		}
	}
	// the first row of the metric ranking is the largest only if it is
	vm := run(t, &world{edit: rewrite("vm-tsdb", func(v any) any {
		rows := v.(map[string]any)["data"].(map[string]any)["seriesCountByMetricName"].([]any)
		rows[1].(map[string]any)["value"] = 1e9
		return v
	})}).Datasets["obs.vm"]
	for _, f := range factsOf(vm, "vm.largest-metric") {
		if f.Args["series"].Known() {
			t.Errorf("a ranking whose second row is larger: largest %v", f.Args["series"])
		}
	}
}

// Codex review 369 entry 10 #3 to #5.
func TestRound3Edges(t *testing.T) {
	pods := func(f func(p obj)) *snapshot.Dataset {
		return run(t, &world{edit: rewrite("pods", func(v any) any {
			m := v.(map[string]any)
			p := pod("schwab-ddowell", "other-1", "Running", "StatefulSet/other", []string{"sidecar"})
			f(p)
			m["items"] = append(m["items"].([]any), p)
			return v
		})}).Datasets["obs.vl"]
	}
	for name, f := range map[string]func(p obj){
		"a pod in phase Unknown": func(p obj) {
			p["status"].(obj)["phase"] = "Unknown"
			p["spec"].(obj)["containers"] = arr{obj{"name": "go-paper-trader"}}
			p["status"].(obj)["containerStatuses"] = arr{obj{"name": "go-paper-trader", "ready": false, "state": obj{"terminated": obj{"exitCode": 0}}}}
		},
		"a ready status the spec does not list": func(p obj) {
			p["status"].(obj)["containerStatuses"] = arr{obj{"name": "go-paper-trader", "ready": true}}
		},
	} {
		if d := pods(f); len(factsOf(d, "log.workload")) != 0 {
			t.Errorf("%s in a second owner: the name is published: %v", name, d.Facts)
		}
	}
	for name, edit := range map[string]func(rows []any){
		"a later row without a name": func(rows []any) { delete(rows[1].(map[string]any), "name") },
		"a metric named twice":       func(rows []any) { rows[1].(map[string]any)["name"] = rows[0].(map[string]any)["name"] },
	} {
		edit := edit
		vm := run(t, &world{edit: rewrite("vm-tsdb", func(v any) any {
			edit(v.(map[string]any)["data"].(map[string]any)["seriesCountByMetricName"].([]any))
			return v
		})}).Datasets["obs.vm"]
		for _, f := range factsOf(vm, "vm.largest-metric") {
			if f.Args["series"].Known() {
				t.Errorf("%s: largest %v", name, f.Args["series"])
			}
		}
	}
	// a refresh offset beside a compression key: CI's rule, and the live one
	s := run(t, &world{edit: rewrite("sql jobs", func(v any) any {
		for _, j := range v.([]any) {
			if jm := j.(map[string]any); jm["proc"] == "policy_compression" {
				jm["settings"] = []any{map[string]any(setting("compress_after", "7 days")), map[string]any(setting("start_offset", "1 day"))}
			}
		}
		return v
	})})
	for _, j := range s.Jobs {
		if j.Policy.Text == "compression" && !j.Settings["compress_after"].Known() {
			t.Errorf("compress_after beside a refresh offset differs from CI's rule: %v", j.Settings["compress_after"])
		}
	}
}

// Phase 1m item 2 (Codex review 345 #3, e2#60, 369 #1): a stream's rate is
// its leader's own series in the account read, a store's size and rows its
// own job's one instance, and the retention flag the one of that name and
// job. A series of another server, account, job or flag is not read.
func TestStoreAndRateNameTheirSeries(t *testing.T) {
	c := collector(&world{})
	s, err := c.Collect()
	if err != nil {
		t.Fatal(err)
	}
	for _, call := range c.Calls() {
		q := strings.TrimPrefix(routeOf(call.Args), "promql ")
		switch {
		case call.Read == "promql:stream-rate" && strings.Contains(q, `"EVENTS"`):
			if !strings.Contains(q, `account="$G"`) || !strings.Contains(q, `server_name="nats-0"`) || strings.Contains(q, "max(") {
				t.Errorf("the rate is not the leader's own series: %s", q)
			}
		case strings.HasPrefix(call.Read, "promql:vl-"), strings.HasPrefix(call.Read, "promql:vm-size"), strings.HasPrefix(call.Read, "promql:vm-rows"):
			if !strings.Contains(q, `job="`) || !strings.Contains(q, "by (job, instance)") {
				t.Errorf("%s: not the store's own job and instance: %s", call.Read, q)
			}
		}
	}
	// the fixture's own numbers (world_test.go promAnswers)
	for id, want := range map[string]float64{"nats.events": 2000, "nats.market": 500000} {
		if r := s.Datasets[id].RowsPerDay; !r.Known() || r.F() != want {
			t.Errorf("%s rows per day: %v, want %v", id, r, want)
		}
	}
	if b := s.Datasets["obs.vm"].Bytes; !b.Known() || b.F() != 4000000000 {
		t.Errorf("obs.vm bytes: %v", b)
	}
	flagOf := func(s *snapshot.Snapshot, id string) value.Value {
		fs := factsOf(s.Datasets[id], "store.retention-flag")
		if len(fs) != 1 {
			t.Fatalf("%s: %d retention-flag facts", id, len(fs))
		}
		return fs[0].Args["flag"]
	}
	if f := flagOf(s, "obs.vm"); !f.Known() {
		t.Errorf("obs.vm flag: %v", f)
	}
	swap := func(route, old, new string) *world {
		return &world{edit: func(r string, b []byte) ([]byte, error) {
			if !strings.Contains(r, route) {
				return b, nil
			}
			return bytes.ReplaceAll(b, []byte(old), []byte(new)), nil
		}}
	}
	for name, w := range map[string]*world{
		"another server's series": swap(`nats_stream_last_seq{stream_name="EVENTS"`, `"server_name":"nats-0"`, `"server_name":"nats-1"`),
		"another account's":       swap(`nats_stream_last_seq{stream_name="EVENTS"`, `"account":"$G"`, `"account":"OTHER"`),
	} {
		if r := run(t, w).Datasets["nats.events"].RowsPerDay; r.Known() {
			t.Errorf("%s read as the leader's rate: %v", name, r)
		}
	}
	if b := run(t, swap("vm_data_size_bytes", `"job":"vmsingle-vmstack"`, `"job":"other"`)).Datasets["obs.vm"].Bytes; b.Known() {
		t.Errorf("another job's size read as the store's: %v", b)
	}
	if f := flagOf(run(t, swap(`flag{name="retentionPeriod",job="vmsingle-vmstack"}`, `"job":"vmsingle-vmstack"`, `"job":"other"`)), "obs.vm"); f.Known() {
		t.Errorf("another job's flag read as the store's: %v", f)
	}
	if f := flagOf(run(t, swap(`flag{name="retentionPeriod",job="vmsingle-vmstack"}`, `"name":"retentionPeriod"`, `"name":"retention.maxDiskSpaceUsageBytes"`)), "obs.vm"); f.Known() {
		t.Errorf("another flag read as the retention period: %v", f)
	}
}

// Copies that disagree on a stream's byte limit leave the limit not known,
// not absent: only 0 or -1 says a stream has none (found by the generator,
// session 466, once its mutations wrote integers as integers).
func TestStreamLimitInDoubtIsNotNone(t *testing.T) {
	w := &world{edit: rewrite("jsz nats-1", func(v any) any {
		for _, a := range v.(map[string]any)["account_details"].([]any) {
			for _, sd := range a.(map[string]any)["stream_detail"].([]any) {
				if m := sd.(map[string]any); m["name"] == "EVENTS" {
					m["config"].(map[string]any)["max_bytes"] = json.Number("268435456")
				}
			}
		}
		return v
	})}
	d := run(t, w).Datasets["nats.events"]
	if d.Limit == nil {
		t.Fatal("a byte limit the copies disagree on read as no limit")
	}
	if d.Limit.Bytes.Known() || d.Limit.Used.Known() {
		t.Errorf("a disputed limit measured: %v %v", d.Limit.Bytes, d.Limit.Used)
	}
}

// Codex review 345 #5: the leader's replica list is the roster only when it
// is the cluster's: a replicated stream whose leader lists no follower, a
// follower the register reads no /jsz of, or the leader listed as its own
// follower, leave the replica counts not known.
func TestReplicaRosterIsTheClusters(t *testing.T) {
	healthy, _ := run(t, &world{}).Stream("EVENTS")
	if !healthy.ReplicasTotal.Known() || healthy.ReplicasTotal.F() != 3 || healthy.ReplicasCurrent.F() != 3 {
		t.Fatalf("healthy: total %v current %v", healthy.ReplicasTotal, healthy.ReplicasCurrent)
	}
	edit := func(f func(cl map[string]any)) *world {
		return &world{edit: rewrite("jsz nats-0", func(v any) any {
			for _, s := range v.(map[string]any)["account_details"].([]any)[0].(map[string]any)["stream_detail"].([]any) {
				if m := s.(map[string]any); m["name"] == "EVENTS" { // nats-0 leads EVENTS
					f(m["cluster"].(map[string]any))
				}
			}
			return v
		})}
	}
	for name, w := range map[string]*world{
		"no follower listed": edit(func(cl map[string]any) { delete(cl, "replicas") }),
		"a follower the register does not read": edit(func(cl map[string]any) {
			cl["replicas"].([]any)[0].(map[string]any)["name"] = "nats-9"
		}),
		"the leader as its own follower": edit(func(cl map[string]any) {
			cl["replicas"].([]any)[0].(map[string]any)["name"] = "nats-0"
		}),
	} {
		// not read: a roster in doubt is not one with nothing to count
		st, _ := run(t, w).Stream("EVENTS")
		if st.ReplicasTotal.State != value.NotRead || st.ReplicasCurrent.State != value.NotRead {
			t.Errorf("%s: total %v current %v", name, st.ReplicasTotal, st.ReplicasCurrent)
		}
	}
}

// Codex review 369 #8 (345 #7): two pods mounting one claim whose
// controllers have one kind and name but two uids (an owner deleted and
// created again) have two owners, not one: the claim's owner is not read.
// A second pod of the same incarnation agrees.
func TestClaimOwnerIsOneIncarnation(t *testing.T) {
	second := func(uid string) *world {
		return &world{edit: rewrite("pods", func(v any) any {
			items := v.(map[string]any)["items"].([]any)
			p := clone(pod("schwab-ddowell", "timescaledb-9", "Running", "Cluster/timescaledb", []string{"x"}, "timescaledb-1")).(map[string]any)
			if uid != "" {
				p["metadata"].(map[string]any)["ownerReferences"].([]any)[0].(map[string]any)["uid"] = uid
			}
			v.(map[string]any)["items"] = append(items, p)
			return v
		})}
	}
	if v, _ := run(t, second("")).Volume("schwab-ddowell/timescaledb-1"); v == nil || !v.Owner.Known() {
		t.Fatalf("two pods of one owner: %v", v)
	}
	if v, _ := run(t, second("uid-another-incarnation")).Volume("schwab-ddowell/timescaledb-1"); v == nil || v.Owner.Known() {
		t.Errorf("two incarnations of Cluster/timescaledb read as one owner: %v", v)
	}
}

// Codex review 345 #8: recovery evidence. A Backup made before its
// Cluster was is an earlier Cluster's and is not this one's last success;
// one whose creation cannot be read may be; two snapshot objects at one
// location are one recovery point listed twice; the chunk-span rate reads
// only chunks of the last 30 days, never backfilled history.
func TestRecoveryEvidenceIsThisIncarnations(t *testing.T) {
	healthy := run(t, &world{}).Datasets["backups.cnpg"].LastSuccess
	withBackup := func(b obj) *world {
		return &world{edit: rewrite("backups", func(v any) any {
			m := v.(map[string]any)
			m["items"] = append(m["items"].([]any), clone(b))
			return v
		})}
	}
	earlier := backup("timescaledb", "completed", time.Hour)
	earlier["metadata"] = obj{"creationTimestamp": ago(40 * day)}
	earlier["status"].(obj)["startedAt"] = ago(40 * day)
	if got := run(t, withBackup(earlier)).Datasets["backups.cnpg"].LastSuccess; got.Text != healthy.Text || !got.Known() {
		t.Errorf("an earlier Cluster's backup: last success %v, want %v", got, healthy)
	}
	unknown := backup("timescaledb", "completed", time.Hour)
	unknown["metadata"] = obj{}
	delete(unknown["status"].(obj), "startedAt")
	if got := run(t, withBackup(unknown)).Datasets["backups.cnpg"].LastSuccess; got.Known() {
		t.Errorf("a backup of no known creation: last success %v", got)
	}
	dup := &world{edit: rewrite("etcd", func(v any) any {
		m := v.(map[string]any)
		again := clone(snap("dpi2", "file:///var/lib/rancher/k3s/server/db/snapshots/a", "12Mi", 12*time.Hour, true)).(map[string]any)
		again["metadata"].(map[string]any)["name"] = "dpi2-renamed"
		m["items"] = append(m["items"].([]any), again)
		return v
	})}
	if d := run(t, dup).Datasets["backups.etcd"]; d.Rows.Known() || d.Bytes.Known() {
		t.Errorf("one snapshot file listed twice: rows %v bytes %v", d.Rows, d.Bytes)
	}
	w := &world{}
	run(t, w)
	if q := w.asked["sql chunk-span"]; len(q) != 1 || !strings.Contains(q[0], "ch.range_end > now() - interval '30 days'") {
		t.Errorf("the chunk-span read is not bounded to recent chunks: %v", q)
	}
}

// An empty stream's first_ts is Go's zero time, NATS's "none" (live,
// session 466): its oldest message is not applicable, not malformed. A
// zero time beside messages is not read; the Unix epoch is a malformed
// answer, which stops the run (Codex review 345 #8).
func TestStreamFirstTime(t *testing.T) {
	s := run(t, &world{})
	tok, _ := s.Stream("SCHWAB_TOKENS")
	if tok == nil || tok.FirstTime.State != value.NotApplicable {
		t.Fatalf("an empty stream's first time: %v", tok)
	}
	if ev, _ := s.Stream("EVENTS"); ev == nil || !ev.FirstTime.Known() {
		t.Fatalf("a stream's first time: %v", ev)
	}
	firstTS := func(ts string) *world {
		return &world{edit: rewrite("jsz nats-0", func(v any) any {
			for _, x := range v.(map[string]any)["account_details"].([]any)[0].(map[string]any)["stream_detail"].([]any) {
				if m := x.(map[string]any); m["name"] == "EVENTS" {
					m["state"].(map[string]any)["first_ts"] = ts
				}
			}
			return v
		})}
	}
	if ev, _ := run(t, firstTS("0001-01-01T00:00:00Z")).Stream("EVENTS"); ev == nil || ev.FirstTime.State != value.NotRead {
		t.Errorf("zero beside messages: %v", ev)
	}
	if _, err := collector(firstTS("1970-01-01T00:00:00Z")).Collect(); err == nil {
		t.Error("the epoch as a first time: the run went on")
	}
}

// Codex review 466 #1 and #4: a failed etcd attempt recorded with no
// location is a not-ready snapshot, not a hole in the ready ones; one path
// on two nodes is two files; an earlier Cluster's Backups count in none of
// the Cluster's figures; a Backup made in the Cluster's own second is of
// no known incarnation.
func TestRecoveryIdentityAndAttempts(t *testing.T) {
	healthy := run(t, &world{})
	etcd := func(f func(items []any) []any) *world {
		return &world{edit: rewrite("etcd", func(v any) any {
			m := v.(map[string]any)
			m["items"] = f(m["items"].([]any))
			return v
		})}
	}
	failed := etcd(func(items []any) []any {
		return append(items, obj{"metadata": obj{"name": "failed-save"}, "spec": obj{"nodeName": "dpi2"}, "status": obj{"readyToUse": false}})
	})
	if d := run(t, failed).Datasets["backups.etcd"]; !d.Rows.Known() || d.Rows.F() != healthy.Datasets["backups.etcd"].Rows.F() || !d.LastSuccess.Known() {
		t.Errorf("a failed attempt with no location: rows %v last %v", d.Rows, d.LastSuccess)
	}
	twoNodes := etcd(func(items []any) []any {
		return append(items, clone(snap("dpi3", "file:///var/lib/rancher/k3s/server/db/snapshots/a", "12Mi", 12*time.Hour, true)))
	})
	if d := run(t, twoNodes).Datasets["backups.etcd"]; !d.Rows.Known() || d.Rows.F() != healthy.Datasets["backups.etcd"].Rows.F()+1 {
		t.Errorf("one path on two nodes: rows %v", d.Rows)
	}
	withBackup := func(b obj) *world {
		return &world{edit: rewrite("backups", func(v any) any {
			m := v.(map[string]any)
			m["items"] = append(m["items"].([]any), clone(b))
			return v
		})}
	}
	earlier := backup("timescaledb", "failed", time.Hour)
	earlier["metadata"] = obj{"creationTimestamp": ago(40 * day)}
	if d := run(t, withBackup(earlier)).Datasets["backups.cnpg"]; d.Rows.F() != healthy.Datasets["backups.cnpg"].Rows.F() || len(d.Facts) != len(healthy.Datasets["backups.cnpg"].Facts) {
		t.Errorf("an earlier Cluster's failed backup counted: rows %v facts %v", d.Rows, d.Facts)
	}
	same := backup("timescaledb", "completed", time.Hour)
	same["metadata"] = obj{"creationTimestamp": ago(30 * day)} // the Cluster's own second
	same["status"].(obj)["startedAt"] = ago(30 * day)
	if d := run(t, withBackup(same)).Datasets["backups.cnpg"]; d.Rows.Known() || d.LastSuccess.Known() {
		t.Errorf("a backup of the Cluster's own second: rows %v last %v", d.Rows, d.LastSuccess)
	}
}

// Codex review 369 #1, 466 #8: the database's size is read only from the
// series it asked for; one for another pod (a replica, a pod of the old
// cluster) in the answer is not the database's size.
func TestDatabaseSeriesIsTheOneAsked(t *testing.T) {
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if !strings.HasPrefix(r, "promql ") || !strings.Contains(r, "cnpg_pg_database_size_bytes") || strings.Contains(r, "offset") {
			return b, nil
		}
		return []byte(strings.ReplaceAll(string(b), `"timescaledb-1"`, `"timescaledb-2"`)), nil
	}}
	if s := run(t, w); s.Database.Bytes.Known() {
		t.Errorf("another pod's series read as the database's size: %v", s.Database.Bytes)
	}
}

// Codex review 466 #2: the rate is the leader's series at the evaluation
// time, with the server_id /varz and /jsz proved; a store's reads all come
// from one instance.
func TestSeriesBoundToTheVerifiedSource(t *testing.T) {
	for name, edit := range map[string][2]string{
		"no longer the leader": {`"is_stream_leader":"true"`, `"is_stream_leader":"false"`},
		"another server's id":  {`"server_id":"SRVnats-0"`, `"server_id":"SRVother"`},
	} {
		w := &world{edit: func(r string, b []byte) ([]byte, error) {
			if !strings.Contains(r, "nats_stream_last_seq") || !strings.Contains(r, `"EVENTS"`) {
				return b, nil
			}
			return bytes.ReplaceAll(b, []byte(edit[0]), []byte(edit[1])), nil
		}}
		if r := run(t, w).Datasets["nats.events"].RowsPerDay; r.Known() {
			t.Errorf("%s: rows per day %v", name, r)
		}
	}
	// the store's size from one instance, its other reads from another
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if !strings.HasPrefix(r, "promql ") || !strings.Contains(r, `job="vmsingle-vmstack"`) || strings.Contains(r, "vm_data_size_bytes") {
			return b, nil
		}
		return bytes.ReplaceAll(b, []byte(`"10.42.5.93:8428"`), []byte(`"10.42.5.94:8428"`)), nil
	}}
	d := run(t, w).Datasets["obs.vm"]
	if !d.Bytes.Known() {
		t.Fatalf("obs.vm bytes: %v", d.Bytes)
	}
	if d.RowsPerDay.Known() {
		t.Errorf("rows per day from another instance than the size: %v", d.RowsPerDay)
	}
	// the flag from another instance than the size (entry 10 #5)
	w = &world{edit: func(r string, b []byte) ([]byte, error) {
		if !strings.Contains(r, "retentionPeriod") || !strings.Contains(r, "vmsingle-vmstack") {
			return b, nil
		}
		return bytes.ReplaceAll(b, []byte(`"10.42.5.93:8428"`), []byte(`"10.42.5.94:8428"`)), nil
	}}
	fs := factsOf(run(t, w).Datasets["obs.vm"], "store.retention-flag")
	if len(fs) != 1 || fs[0].Args["flag"].Known() {
		t.Errorf("a flag from another instance: %v", fs)
	}
}

// Codex review 466 #5: the leader lists nats-1 as a current follower of
// EVENTS, but nats-1's own whole /jsz holds no copy of it: the roster and
// the copies disagree, so the replica counts are not known.
func TestRosterAgreesWithTheCopies(t *testing.T) {
	w := &world{edit: rewrite("jsz nats-1", func(v any) any {
		ad := v.(map[string]any)["account_details"].([]any)[0].(map[string]any)
		var keep []any
		for _, x := range ad["stream_detail"].([]any) {
			if x.(map[string]any)["name"] != "EVENTS" {
				keep = append(keep, x)
			}
		}
		ad["stream_detail"] = keep
		v.(map[string]any)["streams"] = len(keep)
		return v
	})}
	st, _ := run(t, w).Stream("EVENTS")
	if st == nil || st.ReplicasTotal.State != value.NotRead || st.ReplicasCurrent.State != value.NotRead {
		t.Errorf("a follower whose read lacks the stream: %v", st)
	}
}

// The sweeps after Codex review 466: an absolute path is a local file
// (R2), a schedule not read is a suspension not known (R13), and a claim's
// age is from the evaluation time (R1).
func TestSweepSites466(t *testing.T) {
	healthy := run(t, &world{})
	bare := &world{edit: rewrite("etcd", func(v any) any {
		m := v.(map[string]any)
		m["items"] = append(m["items"].([]any),
			clone(snap("dpi2", "/var/lib/rancher/k3s/server/db/snapshots/z", "12Mi", 12*time.Hour, true)),
			clone(snap("dpi3", "/var/lib/rancher/k3s/server/db/snapshots/z", "12Mi", 12*time.Hour, true)))
		return v
	})}
	if d := run(t, bare).Datasets["backups.etcd"]; !d.Rows.Known() || d.Rows.F() != healthy.Datasets["backups.etcd"].Rows.F()+2 {
		t.Errorf("one absolute path on two nodes: rows %v", d.Rows)
	}
	// one file written two ways on one node is one file (entry 10 #2)
	alias := &world{edit: rewrite("etcd", func(v any) any {
		m := v.(map[string]any)
		a := clone(snap("dpi2", "/var/lib/rancher/k3s/server/db/snapshots/a", "12Mi", 12*time.Hour, true))
		a.(map[string]any)["metadata"].(map[string]any)["name"] = "dpi2-alias-of-a"
		m["items"] = append(m["items"].([]any), a)
		return v
	})}
	if d := run(t, alias).Datasets["backups.etcd"]; d.Rows.Known() {
		t.Errorf("file:///a and /a on one node counted as two: rows %v", d.Rows)
	}
	for name, sb := range map[string]any{
		"suspend unreadable": obj{"spec": obj{"cluster": obj{"name": "timescaledb"}, "suspend": "maybe"}},
		"cluster unreadable": obj{"spec": obj{"suspend": false}},
	} {
		w := &world{edit: rewrite("scheduled-backups", func(v any) any {
			v.(map[string]any)["items"] = []any{sb}
			return v
		})}
		fs := factsOf(run(t, w).Datasets["backups.cnpg"], "backup.suspended")
		if len(fs) != 1 || fs[0].Args["suspended"].Known() {
			t.Errorf("%s: suspension facts %v", name, fs)
		}
	}
	if fs := factsOf(healthy.Datasets["backups.cnpg"], "backup.suspended"); len(fs) != 0 {
		t.Errorf("a schedule known running: %v", fs)
	}
	// the clock moves on after the evaluation instant: the traces claim, 20
	// days old then, is still too young for a 30-day growth
	calls := 0
	c := collector(&world{})
	c.Now = func() time.Time {
		calls++
		if calls == 1 {
			return now.Add(time.Minute)
		}
		return now.Add(11 * 24 * time.Hour)
	}
	s, err := c.Collect()
	if err != nil {
		t.Fatal(err)
	}
	if v, _ := s.Volume("observability/server-volume-victoria-traces-vt-single-server-0"); v == nil || v.Growth30d.State != value.NotApplicable {
		t.Errorf("a claim aged by a later clock: %v", v)
	}
}

// Codex review 466 entry 10 #6: every copy of EVENTS says one replica and
// its leader lists no follower, but two servers still hold a copy (a
// downscale between reads): not one healthy replica.
func TestOneReplicaHeldByOneServer(t *testing.T) {
	one := func(server string, keep bool) func(string, []byte) ([]byte, error) {
		return rewrite("jsz "+server, func(v any) any {
			ad := v.(map[string]any)["account_details"].([]any)[0].(map[string]any)
			var out []any
			for _, x := range ad["stream_detail"].([]any) {
				m := x.(map[string]any)
				if m["name"] == "EVENTS" {
					if !keep {
						continue
					}
					m["config"].(map[string]any)["num_replicas"] = 1
					delete(m["cluster"].(map[string]any), "replicas")
				}
				out = append(out, x)
			}
			ad["stream_detail"] = out
			v.(map[string]any)["streams"] = len(out)
			return v
		})
	}
	edits := []func(string, []byte) ([]byte, error){one("nats-0", true), one("nats-1", true), one("nats-2", false)}
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		for _, e := range edits {
			var err error
			if b, err = e(r, b); err != nil {
				return nil, err
			}
		}
		return b, nil
	}}
	// not applicable is what one healthy replica reads as: here it must
	// be a conflict
	st, _ := run(t, w).Stream("EVENTS")
	if st == nil || st.ReplicasTotal.State != value.NotRead || st.ReplicasTotal.Why != value.Conflict || st.ReplicasCurrent.Why != value.Conflict {
		t.Errorf("one replica held by two servers: %v", st)
	}
	edits[1] = one("nats-1", false)
	if st, _ := run(t, w).Stream("EVENTS"); st == nil || st.ReplicasTotal.State != value.NotApplicable {
		t.Errorf("one replica held by its leader alone: %v", st)
	}
}
