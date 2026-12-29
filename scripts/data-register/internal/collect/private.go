package collect

import (
	"fmt"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Private takes out of s what the tables of personal financial data say of
// the account: how many rows they hold, how many come a day, and when the
// first and the last was written. Of a key-value bucket of such data it takes
// its size too: it grows with what the account does. The repository is public. It returns how
// many values it took out; over a snapshot it has been through, none. The
// collector runs it before it writes, and check on what is committed
// (the operator, 2026-12-22).
func Private(s *snapshot.Snapshot, cs []*contract.Contract) int {
	n := 0
	hide := func(v *value.Value) {
		if v.State != value.Withheld || v.Why != value.Personal {
			*v = value.Hide(v.Kind)
			n++
		}
	}
	for _, k := range cs {
		bucket := PersonalBucket(k)
		if !PersonalTable(k) && !bucket {
			continue
		}
		if bucket {
			for i := range s.Streams {
				st := &s.Streams[i]
				if !value.Is(st.Name, k.Measure().Target).True() {
					continue
				}
				for _, v := range []*value.Value{&st.Messages, &st.Bytes, &st.FirstTime} {
					hide(v)
				}
				for j := range st.Consumers {
					for _, v := range []*value.Value{&st.Consumers[j].Pending, &st.Consumers[j].AckPending, &st.Consumers[j].LastActive} {
						hide(v)
					}
				}
			}
		}
		for _, name := range k.Relations() {
			for i := range s.Relations {
				if r := &s.Relations[i]; value.Is(r.Name, name).True() {
					hide(&r.Rows)
				}
			}
		}
		d := s.Datasets[k.ID]
		if d == nil {
			continue
		}
		for _, v := range []*value.Value{&d.Rows, &d.RowsPerDay, &d.BytesPerDay, &d.Oldest, &d.Newest, &d.LastSuccess} {
			hide(v)
		}
		if bucket {
			hide(&d.Bytes)
		}
		for _, f := range d.Facts {
			if policyFacts[f.Key] {
				continue
			}
			for slot, v := range f.Args {
				if v.Kind == value.Time || value.Numeric(v.Kind) && v.Kind != value.Flag {
					hide(&v)
					f.Args[slot] = v
				}
			}
		}
	}
	return n
}

// policyFacts say how the database keeps a table, not what is in it. Of any
// other fact only its flags and names stay.
var policyFacts = map[value.Key]bool{"job": true, "job.setting": true}

// PersonalTable reports a contract of database objects that hold personal
// financial data.
func PersonalTable(k *contract.Contract) bool {
	return SQLKinds[k.Measure().Kind] && personal(k)
}

// PersonalBucket reports a contract of a NATS key-value bucket that holds
// personal financial data. A stream that carries it among public market data
// is not one: its counts say nothing of the account.
func PersonalBucket(k *contract.Contract) bool {
	m := k.Measure()
	return m.Kind == "nats-stream" && strings.HasPrefix(m.Target, "KV_") && personal(k)
}

func personal(k *contract.Contract) bool {
	v, _ := k.Label("sensitivity")
	return strings.Contains(fmt.Sprint(v), "personal financial")
}
