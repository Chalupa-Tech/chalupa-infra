package value

import (
	"math/big"
	"testing"
	"time"
)

// Phase 1ma, numeric: an interval is PostgreSQL's canonical text, whole.
// The texts below are what PostgreSQL's IntervalStyle postgres writes.
func TestIntervalIsPostgresText(t *testing.T) {
	for _, s := range []string{"00:00:00", "7 days", "1 day", "1 mon", "1 year", "1 year 2 mons", "2 years", "1 day 12:00:00", "01:30:00.5",
		"-1 days", "-1 days +02:03:00", "-00:00:01", "1 mon -1 days", "-1 years +2 days", "100:00:00", "3 days -04:00:00", "10000000 days", "2147483647 days", "-2147483648 days",
		"178956970 years 7 mons", "2562047787:59:59.999999"} {
		if !InSet("interval", s) {
			t.Errorf("%q is PostgreSQL's text, and is refused", s)
		}
	}
	for _, s := range []string{"", "1 days", "2 day", "24h", "1 week", "13 mons", "2 days 1 mon", "7 days 00:00:00", "0 days", "01:30:00.50", "1:30:00",
		"01:60:00", "+1 day", "-1 days 02:03:00", "1 day  02:00:00", " 1 day", "7 days ", "P7D", "99999999999 days", "2147483648 days", "178956970 years 8 mons", "9999999999:00:00", "-1 year"} {
		if InSet("interval", s) {
			t.Errorf("%q is not PostgreSQL's text, and is accepted", s)
		}
	}
}

func TestSameInterval(t *testing.T) {
	for _, c := range []struct {
		a, b string
		same bool
	}{
		{"1 day", "24:00:00", true}, {"1 day 12:00:00", "36:00:00", true}, {"1 year", "1 year", true},
		{"1 mon", "30 days", false}, {"1 year", "365 days", false}, {"1 year", "365 days 06:00:00", false},
		{"7 days", "7 days 00:00:00.000001", false}, {"2 days -01:00:00", "1 day 23:00:00", true}, {"2147483647 days", "2147483646 days 24:00:00", true}, {"24h", "24h", false},
	} {
		if got := SameInterval(c.a, c.b); got != c.same {
			t.Errorf("%q and %q: %v", c.a, c.b, got)
		}
	}
}

func TestIntervalOf(t *testing.T) {
	for _, c := range []struct{ n, unit, want string }{
		{"14", "d", "14 days"}, {"0.25", "d", "06:00:00"}, {"1.5", "d", "1 day 12:00:00"}, {"2", "w", "14 days"}, {"168", "h", "168:00:00"},
		{"1", "y", "1 year"}, {"0", "d", "00:00:00"}, {"-1", "d", ""}, {"14", "mon", "1 year 2 mons"}, {"0.5", "mon", ""}, {"0.0000001", "s", ""}, {"1", "fortnight", ""}, {"99999999999999", "d", ""},
	} {
		n, _ := new(big.Rat).SetString(c.n)
		if got, ok := IntervalOf(n, c.unit); got != c.want || ok != (c.want != "") {
			t.Errorf("%s %s: %q %v, want %q", c.n, c.unit, got, ok, c.want)
		}
	}
}

func TestKeeps(t *testing.T) {
	for s, want := range map[string]bool{"0.1": true, "604800.5": true, "9007199254740992": true, "1000000000000000128": false, "9007199254740993": false,
		"604800.50000000000000001": false, "1/3": false} {
		r, _ := new(big.Rat).SetString(s)
		if _, ok := Keeps(r); ok != want {
			t.Errorf("%s: %v", s, ok)
		}
	}
}

func TestUnixTime(t *testing.T) {
	if v := UnixTime(Of(Seconds, 1764000000.75)); v.Text != time.Unix(1764000000, 0).UTC().Format(time.RFC3339) {
		t.Errorf("a time: %v", v)
	}
	if v := UnixTime(Unread(Seconds, NoSample)); v.State != NotRead || v.Kind != Time || v.Why != NoSample {
		t.Errorf("a number not read: %v", v)
	}
	for _, f := range []float64{0, -5, 1 << 33, 1e18, 9.3e18} {
		if v := UnixTime(Of(Seconds, f)); v.Known() {
			t.Errorf("%v seconds is no time: %v", f, v)
		}
	}
}

func TestSumPastAFloat(t *testing.T) {
	if v := Sum(Bytes, Of(Bytes, 1<<52), Of(Bytes, 1<<52), Of(Bytes, 1)); v.Known() {
		t.Errorf("a sum the float rounds: %v", v)
	}
	if v := Sum(Count, Of(Count, 1<<52), Of(Count, 1<<52), Of(Count, 1)); v.Known() {
		t.Errorf("a count the float rounds: %v", v)
	}
	if v := Sum(Seconds, Of(Seconds, 1<<52), Of(Seconds, 1<<52)); !v.Known() {
		t.Errorf("a length of time need not be whole: %v", v)
	}
}

func TestRetentionFlagIsANumber(t *testing.T) {
	for _, s := range []string{"NaN", "nan", "NaNM", "Inf"} {
		if InSet("duration-flag", s) {
			t.Errorf("%q is a retention", s)
		}
	}
	// VictoriaMetrics takes 0 to 1200 months, both included
	for s, want := range map[string]bool{"0": true, "0M": true, "1200": true, "1200M": true, "1201": false, "1201M": false, "-1": false, "-1M": false} {
		if InSet("duration-flag", s) != want {
			t.Errorf("%q a retention: want %v", s, want)
		}
	}
}

func TestRoundedFiguresSaySo(t *testing.T) {
	for want, v := range map[string]Value{"under 1": Of(PerDay, 0.43), "0": Of(PerDay, 0), "3": Of(PerDay, 3),
		"about 25 h": Of(Seconds, 90061), "about 1 h": Of(Seconds, 3661), "90 min": Of(Seconds, 5400), "25 h": Of(Seconds, 90000)} {
		if got := Format(v); got != want {
			t.Errorf("%v: %q, want %q", *v.Num, got, want)
		}
	}
}
