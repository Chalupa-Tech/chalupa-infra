package value

// Decisions over values. A verdict the register publishes (a job's run, a
// condition, "at its cap") is made here from three-valued flags, never from
// a Go bool a recipe computed: a flag that was not read makes every verdict
// that depends on it not read, two verdicts proven at once are a conflict,
// and a fallback is reached only when every flag it rests on is known false.

// Is is the flag "v is the word w": not read when v is not a known word.
func Is(v Value, w string) Value {
	if (v.Kind != Word && v.Kind != Name) || !v.Known() {
		return flagFrom(v)
	}
	return keep(Bool(v.Text == w), v)
}

// IsAny is the flag "v is one of the words".
func IsAny(v Value, ws ...string) Value {
	if v.Kind != Word || !v.Known() {
		return flagFrom(v)
	}
	for _, w := range ws {
		if v.Text == w {
			return keep(Bool(true), v)
		}
	}
	return keep(Bool(false), v)
}

// AtLeast is the flag "v >= x", keeping v's state: a provisional count
// gives a provisional flag, an unread one an unread flag.
func AtLeast(v Value, x float64) Value {
	if !v.Known() || v.Num == nil {
		return flagFrom(v)
	}
	return keep(Bool(*v.Num >= x), v)
}

// Below is the flag "v < x".
func Below(v Value, x float64) Value { return Not(AtLeast(v, x)) }

// Positive is the flag "v > 0".
func Positive(v Value) Value {
	if !v.Known() || v.Num == nil {
		return flagFrom(v)
	}
	return keep(Bool(*v.Num > 0), v)
}

// Not negates a flag; a flag that is not known stays not known.
func Not(f Value) Value {
	if !isFlag(f) {
		return flagFrom(f)
	}
	return keep(Bool(*f.Num == 0), f)
}

// And is true when every flag is known true, false when any is known
// false (whatever the others are), and not read otherwise.
func And(fs ...Value) Value {
	s, why := Measured, Reason("")
	var unknown *Value
	for i, f := range fs {
		if !isFlag(f) {
			if unknown == nil {
				unknown = &fs[i]
			}
			continue
		}
		if *f.Num == 0 {
			return keep(Bool(false), f)
		}
		if states[f.State] > states[s] {
			s, why = f.State, f.Why
		}
	}
	if unknown != nil {
		return flagFrom(*unknown)
	}
	return Value{State: s, Kind: Flag, Num: Bool(true).Num, Why: why}
}

// Or is true when any flag is known true, false when every flag is known
// false, and not read otherwise.
func Or(fs ...Value) Value {
	neg := make([]Value, len(fs))
	for i, f := range fs {
		neg[i] = Not(f)
	}
	return Not(And(neg...))
}

func isFlag(f Value) bool { return f.Kind == Flag && f.Known() && f.Num != nil }

// flagFrom is the unknown flag standing for a value that is not known.
func flagFrom(v Value) Value {
	switch v.State {
	case NotApplicable:
		return NA(Flag, v.Why)
	case Measured, Estimate, Provisional:
		// known but of the wrong kind: a fault in the caller, never true
		return Unread(Flag, Missing)
	}
	why := v.Why
	if why == "" {
		why = Missing
	}
	return Unread(Flag, why)
}

// keep gives r the state of from when from is less trustworthy.
func keep(r, from Value) Value {
	if states[from.State] > states[r.State] {
		r.State, r.Why = from.State, from.Why
	}
	return r
}

// Rule is one outcome of a decision and the flag that proves it.
type Rule struct {
	Word string
	When Value
}

// Decide picks the one outcome of set whose flag is known true. Two proven
// outcomes are a conflict; a proven outcome beside one whose flag is not
// known is not read (the unknown one may hold too); no outcome proven is the
// fallback only when every flag is known false, else not read.
func Decide(set string, fallback string, rules ...Rule) Value {
	var proven []Rule
	unknown := Reason("")
	for _, r := range rules {
		switch {
		case !isFlag(r.When):
			if unknown == "" {
				unknown = flagFrom(r.When).Why
				if unknown == "" {
					unknown = Missing
				}
			}
		case *r.When.Num != 0:
			proven = append(proven, r)
		}
	}
	switch {
	case len(proven) > 1:
		return UnreadWord(set, Conflict)
	case unknown != "":
		return UnreadWord(set, unknown)
	}
	// The one outcome proven, or the fallback, rests on every rule: the
	// others' flags being false is part of the verdict, so it keeps the
	// least trustworthy of them all, not only the chosen rule's (Codex
	// review 345 #12).
	s, why := Measured, Reason("")
	for _, r := range rules {
		if states[r.When.State] > states[s] {
			s, why = r.When.State, r.When.Why
		}
	}
	word := fallback
	if len(proven) == 1 {
		word = proven[0].Word
	}
	return keep(W(set, word), Value{State: s, Why: why})
}

// Agree is the one value several copies or sources give: not read when any
// is not read, a conflict when two known copies differ. Not applicable
// copies agree only with each other.
func Agree(k Kind, vs ...Value) Value {
	if len(vs) == 0 {
		return Unread(k, Missing)
	}
	first := vs[0]
	unread := func(why Reason) Value { u := Unread(k, why); u.Set = first.Set; return u }
	for _, v := range vs {
		if v.State == NotRead || v.State == Withheld {
			return unread(Partial)
		}
	}
	for _, v := range vs[1:] {
		if !same(first, v) {
			return unread(Conflict)
		}
	}
	s, why := combine(vs...)
	if s == NotApplicable {
		return first
	}
	first.State, first.Why = s, why
	return first
}

func same(a, b Value) bool {
	if (a.State == NotApplicable) != (b.State == NotApplicable) {
		return false
	}
	if a.Kind != b.Kind || a.Text != b.Text || a.Set != b.Set || len(a.Items) != len(b.Items) {
		return false
	}
	if (a.Num == nil) != (b.Num == nil) || (a.Num != nil && *a.Num != *b.Num) {
		return false
	}
	for i := range a.Items {
		if !same(a.Items[i], b.Items[i]) {
			return false
		}
	}
	return true
}

// Lookup is how a search for exactly one thing came out.
type Lookup int

const (
	Found Lookup = iota
	Absent
	Ambiguous
	// Incomplete: not found, but the list searched was not read whole, so
	// it may be there.
	Incomplete
)

// Why is the reason a lookup that did not find exactly one gives to the
// values it would have supplied.
func (l Lookup) Why() Reason {
	switch l {
	case Found:
		return ""
	case Ambiguous:
		return Conflict
	case Incomplete:
		return Partial
	}
	return Missing
}

// CountOf is the number of things in a list that was read whole: not read
// when it was not, and a conflict when the list's own declared size
// (pass -1 for none) disagrees.
func CountOf(n int, whole bool, declared int64) Value {
	switch {
	case !whole:
		return Unread(Count, Partial)
	case declared >= 0 && int64(n) != declared:
		return Unread(Count, Conflict)
	}
	return Of(Count, float64(n))
}

// When is then where the flag is true and otherwise where it is false,
// each carrying the flag's state; a flag that is not known gives a value
// of then's kind that is not read.
func When(flag, then, otherwise Value) Value {
	if !isFlag(flag) {
		u := flagFrom(flag)
		r := Value{State: u.State, Kind: then.Kind, Set: then.Set, Why: u.Why}
		return r
	}
	if *flag.Num != 0 {
		return keep(then, flag)
	}
	return keep(otherwise, flag)
}

// WhenRead is When for a branch that reads a field: then runs only once
// flag is known true, so a field absent where it does not apply is never
// read.
func WhenRead(flag Value, then func() Value, otherwise Value) Value {
	if !isFlag(flag) || *flag.Num == 0 {
		return When(flag, Value{Kind: otherwise.Kind, Set: otherwise.Set}, otherwise)
	}
	return keep(then(), flag)
}

// CountTrue is how many flags are true: not read when any is not known.
func CountTrue(fs ...Value) Value {
	n := 0
	var st Value = Of(Count, 0)
	for _, f := range fs {
		if !isFlag(f) {
			return Unread(Count, flagFrom(f).Why)
		}
		if *f.Num != 0 {
			n++
		}
		st = keep(st, f)
	}
	r := Of(Count, float64(n))
	return keep(r, st)
}
