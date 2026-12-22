package source

import (
	"net"
	"strconv"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Binding a reading to the object it is of: a store's pod, the Service in
// front of it, a node's disks, two metrics of one filesystem (phase 1ma,
// the attribution and ranking sites session 466's sweeps left open).

// EndpointSlices are what a Service routes to.
var EndpointSlices = Res{Name: "endpointslices.discovery.k8s.io", Kind: "EndpointSlice", Group: "discovery.k8s.io"}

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

// ServedBy is the flag "everything this Service routes to is pod p":
// slices are the Service's EndpointSlices, and across them there is one
// endpoint, ready, with p's one address and p's uid. A Service in front of
// two pods, or of another, answers a read with somebody else's numbers.
func ServedBy(slices *Doc, p Pod) value.Value {
	n, mine := 0, false
	for _, s := range slices.Items("items") {
		for _, e := range s.OptItems("endpoints") {
			n++
			uid, ok1 := e.str("targetRef.uid")
			ready, ok2 := e.boolean("conditions.ready")
			addrs := e.Items("addresses")
			if !ok1 || !ok2 || len(addrs) != 1 {
				return value.Unread(value.Flag, value.Missing)
			}
			ip, ok := addrs[0].strSelf()
			mine = ok && ready && uid == p.uid && ip == p.ip
		}
	}
	if !slices.OK() {
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(n == 1 && mine && p.uid != "")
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

// streamsWhole reports whether an account's stream_detail is the server's
// whole list of its streams. NATS leaves the field out of an account with
// none and may be asked for a part, so an absent or short list proves
// nothing: the server's own total (streams, over all of its accounts) must
// account for it.
func streamsWhole(jsz, acct *Doc) bool {
	total, ok1 := jsz.integer("streams")
	accounts, ok2 := jsz.integer("accounts")
	// by name: one stream listed twice is one stream, and Index says so
	n := int64(len(IndexBy(acct.OptItems("stream_detail"), acct.OK(), ByField("name")).Keys()))
	switch {
	case !ok1 || !ok2 || !acct.OK():
		return false
	case accounts == 1:
		return n == total
	}
	// other accounts hold some of the total: a list with streams in it is
	// bounded by it, and an empty one is empty only if the total is
	return n <= total && (n > 0 || total == 0)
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
