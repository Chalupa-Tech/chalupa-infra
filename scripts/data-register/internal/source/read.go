package source

import (
	"math/big"
	"strconv"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Reads a recipe needs that would otherwise make it read raw text: each
// answers with a value, a lookup or a checked key, never a Go default.

// OptCondition is Condition for a condition its owner adds only when it
// holds (a Job's Complete and Failed, K7): absent is false.
func (d *Doc) OptCondition(path, typ string) value.Value {
	v := d.Condition(path, typ)
	if v.State == value.NotRead && v.Why == value.Indeterminate && !d.hasCondition(path, typ) {
		return d.state(value.Bool(false))
	}
	return v
}

func (d *Doc) hasCondition(path, typ string) bool {
	for _, c := range d.OptItems(path) {
		if t, _ := c.str("type"); t == typ {
			return true
		}
	}
	return false
}

// OptEnum is Enum with absence meaning there is no word (not applicable).
func (d *Doc) OptEnum(path, set string) value.Value {
	s, ok := d.optStr(path)
	switch {
	case !ok:
		return d.state(value.UnreadWord(set, value.Missing))
	case !d.has(path) || s == "":
		return d.state(value.NAWord(set))
	case !value.InSet(set, s):
		return d.state(value.UnreadWord(set, value.Unrecognised))
	}
	return d.state(value.W(set, s))
}

// NumOrNull is the number at path, which must be present: a null is the
// owner saying there is none (ifNull), an absent key is a fault. A query
// that writes every column distinguishes the two (to_jsonb keeps nulls).
func (d *Doc) NumOrNull(path string, k value.Kind, ifNull value.Value) value.Value {
	if d.null(path) {
		return d.state(ifNull)
	}
	return d.Num(path, k)
}

// null reports a key present with a null value.
func (d *Doc) null(path string) bool {
	parent, key := "", path
	if i := strings.LastIndex(path, "."); i >= 0 {
		parent, key = path[:i], path[i+1:]
	}
	m, ok := d.v.(map[string]any)
	if parent != "" {
		x, _, found, _ := d.lookup(parent, false)
		m, ok = x.(map[string]any)
		ok = ok && found
	}
	if !ok {
		return false
	}
	v, has := m[key]
	if has && v == nil {
		d.lookup(path, true) // the key is read
		return true
	}
	return false
}

// EnumMap is every value of the object at path as a word of set; ok is
// false when the object is absent.
func (d *Doc) EnumMap(path, set string) (vs []value.Value, ok bool) {
	m, ok := d.strMap(path)
	if !ok {
		return nil, false
	}
	for _, s := range m {
		if !value.InSet(set, s) {
			vs = append(vs, d.state(value.UnreadWord(set, value.Unrecognised)))
			continue
		}
		vs = append(vs, d.state(value.W(set, s)))
	}
	return vs, true
}

// Cap is a limit the owner writes as an integer in its own unit, where 0
// and -1 mean none (NATS max_age, max_bytes): none is the known value "unlimited",
// another negative number is malformed. per is how many of the owner's unit
// make one of the kind's; a limit a float64 cannot hold is not read.
func (d *Doc) Cap(path string, k value.Kind, per int64) value.Value {
	n, ok := d.integer(path)
	switch {
	case !ok:
		return value.Unread(k, value.Missing)
	case n == 0 || n == -1:
		return d.state(value.NA(k, value.Unlimited))
	case n < 0:
		d.Fail(path, "a negative limit")
		return value.Unread(k, value.Missing)
	}
	f, ok := value.Keeps(big.NewRat(n, per))
	if !ok {
		d.Fail(path, "more digits than a value keeps")
		return value.Unread(k, value.Missing)
	}
	return d.state(value.Of(k, f))
}

// Interval is a policy setting read as {t: its JSON type, s: PostgreSQL's
// canonical text}: null is unbounded where the policy may be (an offset of
// a refresh window) and a fault anywhere else, a string that is an interval is that
// interval, a number is an integer time column's and no interval. A string
// that is not an interval is a fault in the read.
func (d *Doc) Interval(kind, text string, mayBeOpen bool) value.Value {
	t, ok := d.str(kind)
	switch {
	case !ok:
		return value.UnreadWord("interval", value.Missing)
	case t == "null" && mayBeOpen:
		return d.state(value.Value{State: value.NotApplicable, Kind: value.Word, Set: "interval", Why: value.Unlimited})
	case t == "number":
		return value.UnreadWord("interval", value.Unrecognised)
	case t == "string" && !d.null(text):
		return d.Enum(text, "interval")
	}
	d.Fail(text, "not an interval")
	return value.UnreadWord("interval", value.Missing)
}

// NumText is a whole number the owner writes as a string (LogsQL stats).
func (d *Doc) NumText(path string, k value.Kind) value.Value {
	s, ok := d.str(path)
	if !ok {
		return value.Unread(k, value.Missing)
	}
	n, err := strconv.ParseInt(s, 10, 64)
	f, kept := value.Keeps(new(big.Rat).SetInt64(n))
	if err != nil || n < 0 || !kept {
		d.Fail(path, "not a whole number a value keeps")
		return value.Unread(k, value.Missing)
	}
	return d.state(value.Of(k, f))
}

// JoinedName is the strings at paths joined with "/" as a checked name
// (a workload is namespace/container).
func (d *Doc) JoinedName(n value.Names, k value.NameKind, scope string, paths ...string) value.Value {
	parts := make([]string, len(paths))
	for i, p := range paths {
		s, ok := d.str(p)
		if !ok {
			return value.UnreadName(k, value.Missing)
		}
		parts[i] = s
	}
	return d.state(n.N(k, strings.Join(parts, "/"), scope))
}

// Scheme is a snapshot location's kind from its URL scheme: file:// is
// local, s3:// is s3; any other is not recognised.
func (d *Doc) Scheme(path string) value.Value {
	s, ok := d.str(path)
	if !ok {
		return value.UnreadWord("snapshot.location", value.Missing)
	}
	switch {
	case strings.HasPrefix(s, "s3://"):
		return d.state(value.W("snapshot.location", "s3"))
	case strings.HasPrefix(s, "file://"), strings.HasPrefix(s, "/"):
		return d.state(value.W("snapshot.location", "local"))
	}
	return d.state(value.UnreadWord("snapshot.location", value.Unrecognised))
}

// One is the only element of the array d; any other number of elements is
// a shape fault.
func (d *Doc) One() (*Doc, bool) {
	es := d.Elems()
	if len(es) != 1 {
		d.fail(d.path, "not exactly one row")
		return nil, false
	}
	return es[0], true
}

// Filter is the items whose string field at path is want; ok is false when
// an item's field cannot be read, so the subset may be short.
func Filter(items []*Doc, path, want string) (out []*Doc, ok bool) {
	ok = true
	for _, it := range items {
		s, read := it.str(path)
		if !read {
			ok = false
			continue
		}
		if s == want {
			out = append(out, it)
		}
	}
	return out, ok
}

// Claims is the namespace/name of every claim a pod names, and of every
// claim Kubernetes makes for it under its own name (own): one of that name
// is the pod's only if the pod controls it. ok is false when a volume entry
// cannot be read.
func Claims(pod *Doc) (out, own []string, ok bool) {
	ns, ok := pod.str("metadata.namespace")
	if _, _, spec := pod.req("spec"); !ok || !spec {
		// every pod has a spec: one without is no answer, not a pod
		// holding no volume
		return nil, nil, false
	}
	for _, v := range pod.OptItems("spec.volumes") {
		if v.has("ephemeral") {
			// Kubernetes makes this pod's claim, named after both
			pn, ok1 := pod.str("metadata.name")
			vn, ok2 := v.str("name")
			if !ok1 || !ok2 {
				ok = false
				continue
			}
			own = append(own, ns+"/"+pn+"-"+vn)
			continue
		}
		if !v.has("persistentVolumeClaim") {
			continue
		}
		c, read := v.str("persistentVolumeClaim.claimName")
		if !read || c == "" {
			ok = false
			continue
		}
		out = append(out, ns+"/"+c)
	}
	return out, own, ok && pod.OK()
}

// NodeIP is the node's one InternalIP address.
func NodeIP(n *Doc) (string, value.Lookup) {
	x := IndexBy(n.OptItems("status.addresses"), n.OK(), ByField("type"))
	a, l := x.Get("InternalIP")
	if l != value.Found {
		return "", l
	}
	ip, ok := a.str("address")
	if !ok || ip == "" {
		return "", value.Incomplete
	}
	return ip, value.Found
}

// GuardFor is the guard for a scan of target: the catalog row rels holds
// for it gives the oid the scan must still find.
func GuardFor(rels *Index, target, timeCol string) (*Guard, value.Lookup) {
	r, l := rels.Get(target)
	if l != value.Found {
		return nil, l
	}
	oid, ok := r.str("oid")
	if !ok || oid == "" {
		return nil, value.Incomplete
	}
	return &Guard{Target: target, TimeCol: timeCol, OID: oid}, value.Found
}

// ---- metrics

// Values is each sample's value of kind k keyed by its labels (see
// KeyedBy); every sample must carry want, the labels the selector named.
func (v *Vector) Values(k value.Kind, want map[string]string, labels ...string) map[string]value.Value {
	return asValues(k, v.samplesOf(want, joined(labels), labels...))
}

func asValues(k value.Kind, m map[string]vsample) map[string]value.Value {
	if m == nil {
		return nil // the answer could not be keyed: nothing in it is read
	}
	out := make(map[string]value.Value, len(m))
	for key, x := range m {
		if !x.kept {
			// a number from the server's text, as scalar reads it
			// (Codex review 466 entry 10 #7)
			out[key] = value.Unread(k, value.Missing)
			continue
		}
		out[key] = value.Of(k, x.v)
	}
	return out
}

// OneLabelOf is the label of the one series a selector named by want, as
// a word of set: no sample is no sample, more than one is ambiguous, and a
// sample without want's labels is another series (a flag of another name
// or job is not this store's), a mismatch.
func (v *Vector) OneLabelOf(label, set string, want map[string]string) value.Value {
	if len(want) == 0 {
		panic("source: OneLabelOf without the labels of the series asked for")
	}
	if v == nil {
		return value.UnreadWord(set, value.ReadFailed)
	}
	switch len(v.samples) {
	case 0:
		return value.UnreadWord(set, value.NoSample)
	case 1:
	default:
		v.bad(Ambiguous)
		return value.UnreadWord(set, value.Conflict)
	}
	if !v.carries(0, want) {
		v.bad(Mismatch)
		return value.UnreadWord(set, value.Conflict)
	}
	s, ok := v.label(0, label)
	if !ok {
		return value.UnreadWord(set, value.Missing)
	}
	return value.W(set, s)
}

// LabelWord is the key label of the one sample of name matching match, as
// a word of set (see Label).
func (fs *Families) LabelWord(name string, match map[string]string, key, set string) value.Value {
	s, ok := fs.label(name, match, key)
	if !ok {
		return value.UnreadWord(set, value.NotExposed)
	}
	return value.W(set, s)
}

// LabelBytes is the key label of the one sample of name matching match as
// a byte size the owner writes with a trailing B ("10GB"), in the full
// quantity grammar (P10).
func (fs *Families) LabelBytes(name string, match map[string]string, key string) value.Value {
	s, ok := fs.label(name, match, key)
	if !ok {
		return value.Unread(value.Bytes, value.NotExposed)
	}
	n, ok := parseQuantity(strings.TrimSuffix(s, "B"))
	if !ok {
		return value.Unread(value.Bytes, value.Unrecognised)
	}
	return value.Of(value.Bytes, float64(n))
}

// Token is an identity token (a container id, a uid) a recipe may compare
// for equality between two reads, and never read as text.
type Token struct{ s string }

// Token is the non-empty string at path as a token.
func (d *Doc) Token(path string) (Token, bool) {
	s, ok := d.str(path)
	return Token{s}, ok && s != ""
}

// LogText reports whether the required string at path is there, and
// writes it to the local log after prefix and before suffix: text chosen
// by the cluster reaches the log, never the snapshot.
func (f *Fetcher) LogText(d *Doc, path, prefix, suffix string) bool {
	// the field is required: a row without it is a malformed answer, and
	// the read records the problem as any required field does
	s, ok := d.str(path)
	if ok && s == "" {
		d.fail(path, "empty")
		ok = false
	}
	if ok {
		f.logf("%s: %q %s", prefix, s, suffix)
	}
	return ok
}
