package source

import (
	"fmt"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

func job(ns, name, uid string, extra string) string {
	return fmt.Sprintf(`{"apiVersion":"batch/v1","kind":"Job","metadata":{"namespace":%q,"name":%q,"uid":%q%s}}`, ns, name, uid, extra)
}

func list(items ...string) string {
	return `{"apiVersion":"v1","kind":"List","metadata":{"resourceVersion":""},"items":[` + strings.Join(items, ",") + `]}`
}

// A read whose objects are not the ones asked for is no answer (P1):
// findings e4#28 (another kind), e4#29 (one uid twice), e4#4, e4#6, e4#9
// (another namespace, empty uid), and duplicates of one name.
func TestKubeIdentity(t *testing.T) {
	ok := job("ns1", "a", "u1", "")
	cases := []struct {
		name, body string
		want       ProblemKind // "" for no problem
	}{
		{"whole", list(ok, job("ns1", "b", "u2", "")), ""},
		{"another kind", list(strings.Replace(ok, `"Job"`, `"CronJob"`, 1)), Shape},
		{"empty uid", list(job("ns1", "a", "", "")), Shape},
		{"no uid", list(`{"apiVersion":"batch/v1","kind":"Job","metadata":{"namespace":"ns1","name":"a"}}`), Shape},
		{"another namespace", list(job("ns2", "a", "u1", "")), Shape},
		{"one uid twice", list(ok, job("ns1", "b", "u1", "")), Ambiguous},
		{"one name twice", list(ok, job("ns1", "a", "u2", "")), Ambiguous},
		// Codex review 345 #6: a list is one whole list of the kind and
		// API group asked for
		{"a JobList", `{"apiVersion":"batch/v1","kind":"JobList","metadata":{},"items":[` + ok + `]}`, ""},
		{"another group's kind", list(strings.Replace(ok, `"batch/v1"`, `"example.com/v1"`, 1)), Shape},
		{"the core group's kind", list(strings.Replace(ok, `"batch/v1"`, `"v1"`, 1)), Shape},
		{"no apiVersion", list(strings.Replace(ok, `"apiVersion":"batch/v1",`, ``, 1)), Shape},
		{"no envelope", `{"items":[` + ok + `]}`, Partial},
		{"another list kind", `{"apiVersion":"batch/v1","kind":"CronJobList","metadata":{},"items":[` + ok + `]}`, Partial},
		{"a List of another version", `{"apiVersion":"v2","kind":"List","metadata":{},"items":[` + ok + `]}`, Partial},
		{"a JobList of another group", `{"apiVersion":"apps/v1","kind":"JobList","metadata":{},"items":[` + ok + `]}`, Partial},
		{"a continue token", `{"apiVersion":"v1","kind":"List","metadata":{"continue":"abc"},"items":[` + ok + `]}`, Partial},
		{"a remaining count", `{"apiVersion":"v1","kind":"List","metadata":{"remainingItemCount":3},"items":[` + ok + `]}`, Partial},
		{"an empty continue token", `{"apiVersion":"v1","kind":"List","metadata":{"continue":""},"items":[` + ok + `]}`, ""},
	}
	for _, c := range cases {
		f := &Fetcher{R: on(&fakeRunner{body: []byte(c.body)})}
		d, p := f.Kube("kube:jobs", Jobs, "ns1")
		switch {
		case c.want == "" && (p != nil || d == nil):
			t.Errorf("%s: %v", c.name, p)
		case c.want != "" && (p == nil || p.Kind != c.want || d != nil):
			t.Errorf("%s: got %v, want %s", c.name, p, c.want)
		}
	}
}

func TestKubeGetIdentity(t *testing.T) {
	for body, want := range map[string]bool{
		job("ns1", "a", "u1", ""):                                   true,
		job("ns1", "b", "u1", ""):                                   false, // another object
		job("ns2", "a", "u1", ""):                                   false, // another namespace
		strings.Replace(job("ns1", "a", "u1", ""), "Job", "Pod", 1): false, // another kind
	} {
		f := &Fetcher{R: on(&fakeRunner{body: []byte(body)})}
		_, p := f.KubeGet("kube:job", Jobs, "ns1", "a")
		if (p == nil) != want {
			t.Errorf("%s: problem %v, want ok %v", body, p, want)
		}
	}
}

// A selector read must return only objects the selector matches (e4#6).
func TestKubeSelectChecksLabels(t *testing.T) {
	sel := map[string]string{"role": "primary"}
	good := job("ns1", "a", "u1", `,"labels":{"role":"primary"}`)
	bad := job("ns1", "a", "u1", `,"labels":{"role":"replica"}`)
	for body, want := range map[string]bool{list(good): true, list(bad): false} {
		f := &Fetcher{R: on(&fakeRunner{body: []byte(body)})}
		if _, p := f.KubeSelect("kube:sel", Jobs, "ns1", sel); (p == nil) != want {
			t.Errorf("%s: %v", body, p)
		}
	}
}

// A lookup finds exactly one, or says why not (P3): e4#56, e4#23.
func TestIndex(t *testing.T) {
	d := mustDecode(t, `[{"k":"a"},{"k":"b"},{"k":"b"}]`)
	x := IndexBy(d.Elems(), true, ByField("k"))
	if _, l := x.Get("a"); l != value.Found {
		t.Errorf("a: %v", l)
	}
	if _, l := x.Get("b"); l != value.Ambiguous {
		t.Errorf("b twice: %v", l)
	}
	if _, l := x.Get("c"); l != value.Absent {
		t.Errorf("c: %v", l)
	}
	// an item whose key is unreadable may be the one looked for
	d2 := mustDecode(t, `[{"k":"a"},{"k":7}]`)
	x2 := IndexBy(d2.Elems(), true, ByField("k"))
	if _, l := x2.Get("c"); l != value.Incomplete {
		t.Errorf("c beside an unreadable key: %v", l)
	}
	// Codex review 345 #5: and so may a second copy of a key found once
	if _, l := x2.Get("a"); l != value.Incomplete {
		t.Errorf("a beside an unreadable key: %v", l)
	}
	if _, l := IndexBy(d.Elems(), false, ByField("k")).Get("a"); l != value.Incomplete {
		t.Errorf("a in a list read in part: %v", l)
	}
}

// Conditions are three-valued, a repeated type is a conflict, a stale one
// is not read (P4): e2#54, e4#67.
func TestCondition(t *testing.T) {
	obj := func(conds string) *Doc {
		return mustDecode(t, `{"metadata":{"generation":4},"status":{"conditions":[`+conds+`]}}`)
	}
	cases := []struct {
		name, conds string
		want        string
	}{
		{"true", `{"type":"Ready","status":"True"}`, "true"},
		{"false", `{"type":"Ready","status":"False"}`, "false"},
		{"unknown", `{"type":"Ready","status":"Unknown"}`, string(value.Indeterminate)},
		{"absent", `{"type":"Other","status":"True"}`, string(value.Indeterminate)},
		{"twice, disagreeing", `{"type":"Ready","status":"True"},{"type":"Ready","status":"False"}`, string(value.Conflict)},
		{"twice, agreeing", `{"type":"Ready","status":"True"},{"type":"Ready","status":"True"}`, string(value.Conflict)},
		{"stale", `{"type":"Ready","status":"True","observedGeneration":3}`, string(value.Stale)},
		{"current", `{"type":"Ready","status":"True","observedGeneration":4}`, "true"},
		{"a word outside the three", `{"type":"Ready","status":"Yes"}`, string(value.Missing)},
	}
	for _, c := range cases {
		v := obj(c.conds).Condition("status.conditions", "Ready")
		got := string(v.Why)
		if v.Known() {
			got = map[bool]string{true: "true", false: "false"}[v.True()]
		}
		if got != c.want {
			t.Errorf("%s: got %s (%v), want %s", c.name, got, v, c.want)
		}
	}
}

func TestEnum(t *testing.T) {
	d := mustDecode(t, `{"a":"RW","b":"XX"}`)
	if v := d.Enum("a", "longhorn.mode"); !v.Known() {
		t.Errorf("RW: %v", v)
	}
	if v := d.Enum("b", "longhorn.mode"); v.State != value.NotRead || v.Why != value.Unrecognised {
		t.Errorf("XX: %v", v)
	}
	if !d.OK() {
		t.Errorf("an unknown word is a well-formed answer: %v", d.Detail())
	}
}

// Ownership needs the controller reference's kind, name and uid to be the
// owner's own, in one namespace (P2): e4#15, e4#50, e4#73.
func TestControlledBy(t *testing.T) {
	owner := mustDecode(t, `{"apiVersion":"batch/v1","kind":"CronJob","metadata":{"namespace":"ns1","name":"backup","uid":"cj1"}}`)
	child := func(ns, refs string) *Doc {
		return mustDecode(t, `{"apiVersion":"batch/v1","kind":"Job","metadata":{"namespace":"`+ns+`","name":"j","uid":"j1","ownerReferences":[`+refs+`]}}`)
	}
	ref := func(kind, name, uid string, ctl bool) string {
		return fmt.Sprintf(`{"kind":%q,"name":%q,"uid":%q,"controller":%v}`, kind, name, uid, ctl)
	}
	cases := []struct {
		name string
		d    *Doc
		want string
	}{
		{"owned", child("ns1", ref("CronJob", "backup", "cj1", true)), "true"},
		{"another owner", child("ns1", ref("CronJob", "other", "cj2", true)), "false"},
		{"not a controller", child("ns1", ref("CronJob", "backup", "cj1", false)), "false"},
		{"the uid with another name", child("ns1", ref("CronJob", "renamed", "cj1", true)), string(value.Conflict)},
		{"the uid from another namespace", child("ns2", ref("CronJob", "backup", "cj1", true)), string(value.Conflict)},
		{"two controllers", child("ns1", ref("CronJob", "backup", "cj1", true)+","+ref("CronJob", "x", "cj9", true)), string(value.Conflict)},
		{"a controller without a uid", child("ns1", ref("CronJob", "backup", "", true)), string(value.Partial)},
	}
	for _, c := range cases {
		v := ControlledBy(c.d, owner)
		got := string(v.Why)
		if v.Known() {
			got = map[bool]string{true: "true", false: "false"}[v.True()]
		}
		if got != c.want {
			t.Errorf("%s: got %s (%v), want %s", c.name, got, v, c.want)
		}
	}
}

// A claim's volume is the one its volumeName names and whose claimRef
// points back at it (P2): e4#3, e4#8.
func TestBoundPV(t *testing.T) {
	pvc := mustDecode(t, `{"apiVersion":"v1","kind":"PersistentVolumeClaim","metadata":{"namespace":"ns1","name":"data","uid":"c2"},"spec":{"volumeName":"pv-new"}}`)
	pvs := func(ref string) *Index {
		d := mustDecode(t, `[{"metadata":{"name":"pv-new"},"spec":{"claimRef":`+ref+`}},{"metadata":{"name":"pv-old"},"spec":{"claimRef":{"namespace":"ns1","name":"data","uid":"c1"}}}]`)
		return IndexBy(d.Elems(), true, ByName)
	}
	if pv, l := BoundPV(pvc, pvs(`{"namespace":"ns1","name":"data","uid":"c2"}`)); l != value.Found {
		t.Errorf("bound: %v", l)
	} else if n, _ := pv.str("metadata.name"); n != "pv-new" {
		t.Errorf("bound to %s", n)
	}
	// the volume names the claim by name, but an earlier claim's uid
	if _, l := BoundPV(pvc, pvs(`{"namespace":"ns1","name":"data","uid":"c1"}`)); l != value.Ambiguous {
		t.Errorf("predecessor's volume: %v", l)
	}
	unbound := mustDecode(t, `{"apiVersion":"v1","kind":"PersistentVolumeClaim","metadata":{"namespace":"ns1","name":"data","uid":"c2"},"spec":{}}`)
	if _, l := BoundPV(unbound, pvs(`{}`)); l != value.Absent {
		t.Errorf("unbound: %v", l)
	}
}

// An optional field that is present in the wrong shape is not absent: the
// accessor answers "not read", never the absent default (finding e4#40).
func TestOptionalWrongShapeIsNotAbsent(t *testing.T) {
	d := mustDecode(t, `{"status":[]}`)
	if v := d.OptTime("status.lastSuccessfulTime"); v.State != value.NotRead {
		t.Errorf("OptTime under an array: %v", v)
	}
	if _, ok := d.optBool("status.suspend"); ok {
		t.Error("OptBool under an array answered")
	}
	if _, ok := d.optStr("status.x"); ok {
		t.Error("OptStr under an array answered")
	}
	if _, ok := d.optInt("status.n", 0); ok {
		t.Error("OptInt under an array answered")
	}
	if v := d.OptNum("status.n", value.Count, value.Of(value.Count, 0)); v.State != value.NotRead {
		t.Errorf("OptNum under an array: %v", v)
	}
	if d.OK() {
		t.Error("the wrong shape is a problem")
	}
	// truly absent is still the default
	e := mustDecode(t, `{"status":{}}`)
	if v := e.OptTime("status.lastSuccessfulTime"); v.State != value.NotApplicable || !e.OK() {
		t.Errorf("absent: %v", v)
	}
}

// Integers come from the number's own text (finding e2#65).
func TestIntExact(t *testing.T) {
	d := mustDecode(t, `{"a":9007199254740993,"b":9072000000000000,"c":1.5,"d":1e3}`)
	if n, ok := d.integer("a"); !ok || n != 9007199254740993 {
		t.Errorf("2^53+1: %d %v", n, ok)
	}
	if n, ok := d.integer("b"); !ok || n != 9072000000000000 {
		t.Errorf("105 days in ns: %d %v", n, ok)
	}
	if _, ok := d.integer("c"); ok {
		t.Error("1.5 read as an integer")
	}
	if _, ok := d.integer("d"); ok {
		t.Error("1e3 read as an integer")
	}
}

// A NATS answer must prove it is the configured server's (P1): another
// server's body on this endpoint (e4#2), an empty server_id (e4#30), two
// servers with one id, another account (e4#34).
func TestNATSIdentity(t *testing.T) {
	jsz := func(id, acc string) string {
		return `{"server_id":"` + id + `","accounts":1,"streams":0,"account_details":[{"name":"` + acc + `","stream_detail":[]}]}`
	}
	varz := func(name, id string) string { return `{"server_name":"` + name + `","server_id":"` + id + `"}` }
	run := func(f *Fetcher, server, v, j string) *Problem {
		f.R = on(&fakeRunner{byArg: map[string][]byte{"/varz": []byte(v), "/jsz": []byte(j)}})
		_, p := f.NATS("jsz", Monitor{Namespace: "nats", Pod: server, Container: "nats", Port: 8222}, server, "$G")
		return p
	}
	cases := []struct {
		name, server, varz, jsz string
		want                    ProblemKind
	}{
		{"its own", "nats-0", varz("nats-0", "A"), jsz("A", "$G"), ""},
		{"another server answered", "nats-0", varz("nats-1", "B"), jsz("B", "$G"), Mismatch},
		{"jsz from another server than varz", "nats-0", varz("nats-0", "A"), jsz("B", "$G"), Mismatch},
		{"empty id", "nats-0", varz("nats-0", ""), jsz("", "$G"), Shape},
		{"another account", "nats-0", varz("nats-0", "A"), jsz("A", "OTHER"), Mismatch},
	}
	for _, c := range cases {
		p := run(&Fetcher{}, c.server, c.varz, c.jsz)
		if (c.want == "" && p != nil) || (c.want != "" && (p == nil || p.Kind != c.want)) {
			t.Errorf("%s: %v, want %q", c.name, p, c.want)
		}
	}
	f := &Fetcher{}
	if p := run(f, "nats-0", varz("nats-0", "A"), jsz("A", "$G")); p != nil {
		t.Fatal(p)
	}
	if p := run(f, "nats-1", varz("nats-1", "A"), jsz("A", "$G")); p == nil || p.Kind != Ambiguous {
		t.Errorf("two servers with one id: %v", p)
	}
}

// Everything read from a follower's document is provisional (P6): e2#24,
// e4#36.
func TestProvisionalDoc(t *testing.T) {
	d := mustDecode(t, `{"state":{"messages":5,"first_ts":"2026-12-01T00:00:00Z"},"config":{"discard":"old"},"paused":false,"c":[{"type":"Ready","status":"True"}]}`).Provisional()
	for name, v := range map[string]value.Value{
		"count": d.Num("state.messages", value.Count),
		"time":  d.Time("state.first_ts"),
		"word":  d.Word("config.discard", "stream.discard"),
		"enum":  d.Enum("config.discard", "stream.discard"),
		"child": d.At("state").Num("messages", value.Count),
		"cond":  d.Condition("c", "Ready"),
	} {
		if v.State != value.Provisional {
			t.Errorf("%s from a follower is %s", name, v.State)
		}
	}
}

// Codex review 345 #10: a count or size is read from the number's own
// text, so a fraction below float64's precision, an exponent, or an
// integer past the exact ones is malformed, not rounded into a count.
func TestCountsReadExactly(t *testing.T) {
	d := mustDecode(t, `{"ok":42,"max":9007199254740991,"tiny":5.0000000000000001,"frac":5.0,"exp":5e0,"big":9007199254740993,"two53":9007199254740992,"neg":-1,"s":"5"}`)
	if v := d.num0("ok", value.Count); v.State != value.Measured || v.F() != 42 {
		t.Errorf("42: %v", v)
	}
	if v := d.num0("max", value.Bytes); v.State != value.Measured || v.F() != 9007199254740991 {
		t.Errorf("2^53-1: %v", v)
	}
	for _, path := range []string{"tiny", "frac", "exp", "big", "two53", "neg", "s"} {
		for _, k := range []value.Kind{value.Count, value.Bytes} {
			if v := d.num0(path, k); v.Known() {
				t.Errorf("%s as %s: read as %v", path, k, v)
			}
		}
	}
	if d.OK() {
		t.Error("malformed counts left the document whole")
	}
	// a duration is not a count: its fraction is its own
	if v := mustDecode(t, `{"x":1.5}`).num0("x", value.Seconds); v.F() != 1.5 {
		t.Errorf("1.5 s: %v", v)
	}
	if v := value.Of(value.Count, 1<<53); v.Known() {
		t.Errorf("2^53, which 2^53+1 rounds to, measured: %v", v)
	}
}

// Codex review 369 #7: the evaluation time is compared with the one asked
// from the number's text, so an answer 100 ns away is not the instant.
func TestEvaluationTimeExact(t *testing.T) {
	at := func(ts string) *Problem {
		f := &Fetcher{R: on(&fakeRunner{body: []byte(`{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[` + ts + `,"1"]}]}}`)}), At: 1764000000}
		_, p := f.PromQL("q", "/base", "up")
		return p
	}
	for _, ts := range []string{"1764000000", "1764000000.000"} {
		if p := at(ts); p != nil {
			t.Errorf("%s: the instant asked refused: %v", ts, p)
		}
	}
	for _, ts := range []string{"1764000000.0000001", "1763999999.9999999", "1764000001"} {
		if p := at(ts); p == nil {
			t.Errorf("%s: read as the instant asked", ts)
		}
	}
}
