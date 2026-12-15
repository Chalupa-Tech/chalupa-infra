package collect

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// editStream edits one stream's entry in every server's /jsz.
func editStream(name string, f func(sd map[string]any)) *world {
	return &world{edit: func(route string, b []byte) ([]byte, error) {
		if !strings.HasPrefix(route, "jsz ") {
			return b, nil
		}
		v, _ := decodeAny(b)
		for _, a := range v.(map[string]any)["account_details"].([]any) {
			for _, sd := range a.(map[string]any)["stream_detail"].([]any) {
				if m := sd.(map[string]any); m["name"] == name {
					f(m)
				}
			}
		}
		return json.Marshal(v)
	}}
}

func consumerCountFact(t *testing.T, w *world, selector string) value.Value {
	t.Helper()
	fs := factsOf(run(t, w).Datasets[selector], "stream.consumers")
	if len(fs) != 1 {
		t.Fatalf("%s: %d stream.consumers facts, want 1", selector, len(fs))
	}
	return fs[0].Args["count"]
}

// A stream's consumer list is known whole only when the stream's own count
// of consumers equals the distinct consumers listed on the leader's copy.
func TestConsumerListReadWhole(t *testing.T) {
	if v := consumerCountFact(t, &world{}, "nats.events"); !v.Known() || v.F() != 1 {
		t.Errorf("EVENTS lists one consumer: %v", v)
	}
	if v := consumerCountFact(t, &world{}, "nats.market"); !v.Known() || v.F() != 2 {
		t.Errorf("SCHWAB_MARKET lists two consumers: %v", v)
	}
	// the count and the list agree at none: the stream has no consumers, so
	// the list is whole (NATS leaves consumer_detail out of such a stream)
	none := editStream("EVENTS", func(sd map[string]any) {
		delete(sd, "consumer_detail")
		sd["state"].(map[string]any)["consumer_count"] = json.Number("0")
	})
	if v := consumerCountFact(t, none, "nats.events"); !v.Known() || v.F() != 0 {
		t.Errorf("a stream with no consumers: %v", v)
	}
	// the list is missing (or cut) while the stream counts consumers: it is
	// not the whole list, and says nothing about which consumers exist
	for name, w := range map[string]*world{
		"list absent": editStream("EVENTS", func(sd map[string]any) { delete(sd, "consumer_detail") }),
		"list short": editStream("SCHWAB_MARKET", func(sd map[string]any) {
			sd["consumer_detail"] = sd["consumer_detail"].([]any)[:1]
		}),
		"list longer than the count": editStream("EVENTS", func(sd map[string]any) {
			sd["state"].(map[string]any)["consumer_count"] = json.Number("0")
		}),
		"count not reported": editStream("EVENTS", func(sd map[string]any) { delete(sd["state"].(map[string]any), "consumer_count") }),
		"a consumer listed twice": editStream("EVENTS", func(sd map[string]any) {
			l := sd["consumer_detail"].([]any)
			sd["consumer_detail"] = append(l, l[0])
			sd["state"].(map[string]any)["consumer_count"] = json.Number("2")
		}),
	} {
		sel := "nats.events"
		if strings.Contains(name, "short") {
			sel = "nats.market"
		}
		if v := consumerCountFact(t, w, sel); v.Known() {
			t.Errorf("%s: read as a whole list of %v", name, v)
		}
	}
}

// A copy that is not the leader's does not give the stream's consumer list.
func TestConsumerListFromFollowerIsUnread(t *testing.T) {
	// no server names itself EVENTS' leader
	w := editStream("EVENTS", func(sd map[string]any) {
		sd["cluster"] = map[string]any{"leader": "nats-9"}
	})
	if v := consumerCountFact(t, w, "nats.events"); v.Known() {
		t.Errorf("a stream with no leader's report: %v", v)
	}
}

// max_bytes is a fact of the stream; none (-1 or 0) is a known value, not a
// missing one, and a finite cap shows as before.
func TestStreamMaxBytesFact(t *testing.T) {
	s := run(t, &world{})
	cfg := func(sel string) map[string]value.Value {
		fs := factsOf(s.Datasets[sel], "stream.config")
		if len(fs) != 1 {
			t.Fatalf("%s: %d stream.config facts", sel, len(fs))
		}
		return fs[0].Args
	}
	if v := cfg("nats.events")["maxBytes"]; !v.Known() || v.F() != 134217728 {
		t.Errorf("EVENTS max bytes: %v", v)
	}
	if v := cfg("nats.events")["maxAge"]; !v.Known() || v.F() != 168*3600 || value.Format(v) != "7 days" {
		t.Errorf("a finite age is shown as before: %v (%s)", v, value.Format(v))
	}
	// SCHWAB_TOKENS has max_bytes -1
	if v := cfg("nats.tokens")["maxBytes"]; v.State != value.NotApplicable || v.Why != value.Unlimited || value.Format(v) != "unlimited" {
		t.Errorf("no byte cap: %+v (%s)", v, value.Format(v))
	}
	// an age of 0 is no age limit, and a limit read as 0 is not a number
	w := editStream("EVENTS", func(sd map[string]any) { sd["config"].(map[string]any)["max_age"] = json.Number("0") })
	fs := factsOf(run(t, w).Datasets["nats.events"], "stream.config")
	if v := fs[0].Args["maxAge"]; v.State != value.NotApplicable || v.Why != value.Unlimited || v.Known() || value.Format(v) != "unlimited" {
		t.Errorf("no age limit: %+v (%s)", v, value.Format(v))
	}
}
