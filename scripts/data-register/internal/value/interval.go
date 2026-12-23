package value

import (
	"fmt"
	"math"
	"math/big"
	"regexp"
	"strconv"
	"strings"
)

// Numbers and intervals that keep what their source wrote (phase 1ma,
// numeric): a value a float64 cannot hold is not read, and an interval is
// PostgreSQL's own three parts, never a number of seconds.

// Keeps is r as a float64 when the float's shortest text, which is what
// JSON writes, is r again (0.1). A float that holds r exactly may still be
// written as another number (2^60). A number that would come
// back as another one is refused, not rounded.
func Keeps(r *big.Rat) (float64, bool) {
	f, _ := r.Float64()
	back, ok := new(big.Rat).SetString(strconv.FormatFloat(f, 'g', -1, 64))
	return f, ok && back.Cmp(r) == 0
}

const (
	microsSecond = int64(1_000_000)
	microsMinute = 60 * microsSecond
	microsHour   = 60 * microsMinute
	microsDay    = 24 * microsHour
)

// span is a PostgreSQL interval: months, days and microseconds are kept
// apart, because a month has no fixed number of days.
type span struct{ months, days, micros int64 }

// The fields of IntervalStyle postgres, in its order. The digits are
// bounded by what PostgreSQL holds: months and days in 32 bits, the time in
// 64 (parseInterval checks each).
var reInterval = regexp.MustCompile(`^(?:([+-]?\d{1,9}) years?)?(?: ?([+-]?\d{1,2}) mons?)?(?: ?([+-]?\d{1,10}) days?)?(?: ?([+-]?)(\d{2,10}):([0-5]\d):([0-5]\d)(?:\.(\d{1,6}))?)?$`)

// parseInterval reads PostgreSQL's canonical text of an interval, and only
// that: what it reads must be what text writes back.
func parseInterval(s string) (span, bool) {
	m := reInterval.FindStringSubmatch(s)
	if s == "" || m == nil {
		return span{}, false
	}
	n := func(x string) int64 { i, _ := strconv.ParseInt(x, 10, 64); return i } // bounded by the pattern; "" is 0
	v := span{months: 12*n(m[1]) + n(m[2]), days: n(m[3])}
	if int64(int32(v.months)) != v.months || int64(int32(v.days)) != v.days || n(m[5]) >= math.MaxInt64/microsHour {
		return span{}, false
	}
	v.micros = n(m[5])*microsHour + n(m[6])*microsMinute + n(m[7])*microsSecond + n((m[8] + "000000")[:6])
	if m[4] == "-" {
		v.micros = -v.micros
	}
	return v, v.text() == s
}

// text is the span as PostgreSQL's EncodeInterval writes it under
// IntervalStyle postgres.
func (v span) text() string {
	var b strings.Builder
	before := false // the last part written was negative: a positive one says so
	for _, p := range []struct {
		n    int64
		unit string
	}{{v.months / 12, "year"}, {v.months % 12, "mon"}, {v.days, "day"}} {
		if p.n == 0 {
			continue
		}
		if b.Len() > 0 {
			b.WriteByte(' ')
		}
		if before && p.n > 0 {
			b.WriteByte('+')
		}
		fmt.Fprintf(&b, "%d %s", p.n, p.unit)
		if p.n != 1 {
			b.WriteByte('s')
		}
		before = p.n < 0
	}
	if v.micros == 0 && b.Len() > 0 {
		return b.String()
	}
	t := v.micros
	if b.Len() > 0 {
		b.WriteByte(' ')
	}
	switch {
	case t < 0:
		t = -t
		b.WriteByte('-')
	case before:
		b.WriteByte('+')
	}
	fmt.Fprintf(&b, "%02d:%02d:%02d", t/microsHour, t%microsHour/microsMinute, t%microsMinute/microsSecond)
	if f := t % microsSecond; f != 0 {
		b.WriteString(strings.TrimRight(fmt.Sprintf(".%06d", f), "0"))
	}
	return b.String()
}

func canonInterval(s string) (string, bool) {
	_, ok := parseInterval(s)
	return s, ok
}

// SameInterval reports two canonical intervals as one length: the same
// months, and the same days and time with a day of 24 hours (the database
// runs in UTC). A month is never a number of days: "1 mon" and "30 days"
// differ, where PostgreSQL's seconds call them equal.
func SameInterval(a, b string) bool {
	x, ok1 := parseInterval(a)
	y, ok2 := parseInterval(b)
	return ok1 && ok2 && x.months == y.months && x.whole() == y.whole()
}

// whole is the days and time of a span with every 24 hours a day and the
// time from 0 up to one: two spans of one length are then equal.
func (v span) whole() span {
	d, t := v.days+v.micros/microsDay, v.micros%microsDay
	if t < 0 {
		d, t = d-1, t+microsDay
	}
	return span{days: d, micros: t}
}

// intervalUnits are the units a contract may write a duration in: months,
// or microseconds.
var intervalUnits = map[string]span{
	"s": {micros: microsSecond}, "min": {micros: microsMinute}, "h": {micros: microsHour},
	"d": {days: 1}, "w": {days: 7}, "mon": {months: 1}, "y": {months: 12},
}

// IntervalOf is n of the unit (s, min, h, d, w, mon or y) as PostgreSQL
// writes that interval: part of a day or a week becomes time. Part of a
// month or a year is no length, and is refused.
func IntervalOf(n *big.Rat, unit string) (string, bool) {
	u, ok := intervalUnits[unit]
	if !ok || n.Sign() < 0 {
		return "", false
	}
	whole := func(per int64) (int64, bool) {
		r := new(big.Rat).Mul(n, new(big.Rat).SetInt64(per))
		return r.Num().Int64(), r.IsInt() && r.Num().IsInt64()
	}
	var v span
	switch {
	case u.months != 0:
		v.months, ok = whole(u.months)
	case u.days != 0:
		v.micros, ok = whole(u.days * microsDay)
		v.days, v.micros = v.micros/microsDay, v.micros%microsDay
	default:
		v.micros, ok = whole(u.micros)
	}
	if !ok {
		return "", false
	}
	return canonInterval(v.text())
}
