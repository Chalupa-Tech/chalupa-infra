package contract

import (
	"fmt"
	"sort"
	"strings"
)

// Claim is one checkable statement a contract makes: that what the
// collector measures as Measure (a fact key and slot, "stream.config.maxAge",
// or a dataset column, "dataset.rows") equals Equals. Subject picks one fact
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
			problems = append(problems, fmt.Sprintf("claims[%d].measure must be fact-key.slot or dataset.column", i))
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
