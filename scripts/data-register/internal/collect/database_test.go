package collect

import (
	"fmt"
	"os"
	"os/exec"
	"slices"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// The fake cluster answers a query with rows and never runs its SQL, so a
// query that PostgreSQL refuses, or that asks a view for what it does not
// say, passes every other test here (Codex review 591/2 #1: a job on no
// table stopped every collection). This one runs readCatalog's own queries
// on the database timescaledb-migrations-db-test.sh made: every migration
// on the image the chart runs, and a job on no relation that never ran.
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
	never, policies, aggregates := 0, 0, 0
	for _, j := range c.s.Jobs {
		if j.Hypertable.State == value.NotApplicable && j.TotalFailures.State == value.NotApplicable {
			never++
		}
		if _, ok := policySettings[j.Policy.Text]; ok {
			policies++
			if value.Is(j.Hypertable, "public.candles_1h").True() {
				aggregates++
			}
		}
	}
	if never == 0 {
		t.Error("no job on no relation that never ran: the script makes one")
	}
	if policies == 0 || aggregates == 0 {
		t.Errorf("%d policies, %d of them on public.candles_1h: the migrations make both", policies, aggregates)
	}
	if len(c.inv.caggs.Keys()) == 0 || len(c.inv.compr.Keys()) == 0 {
		t.Errorf("aggregates %v, compressed tables %v", c.inv.caggs.Keys(), c.inv.compr.Keys())
	}
}
