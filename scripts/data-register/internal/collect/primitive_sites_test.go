package collect

import (
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Findings of review 341 that a read-layer primitive closes, each driven at
// the site it named: a primitive's own test does not say the site uses it
// (Codex review 345 #16).

// e4#6, e4#9: the primary is a pod that is what was asked for, and the same
// pod after the run.
func TestPrimaryIsTheObjectAsked(t *testing.T) {
	first := func(f func(m map[string]any)) func(any) any {
		return func(v any) any { f(v.(map[string]any)["items"].([]any)[0].(map[string]any)); return v }
	}
	for name, f := range map[string]func(m map[string]any){
		"a replica": func(m map[string]any) {
			m["metadata"].(map[string]any)["labels"].(map[string]any)["cnpg.io/instanceRole"] = "replica"
		},
		"another cluster's": func(m map[string]any) {
			m["metadata"].(map[string]any)["labels"].(map[string]any)["cnpg.io/cluster"] = "other"
		},
		"without a uid": func(m map[string]any) { m["metadata"].(map[string]any)["uid"] = "" },
	} {
		if _, err := collector(&world{edit: rewrite("db-primary", first(f))}).Collect(); err == nil {
			t.Errorf("a primary that is %s was read", name)
		}
	}
	reads := 0
	w := &world{edit: func(r string, b []byte) ([]byte, error) {
		if r == "db-primary" {
			if reads++; reads > 1 {
				return rewrite(r, first(func(m map[string]any) { m["metadata"].(map[string]any)["uid"] = "uid-later" }))(r, b)
			}
		}
		return b, nil
	}}
	if _, err := collector(w).Collect(); err == nil || reads < 2 {
		t.Errorf("another pod of the primary's name after the run: %v (%d reads)", err, reads)
	}
}

// e4#28: every Kubernetes read refuses an object of another kind.
func TestEveryKubeReadChecksTheKind(t *testing.T) {
	c := collector(&world{})
	if _, err := c.Collect(); err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, call := range c.Calls() {
		r, read := routeOf(call.Args), call.Read
		if !strings.HasPrefix(read, "kube:") || seen[r] {
			continue
		}
		seen[r] = true
		s, err := collector(&world{edit: rewrite(r, func(v any) any {
			m := v.(map[string]any)
			if l, ok := m["items"].([]any); ok {
				m = l[0].(map[string]any)
			}
			m["kind"] = "Widget"
			return v
		})}).Collect()
		if err != nil {
			continue
		}
		found := false
		for _, p := range s.Warnings {
			found = found || p.Read == read
		}
		for _, d := range s.Datasets {
			for _, p := range d.Problems {
				found = found || p.Read == read
			}
		}
		if !found {
			t.Errorf("%s: an object of another kind was read as if it were the one asked for", r)
		}
	}
	if len(seen) < 14 {
		t.Errorf("only %d Kubernetes reads seen", len(seen))
	}
}

// e4#8: Longhorn's figures are the bound volume's.
func TestLonghornFiguresOfTheBoundVolume(t *testing.T) {
	w := &world{edit: rewrite("pvs", each(func(m map[string]any) {
		if ref := m["spec"].(map[string]any)["claimRef"].(map[string]any); ref["name"] == "timescaledb-1" {
			ref["uid"] = "uid-an-earlier-claim"
		}
	}))}
	if v := volumeOf(t, run(t, w), "schwab-ddowell/timescaledb-1"); v.Healthy.Known() || v.Replicas.Known() || v.LonghornBytes.Known() {
		t.Errorf("a volume bound to another claim: replicas %v, healthy %v, bytes %v", v.Replicas, v.Healthy, v.LonghornBytes)
	}
}

// e4#50: a Job whose owner is contradictory may be the newest run.
func TestLatestRunNeedsItsOwner(t *testing.T) {
	latest := func(name, uid string) value.Value {
		j := job("openbao-snapshot-9", time.Hour, uid, map[string]any{"conditions": []any{map[string]any{"type": "Failed", "status": "True"}}})
		j["metadata"].(map[string]any)["ownerReferences"].([]any)[0].(map[string]any)["name"] = name
		f := factsOf(run(t, &world{edit: rewrite("jobs", plus(j))}).Datasets["backups.openbao"], "cron.latest")
		return f[0].Args["run"]
	}
	if v := latest("openbao-snapshot", "cj-1"); v.Text != "failed" {
		t.Fatalf("this CronJob's newest run: %v", v)
	}
	if v := latest("openbao-snapshot", "cj-0"); v.Text != "succeeded" {
		t.Errorf("an earlier CronJob's Job is the newest run: %v", v)
	}
	if v := latest("another", "cj-1"); v.Known() {
		t.Errorf("a Job whose owner has this uid and another name: %v", v)
	}
}

// e4#23, e4#56: two rows of one key are not the first of them.
func TestTwoRowsOfOneKey(t *testing.T) {
	dup := func(route string, edit func(m map[string]any)) (*snapshot.Snapshot, error) {
		return collector(&world{edit: rewrite(route, func(v any) any {
			l := v.([]any)
			for _, x := range l {
				if m := x.(map[string]any); m["view"] == "public.candles_1h" || m["name"] == "public.orders" {
					again := clone(m).(map[string]any)
					edit(again)
					return append(l, again)
				}
			}
			t.Fatal("no row to repeat")
			return v
		})}).Collect()
	}
	s, err := dup("sql caggs", func(m map[string]any) { m["mat"] = "_timescaledb_internal._materialized_hypertable_9" })
	if err != nil {
		t.Fatal(err)
	}
	if d := s.Datasets["db.candles_1h"]; !hasProblem(d, "sql:caggs", "ambiguous") {
		t.Errorf("two materialization tables of one aggregate, and one is taken: %v", d.Problems)
	}
	// a contracted table that is not one row of the catalog stops the run
	if s, err := dup("sql catalog", func(m map[string]any) { m["bytes"] = 1 }); err == nil {
		t.Errorf("two catalog rows of one table, and one is taken: %v bytes", s.Datasets["db.orders"].Bytes)
	}
}

// e2#54: archiving is broken only when the condition says so.
func TestArchivingUnknownIsNotFailure(t *testing.T) {
	working := func(status any) value.Value {
		s := run(t, &world{edit: rewrite("cnpg-cluster", func(v any) any {
			for _, x := range v.(map[string]any)["status"].(map[string]any)["conditions"].([]any) {
				if m := x.(map[string]any); m["type"] == "ContinuousArchiving" {
					m["status"] = status
				}
			}
			return v
		})})
		return factsOf(s.Datasets["backups.cnpg"], "backup.archiving")[0].Args["working"]
	}
	if v := working("False"); !v.Known() || v.True() {
		t.Errorf("archiving that fails: %v", v)
	}
	if v := working("Unknown"); v.Known() {
		t.Errorf("a condition whose status is Unknown: archiving %v", v)
	}
}

// e2#30, e4#74: a single-row question answered by none or two rows.
func TestSingleRowQuestions(t *testing.T) {
	rows := func(route string, n int) *snapshot.Dataset {
		return run(t, &world{edit: rewrite(route, func(v any) any {
			row := v.([]any)[0]
			out := []any{}
			for i := 0; i < n; i++ {
				out = append(out, clone(row))
			}
			return out
		})}).Datasets["db.orders"]
	}
	for _, n := range []int{0, 2} {
		if d := rows("sql time-range public.orders", n); d.RowsPerDay.Known() || d.Oldest.Known() || !hasProblem(d, "sql:time-range", "shape") {
			t.Errorf("%d time-range rows: %v a day, oldest %v, problems %v", n, d.RowsPerDay, d.Oldest, d.Problems)
		}
		if d := rows("sql count public.orders", n); d.Rows.Known() || !hasProblem(d, "sql:count", "shape") {
			t.Errorf("%d count rows: %v rows, problems %v", n, d.Rows, d.Problems)
		}
	}
}

// e2#64, e4#45: two exporters' samples for one node's address are not one
// of them, whatever their ports.
func TestTwoRootFilesystemsOfOneNode(t *testing.T) {
	// both figures from both endpoints, or the pairing refuses them first
	w := answering("node_filesystem_", func(string) []byte {
		return vector(rootOn("100", "10.0.0.1:9100"), rootOn("900", "10.0.0.1:9101"))
	})
	if n := nodeNamed(t, run(t, w), "dpi1"); n.RootSize.Known() {
		t.Errorf("two endpoints of one address: root size %v", n.RootSize)
	}
}

// Codex review 591 #2: the size from one exporter and the free space from
// another of the same host are two observers, not one filesystem.
func TestSizeAndFreeOfOneExporter(t *testing.T) {
	w := answering("node_filesystem_avail_bytes", func(string) []byte { return vector(rootOn("60", "10.0.0.1:9101")) })
	if n := nodeNamed(t, run(t, w), "dpi1"); n.RootSize.Known() || n.RootAvail.Known() {
		t.Errorf("size %v and free %v of two exporters", n.RootSize, n.RootAvail)
	}
}

// e2#45: CloudNativePG writes no phase on a Backup it has not started. One
// that says it ran and has no phase may have completed.
func TestBackupWithoutAPhase(t *testing.T) {
	with := func(ran bool) *snapshot.Dataset {
		b := backup("timescaledb", "completed", time.Hour)
		b["status"] = obj{}
		if ran {
			b["status"] = obj{"startedAt": ago(2 * time.Hour), "stoppedAt": ago(time.Hour)}
		}
		return run(t, &world{edit: rewrite("backups", plus(b))}).Datasets["backups.cnpg"]
	}
	if d := with(false); !d.LastSuccess.Known() || len(factsOf(d, "backup.other-phase")) != 1 {
		t.Errorf("a Backup not started: last success %v", d.LastSuccess)
	}
	if d := with(true); d.LastSuccess.Known() {
		t.Errorf("a Backup that ran and has no phase: last success %v", d.LastSuccess)
	}
}
