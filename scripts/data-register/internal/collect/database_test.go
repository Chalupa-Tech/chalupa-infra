package collect

import (
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// The fake cluster answers a query with rows and never runs its SQL, so a
// query that PostgreSQL refuses, or that asks a view for what it does not
// say, passes every other test here (Codex review 591/2 #1: a job on no
// table stopped every collection). This one runs readCatalog's own queries
// on the database timescaledb-migrations-db-test.sh made: every migration
// on the image the chart runs, a job on no relation planned for later, and
// two hypertables with no chunk, of which register_on has compression on.
func TestCatalogOnARealDatabase(t *testing.T) {
	db := os.Getenv("DATA_REGISTER_DB")
	if db == "" {
		t.Skip("DATA_REGISTER_DB names no database; CI's timescaledb-migrations-db-test.sh sets it")
	}
	c := collector(&world{})
	c.Cfg.DB.Database = db
	c.R = source.Answering(func(args ...string) ([]byte, error) {
		// what follows -- is what the pod would run
		cmd := args[slices.Index(args, "--")+1:]
		out, err := exec.Command(cmd[0], cmd[1:]...).Output()
		if e, ok := err.(*exec.ExitError); ok {
			return nil, fmt.Errorf("%w: %s", err, e.Stderr)
		}
		return out, err
	})
	c.Log = os.Stderr
	c.begin()
	if err := c.readCatalog(); err != nil {
		t.Fatal(err)
	}
	// the probe by its own id: another job that never ran proves nothing of it
	probe, err := strconv.ParseFloat(os.Getenv("DATA_REGISTER_PROBE"), 64)
	if err != nil {
		t.Fatalf("DATA_REGISTER_PROBE is the id of the script's job: %v", err)
	}
	probes, refreshes := 0, 0
	for _, j := range c.s.Jobs {
		if j.ID.Known() && j.ID.F() == probe {
			probes++
			if j.Hypertable.State != value.NotApplicable || j.TotalFailures.State != value.NotApplicable || j.LastSuccess.State != value.NotApplicable || j.LastStatus.State != value.NotApplicable {
				t.Errorf("a planned job on no relation that never ran: %+v", j)
			}
		}
		// the chart's bootstrap makes one refresh policy on each aggregate
		if value.Is(j.Policy, "refresh").True() && value.Is(j.Hypertable, "public.candles_1h").True() {
			refreshes++
			if !j.Settings["start_offset"].Known() || !j.Settings["end_offset"].Known() || !j.Every.Known() {
				t.Errorf("the refresh policy of candles_1h: %+v", j)
			}
		}
	}
	if probes != 1 || refreshes != 1 {
		t.Errorf("job %v is listed %d times, and candles_1h has %d refresh policies: one of each", probe, probes, refreshes)
	}
	for table, want := range map[string]string{"public.register_on": "compression.none-yet", "public.register_off": "compression.off"} {
		d := &snapshot.Dataset{}
		c.compressionFacts(d, table, "hypertable")
		if len(d.Facts) != 1 || d.Facts[0].Key != value.Key(want) || len(d.Problems) != 0 {
			t.Errorf("%s: %v %v, want %s", table, d.Facts, d.Problems, want)
		}
	}
	// quotes is compressed by migration 007, and says so of itself
	if row, l := c.inv.compr.Get("public.quotes"); l != value.Found || !row.Flag("enabled").True() {
		t.Errorf("quotes: %v", l)
	}
	if _, l := c.inv.caggs.Get("public.candles_1h"); l != value.Found {
		t.Errorf("the aggregate candles_1h: %v", l)
	}
}
