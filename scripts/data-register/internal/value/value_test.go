package value

import (
	"strings"
	"testing"
	"time"
)

func TestSumNotReadOperandGivesPartial(t *testing.T) {
	got := Sum(Count, Of(Count, 1), Unread(Count, ReadFailed), Of(Count, 2))
	if got.State != NotRead || got.Why != Partial || got.Num != nil {
		t.Fatalf("got %v", got)
	}
}

func TestSumSkipsNA(t *testing.T) {
	got := Sum(Count, Of(Count, 1), NA(Count, Empty), Of(Count, 2))
	if got.State != Measured || got.F() != 3 {
		t.Fatalf("got %v", got)
	}
}

func TestSumAllNA(t *testing.T) {
	got := Sum(Count, NA(Count, Empty), NA(Count, NotExposed))
	if got.State != NotApplicable {
		t.Fatalf("got %v", got)
	}
	if got := Sum(Count); got.State != NotApplicable {
		t.Fatalf("empty sum: %v", got)
	}
}

func TestSumWorstState(t *testing.T) {
	got := Sum(Count, Of(Count, 1), Est(Count, 2, PlannerStats))
	if got.State != Estimate || got.Why != PlannerStats || got.F() != 3 {
		t.Fatalf("got %v", got)
	}
}

func TestDivZeroDenominator(t *testing.T) {
	got := Div(Fraction, Of(Count, 1), Of(Count, 0))
	if got.State != NotApplicable || got.Why != ZeroDenom {
		t.Fatalf("got %v", got)
	}
	if got := Div(Fraction, Of(Count, 1), Of(Count, 4)); got.F() != 0.25 || got.State != Measured {
		t.Fatalf("got %v", got)
	}
}

func TestArithmeticPropagatesState(t *testing.T) {
	nr := Unread(Count, ReadFailed)
	na := NA(Count, Empty)
	est := Est(Count, 4, PlannerStats)
	ops := map[string]func(a, b Value) Value{
		"div":   func(a, b Value) Value { return Div(Count, a, b) },
		"mul":   func(a, b Value) Value { return Mul(Count, a, b) },
		"minus": func(a, b Value) Value { return Minus(Count, a, b) },
	}
	for name, op := range ops {
		if got := op(nr, Of(Count, 2)); got.State != NotRead || got.Num != nil {
			t.Errorf("%s not-read: %v", name, got)
		}
		if got := op(Of(Count, 2), nr); got.State != NotRead {
			t.Errorf("%s not-read rhs: %v", name, got)
		}
		if got := op(na, Of(Count, 2)); got.State != NotApplicable {
			t.Errorf("%s n/a: %v", name, got)
		}
		if got := op(est, Of(Count, 2)); got.State != Estimate || got.Why != PlannerStats {
			t.Errorf("%s estimate: %v", name, got)
		}
	}
	if got := Mul(Count, Of(Count, 3), Of(Count, 4)); got.F() != 12 {
		t.Errorf("mul %v", got)
	}
	if got := Minus(Count, Of(Count, 3), Of(Count, 4)); got.F() != -1 {
		t.Errorf("minus %v", got)
	}
	// a withheld operand must not turn into a number
	if got := Mul(Count, Value{State: Withheld, Kind: Count}, Of(Count, 1)); got.State != NotRead {
		t.Errorf("withheld: %v", got)
	}
}

func TestScale(t *testing.T) {
	if got := Scale(Bytes, Of(Count, 2), 1024); got.F() != 2048 || got.Kind != Bytes || got.State != Measured {
		t.Errorf("got %v", got)
	}
	if got := Scale(Bytes, Est(Count, 2, PerRow), 2); got.State != Estimate || got.Why != PerRow {
		t.Errorf("estimate: %v", got)
	}
	if got := Scale(Bytes, Unread(Count, ReadFailed), 2); got.State != NotRead || got.Num != nil || got.Why != ReadFailed {
		t.Errorf("not read: %v", got)
	}
	if got := Scale(Bytes, NA(Count, Empty), 2); got.State != NotApplicable {
		t.Errorf("n/a: %v", got)
	}
}

func TestMin(t *testing.T) {
	if got := Min(Count, Of(Count, 5), Of(Count, 2), NA(Count, Empty), Of(Count, 9)); got.F() != 2 {
		t.Errorf("got %v", got)
	}
	if got := Min(Count, Of(Count, 5), Unread(Count, ReadFailed)); got.State != NotRead || got.Why != Partial {
		t.Errorf("not read: %v", got)
	}
	if got := Min(Count, NA(Count, Empty)); got.State != NotApplicable {
		t.Errorf("all n/a: %v", got)
	}
}

func TestLatest(t *testing.T) {
	a := At(time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC))
	b := At(time.Date(2026, 3, 1, 0, 0, 0, 0, time.UTC))
	c := At(time.Date(2026, 2, 1, 0, 0, 0, 0, time.UTC))
	if got := Latest(a, b, c, NA(Time, Empty)); got.Text != b.Text {
		t.Errorf("got %v", got)
	}
	if got := Latest(a, Unread(Time, ReadFailed), b); got.State != NotRead || got.Why != Partial {
		t.Errorf("not read: %v", got)
	}
	if got := Latest(NA(Time, Empty)); got.State != NotApplicable {
		t.Errorf("all n/a: %v", got)
	}
}

func TestAtZeroIsNever(t *testing.T) {
	v := At(time.Time{})
	if v.State != NotApplicable || v.Why != Empty {
		t.Fatalf("got %v", v)
	}
	if got := AtText("not a time"); got.State != NotRead {
		t.Errorf("bad text: %v", got)
	}
	if got := AtText(""); got.State != NotApplicable {
		t.Errorf("empty text: %v", got)
	}
}

func TestNaNBecomesNotRead(t *testing.T) {
	zero := 0.0
	nan := zero / zero
	if got := Of(Count, nan); got.State != NotRead || got.Num != nil {
		t.Fatalf("got %v", got)
	}
}

func TestCheckRejectsMalformed(t *testing.T) {
	one := 1.0
	cases := map[string]Value{
		"measured count nil num": {State: Measured, Kind: Count},
		"word outside set":       {State: Measured, Kind: Word, Set: "pvc.phase", Text: "Bogus"},
		"unknown reason":         {State: NotRead, Kind: Count, Why: Reason("because")},
		"unknown state":          {State: State("fine"), Kind: Count, Num: &one},
		"unknown kind":           {State: Measured, Kind: Kind("blob"), Num: &one},
		"not-read with num":      {State: NotRead, Kind: Count, Num: &one},
		"count with text":        {State: Measured, Kind: Count, Num: &one, Text: "x"},
		"time not rfc3339":       {State: Measured, Kind: Time, Text: "yesterday"},
		"word unknown set":       {State: Measured, Kind: Word, Set: "nope", Text: "x"},
		"name unknown kind":      {State: Measured, Kind: Name, Set: "nope", Text: "x"},
		"list with scalar":       {State: Measured, Kind: List, Num: &one},
	}
	for name, v := range cases {
		if p := Check(v); len(p) == 0 {
			t.Errorf("%s: Check accepted %v", name, v)
		}
	}
	good := []Value{Of(Count, 1), Unread(Count, ReadFailed), NA(Time, Empty), W("pvc.phase", "Bound"),
		At(time.Now()), ListOf(Of(Count, 1)), Bool(true), UnreadWord("pvc.phase", Missing)}
	for _, v := range good {
		if p := Check(v); len(p) != 0 {
			t.Errorf("Check rejected %v: %v", v, p)
		}
	}
}

func TestCheckListChecksItems(t *testing.T) {
	bad := Value{State: Measured, Kind: List, Items: []Value{{State: Measured, Kind: Count}}}
	if p := Check(bad); len(p) == 0 {
		t.Fatal("list with a malformed item accepted")
	}
}

func TestListOfState(t *testing.T) {
	l := ListOf(Of(Count, 1), Unread(Count, ReadFailed))
	if l.State != NotRead || l.Why != Mixed {
		t.Fatalf("got %v", l)
	}
	if e := ListOf(); e.Items == nil || e.State != Measured {
		t.Fatalf("empty list %v", e)
	}
}

func TestKnownAndF(t *testing.T) {
	nr := Unread(Count, ReadFailed)
	if nr.Known() || nr.F() != 0 {
		t.Fatal("not-read must not be known")
	}
	if !Of(Count, 0).Known() {
		t.Fatal("measured zero is known")
	}
	if !Bool(true).True() || Bool(false).True() || Unread(Flag, Missing).True() {
		t.Fatal("True")
	}
}

func TestFormatNotReadNeverDigits(t *testing.T) {
	kinds := []Kind{Count, Bytes, PerDay, BytesDay, Fraction, Days, Seconds, Time, Word, Name, Flag, List}
	reasons := []Reason{"", ReadFailed, NoSample, Missing, Partial, ZeroDenom}
	for _, k := range kinds {
		for _, r := range reasons {
			for _, v := range []Value{Unread(k, r), {State: Withheld, Kind: k, Why: r}} {
				s := Format(v)
				if s == "0" || s == "" || strings.Trim(s, "0123456789,. ") == "" {
					t.Errorf("%v formats as %q", v, s)
				}
				if c := Cell(v); c == "0" || strings.Trim(c, "0123456789,. ") == "" {
					t.Errorf("%v cell %q", v, c)
				}
			}
		}
	}
	if got := Format(Unread(Count, ReadFailed)); !strings.HasPrefix(got, "not read") {
		t.Errorf("got %q", got)
	}
}

func TestFormatStates(t *testing.T) {
	if got := Format(Est(Count, 1500, PlannerStats)); !strings.Contains(got, "estimate") || !strings.Contains(got, "1,500") {
		t.Errorf("estimate: %q", got)
	}
	if got := Format(Prov(Count, 7)); !strings.Contains(got, "provisional") {
		t.Errorf("provisional: %q", got)
	}
	if got := Format(NA(Time, Empty)); got != "never" {
		t.Errorf("never: %q", got)
	}
	if got := Format(NA(Count, Empty)); got != "-" {
		t.Errorf("n/a: %q", got)
	}
	if got := Format(Of(Count, 1234567)); got != "1,234,567" {
		t.Errorf("group: %q", got)
	}
	if got := Format(Of(Bytes, 2048)); got != "2.0 KiB" {
		t.Errorf("bytes: %q", got)
	}
	if got := Format(Bool(true)); got != "yes" {
		t.Errorf("flag: %q", got)
	}
}

func TestCell(t *testing.T) {
	if got := Cell(Est(Count, 12, PlannerStats)); !strings.HasPrefix(got, "~") {
		t.Errorf("estimate cell: %q", got)
	}
	if got := Cell(Of(Count, 12)); got != "12" {
		t.Errorf("measured cell: %q", got)
	}
	if got := Cell(Prov(Count, 12)); !strings.Contains(got, "provisional") {
		t.Errorf("provisional cell: %q", got)
	}
	if got := Cell(NA(Count, Empty)); got != "-" {
		t.Errorf("n/a cell: %q", got)
	}
}

func TestW(t *testing.T) {
	v := W("pvc.phase", "Exploded")
	if v.State != Withheld || v.Text != "" {
		t.Fatalf("got %v", v)
	}
	if got := Format(v); strings.Contains(got, "Exploded") {
		t.Errorf("withheld word leaked: %q", got)
	}
	if v := W("pvc.phase", "Bound"); v.State != Measured || v.Text != "Bound" {
		t.Errorf("good word: %v", v)
	}
	if v := W("cron", "*/5 * * * *"); v.State != Measured {
		t.Errorf("pattern word: %v", v)
	}
	if v := W("cron", "whenever"); v.State != Withheld {
		t.Errorf("pattern word bad: %v", v)
	}
}

func TestNamesN(t *testing.T) {
	n := Names{D: &Declared{
		Streams: map[string]bool{"TRADES": true},
		Site:    map[NameKind]map[string]bool{NWorkload: {"ns/app": true}},
	}}
	if v := n.N(NStream, "TRADES", ""); v.State != Measured || v.Text != "TRADES" {
		t.Errorf("declared stream: %v", v)
	}
	if v := n.N(NStream, "OTHER", ""); v.State != Withheld || v.Text != "" {
		t.Errorf("undeclared stream: %v", v)
	}
	if v := n.N(NWorkload, "ns/app", ""); v.State != Measured {
		t.Errorf("declared workload: %v", v)
	}
	if v := n.N(NWorkload, "ns/other", ""); v.State != Withheld {
		t.Errorf("unlisted workload: %v", v)
	}
	// Site nil means any workload of the right shape.
	open := Names{D: &Declared{}}
	if v := open.N(NWorkload, "ns/other", ""); v.State != Measured {
		t.Errorf("nil Site: %v", v)
	}
	// shape is checked even with nil Declared
	if v := (Names{}).N(NNamespace, "Bad Name", ""); v.State != Withheld {
		t.Errorf("bad shape: %v", v)
	}
	if v := (Names{}).N(NNamespace, "good-ns", ""); v.State != Measured {
		t.Errorf("nil D shape ok: %v", v)
	}
	// A KV bucket's subject has the shape; only the subject its stream's contract declares is shown.
	kv := Names{D: &Declared{Subjects: map[string]map[string]bool{"KV_STATE": {"$KV.STATE.>": true}}}}
	if v := kv.N(NSubject, "$KV.STATE.>", "KV_STATE"); v.State != Measured || v.Text != "$KV.STATE.>" {
		t.Errorf("declared KV subject: %v", v)
	}
	for _, s := range []string{"$KV.OTHER.>", "$JS.API.>"} {
		if v := kv.N(NSubject, s, "KV_STATE"); v.State != Withheld {
			t.Errorf("undeclared subject %s: %v", s, v)
		}
	}
	if v := kv.N(NSubject, "$$KV.STATE.>", "KV_STATE"); v.State != Withheld {
		t.Errorf("bad subject shape: %v", v)
	}
	if got := Format(n.N(NStream, "OTHER", "")); strings.Contains(got, "OTHER") {
		t.Errorf("withheld name leaked: %q", got)
	}
}

func mustPanic(t *testing.T, name string, f func()) {
	t.Helper()
	defer func() {
		if recover() == nil {
			t.Errorf("%s: did not panic", name)
		}
	}()
	f()
}

func TestFPanics(t *testing.T) {
	mustPanic(t, "missing slot", func() { F("compression.chunks", "compressed", Of(Count, 1)) })
	mustPanic(t, "extra slot", func() {
		F("compression.none-yet", "bogus", Of(Count, 1))
	})
	mustPanic(t, "wrong kind", func() {
		F("stream.replicas", "current", Of(Bytes, 1), "total", Of(Count, 3))
	})
	mustPanic(t, "unknown key", func() { F("no.such.key") })
	mustPanic(t, "odd args", func() { F("stream.replicas", "current") })
	f := F("stream.replicas", "current", Of(Count, 2), "total", Of(Count, 3))
	if got := f.Words(); got != "2 of 3 replicas current" {
		t.Errorf("words: %q", got)
	}
}
