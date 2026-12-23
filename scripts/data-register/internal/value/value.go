// Package value is the one type every number, time, word and name the
// register shows is held in. A Value carries a State, so "not read" and
// "estimate" travel with the number instead of being remembered by each
// reader of it; the renderer, not the code that read it, turns a state into
// words (Format).
package value

import (
	"fmt"
	"math"
	"sort"
	"time"
)

// State says how far a Value can be trusted.
type State string

const (
	Measured State = "measured"
	// Estimate: planner statistics, a sampled count, or a figure derived
	// with an assumption the Why names.
	Estimate State = "estimate"
	// Provisional: read from a follower or replica, not the source of truth.
	Provisional State = "provisional"
	// NotRead: the read failed, or returned nothing for this value.
	NotRead State = "not-read"
	// NotApplicable: there is nothing to measure (an empty stream's oldest
	// message, a growth rate with no growth).
	NotApplicable State = "n/a"
	// Withheld: a name or word was read but failed its check, so it is not
	// written.
	Withheld State = "withheld"
)

var states = map[State]int{Measured: 0, Estimate: 1, Provisional: 2, Withheld: 3, NotApplicable: 4, NotRead: 5}

// ValidState reports one of the states above.
func ValidState(s State) bool { _, ok := states[s]; return ok }

// Kind says what a Value holds and how it is written.
type Kind string

const (
	Count    Kind = "count"   // a whole number of things
	Bytes    Kind = "bytes"   // a whole number of bytes
	PerDay   Kind = "per-day" // things a day
	BytesDay Kind = "bytes/day"
	Fraction Kind = "fraction" // 0.5 is half
	Days     Kind = "days"
	Seconds  Kind = "seconds" // a duration
	Time     Kind = "time"    // a moment, RFC 3339 in Text
	Word     Kind = "word"    // a member of Words[Set]
	Name     Kind = "name"    // a name of NameKind, checked when made
	Flag     Kind = "flag"    // true or false, in Num as 1 or 0
	List     Kind = "list"    // Items, each a Value of one kind
)

var kinds = map[Kind]bool{Count: true, Bytes: true, PerDay: true, BytesDay: true, Fraction: true, Days: true,
	Seconds: true, Time: true, Word: true, Name: true, Flag: true, List: true}

// ValidKind reports one of the kinds above.
func ValidKind(k Kind) bool { return kinds[k] }

// Numeric reports a kind held in Num.
func Numeric(k Kind) bool {
	switch k {
	case Count, Bytes, PerDay, BytesDay, Fraction, Days, Seconds, Flag:
		return true
	}
	return false
}

// Reason says why a Value is not plainly measured. A fixed set, so no read
// can put text here.
type Reason string

const (
	ReadFailed     Reason = "read-failed"      // the read itself failed
	NoSample       Reason = "no-sample"        // the query returned no recent sample
	Missing        Reason = "missing"          // a field the decoder needs was absent or malformed
	Partial        Reason = "partial"          // part of a sum was not read
	NotAnalyzed    Reason = "not-analyzed"     // the table was never analyzed
	RowSecurity    Reason = "row-security"     // row-level security hides rows from the read-only role
	PlannerStats   Reason = "planner-stats"    // a planner statistic or approximate count
	Follower       Reason = "follower"         // no server identified itself as leader
	NotExposed     Reason = "not-exposed"      // the store does not publish it
	LocalPath      Reason = "local-path"       // the kubelet reports the node's filesystem, not the volume
	Unrecognised   Reason = "unrecognised"     // a word outside its fixed set
	Unreviewed     Reason = "unreviewed"       // a name no contract declares
	NoGrowth       Reason = "no-growth"        // no positive growth to project
	Empty          Reason = "empty"            // nothing stored yet
	Young          Reason = "young"            // younger than the window; divided by its age
	ChunkSpan      Reason = "chunk-span"       // per day over the span of its compressed chunks
	SinceStart     Reason = "since-start"      // a mean since the process started
	Calendar       Reason = "calendar"         // a length in months, written in seconds
	FilledVolume   Reason = "filling"          // a store created recently may still be filling
	ZeroDenom      Reason = "zero-denominator" // divided by zero
	NotScheduled   Reason = "not-scheduled"    // a job that will not run
	Mixed          Reason = "mixed"            // combined from values with different states
	UsedNotLimited Reason = "nominal"          // a claim size the storage does not enforce
	PerRow         Reason = "per-row"          // at the current bytes per row
	Conflict       Reason = "conflict"         // sources disagree, or which object answers is ambiguous
	Indeterminate  Reason = "indeterminate"    // the owner itself says it does not know (a condition with status Unknown, or none)
	Stale          Reason = "stale"            // describes an older generation of the object than the current one
	Unlimited      Reason = "unlimited"        // a limit the owner records as none: known, and compared as such
	Drains         Reason = "drains"           // a queue: a message leaves when it is taken, so its publish rate is not its growth
	Expires        Reason = "expires"          // old messages reach the age limit on the way, at a rate not read
	Replaces       Reason = "replaces"         // a stream whose messages can go before their age or its byte cap says
	UnderADay      Reason = "under-a-day"      // less than a day of data: no day's figure
	NotCollected   Reason = "not-collected"    // no collection has read it since its contract was written or its measure changed
	Personal       Reason = "personal"         // of the account: counted here, never written
	NotListed      Reason = "not-listed"       // a list read whole does not hold it
)

var reasons = map[Reason]bool{ReadFailed: true, NoSample: true, Missing: true, Partial: true, NotAnalyzed: true,
	RowSecurity: true, PlannerStats: true, Follower: true, NotExposed: true, LocalPath: true, Unrecognised: true,
	Unreviewed: true, NoGrowth: true, Empty: true, Young: true, ChunkSpan: true, SinceStart: true, Calendar: true, FilledVolume: true,
	ZeroDenom: true, NotScheduled: true, Mixed: true, UsedNotLimited: true, PerRow: true, Conflict: true,
	Indeterminate: true, Stale: true, Unlimited: true, NotListed: true, Drains: true, Expires: true, Replaces: true, UnderADay: true, NotCollected: true, Personal: true}

// ValidReason reports a reason above or none.
func ValidReason(r Reason) bool { return r == "" || reasons[r] }

// Value is one number, time, word or name and how far it can be trusted.
// The zero Value is not valid: every Value is made by a constructor below.
type Value struct {
	State State    `json:"state"`
	Kind  Kind     `json:"kind"`
	Num   *float64 `json:"num,omitempty"`
	// Text holds a time (RFC 3339), a word or a name.
	Text string `json:"text,omitempty"`
	// Set is the word set (Words) a Word belongs to, or the NameKind of a Name.
	Set   string  `json:"set,omitempty"`
	Items []Value `json:"items,omitempty"`
	Why   Reason  `json:"why,omitempty"`
}

func num(k Kind, s State, v float64, why Reason) Value {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return Value{State: NotRead, Kind: k, Why: Missing}
	}
	return Value{State: s, Kind: k, Num: &v, Why: why}
}

// Of is a measured number of kind k. A count or size read from a source
// is whole, not negative and within float64's exact integers; anything
// else is malformed, not a measurement (finding e2#80). Arithmetic on
// values (a growth, a difference) may go negative; it uses num directly.
func Of(k Kind, v float64) Value { return reading(k, Measured, v, "") }

// Est is an estimated number of kind k, with the reason it is one.
func Est(k Kind, v float64, why Reason) Value { return reading(k, Estimate, v, why) }

// Prov is a provisional number of kind k (read from a follower).
func Prov(k Kind, v float64) Value { return reading(k, Provisional, v, Follower) }

// MaxExact bounds a count or size: below it every integer is a float64 of
// its own; 2^53 itself may be 2^53+1 rounded.
const MaxExact = 1 << 53

func reading(k Kind, s State, v float64, why Reason) Value {
	if (k == Count || k == Bytes) && (v < 0 || v != math.Trunc(v) || v >= MaxExact) {
		return Unread(k, Missing)
	}
	return num(k, s, v, why)
}

// Unread is a value of kind k that was not read, and why.
func Unread(k Kind, why Reason) Value { return Value{State: NotRead, Kind: k, Why: why} }

// Hide is a value of kind k that is of the account, and so not written.
func Hide(k Kind) Value { return Value{State: Withheld, Kind: k, Why: Personal} }

// NA is a value of kind k with nothing to measure.
func NA(k Kind, why Reason) Value { return Value{State: NotApplicable, Kind: k, Why: why} }

// At is a measured moment; the zero time is not applicable (no time at all).
func At(t time.Time) Value {
	if t.IsZero() || t.Year() <= 1 {
		return NA(Time, Empty)
	}
	return Value{State: Measured, Kind: Time, Text: t.UTC().Format(time.RFC3339)}
}

// AtText is a moment given as RFC 3339 text: an empty string is "never"
// (not applicable), an unreadable one is not read.
func AtText(s string) Value {
	if s == "" {
		return NA(Time, Empty)
	}
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return Unread(Time, Missing)
	}
	return At(t)
}

// Bool is a measured flag.
func Bool(b bool) Value {
	if b {
		return Of(Flag, 1)
	}
	return Of(Flag, 0)
}

// ListOf is a list of values, measured unless any item is not.
func ListOf(items ...Value) Value {
	v := Value{State: Measured, Kind: List, Items: append([]Value{}, items...)}
	for _, it := range items {
		if it.State != Measured {
			v.State, v.Why = worse(v.State, it.State), Mixed
		}
	}
	if v.Items == nil {
		v.Items = []Value{}
	}
	return v
}

// Known reports a value whose number, time, word or name can be used.
func (v Value) Known() bool {
	switch v.State {
	case Measured, Estimate, Provisional:
		return v.Kind == List || v.Num != nil || v.Text != ""
	}
	return false
}

// F is the number, or 0 for a value that is not Known: callers that need
// to tell the two apart check Known first.
func (v Value) F() float64 {
	if v.Num == nil || !v.Known() {
		return 0
	}
	return *v.Num
}

// True reports a known flag set to true.
func (v Value) True() bool { return v.Kind == Flag && v.Known() && v.F() != 0 }

// Time is the moment of a known Time value.
func (v Value) Time() (time.Time, bool) {
	if v.Kind != Time || !v.Known() {
		return time.Time{}, false
	}
	t, err := time.Parse(time.RFC3339, v.Text)
	return t, err == nil
}

func worse(a, b State) State {
	if states[b] > states[a] {
		return b
	}
	return a
}

// combine gives the state of a value derived from these: the least
// trustworthy of them. Not applicable inputs make it not applicable.
func combine(vs ...Value) (State, Reason) {
	s, why := Measured, Reason("")
	for _, v := range vs {
		if states[v.State] > states[s] {
			s, why = v.State, v.Why
		}
	}
	if s == Withheld {
		s, why = NotRead, Missing
	}
	return s, why
}

// UnixTime is the moment a number of seconds since 1970 names, kept to the
// second as every time here is; a number that is no such moment is not read.
func UnixTime(v Value) Value {
	if !v.Known() || v.Num == nil {
		return Value{State: v.State, Kind: Time, Why: v.Why}
	}
	sec, frac := math.Modf(*v.Num)
	if sec <= 0 || sec >= 1<<33 {
		return Unread(Time, Missing)
	}
	return keep(At(time.Unix(int64(sec), int64(frac*1e9))), v)
}

// Sum adds values of one kind. Any part not read makes the sum not read
// (a partial sum would read as the whole); n/a parts are skipped.
func Sum(k Kind, vs ...Value) Value {
	total, s, why := 0.0, Measured, Reason("")
	any := false
	for _, v := range vs {
		if v.State == NotApplicable {
			continue
		}
		if !v.Known() {
			return Unread(k, Partial)
		}
		total += *v.Num
		any = true
		if states[v.State] > states[s] {
			s, why = v.State, v.Why
		}
	}
	if !any {
		return NA(k, Empty)
	}
	if (k == Count || k == Bytes) && total >= MaxExact {
		return Unread(k, Missing) // past what a float adds exactly
	}
	return num(k, s, total, why)
}

// Div is a / b as kind k; the state is the worse of the two, and a zero
// denominator is not applicable.
func Div(k Kind, a, b Value) Value {
	s, why := combine(a, b)
	if s == NotRead || s == NotApplicable {
		return Value{State: s, Kind: k, Why: why}
	}
	if *b.Num == 0 {
		return NA(k, ZeroDenom)
	}
	return num(k, s, *a.Num / *b.Num, why)
}

// Mul is a * b as kind k.
func Mul(k Kind, a, b Value) Value {
	s, why := combine(a, b)
	if s == NotRead || s == NotApplicable {
		return Value{State: s, Kind: k, Why: why}
	}
	return num(k, s, *a.Num**b.Num, why)
}

// Minus is a - b as kind k.
func Minus(k Kind, a, b Value) Value {
	s, why := combine(a, b)
	if s == NotRead || s == NotApplicable {
		return Value{State: s, Kind: k, Why: why}
	}
	return num(k, s, *a.Num-*b.Num, why)
}

// Scale is v * f as kind k, keeping v's state.
func Scale(k Kind, v Value, f float64) Value {
	if !v.Known() {
		return Value{State: v.State, Kind: k, Why: v.Why}
	}
	return num(k, v.State, *v.Num*f, v.Why)
}

// As is v marked estimate for the reason given, unless it is already less
// trustworthy than an estimate.
func As(v Value, s State, why Reason) Value {
	if states[v.State] >= states[s] {
		return v
	}
	v.State, v.Why = s, why
	return v
}

// Min is the smallest known value; not read if any is not read. It is as
// trustworthy as the least trustworthy value compared: a provisional one
// not chosen may be the smallest (Codex review 345 #12).
func Min(k Kind, vs ...Value) Value {
	var best *Value
	weakest := Of(k, 0)
	for i := range vs {
		v := vs[i]
		if v.State == NotApplicable {
			continue
		}
		if !v.Known() {
			return Unread(k, Partial)
		}
		weakest = keep(weakest, v)
		if best == nil || *v.Num < *best.Num {
			best = &vs[i]
		}
	}
	if best == nil {
		return NA(k, Empty)
	}
	return keep(*best, weakest)
}

// Latest is the latest known time among vs, skipping not applicable ones;
// not read if any is not read.
//
// Like Min, it keeps the least trustworthy state of the times compared.
func Latest(vs ...Value) Value {
	var best Value
	weakest := Value{State: Measured}
	found := false
	for _, v := range vs {
		if v.State == NotApplicable {
			continue
		}
		t, ok := v.Time()
		if !ok {
			return Unread(Time, Partial)
		}
		weakest = keep(weakest, v)
		if bt, _ := best.Time(); !found || t.After(bt) {
			best, found = v, true
		}
	}
	if !found {
		return NA(Time, Empty)
	}
	return keep(best, weakest)
}

// Check returns the problems with one value: an unknown state, kind or
// reason, a number where there should be text or the reverse, a word
// outside its set. Seal uses it on every Value of a loaded snapshot.
func Check(v Value) []string {
	var p []string
	if !ValidState(v.State) {
		p = append(p, "state")
	}
	if !ValidKind(v.Kind) {
		p = append(p, "kind")
	}
	if !ValidReason(v.Why) {
		p = append(p, "reason")
	}
	known := v.State == Measured || v.State == Estimate || v.State == Provisional
	switch {
	case v.Kind == List:
		if v.Num != nil || v.Text != "" || v.Set != "" {
			p = append(p, "list with a scalar")
		}
		for _, it := range v.Items {
			p = append(p, Check(it)...)
		}
	case Numeric(v.Kind):
		if v.Text != "" || v.Set != "" || len(v.Items) > 0 || (known && v.Num == nil) || (!known && v.Num != nil) {
			p = append(p, "number shape")
		}
		if v.Num != nil && (math.IsNaN(*v.Num) || math.IsInf(*v.Num, 0)) {
			p = append(p, "not a number")
		}
	case v.Kind == Time:
		if v.Num != nil || v.Set != "" || len(v.Items) > 0 || (known != (v.Text != "")) {
			p = append(p, "time shape")
		} else if known {
			if _, err := time.Parse(time.RFC3339, v.Text); err != nil {
				p = append(p, "time")
			}
		}
	case v.Kind == Word:
		if v.Num != nil || len(v.Items) > 0 || (known != (v.Text != "")) {
			p = append(p, "word shape")
		} else if known && !InSet(v.Set, v.Text) {
			p = append(p, "word not in its set")
		}
		if _, ok := Words[v.Set]; !ok {
			p = append(p, "word set")
		}
	case v.Kind == Name:
		if v.Num != nil || len(v.Items) > 0 || (known != (v.Text != "")) {
			p = append(p, "name shape")
		}
		if _, ok := nameShapes[NameKind(v.Set)]; !ok {
			p = append(p, "name kind")
		}
	}
	sort.Strings(p)
	return p
}

// String is for test failures and the local log only; reports use Format.
func (v Value) String() string {
	switch {
	case v.Num != nil:
		return fmt.Sprintf("%s %s %g", v.State, v.Kind, *v.Num)
	case v.Text != "":
		return fmt.Sprintf("%s %s %s", v.State, v.Kind, v.Text)
	}
	return fmt.Sprintf("%s %s (%s)", v.State, v.Kind, v.Why)
}
