package source

import (
	"net"
	"strconv"
	"strings"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Binding a reading to the object it is of: a store's pod, the Service in
// front of it, a node's disks, two metrics of one filesystem (phase 1ma,
// the attribution and ranking sites session 466's sweeps left open).

// Pod is where one pod answers, from the list that proved the pod's
// identity. Its fields are not exported: it is only bound to other reads.
type Pod struct{ ns, name, uid, ip string }

// PodOf is the pod d; ok is false when it has no address yet.
func PodOf(d *Doc) (Pod, bool) {
	o, ok := readObject(d)
	ip, ok2 := d.optStr("status.podIP")
	return Pod{ns: o.ns, name: o.name, uid: o.uid, ip: ip}, ok && ok2 && net.ParseIP(ip) != nil
}

// PinTo binds a store's metric reads to the pod that holds the store's
// volume: a sample of another instance is a mismatch from the first read
// on, not whichever instance answered first.
func PinTo(p Pod, port int) *Pin {
	return &Pin{instance: net.JoinHostPort(p.ip, strconv.Itoa(port)), set: true}
}

// Endpoint is a Service's path to the one pod proven to be behind it. The
// API server resolves a Service again for every call, so the path alone
// does not say which pod answered (Codex review 591/3 #4). What says it is
// the list of the Service's endpoints: it held this pod and no other
// (EndpointOf), and is the same object at the same version after the reads
// (Held), so the list named no other pod between. The API server may route
// by the Service's older Endpoints object, which another controller writes
// from the same pods: a pod that one names moments before the other is not
// seen here.
//
// A pod's own path would say it by itself, and Claude sessions, which run
// the collection, are refused it (data-estate phase 3zu).
type Endpoint struct {
	ns, service string
	port        int
	uid, at     string // the endpoint list's uid and version
}

// EndpointOf is the Service named, proven to lead to p's port and nowhere
// else.
func (f *Fetcher) EndpointOf(read, service string, port int, p Pod) (Endpoint, *Problem) {
	var none Endpoint
	d, prob := f.KubeSelect(read, EndpointSlices, p.ns, map[string]string{"kubernetes.io/service-name": service})
	if prob != nil {
		return none, prob
	}
	refuse := func(k ProblemKind, why string) (Endpoint, *Problem) {
		f.logf("%s: Service %s: %s", read, service, why)
		return none, f.failed(&Problem{Read: read, Kind: k})
	}
	lists := d.Items("items")
	if len(lists) != 1 {
		return refuse(Mismatch, "not exactly one list of endpoints")
	}
	l := lists[0]
	o, ok := readObject(l)
	at, ok2 := l.str("metadata.resourceVersion")
	eps, ports := l.Items("endpoints"), l.Items("ports")
	if !ok || !ok2 || at == "" || !l.OK() {
		return refuse(Shape, "its list of endpoints does not say which it is")
	}
	if len(eps) != 1 || len(ports) != 1 {
		return refuse(Mismatch, "not exactly one endpoint and one port")
	}
	kind, ok1 := eps[0].str("targetRef.kind")
	uid, ok2 := eps[0].str("targetRef.uid")
	n, ok3 := ports[0].integer("port")
	switch {
	case !ok1 || !ok2 || !ok3:
		return refuse(Shape, "its endpoint does not say what it is")
	case kind != "Pod" || uid != p.uid || n != int64(port):
		return refuse(Mismatch, "its endpoint is not the store's pod and port")
	}
	return Endpoint{ns: p.ns, service: service, port: port, uid: o.uid, at: at}, nil
}

// Held is the flag "e's list of endpoints is the object it was, unchanged".
func (f *Fetcher) Held(read string, e Endpoint) value.Value {
	d, prob := f.KubeSelect(read, EndpointSlices, e.ns, map[string]string{"kubernetes.io/service-name": e.service})
	if prob != nil {
		return value.Unread(value.Flag, value.ReadFailed)
	}
	lists := d.Items("items")
	if len(lists) != 1 {
		return value.Bool(false)
	}
	o, ok := readObject(lists[0])
	at, ok2 := lists[0].str("metadata.resourceVersion")
	if !ok || !ok2 {
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(o.uid == e.uid && at == e.at)
}

// Proxy is the API server's path to the endpoint, or "" for none.
func (e Endpoint) Proxy() string {
	if e.service == "" {
		return "" // no endpoint: PromQL refuses it
	}
	return "/api/v1/namespaces/" + e.ns + "/services/" + e.service + ":" + strconv.Itoa(e.port) + "/proxy"
}

// Same is the flag "the pod of p's name is still p": no uid is used twice,
// so a pod that is p now has been p since the list p came from.
func (f *Fetcher) Same(read string, p Pod) value.Value {
	d, prob := f.KubeGet(read, Pods, p.ns, p.name)
	if prob != nil {
		return value.Unread(value.Flag, value.ReadFailed)
	}
	o, ok := readObject(d)
	if !ok {
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(o.uid == p.uid)
}

// SameField is the flag "both objects hold the same text at path", which
// both must hold: an oid two statements gave for one relation.
func SameField(a, b *Doc, path string) value.Value { return SameText(a, path, b, path) }

// SameText is SameField of two fields.
func SameText(a *Doc, pa string, b *Doc, pb string) value.Value {
	x, ok1 := a.str(pa)
	y, ok2 := b.str(pb)
	if !ok1 || !ok2 {
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(x == y)
}

// SameTime is the flag "both objects hold the same instant at path", to the
// nanosecond: a value.Time keeps whole seconds.
func SameTime(a, b *Doc, path string) value.Value {
	at := func(d *Doc) (time.Time, bool) {
		s, ok := d.optStr(path)
		if !ok || s == "" {
			return time.Time{}, false
		}
		t, err := time.Parse(time.RFC3339Nano, s)
		if err != nil {
			d.fail(path, "not a time")
		}
		return t, err == nil
	}
	x, ok1 := at(a)
	y, ok2 := at(b)
	if !ok1 || !ok2 {
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(x.Equal(y))
}

// OwnedBy is the flag "one of child's owner references is owner", by uid:
// Longhorn makes a volume the owner of its engines and marks no controller.
func OwnedBy(child, owner *Doc) value.Value {
	o, ok := readObject(owner)
	if !ok {
		return value.Unread(value.Flag, value.Missing)
	}
	is := false
	for _, r := range child.OptItems("metadata.ownerReferences") {
		uid, ok := r.str("uid")
		if !ok {
			return value.Unread(value.Flag, value.Missing)
		}
		is = is || uid == o.uid
	}
	if !child.OK() {
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(is)
}

// OfEarlier is the flag "child is owned by an earlier object of owner's
// kind and name": its controller has them and another uid. A child nobody
// controls, or an object of another kind does, is not.
func OfEarlier(child, owner *Doc) value.Value {
	r, l := child.Controller()
	if l == value.Absent {
		return value.Bool(false)
	}
	o, ok := readObject(owner)
	switch {
	case l != value.Found:
		return value.Unread(value.Flag, l.Why())
	case !ok:
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(r.Kind == o.kind && r.Name == o.name && r.UID != o.uid)
}

// Running is a container status's own word for whether the container runs
// now: its state names exactly one of running, waiting and terminated. The
// ready flag is not that word: a container failing its readiness probe
// runs, and writes logs. No state, or two, is not known.
func (d *Doc) Running() value.Value {
	run, wait, term := d.has("state.running"), d.has("state.waiting"), d.has("state.terminated")
	switch {
	case !d.OK():
		return value.Unread(value.Flag, value.Missing)
	case run && !wait && !term:
		return d.state(value.Bool(true))
	case !run && wait != term:
		return d.state(value.Bool(false))
	case !run:
		if wait {
			return value.Unread(value.Flag, value.Conflict)
		}
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Unread(value.Flag, value.Conflict)
}

// DiskTotal is the sum, over exactly the disks a Longhorn node's object
// lists, of vals (keyed node/disk): a disk without a sample makes the sum
// not known rather than smaller, and a sample for a disk the node does not
// list contradicts the list.
func DiskTotal(vals map[string]value.Value, node string, lhNode *Doc) value.Value {
	if vals == nil {
		return value.Unread(value.Bytes, value.ReadFailed)
	}
	disks, ok := lhNode.keysOf("spec.disks")
	if !ok {
		return value.Unread(value.Bytes, value.Missing)
	}
	var parts []value.Value
	for _, name := range disks {
		v, ok := vals[node+"/"+name]
		if !ok {
			return value.Unread(value.Bytes, value.Partial)
		}
		parts = append(parts, v)
	}
	n := 0
	for k := range vals {
		if strings.HasPrefix(k, node+"/") {
			n++
		}
	}
	if n != len(disks) {
		return value.Unread(value.Bytes, value.Conflict)
	}
	if len(parts) == 0 {
		return value.NA(value.Bytes, value.Empty)
	}
	return value.Sum(value.Bytes, parts...)
}

// keysOf is the keys of the object at path (required).
func (d *Doc) keysOf(path string) ([]string, bool) {
	o := d.At(path)
	d.s.access[o.path+".*"] = false // entries are data, not fields (strMap)
	m, ok := o.v.(map[string]any)
	if !ok {
		return nil, false
	}
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out, true
}

// PairByHost reads two metrics of one object (a filesystem's size and what
// is free of it), each keyed by the host of its instance label. Every
// sample must carry want, and where both hold a host their samples must
// agree on every label of same: two objects on one host are not one
// object's size and free space.
func PairByHost(k value.Kind, a, b *Vector, want map[string]string, same ...string) (ma, mb map[string]value.Value) {
	host := func(get func(string) (string, bool)) (string, bool) {
		s, ok := get("instance")
		h, _, err := net.SplitHostPort(s)
		return h, ok && err == nil && h != ""
	}
	sa, sb := a.samplesOf(want, host, "instance"), b.samplesOf(want, host, "instance")
	ma, mb = asValues(k, sa), asValues(k, sb)
	for at, x := range sa {
		y, both := sb[at]
		if !both {
			continue
		}
		if x.labels["instance"] != y.labels["instance"] {
			// two exporters on one host are two observers of it
			a.bad(Mismatch)
			ma[at], mb[at] = value.Unread(k, value.Conflict), value.Unread(k, value.Conflict)
		}
		for _, l := range same {
			if x.labels[l] == "" || x.labels[l] != y.labels[l] {
				a.bad(Mismatch)
				ma[at], mb[at] = value.Unread(k, value.Conflict), value.Unread(k, value.Conflict)
			}
		}
	}
	return ma, mb
}

// samplesOf is keyedSamples of a selector's answer: every sample must
// carry the labels the selector named, or the answer is not that
// selector's and none of it is read.
func (v *Vector) samplesOf(want map[string]string, key func(get func(string) (string, bool)) (string, bool), labels ...string) map[string]vsample {
	if v == nil {
		return nil
	}
	if len(want) == 0 {
		panic("source: a keyed read without the labels of the series asked for")
	}
	for i := range v.samples {
		if !v.carries(i, want) {
			v.bad(Mismatch)
			return nil
		}
	}
	return v.keyedSamples(key, labels...)
}

// streamsWhole reports whether a /jsz answer lists every stream the server
// holds. NATS leaves stream_detail out of an account with none and may be
// asked for a part, so an absent or short list proves nothing: the answer
// must describe as many accounts as the server counts, and their lists
// must add up to the server's own total (Codex review 591 #4: one
// account's list below a total of several was taken as whole).
func streamsWhole(jsz *Doc) bool {
	total, ok1 := jsz.integer("streams")
	accounts, ok2 := jsz.integer("accounts")
	accts := IndexBy(jsz.OptItems("account_details"), jsz.OK(), ByField("name"))
	whole, n := accts.Whole(), int64(0)
	for _, k := range accts.Keys() {
		a, l := accts.Get(k)
		if l != value.Found {
			return false
		}
		// by name: one stream listed twice is one stream, and Index says so;
		// one with no name is a stream not read, whatever the total
		streams := IndexBy(a.OptItems("stream_detail"), a.OK(), ByField("name"))
		whole = whole && streams.Whole()
		n += int64(len(streams.Keys()))
	}
	return ok1 && ok2 && whole && jsz.OK() && int64(len(accts.Keys())) == accounts && n == total
}

// Subjects is a stream copy's configured subjects as checked names. NATS
// leaves the field out only for a stream that takes none (a mirror, or one
// fed by sources); absent from any other, the list was not read.
func (d *Doc) Subjects(n value.Names, stream string) value.Value {
	var subs []value.Value
	if !d.has("config.subjects") && !d.has("config.mirror") && !d.has("config.sources") {
		return d.state(value.Unread(value.List, value.Missing))
	}
	for _, x := range d.OptItems("config.subjects") {
		subs = append(subs, x.SelfName(n, value.NSubject, stream))
	}
	return value.ListOf(subs...)
}
