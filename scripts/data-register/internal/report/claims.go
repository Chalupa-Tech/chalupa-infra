package report

import (
	"math"
	"sort"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Verdict is what comparing a claim with the cluster found.
type Verdict string

const (
	Matches    Verdict = "matches"
	Differs    Verdict = "differs"
	NotChecked Verdict = "not checked"
)

// Checked is one claim and the value it was compared with.
type Checked struct {
	Claim    contract.Claim
	Measured value.Value
	Verdict  Verdict
}

// Says is the claim in words, all of it from the contract.
func (x Checked) Says() string {
	s := x.Claim.Measure
	if x.Claim.Subject != "" {
		s += " of " + x.Claim.Subject
	}
	return s + " is " + contract.Text(x.Claim.Equals)
}

// CheckClaims compares each claim with the fact the collection recorded.
// A value that was not read, an estimate, or a fact that is missing or
// ambiguous is not checked: only a value read whole can contradict a claim.
func CheckClaims(c *contract.Contract, d *snapshot.Dataset) []Checked {
	cls, _ := c.Claims()
	var out []Checked
	missing := value.Missing
	if d.Rows.Why == value.NotCollected {
		missing = value.NotCollected
	}
	for _, cl := range cls {
		x := Checked{Claim: cl, Verdict: NotChecked, Measured: value.Unread(value.Count, missing)}
		ph, ok := value.Phrases[value.Key(cl.Key())]
		var slot *value.Slot
		for i := range ph.Slots {
			if ph.Slots[i].Name == cl.Slot() {
				slot = &ph.Slots[i]
			}
		}
		if !ok || slot == nil || contract.EqualsFits(*slot, cl.Equals) != "" {
			out = append(out, x) // check refuses such a contract; the report still renders
			continue
		}
		x.Measured = value.Unread(slot.Kind, missing)
		var found []value.Value
		for _, f := range d.Facts {
			if string(f.Key) != cl.Key() {
				continue
			}
			if cl.Subject != "" {
				if sv, ok := f.Subject(); !ok || sv.State != value.Measured || sv.Text != cl.Subject {
					continue
				}
			}
			if v, ok := f.Args[slot.Name]; ok {
				found = append(found, v)
			}
		}
		if len(found) == 0 && absentFromWholeList(cl, d) {
			// the consumer list was read whole and the claimed consumer is
			// not in it: that contradicts the claim, it is not unread
			x.Measured = value.NA(slot.Kind, value.NotListed)
			x.Verdict = Differs
			out = append(out, x)
			continue
		}
		if len(found) != 1 {
			out = append(out, x) // none, or several: nothing single to compare
			continue
		}
		v := found[0]
		x.Measured = v
		if v.State == value.NotApplicable && v.Why == value.Unlimited && (v.Kind == value.Seconds || v.Kind == value.Bytes) {
			// a limit the owner records as none is a known value
			if s, ok := cl.Equals.(string); ok && strings.EqualFold(strings.TrimSpace(s), "unlimited") {
				x.Verdict = Matches
			} else {
				x.Verdict = Differs
			}
			out = append(out, x)
			continue
		}
		if !v.Known() || v.State == value.Estimate || v.State == value.Provisional {
			out = append(out, x) // a follower's copy is not the owner's answer
			continue
		}
		if equal(v, cl.Equals) {
			x.Verdict = Matches
		} else if consumerClaim(cl) && !wholeListIfStated(d) {
			// a consumer row read beside a list that was not read whole (a
			// lagging copy, copies that disagree) is not enough to contradict
			x.Verdict = NotChecked
		} else {
			x.Verdict = Differs
		}
		out = append(out, x)
	}
	return out
}

// consumerClaim is a claim about one consumer of a stream.
func consumerClaim(cl contract.Claim) bool {
	return cl.Subject != "" && (cl.Key() == "consumer" || strings.HasPrefix(cl.Key(), "consumer."))
}

// listState is how the stream's consumer list was read: stated is whether
// the dataset has a stream.consumers fact at all, whole whether it gave a
// known count (the list is every consumer of every copy of the stream).
func listState(d *snapshot.Dataset) (stated, whole bool) {
	for _, f := range d.Facts {
		if f.Key == "stream.consumers" {
			n, ok := f.Args["count"]
			return true, ok && n.State == value.Measured && n.Known()
		}
	}
	return false, false
}

// wholeListIfStated is false only when the collection says the consumer
// list was not read whole; a dataset that says nothing is as it was.
func wholeListIfStated(d *snapshot.Dataset) bool {
	stated, whole := listState(d)
	return !stated || whole
}

// absentFromWholeList reports a claim about one consumer of a stream whose
// consumer list was read whole and holds no such consumer. The list is
// searched by the consumer's own fact, not by the property claimed: a
// consumer.paused fact is written only for a paused consumer, so its
// absence says nothing about whether the consumer exists.
func absentFromWholeList(cl contract.Claim, d *snapshot.Dataset) bool {
	if !consumerClaim(cl) {
		return false
	}
	if _, whole := listState(d); !whole {
		return false
	}
	for _, f := range d.Facts {
		if f.Key == "consumer" {
			// listed, or a consumer whose name the collection did not keep
			// (a name no contract declared when it was collected, or one the
			// register's name filter refuses): it may be the claimed one
			if sv, ok := f.Subject(); !ok || sv.State != value.Measured || sv.Text == cl.Subject {
				return false
			}
		}
	}
	return true
}

// equal compares a known value with a claim's equals of the right kind
// (EqualsFits has passed).
func equal(v value.Value, eq any) bool {
	switch v.Kind {
	case value.Seconds:
		sec, unlimited, _ := contract.Seconds(eq.(string))
		return !unlimited && v.F() == sec
	case value.Bytes:
		if s, ok := eq.(string); ok {
			b, ok := contract.ParseBytes(s)
			return ok && v.F() == b // "unlimited" is not a finite size
		}
		return v.F() == num(eq)
	case value.Count, value.PerDay, value.BytesDay, value.Days, value.Fraction:
		return v.F() == num(eq)
	case value.Word, value.Name:
		return v.Text == eq.(string)
	case value.Flag:
		return v.True() == eq.(bool)
	case value.List:
		var got, want []string
		for _, it := range v.Items {
			if it.State != value.Measured {
				return false // a withheld or unread item is not the claimed name
			}
			got = append(got, it.Text)
		}
		for _, e := range eq.([]any) {
			want = append(want, e.(string))
		}
		sort.Strings(got)
		sort.Strings(want)
		return strings.Join(got, "\x00") == strings.Join(want, "\x00")
	}
	return false
}

func num(x any) float64 {
	switch n := x.(type) {
	case int:
		return float64(n)
	case int64:
		return float64(n)
	case float64:
		return n
	}
	return math.NaN() // never: EqualsFits has passed
}
