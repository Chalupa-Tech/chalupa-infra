package collect

import (
	"encoding/json"
	"strings"
	"testing"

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
	v := s.Volume("schwab-ddowell/timescaledb-1")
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
	st := s.Stream("SCHWAB_MARKET")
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
}
