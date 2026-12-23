package contract

import "testing"

// Phase 1ma, numeric: a contract's number is kept whole, or refused.
func TestContractNumbersAreExact(t *testing.T) {
	for s, want := range map[string]float64{"512Mi": 536870912, "9007199254740992": 9007199254740992, "9007199254740993": -1, "9007199254740993Ki": -1,
		"999999999999999999T": -1, "1.5Gi": -1} {
		if got, ok := ParseBytes(s); ok != (want >= 0) || ok && got != want {
			t.Errorf("%s: %v %v", s, got, ok)
		}
	}
	for s, want := range map[string]float64{"0.25 d": 21600, "0.1 s": 0.1, "168h": 604800, "999999999999999 y": -1, "0.123456789012345 y": -1} {
		if got, _, ok := Seconds(s); ok != (want >= 0) || ok && got != want {
			t.Errorf("%s: %v %v", s, got, ok)
		}
	}
}
