package value

import (
	"fmt"
	"math"
	"strings"
)

// Format writes a value for the report. It is the only place a state
// becomes words: a value not read says so and never prints as 0, an
// estimate or provisional figure says what it is.
func Format(v Value) string {
	switch v.State {
	case NotRead:
		return "not read" + why(v.Why)
	case NotApplicable:
		if v.Why == NotListed {
			return "not among those listed"
		}
		switch v.Kind {
		case Time:
			if v.Why == Empty {
				return "never"
			}
		case Seconds:
			if v.Why == Empty || v.Why == Unlimited {
				return "unlimited"
			}
		case Bytes, Word:
			if v.Why == Unlimited {
				return "unlimited"
			}
		}
		return "-"
	case Withheld:
		if v.Why == Personal {
			return "withheld"
		}
		if v.Kind == Name {
			return "(unreviewed " + v.Set + " name)"
		}
		return "(unrecognised)"
	}
	s := bare(v)
	switch v.State {
	case Estimate:
		return s + " (estimate" + whySuffix(v.Why) + ")"
	case Provisional:
		return s + " (provisional: from a follower)"
	}
	return s
}

// Bare writes a known value without its state: for a table cell whose
// column already says what the state is.
func bare(v Value) string {
	switch v.Kind {
	case Count:
		return Group(int64(math.Round(*v.Num)))
	case PerDay:
		if n := *v.Num; n > 0 && n < 0.5 {
			return "under 1" // not none
		}
		return Group(int64(math.Round(*v.Num)))
	case Bytes:
		return Human(int64(*v.Num))
	case BytesDay:
		return Human(int64(*v.Num))
	case Fraction:
		return fmt.Sprintf("%.0f%%", 100**v.Num)
	case Days:
		return fmt.Sprintf("%.0f", *v.Num)
	case Seconds:
		return Duration(*v.Num)
	case Flag:
		if *v.Num != 0 {
			return "yes"
		}
		return "no"
	case Word:
		if w, ok := display[v.Set][v.Text]; ok {
			return w
		}
		return v.Text
	case Time, Name:
		return v.Text
	case List:
		parts := make([]string, 0, len(v.Items))
		for _, it := range v.Items {
			parts = append(parts, Format(it))
		}
		if len(parts) == 0 {
			return "none"
		}
		return strings.Join(parts, ", ")
	}
	return "(unrecognised)"
}

// display is how a word whose identifier is not English reads.
var display = map[string]map[string]string{
	"limit": {"stream-max-bytes": "stream max_bytes", "volume-capacity": "usable volume space", "volume-nominal": "nominal volume capacity",
		"store-disk-cap": "store disk cap", "database-volume": "database volume"},
}

var reasonWords = map[Reason]string{
	ReadFailed:     "the read failed",
	NoSample:       "no recent sample",
	Missing:        "a field was missing or malformed",
	Partial:        "part of it was not read",
	NotAnalyzed:    "never analyzed",
	RowSecurity:    "row-level security",
	PlannerStats:   "planner statistics",
	Follower:       "from a follower",
	Conflict:       "the answers conflict",
	NotExposed:     "not exposed",
	LocalPath:      "local-path volume: the kubelet reports the node's filesystem",
	NoGrowth:       "no growth",
	Young:          "younger than the window",
	ChunkSpan:      "over the span of compressed chunks",
	SinceStart:     "mean since the process started",
	Calendar:       "a month counted as 30 days",
	FilledVolume:   "the store may still be filling",
	UsedNotLimited: "nominal",
	PerRow:         "at the current bytes per row",
	Indeterminate:  "the owner reports it unknown",
	Stale:          "describes an older generation",
	Drains:         "a message leaves when it is taken",
	Expires:        "old messages expire on the way",
	Replaces:       "its messages can be dropped or replaced before its age or byte limit",
	UnderADay:      "less than a day of data",
	NotCollected:   "not collected since its contract was written or its measure changed",
}

func why(r Reason) string {
	if w, ok := reasonWords[r]; ok {
		return " (" + w + ")"
	}
	return ""
}

func whySuffix(r Reason) string {
	if w, ok := reasonWords[r]; ok {
		return ": " + w
	}
	return ""
}

// Cell is Format for a table cell: "-" for not applicable, and an estimate
// marked with a tilde rather than words, so a summary column stays narrow.
func Cell(v Value) string {
	switch v.State {
	case Measured:
		return bare(v)
	case Estimate:
		return "~" + bare(v)
	case Provisional:
		return bare(v) + " (provisional)"
	case NotRead:
		return "not read"
	}
	return Format(v)
}

// Group writes n with thousands separators.
func Group(n int64) string {
	s := fmt.Sprint(n)
	neg := strings.HasPrefix(s, "-")
	s = strings.TrimPrefix(s, "-")
	var out []string
	for len(s) > 3 {
		out = append([]string{s[len(s)-3:]}, out...)
		s = s[:len(s)-3]
	}
	out = append([]string{s}, out...)
	r := strings.Join(out, ",")
	if neg {
		r = "-" + r
	}
	return r
}

// Human writes bytes in binary units.
func Human(b int64) string {
	neg := b < 0
	f := math.Abs(float64(b))
	units := []string{"B", "KiB", "MiB", "GiB", "TiB"}
	i := 0
	for f >= 1024 && i < len(units)-1 {
		f /= 1024
		i++
	}
	s := fmt.Sprintf("%.0f %s", f, units[i])
	if f < 10 && i > 0 {
		s = fmt.Sprintf("%.1f %s", f, units[i])
	}
	if neg {
		s = "-" + s
	}
	return s
}

// Duration writes seconds as days, hours, minutes or seconds, whichever is
// the largest whole unit; a length over an hour that is none of them whole
// is about so many hours, and says so.
func Duration(sec float64) string {
	switch {
	case sec == 0:
		return "0 s"
	case math.Mod(sec, 86400) == 0:
		d := sec / 86400
		if d == 1 {
			return "1 day"
		}
		return fmt.Sprintf("%.0f days", d)
	case math.Mod(sec, 3600) == 0:
		return fmt.Sprintf("%.0f h", sec/3600)
	case math.Mod(sec, 60) == 0:
		return fmt.Sprintf("%.0f min", sec/60)
	case sec >= 3600:
		return fmt.Sprintf("about %.0f h", sec/3600)
	}
	return fmt.Sprintf("%.0f s", sec)
}
