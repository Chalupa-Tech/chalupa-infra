package value

import (
	"testing"
	"time"
)

var (
	yes     = Bool(true)
	no      = Bool(false)
	unknown = Unread(Flag, Indeterminate)
	provYes = Value{State: Provisional, Kind: Flag, Num: Bool(true).Num, Why: Follower}
)

func TestThreeValuedLogic(t *testing.T) {
	cases := []struct {
		name string
		got  Value
		want string // "true", "false" or "unknown"
	}{
		{"and all true", And(yes, yes), "true"},
		{"and a false beats an unknown", And(unknown, no), "false"},
		{"and an unknown with trues", And(yes, unknown), "unknown"},
		{"or a true beats an unknown", Or(unknown, yes), "true"},
		{"or all false", Or(no, no), "false"},
		{"or an unknown with falses", Or(no, unknown), "unknown"},
		{"not unknown", Not(unknown), "unknown"},
		{"not true", Not(yes), "false"},
		{"a word that is not known is no answer", Is(UnreadWord("pvc.phase", Missing), "Bound"), "unknown"},
		{"a word compared", Is(W("pvc.phase", "Bound"), "Bound"), "true"},
		{"a count that is not known gives no comparison", AtLeast(Unread(Count, Partial), 1), "unknown"},
		{"a count compared", AtLeast(Of(Count, 3), 3), "true"},
	}
	for _, c := range cases {
		got := "unknown"
		if isFlag(c.got) {
			got = map[bool]string{true: "true", false: "false"}[*c.got.Num != 0]
		}
		if got != c.want {
			t.Errorf("%s: got %s (%v), want %s", c.name, got, c.got, c.want)
		}
	}
}

// A flag made from a provisional value is provisional: a follower's count
// cannot make a measured "at its cap" (finding e2#24).
func TestFlagsKeepTheirInputsState(t *testing.T) {
	f := AtLeast(Prov(Fraction, 0.99), 0.98)
	if f.State != Provisional {
		t.Fatalf("flag from a provisional value is %s, want provisional", f.State)
	}
	if a := And(yes, provYes); a.State != Provisional {
		t.Fatalf("and with a provisional input is %s", a.State)
	}
}

// A verdict needs positive evidence: two outcomes proven are a conflict,
// an outcome beside an unknown is not read, and the fallback needs every
// flag known false (findings e4#14, e4#49).
func TestDecide(t *testing.T) {
	job := func(complete, failed, active Value) Value {
		return Decide("cron.run", "unfinished",
			Rule{"succeeded", complete}, Rule{"failed", failed}, Rule{"running", active})
	}
	cases := []struct {
		name                     string
		complete, failed, active Value
		want                     string
	}{
		{"complete", yes, no, no, "succeeded"},
		{"failed", no, yes, no, "failed"},
		{"complete and failed", yes, yes, no, "conflict"},
		{"complete with active pods", yes, no, yes, "conflict"},
		{"complete beside an unknown condition", yes, unknown, no, "not read"},
		{"nothing proven, all known", no, no, no, "unfinished"},
		{"nothing proven, one unknown", no, unknown, no, "not read"},
	}
	for _, c := range cases {
		v := job(c.complete, c.failed, c.active)
		got := v.Text
		switch {
		case v.State == NotRead && v.Why == Conflict:
			got = "conflict"
		case v.State == NotRead:
			got = "not read"
		}
		if got != c.want {
			t.Errorf("%s: got %s (%v), want %s", c.name, got, v, c.want)
		}
	}
	if v := Decide("cron.run", "unfinished", Rule{"succeeded", provYes}); v.State != Provisional {
		t.Errorf("a verdict from a provisional flag is %s", v.State)
	}
}

func TestAgree(t *testing.T) {
	if v := Agree(Count, Of(Count, 5), Of(Count, 5)); !v.Known() || v.F() != 5 {
		t.Errorf("equal copies: %v", v)
	}
	if v := Agree(Count, Of(Count, 5), Of(Count, 999)); v.State != NotRead || v.Why != Conflict {
		t.Errorf("disagreeing copies: %v", v)
	}
	if v := Agree(Count, Of(Count, 5), Unread(Count, ReadFailed)); v.State != NotRead || v.Why != Partial {
		t.Errorf("a copy not read: %v", v)
	}
	if v := Agree(Count, Of(Count, 5), Prov(Count, 5)); v.State != Provisional {
		t.Errorf("a provisional copy: %v", v)
	}
}

// A count is a list's length only when the list was read whole and agrees
// with the size its owner declares (findings e2#25, e4#18).
func TestCountOf(t *testing.T) {
	if v := CountOf(2, true, 3); v.State != NotRead || v.Why != Conflict {
		t.Errorf("short roster: %v", v)
	}
	if v := CountOf(2, false, -1); v.State != NotRead || v.Why != Partial {
		t.Errorf("damaged list: %v", v)
	}
	if v := CountOf(3, true, 3); !v.Known() || v.F() != 3 {
		t.Errorf("whole roster: %v", v)
	}
}

// A count or size read from a source is whole and not negative (e2#80).
func TestReadingsAreWellFormed(t *testing.T) {
	for _, v := range []Value{Of(Bytes, -5), Of(Count, 2.5), Of(Bytes, 1<<54), Prov(Count, -1)} {
		if v.State != NotRead {
			t.Errorf("%v accepted", v)
		}
	}
	if v := Minus(Bytes, Of(Bytes, 5), Of(Bytes, 10)); !v.Known() || v.F() != -5 {
		t.Errorf("a negative growth is arithmetic, not a reading: %v", v)
	}
}

// Value-shaped words are parsed and written back by the parser, and a
// value out of range is not a word (P10): e2#83, e4#20, e4#32, e4#54, e4#70.
func TestCanonicalWords(t *testing.T) {
	for set, cases := range map[string]map[string]string{
		// Kubernetes validates a CronJob's schedule with robfig/cron/v3's
		// ParseStandard and refuses TZ in it: names, steps over ranges and
		// descriptors are schedules there, so they are here (Codex review
		// 345 #11).
		"cron": {"0 3 * * *": "0 3 * * *", "*/15  1-5 * * 1,3": "*/15 1-5 * * 1,3", "@daily": "@daily",
			"0 9 * * MON-FRI": "0 9 * * MON-FRI", "0 0 1 JAN *": "0 0 1 JAN *", "1-30/5 * * * *": "1-30/5 * * * *", "@every 1h": "@every 1h",
			"99 99 99 99 99": "", "999999999999 1 1 1 1": "", "0 3 * *": "", "0 3 * * 8": "", "5-2 * * * *": "",
			"TZ=UTC 0 3 * * *": "", "CRON_TZ=UTC 0 3 * * *": "", "0 0 3 * * *": ""},
		// The owner's own cases: TestDurationSetFailure and
		// TestDurationSetSuccess of VictoriaMetrics v1.138.0
		// lib/flagutil/duration_test.go; the member is the valueString
		// Set keeps.
		"duration-flag": {"0": "0", "1": "1", "123.456": "123.456", "1h": "1h", "1.5d": "1.5d", "2.3W": "2.3w", "1w": "1w",
			"0.25y": "0.25y", "3M": "3M", "100y": "100y", "014d": "014d", "1y30d": "1y30d",
			"foobar": "", "5foobar": "", "ah": "", "134xd": "", "2.43sdfw": "", "12345": "", "999y": "", "100000000000y": "",
			"-1": "", "-34h": "", "1mM": "", "1m": "", "": ""},
	} {
		for in, want := range cases {
			v := W(set, in)
			got := ""
			if v.Known() {
				got = v.Text
			}
			if got != want {
				t.Errorf("%s %q: got %q (%v), want %q", set, in, got, v, want)
			}
		}
	}
}

// Codex review 345 #12: a verdict keeps the provenance of the weakest
// input it rests on, not only of the one it chose. A smallest value beside
// a provisional one, a latest time beside a provisional one, and one rule
// proven beside a provisional false rule are provisional.
func TestVerdictsKeepTheWeakestInput(t *testing.T) {
	if m := Min(Count, Of(Count, 1), Prov(Count, 5)); m.F() != 1 || m.State != Provisional {
		t.Errorf("min beside a provisional value: %+v", m)
	}
	t0 := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	p := At(t0)
	p.State, p.Why = Provisional, Follower
	if l := Latest(At(t0.Add(time.Hour)), p); l.State != Provisional {
		t.Errorf("latest beside a provisional time: %+v", l)
	}
	provNo := Bool(false)
	provNo.State, provNo.Why = Provisional, Follower
	if d := Decide("cron.run", "unfinished", Rule{"succeeded", Bool(true)}, Rule{"failed", provNo}); d.Text != "succeeded" || d.State != Provisional {
		t.Errorf("one rule proven beside a provisional false one: %+v", d)
	}
	if d := Decide("cron.run", "unfinished", Rule{"succeeded", Bool(true)}, Rule{"failed", Bool(false)}); d.State != Measured {
		t.Errorf("measured rules: %+v", d)
	}
}
