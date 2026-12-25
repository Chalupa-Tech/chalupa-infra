package collect

import (
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/snapshot"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// A key-value bucket of personal financial data is listed without its counts,
// its size or a time; a stream that carries such data among public data, and a
// bucket of anything else, keep theirs.
func TestPersonalBucketsAreNotCounted(t *testing.T) {
	mk := func(id, target, sensitivity string) *contract.Contract {
		return &contract.Contract{ID: id, Custom: []contract.Prop{
			{Property: "sensitivity", Value: sensitivity},
			{Property: "measure", Value: map[string]any{"kind": "nats-stream", "target": target}},
		}}
	}
	cs := []*contract.Contract{mk("a", "KV_A", "personal financial"), mk("b", "KV_B", "operational"), mk("m", "M", "personal financial")}
	s := &snapshot.Snapshot{Datasets: map[string]*snapshot.Dataset{}}
	num := func(k value.Kind) value.Value { return value.Unread(k, value.ReadFailed) }
	for _, k := range cs {
		name := k.Measure().Target
		if name == "" {
			t.Fatal("the contract has no measure target")
		}
		s.Datasets[k.ID] = snapshot.NewDataset("x")
		s.Streams = append(s.Streams, snapshot.Stream{
			Name:     value.Value{State: value.Measured, Kind: value.Name, Text: name},
			Messages: num(value.Count), Bytes: num(value.Bytes), FirstTime: num(value.Time),
			Consumers: []snapshot.Consumer{{Pending: num(value.Count), AckPending: num(value.Count), LastActive: num(value.Time)}},
		})
	}
	if Private(s, cs) == 0 {
		t.Fatal("nothing was taken out")
	}
	for i, k := range cs {
		st, d := s.Streams[i], s.Datasets[k.ID]
		for what, v := range map[string]value.Value{
			"messages": st.Messages, "bytes": st.Bytes, "first time": st.FirstTime,
			"pending": st.Consumers[0].Pending, "ack pending": st.Consumers[0].AckPending, "last active": st.Consumers[0].LastActive,
			"dataset rows": d.Rows, "dataset bytes": d.Bytes, "dataset bytes a day": d.BytesPerDay, "dataset oldest": d.Oldest, "dataset newest": d.Newest,
		} {
			if hidden := v.State == value.Withheld && v.Why == value.Personal; hidden != (k.ID == "a") {
				t.Errorf("%s %s: hidden = %v", k.Measure().Target, what, hidden)
			}
		}
	}
	if Private(s, cs) != 0 {
		t.Error("a snapshot that was through it is changed again")
	}
}
