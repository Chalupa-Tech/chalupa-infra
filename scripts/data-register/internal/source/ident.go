package source

import (
	"net/url"
	"path"
	"sort"
	"strconv"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Identity, uniqueness, binding and conditions. A recipe never compares an
// object's name, uid, owner or condition text itself: these functions do,
// and each answers "not known" rather than guess (brief
// 2026-12-read-layer-primitives, P1 to P4).

// Res is a Kubernetes resource the collector reads and the kind and API
// group its objects carry: a response whose objects are of another kind,
// or of the same kind in another group (a Longhorn Node is not a Node), is
// no answer.
type Res struct {
	Name, Kind string
	// Group is the API group, "" for the core group.
	Group string
	// Cluster is true for a cluster-scoped resource.
	Cluster bool
}

var (
	Pods              = Res{Name: "pods", Kind: "Pod"}
	PVCs              = Res{Name: "persistentvolumeclaims", Kind: "PersistentVolumeClaim"}
	PVs               = Res{Name: "persistentvolumes", Kind: "PersistentVolume", Cluster: true}
	Nodes             = Res{Name: "nodes", Kind: "Node", Cluster: true}
	Jobs              = Res{Name: "jobs.batch", Kind: "Job", Group: "batch"}
	CronJobs          = Res{Name: "cronjobs.batch", Kind: "CronJob", Group: "batch"}
	ReplicaSets       = Res{Name: "replicasets.apps", Kind: "ReplicaSet", Group: "apps"}
	LonghornVolumes   = Res{Name: "volumes.longhorn.io", Kind: "Volume", Group: "longhorn.io"}
	LonghornEngines   = Res{Name: "engines.longhorn.io", Kind: "Engine", Group: "longhorn.io"}
	LonghornNodes     = Res{Name: "nodes.longhorn.io", Kind: "Node", Group: "longhorn.io"}
	CNPGClusters      = Res{Name: "clusters.postgresql.cnpg.io", Kind: "Cluster", Group: "postgresql.cnpg.io"}
	CNPGBackups       = Res{Name: "backups.postgresql.cnpg.io", Kind: "Backup", Group: "postgresql.cnpg.io"}
	CNPGScheduled     = Res{Name: "scheduledbackups.postgresql.cnpg.io", Kind: "ScheduledBackup", Group: "postgresql.cnpg.io"}
	EndpointSlices    = Res{Name: "endpointslices.discovery.k8s.io", Kind: "EndpointSlice", Group: "discovery.k8s.io"}
	EtcdSnapshotFiles = Res{Name: "etcdsnapshotfiles.k3s.cattle.io", Kind: "ETCDSnapshotFile", Group: "k3s.cattle.io", Cluster: true}
)

// apiGroup is the group of an apiVersion: "v1" is the core group "",
// "apps/v1" is "apps". ok is false for an apiVersion that is neither.
func apiGroup(apiVersion string) (string, bool) {
	g, v, found := strings.Cut(apiVersion, "/")
	if !found {
		return "", g != ""
	}
	return g, g != "" && v != "" && !strings.Contains(v, "/")
}

// listFault says why a list response is not one whole list of r, or "":
// its envelope is a List (kubectl's) or an r.Kind+"List" of r's group, and
// it says nothing is left to read: a continue token or a remaining count
// means the items are one page of more (Codex review 345 #6).
func listFault(r Res, d *Doc) string {
	kind, ok1 := d.str("kind")
	av, ok2 := d.str("apiVersion")
	g, ok3 := apiGroup(av)
	switch {
	case !ok1 || !ok2 || !ok3:
		return "a list without its kind or apiVersion"
	case kind == "List" && av == "v1":
	case kind == r.Kind+"List" && g == r.Group:
	default:
		return "a list of another kind"
	}
	if c, ok := d.optStr("metadata.continue"); !ok || c != "" {
		return "a list with more to read (a continue token)"
	}
	if d.has("metadata.remainingItemCount") {
		return "a list with more to read (a remaining count)"
	}
	return ""
}

// object is one object's identity as the API server reports it.
type object struct{ kind, group, ns, name, uid string }

func readObject(d *Doc) (object, bool) {
	var o object
	var ok1, ok2, ok3 bool
	av, okv := d.str("apiVersion")
	g, okg := apiGroup(av)
	if !okv || !okg {
		return o, false
	}
	o.group = g
	o.kind, ok1 = d.str("kind")
	o.name, ok2 = d.str("metadata.name")
	o.uid, ok3 = d.str("metadata.uid")
	ns, ok4 := d.optStr("metadata.namespace")
	o.ns = ns
	return o, ok1 && ok2 && ok3 && ok4 && o.kind != "" && o.name != "" && o.uid != ""
}

// identityFault says why a response's objects are not the ones asked for,
// or "" when they are: each object of the resource's kind, with a name and
// a uid, in the namespace asked for (none when cluster-scoped), every uid
// and every namespace/name once, and the labels the selector named.
func identityFault(r Res, ns string, sel map[string]string, objs []*Doc) string {
	uids, keys := map[string]bool{}, map[string]bool{}
	for _, d := range objs {
		o, ok := readObject(d)
		switch {
		case !ok:
			return "an object without apiVersion, kind, name or uid"
		case o.kind != r.Kind || o.group != r.Group:
			return "an object of another kind"
		case r.Cluster && o.ns != "":
			return "a namespaced object from a cluster-scoped read"
		case !r.Cluster && o.ns == "":
			return "an object without a namespace"
		case !r.Cluster && ns != "" && o.ns != ns:
			return "an object from another namespace"
		case uids[o.uid]:
			return "two objects with one uid"
		case keys[o.ns+"/"+o.name]:
			return "two objects with one name"
		}
		uids[o.uid], keys[o.ns+"/"+o.name] = true, true
		if len(sel) > 0 {
			labels, lok := d.strMap("metadata.labels")
			if !lok {
				return "unreadable labels"
			}
			for k, v := range sel {
				if labels[k] != v {
					return "an object the selector does not match"
				}
			}
		}
	}
	return ""
}

func (f *Fetcher) kube(read string, r Res, ns, name string, sel map[string]string, args []string) (*Doc, *Problem) {
	d, p := f.kubeArgs(read, args...)
	if p != nil {
		return nil, p
	}
	var objs []*Doc
	if name != "" {
		objs = []*Doc{d}
		if n, _ := d.str("metadata.name"); n != name {
			f.logf("%s: the response is not the object asked for", read)
			return nil, f.failed(&Problem{Read: read, Kind: Shape})
		}
	} else {
		if why := listFault(r, d); why != "" {
			f.logf("%s: %s", read, why)
			return nil, f.failed(&Problem{Read: read, Kind: Partial})
		}
		objs = d.Items("items")
	}
	if why := identityFault(r, ns, sel, objs); why != "" {
		f.logf("%s: %s", read, why)
		kind := Shape
		if strings.HasPrefix(why, "two objects") {
			kind = Ambiguous
		}
		return nil, f.failed(&Problem{Read: read, Kind: kind})
	}
	return d, nil
}

func nsArgs(r Res, ns string, args []string) []string {
	switch {
	case r.Cluster:
		return args
	case ns == "":
		return append(args, "-A")
	}
	return append([]string{"-n", ns}, args...)
}

// Kube reads a list of r's objects as JSON (ns empty is every namespace).
// Every object must prove its identity (identityFault) or the read fails.
func (f *Fetcher) Kube(read string, r Res, ns string) (*Doc, *Problem) {
	return f.kube(read, r, ns, "", nil, nsArgs(r, ns, []string{"get", r.Name, "-o", "json"}))
}

// KubeGet reads one named object; it must be the object asked for.
func (f *Fetcher) KubeGet(read string, r Res, ns, name string) (*Doc, *Problem) {
	args := []string{"get", r.Name, name, "-o", "json"}
	if !r.Cluster {
		args = append([]string{"-n", ns}, args...)
	}
	return f.kube(read, r, ns, name, nil, args)
}

// KubeSelect reads r's objects in ns matching every label in sel; an object
// the selector does not match fails the read.
func (f *Fetcher) KubeSelect(read string, r Res, ns string, sel map[string]string) (*Doc, *Problem) {
	var parts []string
	for k, v := range sel {
		parts = append(parts, k+"="+v)
	}
	sort.Strings(parts)
	return f.kube(read, r, ns, "", sel, []string{"-n", ns, "get", r.Name, "-l", strings.Join(parts, ","), "-o", "json"})
}

// ---- exactly one

// Index finds objects by a key that must name exactly one of them.
type Index struct {
	by    map[string][]*Doc
	whole bool
}

// IndexBy indexes items by key. An item whose key cannot be read leaves the
// index incomplete: a lookup that finds nothing then cannot say "absent".
// whole is whether the list itself was read whole (its Doc was OK).
func IndexBy(items []*Doc, whole bool, key Key) *Index {
	x := &Index{by: map[string][]*Doc{}, whole: whole}
	for _, it := range items {
		k, ok := key.of(it)
		if !ok || k == "" {
			x.whole = false
			continue
		}
		x.by[k] = append(x.by[k], it)
	}
	return x
}

// Key is how an item is keyed. It is opaque: the text it reads from an
// item goes into an Index and to nobody who holds the Key.
type Key struct {
	of func(*Doc) (string, bool)
}

// Keys is Key for an item with several (Group).
type Keys struct {
	of func(*Doc) ([]string, bool)
}

// ByName keys objects by metadata.name.
var ByName = Key{byName}

func byName(d *Doc) (string, bool) { return d.str("metadata.name") }

// SnapshotFile keys an etcd snapshot file by what K3s takes as its
// identity: a local file by its node and path (one path on two nodes is
// two files), a remote one by its storage endpoint and location (Codex
// review 466 #4).
var SnapshotFile = Key{snapshotFile}

func snapshotFile(d *Doc) (string, bool) {
	loc, ok := d.str("spec.location")
	if !ok || loc == "" {
		return "", false
	}
	// a local file as Scheme reads one: file:// or an absolute path
	if strings.HasPrefix(loc, "file://") || strings.HasPrefix(loc, "/") {
		// one file, one key: file:///a and /a are the same path (Codex
		// review 466 entry 10 #2)
		n, ok := d.str("spec.nodeName")
		return "local\x00" + n + "\x00" + path.Clean(strings.TrimPrefix(loc, "file://")), ok && n != ""
	}
	ep, ok := d.optStr("spec.s3.endpoint")
	host, ok2 := endpoint(ep)
	return "remote\x00" + host + "\x00" + loc, ok && ok2
}

// endpoint is an S3 endpoint's one spelling: K3s takes a host with or
// without a scheme and port, a host name has no case, and 443 is what https
// means. Two spellings of one store would list one snapshot twice (phase
// 1ma). An empty endpoint is AWS's own.
func endpoint(s string) (string, bool) {
	if s == "" {
		return "", true
	}
	if !strings.Contains(s, "://") {
		s = "https://" + s
	}
	u, err := url.Parse(s)
	if err != nil || u.Hostname() == "" || u.User != nil {
		return "", false
	}
	scheme, port := strings.ToLower(u.Scheme), u.Port()
	switch {
	case port != "":
	case scheme == "https":
		port = "443"
	case scheme == "http":
		port = "80"
	default:
		return "", false
	}
	return scheme + "://" + strings.TrimSuffix(strings.ToLower(u.Hostname()), ".") + ":" + port + strings.TrimSuffix(u.EscapedPath(), "/"), true
}

// ByNamespacedName keys objects by namespace/name.
var ByNamespacedName = Key{byNamespacedName}

func byNamespacedName(d *Doc) (string, bool) {
	ns, ok1 := d.str("metadata.namespace")
	n, ok2 := d.str("metadata.name")
	return ns + "/" + n, ok1 && ok2 && ns != "" && n != ""
}

// ByField keys items by a required, non-empty string field.
func ByField(path string) Key {
	return Key{func(d *Doc) (string, bool) {
		s, ok := d.str(path)
		return s, ok && s != ""
	}}
}

// Aliases keys an item by every string of the array at path (an image by
// each name it is listed under); none, or one that is not a string, and
// the item cannot be keyed.
func Aliases(path string) Keys {
	return Keys{func(d *Doc) ([]string, bool) {
		ns := d.Items(path)
		if len(ns) == 0 {
			return nil, false
		}
		out := make([]string, 0, len(ns))
		for _, x := range ns {
			s, ok := x.strSelf()
			if !ok || s == "" {
				return nil, false
			}
			out = append(out, s)
		}
		return out, true
	}}
}

// Named is the item whose key is the text d holds at path; absent when d
// holds none.
func (x *Index) Named(d *Doc, path string) (*Doc, value.Lookup) {
	s, ok := d.optStr(path)
	switch {
	case !ok:
		return nil, value.Incomplete
	case s == "":
		return nil, value.Absent
	}
	return x.Get(s)
}

// Group joins items that share any key: one group is one thing, however
// many names it has (Codex review 345 #7: a first name alone lets two
// entries sharing an alias count twice). whole is false when an item
// could not be keyed or the list itself was not read whole.
func Group(items []*Doc, whole bool, keys Keys) (groups [][]*Doc, complete bool) {
	parent := make([]int, len(items))
	for i := range parent {
		parent[i] = i
	}
	var find func(int) int
	find = func(i int) int {
		for parent[i] != i {
			parent[i] = parent[parent[i]]
			i = parent[i]
		}
		return i
	}
	owner := map[string]int{}
	keyed := make([]bool, len(items))
	for i, it := range items {
		ks, ok := keys.of(it)
		if !ok {
			whole = false
			continue
		}
		keyed[i] = true
		for _, k := range ks {
			if j, seen := owner[k]; seen {
				parent[find(i)] = find(j)
			} else {
				owner[k] = i
			}
		}
	}
	at := map[int]int{}
	for i, it := range items {
		if !keyed[i] {
			continue
		}
		r := find(i)
		g, ok := at[r]
		if !ok {
			g = len(groups)
			at[r] = g
			groups = append(groups, nil)
		}
		groups[g] = append(groups[g], it)
	}
	return groups, whole
}

// ByNumber keys items by a required whole number (a job by its id).
func ByNumber(path string) Key {
	return Key{func(d *Doc) (string, bool) {
		n, ok := d.integer(path)
		return strconv.FormatInt(n, 10), ok
	}}
}

// ByJoined keys items by required strings joined with "/" (a workload by
// namespace and container). A part that is empty or holds the separator
// cannot be told from another key, so the item is not keyable (Codex
// review 369 entry 4 #3).
func ByJoined(paths ...string) Key {
	return Key{func(d *Doc) (string, bool) {
		parts := make([]string, len(paths))
		for i, p := range paths {
			s, ok := d.str(p)
			if !ok || s == "" || strings.Contains(s, "/") {
				return "", false
			}
			parts[i] = s
		}
		return strings.Join(parts, "/"), true
	}}
}

// Get is the one item with key k.
//
// An index that is not whole answers no key: the item whose key could not
// be read, or the list read in part, may hold a second copy of any key, so
// one copy found is not one copy (Codex review 345 #5).
func (x *Index) Get(k string) (*Doc, value.Lookup) {
	switch ds := x.by[k]; {
	case len(ds) > 1:
		return nil, value.Ambiguous
	case !x.whole:
		return nil, value.Incomplete
	case len(ds) == 1:
		return ds[0], value.Found
	}
	return nil, value.Absent
}

// Keys lists the keys in order; a key held by two items is listed once.
func (x *Index) Keys() []string {
	out := make([]string, 0, len(x.by))
	for k := range x.by {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// Whole reports that every item had a readable key.
func (x *Index) Whole() bool { return x.whole }

// ---- closed words and conditions

// Enum is the string at path as a word of a closed set: a word outside it
// is not read (unrecognised), never a default; the response itself is well
// formed, so it is not a problem.
func (d *Doc) Enum(path, set string) value.Value { return d.state(d.enum0(path, set)) }

func (d *Doc) enum0(path, set string) value.Value {
	s, ok := d.str(path)
	if !ok {
		return value.UnreadWord(set, value.Missing)
	}
	if !value.InSet(set, s) {
		return value.UnreadWord(set, value.Unrecognised)
	}
	return value.W(set, s)
}

// Condition is the condition of type typ in the conditions list at path, as
// a flag: True or False; Unknown and absent are not read (the owner does
// not know, K2); two conditions of one type are a conflict; one written
// for an older generation of the object than its current one is stale (K1).
func (d *Doc) Condition(path, typ string) value.Value { return d.state(d.condition0(path, typ)) }

func (d *Doc) condition0(path, typ string) value.Value {
	var hits []*Doc
	for _, c := range d.OptItems(path) {
		t, ok := c.str("type")
		if !ok {
			return value.Unread(value.Flag, value.Missing)
		}
		if t == typ {
			hits = append(hits, c)
		}
	}
	switch {
	case !d.OK():
		return value.Unread(value.Flag, value.Missing)
	case len(hits) == 0:
		return value.Unread(value.Flag, value.Indeterminate)
	case len(hits) > 1:
		return value.Unread(value.Flag, value.Conflict)
	}
	c := hits[0]
	st, ok := c.str("status")
	if !ok {
		return value.Unread(value.Flag, value.Missing)
	}
	if c.has("observedGeneration") {
		og, ok1 := c.integer("observedGeneration")
		gen, ok2 := d.integer("metadata.generation")
		if !ok1 || !ok2 {
			return value.Unread(value.Flag, value.Missing)
		}
		if og < gen {
			return value.Unread(value.Flag, value.Stale)
		}
	}
	switch st {
	case "True":
		return value.Bool(true)
	case "False":
		return value.Bool(false)
	case "Unknown":
		return value.Unread(value.Flag, value.Indeterminate)
	default:
		c.Fail("status", "not True, False or Unknown")
		return value.Unread(value.Flag, value.Missing)
	}
}

// ---- references

// Ref is a reference one object holds to another.
type Ref struct{ Kind, Name, UID string }

// Self is the object's own identity as a reference: its kind, name and
// uid, as the read that listed it proved them.
func Self(d *Doc) (Ref, bool) {
	o, ok := readObject(d)
	return Ref{Kind: o.kind, Name: o.name, UID: o.uid}, ok
}

// Controller is the one ownerReferences entry with controller true (at most
// one may have it, K4), complete with kind, name and uid. None is Absent;
// a malformed list is Incomplete; two controllers are Ambiguous.
func (d *Doc) Controller() (Ref, value.Lookup) {
	var out []Ref
	for _, o := range d.OptItems("metadata.ownerReferences") {
		c, ok := o.optBool("controller")
		if !ok {
			return Ref{}, value.Incomplete
		}
		if !c {
			continue
		}
		var r Ref
		var ok1, ok2, ok3 bool
		r.Kind, ok1 = o.str("kind")
		r.Name, ok2 = o.str("name")
		r.UID, ok3 = o.str("uid")
		if !ok1 || !ok2 || !ok3 || r.Kind == "" || r.Name == "" || r.UID == "" {
			return Ref{}, value.Incomplete
		}
		out = append(out, r)
	}
	switch {
	case !d.OK():
		return Ref{}, value.Incomplete
	case len(out) > 1:
		return Ref{}, value.Ambiguous
	case len(out) == 0:
		return Ref{}, value.Absent
	}
	return out[0], value.Found
}

// ControlledBy is the flag "owner is child's controller": the reference's
// kind, name and uid all match the owner's own, and they are in one
// namespace. A reference that cannot be read is not known.
func ControlledBy(child, owner *Doc) value.Value {
	r, l := child.Controller()
	switch l {
	case value.Absent:
		return value.Bool(false)
	case value.Found:
	default:
		return value.Unread(value.Flag, l.Why())
	}
	o, ok := readObject(owner)
	cns, ok2 := child.optStr("metadata.namespace")
	if !ok || !ok2 {
		return value.Unread(value.Flag, value.Missing)
	}
	if r.UID != o.uid {
		return value.Bool(false)
	}
	// the uid is the owner's: anything else that differs is a contradiction
	if r.Kind != o.kind || r.Name != o.name || cns != o.ns {
		return value.Unread(value.Flag, value.Conflict)
	}
	return value.Bool(true)
}

// BoundPV is the PersistentVolume a claim is bound to: the one the claim's
// spec.volumeName names (K5), whose claimRef points back at this claim by
// namespace, name and uid. A volume whose claimRef names another claim is a
// conflict; a claim with no volumeName is Absent.
func BoundPV(pvc *Doc, pvs *Index) (*Doc, value.Lookup) {
	vn, ok := pvc.optStr("spec.volumeName")
	if !ok {
		return nil, value.Incomplete
	}
	if vn == "" {
		return nil, value.Absent
	}
	pv, l := pvs.Get(vn)
	switch l {
	case value.Found:
	case value.Absent:
		// the claim names a volume the list does not hold: the claim and
		// the list disagree, which is not a claim with no volume
		return nil, value.Incomplete
	default:
		return nil, l
	}
	c, ok := readObject(pvc)
	if !ok {
		return nil, value.Incomplete
	}
	rns, ok1 := pv.str("spec.claimRef.namespace")
	rn, ok2 := pv.str("spec.claimRef.name")
	ru, ok3 := pv.str("spec.claimRef.uid")
	if !ok1 || !ok2 || !ok3 {
		return nil, value.Incomplete
	}
	if rns != c.ns || rn != c.name || ru != c.uid {
		return nil, value.Ambiguous
	}
	return pv, value.Found
}

// OnHost is the flag "the volume is a directory of its node": its spec
// names a host path or a local volume. A PersistentVolume names one source;
// one that names neither those nor a CSI driver is not known, and fails the
// read.
func OnHost(pv *Doc) value.Value {
	host, csi := pv.has("spec.hostPath") || pv.has("spec.local"), pv.has("spec.csi")
	if host == csi {
		pv.Fail("spec", "no source of a kind the register knows, or two")
		return value.Unread(value.Flag, value.Missing)
	}
	return value.Bool(host)
}

// CSIHandle is the CSI volume handle of a PersistentVolume and its driver;
// a volume that is not CSI has none.
func CSIHandle(pv *Doc) (driver, handle string, l value.Lookup) {
	if !pv.has("spec.csi") {
		if h := OnHost(pv); !h.True() {
			return "", "", value.Incomplete
		}
		return "", "", value.Absent
	}
	dr, ok1 := pv.str("spec.csi.driver")
	h, ok2 := pv.str("spec.csi.volumeHandle")
	if !ok1 || !ok2 || dr == "" || h == "" {
		return "", "", value.Incomplete
	}
	return dr, h, value.Found
}

// ---- NATS servers

// Monitor is where a NATS server answers about itself: a port of its pod
// that is open without a login, asked from inside the pod. Sessions, which
// run the collection, may exec there and are refused the pod's proxy
// (data-estate phase 3zu). An answer the exec stream cut is not JSON.
type Monitor struct {
	Namespace, Pod, Container string
	Port                      int
}

func (f *Fetcher) monitor(read string, m Monitor, path string) (*Doc, *Problem) {
	return f.kubeArgs(read, "-n", m.Namespace, "exec", m.Pod, "-c", m.Container, "--",
		"wget", "-qO-", "http://127.0.0.1:"+strconv.Itoa(m.Port)+path)
}

// NATS reads one NATS server's /jsz for account acc at m, and proves the answer is that server's (brief P1): /varz
// from the same endpoint must name the configured server (O1b) and carry
// the server_id /jsz carries (O1a), no two configured servers may share a
// server_id, and /jsz must describe exactly the one account asked for.
func (f *Fetcher) NATS(read string, m Monitor, server, acc string) (*Doc, *Problem) {
	vz, p := f.monitor(read+":varz", m, "/varz")
	if p != nil {
		return nil, p
	}
	name, ok1 := vz.str("server_name")
	vid, ok2 := vz.str("server_id")
	if !ok1 || !ok2 || vid == "" {
		return nil, f.failed(&Problem{Read: read, Kind: Shape})
	}
	if name != server {
		f.logf("%s: the endpoint for %s answered as another server", read, server)
		return nil, f.failed(&Problem{Read: read, Kind: Mismatch})
	}
	d, p := f.monitor(read, m, "/jsz?accounts=true&streams=true&consumers=true&config=true")
	if p != nil {
		return nil, p
	}
	jid, ok := d.str("server_id")
	if !ok || jid != vid {
		f.logf("%s: /jsz and /varz of %s are from different servers", read, server)
		return nil, f.failed(&Problem{Read: read, Kind: Mismatch})
	}
	if f.natsIDs == nil {
		f.natsIDs = map[string]string{}
	}
	if other, seen := f.natsIDs[jid]; seen && other != server {
		f.logf("%s: %s and %s answered with one server_id", read, other, server)
		return nil, f.failed(&Problem{Read: read, Kind: Ambiguous})
	}
	f.natsIDs[jid] = server
	// every account, so that the server's total can be checked; the
	// register reads one of them
	a, l := IndexBy(d.Items("account_details"), d.OK(), ByField("name")).Get(acc)
	switch l {
	case value.Found:
	case value.Absent:
		f.logf("%s: /jsz does not describe the account", read)
		return nil, f.failed(&Problem{Read: read, Kind: Mismatch})
	default:
		return nil, f.failed(&Problem{Read: read, Kind: Shape})
	}
	if !streamsWhole(d) {
		f.logf("%s: the accounts' streams are not the number the server says it holds", read)
		return nil, f.failed(&Problem{Read: read, Kind: Partial})
	}
	return a, nil
}

// NATSServerID is the server_id that server's /varz and /jsz agreed on
// in this run (NATS): the identity a metric series from that server must
// carry, since a server name can be reused by another server (Codex review
// 466 #2). Not known before NATS has read that server.
func (f *Fetcher) NATSServerID(server string) (string, bool) {
	for id, s := range f.natsIDs {
		if s == server {
			return id, true
		}
	}
	return "", false
}

// Flag is the boolean at path as a flag (required): not read when absent
// or malformed, provisional from a follower's document.
func (d *Doc) Flag(path string) value.Value {
	b, ok := d.boolean(path)
	if !ok {
		return value.Unread(value.Flag, value.Missing)
	}
	return d.state(value.Bool(b))
}

// OptFlag is Flag with absence meaning the flag given; a present field of
// the wrong type, or the wrong shape on the way, is not read.
func (d *Doc) OptFlag(path string, absent bool) value.Value {
	b, ok := d.optBool(path)
	if !ok {
		return value.Unread(value.Flag, value.Missing)
	}
	if !d.has(path) {
		b = absent
	}
	return d.state(value.Bool(b))
}

// Len is the number of items in the array at path as a count, when the
// array and every item were read whole; declared (-1 for none) is the size
// the object itself says the list has, which a shorter or longer list
// contradicts (P7: e2#25, e2#59, e4#18, e4#37).
func (d *Doc) Len(items []*Doc, declared int64) value.Value {
	return d.state(value.CountOf(len(items), d.OK(), declared))
}

// OptName is Name with absence (or an empty string) meaning there is none
// (not applicable); a field of the wrong type is not read.
func (d *Doc) OptName(n value.Names, k value.NameKind, path, scope string) value.Value {
	s, ok := d.optStr(path)
	switch {
	case !ok:
		return d.state(value.UnreadName(k, value.Missing))
	case s == "":
		return d.state(value.NAName(k))
	}
	return d.state(n.N(k, s, scope))
}

// NonEmpty is the flag "the string at path is present and not empty"; a
// field of the wrong type is not known.
func (d *Doc) NonEmpty(path string) value.Value {
	s, ok := d.optStr(path)
	if !ok {
		return value.Unread(value.Flag, value.Missing)
	}
	return d.state(value.Bool(s != ""))
}

// Object is the object's own identity (kind, name, uid), when all three
// were read.
func (d *Doc) Object() (Ref, bool) {
	o, ok := readObject(d)
	return Ref{Kind: o.kind, Name: o.name, UID: o.uid}, ok
}

// ---- NATS leadership

// Copy is one server's report of a stream or consumer.
type Copy struct {
	Server string
	D      *Doc
}

// Leader is the one copy whose server reports itself the leader (cluster.
// leader equal to its own name). The servers are read one after another,
// so leadership can move between reads: two self-reports, or copies that
// name different leaders, are Ambiguous; a leader field that cannot be read
// is Incomplete; no copy naming a leader is Absent. named says the copies
// agree on a leader that is not among them (a follower's copy of a stream
// whose leader was not read).
func Leader(copies []Copy) (lead Copy, named bool, l value.Lookup) {
	names := map[string]bool{}
	var self []Copy
	for _, c := range copies {
		s, ok := c.D.optStr("cluster.leader")
		if !ok {
			return Copy{}, false, value.Incomplete
		}
		if s == "" {
			continue
		}
		names[s] = true
		if s == c.Server {
			self = append(self, c)
		}
	}
	switch {
	case len(names) > 1 || len(self) > 1:
		return Copy{}, false, value.Ambiguous
	case len(self) == 1:
		return self[0], false, value.Found
	}
	return Copy{}, len(names) == 1, value.Absent
}
