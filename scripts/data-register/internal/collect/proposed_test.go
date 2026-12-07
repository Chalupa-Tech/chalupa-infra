package collect

import (
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
)

// A contract written ahead of its dataset (status proposed) does not stop a
// collection for the objects it names being absent; the same contract active does.
func TestProposedContractIsNotRequiredLive(t *testing.T) {
	mk := func(status string) *contract.Contract {
		return &contract.Contract{
			ID: "db.x", Status: status,
			Schema: []contract.Object{{Name: "x", PhysicalName: "public.x"}},
			Custom: []contract.Prop{{Property: "measure", Value: map[string]any{"kind": "table", "target": "public.x"}}},
		}
	}
	for status, want := range map[string]bool{"active": true, "proposed": false} {
		c := &Collector{Contracts: []*contract.Contract{mk(status)}, s: &snapshot.Snapshot{}}
		got := strings.Join(c.missingContracted(), ",")
		if (got != "") != want {
			t.Errorf("status %s: missing %q, want a refusal %v", status, got, want)
		}
	}
}
