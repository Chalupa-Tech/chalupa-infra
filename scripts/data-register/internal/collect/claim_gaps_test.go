package collect

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// editStream edits one stream's entry in every server's /jsz.
func editStream(name string, f func(sd map[string]any)) *world { return editStreamOn(nil, name, f) }

// editStreamOn edits it in the /jsz of the named servers (every server when none is named).
func editStreamOn(servers []string, name string, f func(sd map[string]any)) *world {
	return &world{edit: func(route string, b []byte) ([]byte, error) {
		if !strings.HasPrefix(route, "jsz ") {
			return b, nil
		}
		if len(servers) > 0 && !slices.Contains(servers, strings.TrimPrefix(route, "jsz ")) {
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

// /jsz lists the consumers a server holds, and a consumer can live on some
// of a stream's servers only: the leader's list is the stream's whole list
// only when every copy of the stream agrees with it (R13).
func TestConsumerListNeedsEveryCopy(t *testing.T) {
	extra := func(name string) func(sd map[string]any) {
		return func(sd map[string]any) {
			sd["consumer_detail"] = append(sd["consumer_detail"].([]any), jszConsumer("EVENTS", name, "nats-1", []string{"events.>"}, 0))
			sd["state"].(map[string]any)["consumer_count"] = json.Number("2")
		}
	}
	for name, w := range map[string]*world{
		// a durable only a follower holds (EVENTS' leader is nats-0)
		"a consumer only a follower lists": editStreamOn([]string{"nats-1"}, "EVENTS", extra("only-on-nats-1")),
		// the same number of consumers, another one
		"a follower lists another consumer": editStreamOn([]string{"nats-2"}, "EVENTS", func(sd map[string]any) {
			sd["consumer_detail"] = arr{jszConsumer("EVENTS", "someone-else", "nats-1", []string{"events.>"}, 0)}
		}),
		// a follower whose own count and list disagree
		"a follower's list is short": editStreamOn([]string{"nats-2"}, "EVENTS", func(sd map[string]any) { delete(sd, "consumer_detail") }),
	} {
		if v := consumerCountFact(t, w, "nats.events"); v.Known() {
			t.Errorf("%s: read as a whole list of %v", name, v)
		}
	}
	// every copy agrees: the list is the stream's
	if v := consumerCountFact(t, &world{}, "nats.events"); !v.Known() {
		t.Errorf("copies that agree: %v", v)
	}
}

// The copies must be the stream's roster, and a limit is the stream's only
// when every copy was read.
func TestRosterGatesConsumersAndLimits(t *testing.T) {
	// the leader lists no follower: the roster is not the copies'
	noRoster := editStreamOn([]string{"nats-0"}, "EVENTS", func(sd map[string]any) { delete(sd["cluster"].(map[string]any), "replicas") })
	if v := consumerCountFact(t, noRoster, "nats.events"); v.Known() {
		t.Errorf("a leader with no roster: read as a whole list of %v", v)
	}
	// only one of three servers lists the stream: a lone copy
	lone := &world{edit: func(route string, b []byte) ([]byte, error) {
		if route != "jsz nats-1" && route != "jsz nats-2" {
			return b, nil
		}
		v, _ := decodeAny(b)
		for _, a := range v.(map[string]any)["account_details"].([]any) {
			m := a.(map[string]any)
			var keep []any
			for _, sd := range m["stream_detail"].([]any) {
				if sd.(map[string]any)["name"] != "SCHWAB_TOKENS" { // EVENTS stays on all three
					keep = append(keep, sd)
				}
			}
			m["stream_detail"] = keep
			v.(map[string]any)["streams"] = len(keep)
		}
		return json.Marshal(v)
	}}
	st, _ := run(t, lone).Stream("SCHWAB_TOKENS")
	if st != nil && (st.MaxBytes.Known() || st.MaxAge.Known() || st.ConsumersListed.Known()) {
		t.Errorf("a lone copy decided a limit or the consumer list: %v %v %v", st.MaxAge, st.MaxBytes, st.ConsumersListed)
	}
}
