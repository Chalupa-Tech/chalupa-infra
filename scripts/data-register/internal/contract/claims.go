package contract

import (
	"fmt"
	"math/big"
	"regexp"
	"sort"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Claim is one checkable statement a contract makes: that what the
// collector measures as Measure (a fact key and slot, "stream.config.maxAge")
// equals Equals. Subject picks one fact
// when the fact is about one of several things (a consumer, a volume).
type Claim struct {
	Measure string
	Subject string
	Equals  any
}

// Key and Slot split Measure at its last dot.
func (c Claim) Key() string {
	i := strings.LastIndex(c.Measure, ".")
	if i < 0 {
		return ""
	}
	return c.Measure[:i]
}

func (c Claim) Slot() string {
	i := strings.LastIndex(c.Measure, ".")
	if i < 0 {
		return c.Measure
	}
	return c.Measure[i+1:]
}

// Claims returns the contract's claims label, parsed; problems says what
// does not parse. A contract with no claims label has none.
func (c *Contract) Claims() (out []Claim, problems []string) {
	v, ok := c.Label("claims")
	if !ok {
		return nil, nil
	}
	list, isList := v.([]any)
	if !isList {
		return nil, []string{"claims must be a list of { measure, subject?, equals }"}
	}
	for i, x := range list {
		m, isMap := x.(map[string]any)
		if !isMap {
			problems = append(problems, fmt.Sprintf("claims[%d] must be a map", i))
			continue
		}
		var cl Claim
		for k, e := range m {
			switch k {
			case "measure":
				cl.Measure, _ = e.(string)
			case "subject":
				cl.Subject, _ = e.(string)
				if _, isStr := e.(string); !isStr {
					problems = append(problems, fmt.Sprintf("claims[%d].subject must be a string", i))
				}
			case "equals":
				cl.Equals = e
			default:
				problems = append(problems, fmt.Sprintf("claims[%d] has unknown key %q", i, k))
			}
		}
		if cl.Measure == "" || !strings.Contains(cl.Measure, ".") {
			problems = append(problems, fmt.Sprintf("claims[%d].measure must be fact-key.slot", i))
		}
		if cl.Equals == nil {
			problems = append(problems, fmt.Sprintf("claims[%d] has no equals", i))
		}
		out = append(out, cl)
	}
	sort.Strings(problems)
	return out, problems
}

// Declared NATS names: a stream contract declares its subjects (schema
// objects of physicalType subject, and a stream.subjects.subjects claim),
// its consumers (the subject of every consumer.* claim) and their filters
// (consumer.filters claims). Only these names are written from /jsz.
func (c *Contract) StreamNames() (subjects, consumers map[string]bool) {
	subjects, consumers = map[string]bool{}, map[string]bool{}
	for _, o := range c.Schema {
		if o.PhysicalType == "subject" && o.PhysicalName != "" {
			subjects[o.PhysicalName] = true
		}
	}
	cls, _ := c.Claims()
	for _, cl := range cls {
		k := cl.Key()
		if k == "consumer" || strings.HasPrefix(k, "consumer.") {
			if cl.Subject != "" {
				consumers[cl.Subject] = true
			}
		}
		if cl.Measure == "consumer.filters" || cl.Measure == "stream.subjects.subjects" {
			if l, ok := cl.Equals.([]any); ok {
				for _, s := range l {
					if t, ok := s.(string); ok {
						subjects[t] = true
					}
				}
			}
		}
	}
	return subjects, consumers
}

// validateClaims checks every claim against the phrase table: its measure
// names a fact key and one of its slots, its subject is given exactly when
// the fact has a subject slot, and its equals is a value of the slot's kind
// in the grammar Seconds and the word sets define.
func validateClaims(c *Contract) []string {
	cls, probs := c.Claims()
	for i, cl := range cls {
		ph, ok := value.Phrases[value.Key(cl.Key())]
		if !ok {
			probs = append(probs, fmt.Sprintf("claims[%d].measure %q: no fact %q", i, cl.Measure, cl.Key()))
			continue
		}
		var slot *value.Slot
		for j := range ph.Slots {
			if ph.Slots[j].Name == cl.Slot() {
				slot = &ph.Slots[j]
			}
		}
		if slot == nil {
			probs = append(probs, fmt.Sprintf("claims[%d].measure %q: fact %s has no slot %q", i, cl.Measure, cl.Key(), cl.Slot()))
			continue
		}
		if ph.Subject != "" && cl.Subject == "" {
			probs = append(probs, fmt.Sprintf("claims[%d]: fact %s is about one %s: give a subject", i, cl.Key(), ph.Subject))
		}
		if ph.Subject == "" && cl.Subject != "" {
			probs = append(probs, fmt.Sprintf("claims[%d]: fact %s has no subject", i, cl.Key()))
		}
		if why := EqualsFits(*slot, cl.Equals); why != "" {
			probs = append(probs, fmt.Sprintf("claims[%d].equals: %s", i, why))
		}
	}
	sort.Strings(probs)
	return probs
}

// EqualsFits says why a claim's equals is not a value of the slot's kind,
// or "" when it is.
func EqualsFits(s value.Slot, eq any) string {
	switch s.Kind {
	case value.Count, value.Bytes, value.PerDay, value.BytesDay, value.Days, value.Fraction:
		switch x := eq.(type) {
		case int, int64, float64:
			return ""
		case string:
			if s.Kind == value.Bytes {
				if _, ok := ParseBytes(x); ok || strings.EqualFold(strings.TrimSpace(x), "unlimited") {
					return ""
				}
			}
		}
		return fmt.Sprintf("%v is not a number", eq)
	case value.Seconds:
		if x, ok := eq.(string); ok {
			if _, _, ok := Seconds(x); ok {
				return ""
			}
		}
		return fmt.Sprintf("%v is not a duration such as \"168h\", \"7 days\" or \"unlimited\"", eq)
	case value.Word:
		if x, ok := eq.(string); ok && value.InSet(s.Set, x) {
			return ""
		}
		return fmt.Sprintf("%v is not a word of %s", eq, s.Set)
	case value.Name:
		if _, ok := eq.(string); ok {
			return ""
		}
		return fmt.Sprintf("%v is not a name", eq)
	case value.Flag:
		if _, ok := eq.(bool); ok {
			return ""
		}
		return fmt.Sprintf("%v is not true or false", eq)
	case value.List:
		if l, ok := eq.([]any); ok {
			for _, x := range l {
				if _, isStr := x.(string); !isStr {
					return fmt.Sprintf("%v is not a string", x)
				}
			}
			return ""
		}
		return fmt.Sprintf("%v is not a list", eq)
	}
	return "a " + string(s.Kind) + " cannot be claimed: it changes with every collection"
}

// durationUnits are the units a contract may write a duration in: the name
// value.IntervalOf knows it by, and its seconds. A year is 365.25 days and a
// month 30, the lengths PostgreSQL's extract(epoch) gives them.
var durationUnits = map[string]struct {
	unit string
	sec  int64
}{
	"s": {"s", 1}, "sec": {"s", 1}, "second": {"s", 1}, "seconds": {"s", 1},
	"min": {"min", 60}, "minute": {"min", 60}, "minutes": {"min", 60},
	"h": {"h", 3600}, "hour": {"h", 3600}, "hours": {"h", 3600},
	"d": {"d", 86400}, "day": {"d", 86400}, "days": {"d", 86400},
	"w": {"w", 604800}, "week": {"w", 604800}, "weeks": {"w", 604800},
	"mon": {"mon", 2592000}, "month": {"mon", 2592000}, "months": {"mon", 2592000},
	"y": {"y", 31557600}, "year": {"y", 31557600}, "years": {"y", 31557600},
}

var reDuration = regexp.MustCompile(`^(\d{1,15}(?:\.\d{1,15})?) ?([a-z]+)$`)

// duration reads our contracts' grammar: one number and one unit ("168h",
// "7 days", "0.25 d"), or "unlimited".
func duration(s string) (n *big.Rat, unit string, sec int64, unlimited, ok bool) {
	s = strings.ToLower(strings.TrimSpace(s))
	if s == "unlimited" {
		return nil, "", 0, true, true
	}
	m := reDuration.FindStringSubmatch(s)
	if m == nil {
		return nil, "", 0, false, false
	}
	u, known := durationUnits[m[2]]
	n, ok = new(big.Rat).SetString(m[1])
	return n, u.unit, u.sec, false, known && ok
}

// Seconds is a duration in our contracts' grammar in seconds. It is the
// grammar of our own files; a duration read from a source arrives in
// seconds. One a float64 cannot hold is refused.
func Seconds(s string) (sec float64, unlimited bool, ok bool) {
	n, _, per, unlimited, ok := duration(s)
	if !ok || unlimited {
		return 0, unlimited, ok
	}
	sec, ok = value.Keeps(n.Mul(n, new(big.Rat).SetInt64(per)))
	return sec, false, ok
}

// RetentionInterval is the slaProperties retention as PostgreSQL writes the
// interval, to compare with a live policy's; ok is false when the contract
// states none, states it outside the grammar, or states part of a month.
func (c *Contract) RetentionInterval() (text string, unlimited bool, ok bool) {
	r := strings.TrimSpace(c.Retention())
	if r == "" || IsUnknown(r) {
		return "", false, false
	}
	n, unit, _, unlimited, ok := duration(r)
	if !ok || unlimited {
		return "", unlimited, ok
	}
	text, ok = value.IntervalOf(n, unit)
	return text, false, ok
}

var reBytes = regexp.MustCompile(`^(\d{1,18})(Ki|Mi|Gi|Ti|K|M|G|T)?$`)

// ParseBytes reads a byte count in a contract: an integer with an optional
// Kubernetes-style suffix ("512Mi"). One a float64 cannot hold is refused.
func ParseBytes(s string) (float64, bool) {
	m := reBytes.FindStringSubmatch(strings.TrimSpace(s))
	if m == nil {
		return 0, false
	}
	n, ok := new(big.Rat).SetString(m[1])
	if !ok {
		return 0, false
	}
	mult := map[string]int64{"": 1, "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40}[m[2]]
	return value.Keeps(n.Mul(n, new(big.Rat).SetInt64(mult)))
}
