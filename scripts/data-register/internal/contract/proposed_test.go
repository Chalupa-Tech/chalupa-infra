package contract

import "testing"

func TestProposedIsOnlyStatusProposed(t *testing.T) {
	for status, want := range map[string]bool{"proposed": true, "active": false, "": false, "Proposed": false} {
		if got := (&Contract{Status: status}).Proposed(); got != want {
			t.Errorf("status %q: Proposed() = %v, want %v", status, got, want)
		}
	}
}
