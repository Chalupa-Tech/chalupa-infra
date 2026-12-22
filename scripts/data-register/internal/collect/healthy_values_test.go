package collect

import (
	"math"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// The healthy run's numbers, each computed here by hand from the fake
// world's inputs (world_test.go), not taken from the collector: the
// generator compares faulted runs with the healthy one, so a formula wrong
// in both (a growth computed by addition) passed all its faults (Codex
// review 369 #3, 345 #15). Each want is the formula over the fixture's
// own numbers.
func TestHealthyValuesByHand(t *testing.T) {
	const (
		gib = 1 << 30
		// kubelet_volume_stats_used_bytes now, 7 and 30 days ago
		dbNow, db7, db30 = 2.7e9, 2.0e9, 1.0e9
		vmNow, vm7, vm30 = 4.6e9, 4.5e9, 4.0e9
		vlNow, vl7, vl30 = 2.0e9, 1.5e9, 1.0e9
		vtNow, vt7       = 2.0e8, 1.5e8
		// the claims' requests
		dbCap = 8 * gib
		// what their filesystems hold: used and available
		dbHolds, vmHolds, vlHolds, vtHolds = 8.3e9, 20.6e9, 10.0e9, 8.2e9
		// cnpg_pg_database_size_bytes now and 7 days ago
		dbSize, dbSize7 = 2.6e9, 2.0e9
		// jszStream: messages, bytes, max_bytes; the leaders' rates
		evMsgs, evBytes, evMax, evRate = 10000, 134000000, 134217728, 2000
		mkMsgs, mkBytes, mkMax, mkRate = 900000, 290000000, 1 * gib, 500000
	)
	s := run(t, &world{})
	vol := func(key string) *snapshot.Volume {
		v, l := s.Volume(key)
		if l != value.Found {
			t.Fatalf("volume %s: %v", key, l)
		}
		return v
	}
	ds := func(id string) *snapshot.Dataset {
		d := s.Datasets[id]
		if d == nil {
			t.Fatalf("no dataset %s", id)
		}
		return d
	}
	db, vm, vl, vt := vol("schwab-ddowell/timescaledb-1"), vol("observability/vmsingle-vmstack"),
		vol("observability/server-volume-victoria-logs-victoria-logs-single-server-0"), vol("observability/server-volume-victoria-traces-vt-single-server-0")
	daysToFull := func(capacity, now, then float64) float64 { return (capacity - now) / ((now - then) / 7) }
	for _, c := range []struct {
		what string
		got  value.Value
		want float64
	}{
		{"database volume used", db.Used, dbNow},
		{"database volume capacity", db.Capacity, dbCap},
		{"database volume usable", db.Usable, dbHolds},
		{"database volume growth 7d", db.Growth7d, dbNow - db7},
		{"database volume growth 30d", db.Growth30d, dbNow - db30},
		{"database volume days to full", db.DaysToFull, daysToFull(dbHolds, dbNow, db7)},
		{"vmstack growth 7d", vm.Growth7d, vmNow - vm7},
		{"vmstack growth 30d", vm.Growth30d, vmNow - vm30},
		{"vmstack days to full", vm.DaysToFull, daysToFull(vmHolds, vmNow, vm7)},
		{"logs volume growth 7d", vl.Growth7d, vlNow - vl7},
		{"logs volume growth 30d", vl.Growth30d, vlNow - vl30},
		{"logs volume days to full", vl.DaysToFull, daysToFull(vlHolds, vlNow, vl7)},
		{"traces volume days to full", vt.DaysToFull, daysToFull(vtHolds, vtNow, vt7)},
		{"database size", s.Database.Bytes, dbSize},
		{"database growth 7d", s.Database.Growth7d, dbSize - dbSize7},
		{"database days to full (its volume's)", s.Database.DaysToFull, daysToFull(dbHolds, dbNow, db7)},
		{"events rows a day", ds("nats.events").RowsPerDay, evRate},
		{"events bytes a day", ds("nats.events").BytesPerDay, evRate * float64(evBytes) / evMsgs},
		{"events limit used", ds("nats.events").Limit.Used, float64(evBytes) / evMax},
		{"market bytes a day", ds("nats.market").BytesPerDay, mkRate * float64(mkBytes) / mkMsgs},
		{"market limit used", ds("nats.market").Limit.Used, float64(mkBytes) / mkMax},
		{"market days to its limit", ds("nats.market").Limit.DaysTo, (mkMax - mkBytes) / (mkRate * float64(mkBytes) / mkMsgs)},
		{"vm limit used (its volume)", ds("obs.vm").Limit.Used, vmNow / vmHolds},
		{"vl limit used (its volume)", ds("obs.vl").Limit.Used, vlNow / vlHolds},
	} {
		if !c.got.Known() || math.Abs(c.got.F()-c.want) > 1e-9*math.Max(1, math.Abs(c.want)) {
			t.Errorf("%s: %v, by hand %v", c.what, c.got, c.want)
		}
	}
	// at its cap: the stream has no days left
	if l := ds("nats.events").Limit; !l.AtCap.True() || !l.DaysTo.Known() || l.DaysTo.F() != 0 {
		t.Errorf("events at cap: %v, days %v", l.AtCap, l.DaysTo)
	}
}
