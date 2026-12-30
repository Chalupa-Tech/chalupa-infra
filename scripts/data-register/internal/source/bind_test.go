package source

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

func docOf(t *testing.T, f *Fetcher, body string) *Doc {
	t.Helper()
	d, p := f.decode("x", []byte(body))
	if p != nil {
		t.Fatal(p)
	}
	return d
}

// Phase 1ma, ranking: a stream list is whole only against the server's own
// totals.
func TestStreamsWhole(t *testing.T) {
	for _, c := range []struct {
		accounts, total, listed string
		want                    bool
	}{
		{"1", "2", `[{"name":"a"},{"name":"b"}]`, true},
		{"1", "3", `[{"name":"a"},{"name":"b"}]`, false},
		{"1", "0", "", true},
		{"1", "1", "", false},
		{"2", "3", `[{"name":"a"}]`, false}, // the other account is not described
		{"2", "1", `[{"name":"a"}]`, false},
		{"1", "2", `[{"name":"a"},{"name":"a"}]`, false},
		{"2", "0", `[{"name":"a"}]`, false},
		{"2", "3", "", false},
		{"2", "0", "", false},
	} {
		det := ""
		if c.listed != "" {
			det = `,"stream_detail":` + c.listed
		}
		d := docOf(t, &Fetcher{}, fmt.Sprintf(`{"accounts":%s,"streams":%s,"account_details":[{"name":"$G"%s}]}`, c.accounts, c.total, det))
		if got := streamsWhole(d); got != c.want {
			t.Errorf("%+v: %v", c, got)
		}
	}
	// several accounts, and their lists add up to the server's total or not
	for total, want := range map[string]bool{"3": true, "4": false} {
		d := docOf(t, &Fetcher{}, `{"accounts":2,"streams":`+total+`,"account_details":[{"name":"$G","stream_detail":[{"name":"a"},{"name":"b"}]},{"name":"X","stream_detail":[{"name":"a"}]}]}`)
		if got := streamsWhole(d); got != want {
			t.Errorf("two accounts, 3 streams listed of %s: %v", total, got)
		}
	}
	d := docOf(t, &Fetcher{}, `{"account_details":[{"name":"$G"}]}`)
	if streamsWhole(d) {
		t.Error("no totals: whole")
	}
}

// Phase 1ma, numeric: a number is what its text says, or it is not read.
func TestNumbersKeepTheirText(t *testing.T) {
	for text, want := range map[string]bool{"0.1": true, "604800.5": true, "300.000000": true, "604800.50000000000000001": false} {
		d := docOf(t, &Fetcher{}, `{"x":`+text+`}`)
		if v := d.Num("x", value.Seconds); v.Known() != want {
			t.Errorf("%s: %v", text, v)
		}
	}
	for text, want := range map[string]string{"604800000000000": "604800", "1500000000": "1.5", "0": "", "-1": "", "9007199254740993": "9007199.254740993", "9223372036854775807": ""} {
		v := docOf(t, &Fetcher{}, `{"x":`+text+`}`).Cap("x", value.Seconds, 1e9)
		b, _ := json.Marshal(v.F())
		if want != "" && string(b) != want || want == "" && v.Known() {
			t.Errorf("max_age %s ns: %v, want %q", text, v, want)
		}
	}
	if v := docOf(t, &Fetcher{}, `{"x":9007199254740993}`).Cap("x", value.Bytes, 1); v.Known() {
		t.Errorf("a byte cap the float rounds: %v", v)
	}
	for text, want := range map[string]bool{"0": true, "874366": true, "-1": false, "x": false, "5.5": false, "": false} {
		if v := docOf(t, &Fetcher{}, `{"x":"`+text+`"}`).NumText("x", value.Count); v.Known() != want {
			t.Errorf("the count %q: %v", text, v)
		}
	}
	d := docOf(t, &Fetcher{}, `{"x":"9007199254740993"}`)
	if v := d.NumText("x", value.Count); v.Known() || d.OK() {
		t.Errorf("a count the float rounds: %v, and the document reads well: %v", v, d.OK())
	}
}

// A generic ephemeral volume's claim is the pod's own, named after both.
func TestClaimsOfAPod(t *testing.T) {
	d := docOf(t, &Fetcher{}, `{"metadata":{"namespace":"n","name":"p"},"spec":{"volumes":[{"name":"a","persistentVolumeClaim":{"claimName":"c"}},{"name":"b","ephemeral":{}},{"name":"e","emptyDir":{}}]}}`)
	if got, own, ok := Claims(d); !ok || fmt.Sprint(got, own) != "[n/c] [n/p-b]" {
		t.Errorf("%v %v %v", got, own, ok)
	}
}

// VictoriaMetrics answers a query for the last 30 seconds as of an earlier
// instant and writes the asked one on it.
func TestEvaluatedOutsideTheLatencyWindow(t *testing.T) {
	now := time.Date(2026, 12, 5, 12, 0, 0, 5, time.UTC)
	if d := now.Sub(EvalAt(now)); d <= 30*time.Second || d > 2*time.Minute {
		t.Errorf("metrics are evaluated %v behind the clock", d)
	}
	f := &Fetcher{R: on(&fakeRunner{}), At: EvalAt(now).Unix()}
	f.PromQL("x", "/b", "up")
	if q := strings.Join(f.Calls[0].Args, " "); !strings.Contains(q, "nocache=1&") || !strings.Contains(q, "&time=1796471940") {
		t.Error(q)
	}
}

// A stream listed with no name is one not read, also when the named ones
// add up to the server's total.
func TestStreamWithNoName(t *testing.T) {
	for want, detail := range map[bool]string{true: `{"name":"A"}`, false: `{"name":"A"},{"name":""}`} {
		d := docOf(t, &Fetcher{}, `{"streams":1,"accounts":1,"account_details":[{"name":"$G","stream_detail":[`+detail+`]}]}`)
		if got := streamsWhole(d); got != want {
			t.Errorf("%s: whole %v", detail, got)
		}
	}
}

// storePodOf is the pod a Service's Endpoints object is held against.
var storePodOf = Pod{ns: "ns1", name: "store-0", uid: "p1", ip: "10.0.0.9"}

// endpointsOf is the Endpoints object of the Service "svc".
func endpointsOf(meta, addresses, ports string) string {
	return `{"apiVersion":"v1","kind":"Endpoints","metadata":{"namespace":"ns1","name":"svc"` + meta + `},"subsets":[{"addresses":[` + addresses + `],"ports":[` + ports + `]}]}`
}

const (
	epMeta = `,"uid":"e1","resourceVersion":"7"`
	epPod  = `{"ip":"10.0.0.9","targetRef":{"kind":"Pod","name":"store-0","uid":"p1"}}`
	epPort = `{"name":"http","port":8428}`
)

// A Service's answer is the store's only while the Endpoints object the API
// server routes it by holds the store's pod and port and nothing else.
func TestEndpointIsTheStoresPodAlone(t *testing.T) {
	good := endpointsOf(epMeta, epPod, epPort)
	pod := func(old, with string) string {
		return endpointsOf(epMeta, strings.Replace(epPod, old, with, 1), epPort)
	}
	set := good[strings.Index(good, `[{"addresses"`)+1 : len(good)-2]
	for name, c := range map[string]struct {
		body string
		want ProblemKind // "" for an endpoint
	}{
		"the store's pod alone": {good, ""},
		"no ready pod":          {`{"apiVersion":"v1","kind":"Endpoints","metadata":{"namespace":"ns1","name":"svc"` + epMeta + `}}`, Mismatch},
		"two sets":              {strings.Replace(good, set, set+","+set, 1), Mismatch},
		"no address":            {endpointsOf(epMeta, "", epPort), Mismatch},
		"a second address":      {endpointsOf(epMeta, epPod+","+strings.Replace(epPod, "p1", "p2", 1), epPort), Mismatch},
		"a second port":         {endpointsOf(epMeta, epPod, epPort+`,{"name":"x","port":9}`), Mismatch},
		"another pod":           {pod("p1", "p2"), Mismatch},
		"another address":       {pod("10.0.0.9", "10.0.0.8"), Mismatch},
		"another port":          {endpointsOf(epMeta, epPod, `{"name":"http","port":8429}`), Mismatch},
		"not a pod":             {pod(`"Pod"`, `"Node"`), Mismatch},
		"no target":             {endpointsOf(epMeta, `{"ip":"10.0.0.9"}`, epPort), Shape},
		"no port number":        {endpointsOf(epMeta, epPod, `{"name":"http"}`), Shape},
		"no version":            {endpointsOf(`,"uid":"e1"`, epPod, epPort), Shape},
		"an empty version":      {endpointsOf(`,"uid":"e1","resourceVersion":""`, epPod, epPort), Shape},
	} {
		f := &Fetcher{R: on(&fakeRunner{body: []byte(c.body)})}
		m := f.Mark()
		e, p := f.EndpointOf("kube:ep", "svc", 8428, storePodOf)
		if c.want != "" {
			if p == nil || p.Kind != c.want || e.Proxy() != "" || len(f.ProblemsSince(m)) == 0 {
				t.Errorf("%s: %q, %v, want %s", name, e.Proxy(), p, c.want)
			}
			continue
		}
		if p != nil || e.Proxy() != "/api/v1/namespaces/ns1/services/svc:8428/proxy" {
			t.Errorf("%s: %q, %v", name, e.Proxy(), p)
		}
	}
	f := &Fetcher{R: on(&fakeRunner{err: fmt.Errorf("refused")})}
	if e, p := f.EndpointOf("kube:ep", "svc", 8428, storePodOf); p == nil || e.Proxy() != "" {
		t.Errorf("a refused read: %q, %v", e.Proxy(), p)
	}
}

// The endpoints are held only as the same object at the same version.
func TestEndpointHeld(t *testing.T) {
	good := endpointsOf(epMeta, epPod, epPort)
	e, p := (&Fetcher{R: on(&fakeRunner{body: []byte(good)})}).EndpointOf("kube:ep", "svc", 8428, storePodOf)
	if p != nil {
		t.Fatal(p)
	}
	yes, no := value.Bool(true), value.Bool(false)
	for name, c := range map[string]struct {
		body string
		want value.Value
	}{
		"unchanged":       {good, yes},
		"another version": {strings.Replace(good, `"7"`, `"8"`, 1), no},
		"made again":      {strings.Replace(good, `"e1"`, `"e2"`, 1), no},
		"no version":      {strings.Replace(good, `,"resourceVersion":"7"`, "", 1), value.Unread(value.Flag, value.Missing)},
		"another pod":     {strings.Replace(good, `"p1"`, `"p2"`, 1), value.Unread(value.Flag, value.ReadFailed)},
		"no ready pod":    {strings.Replace(good, `"addresses"`, `"notReadyAddresses"`, 1), value.Unread(value.Flag, value.ReadFailed)},
	} {
		if got := (&Fetcher{R: on(&fakeRunner{body: []byte(c.body)})}).Held("kube:ep", e); got.State != c.want.State || got.True() != c.want.True() {
			t.Errorf("%s: %v, want %v", name, got, c.want)
		}
	}
	if got := (&Fetcher{R: on(&fakeRunner{err: fmt.Errorf("refused")})}).Held("kube:ep", e); got.Known() {
		t.Errorf("a refused read: %v", got)
	}
}
