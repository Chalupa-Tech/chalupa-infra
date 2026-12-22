// Package wanted loads and checks the entries under data-contracts/wanted/:
// one file per dataset we intend to acquire and do not yet hold. An entry has
// no source declaration (no servers, schema, retention or measure), so the
// collector measures nothing for it; the report says so. An entry whose
// dataset now exists must be promoted to a collected contract.
package wanted

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"regexp"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/contract"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/strict"
)

// Statuses: wanted is a dataset we can build or fetch for free; priced is a
// paid source with a price and no purchase (operator decision, 2026-12-06);
// bought is a source paid for whose data is in files, or in a database the
// collector does not read, until it has contracts of its own.
const (
	StatusWanted = "wanted"
	StatusPriced = "priced"
	PricedPrefix = "priced, not bought"
	StatusBought = "bought"
	BoughtPrefix = "bought: "
)

// Labels every wanted entry carries, in report order.
var Labels = []string{
	"source", "cost", "servesPlan", "priority", "backfillable", "owner",
	"gate", "measurement", "appearsAs",
}

// Entry is one wanted dataset.
type Entry struct {
	Path        string            `yaml:"-"`
	RelPath     string            `yaml:"-"`
	APIVersion  string            `yaml:"apiVersion"`
	Kind        string            `yaml:"kind"`
	ID          string            `yaml:"id"`
	Name        string            `yaml:"name"`
	Version     string            `yaml:"version"`
	Status      string            `yaml:"status"`
	Domain      string            `yaml:"domain"`
	Description map[string]string `yaml:"description"`
	Custom      []contract.Prop   `yaml:"customProperties"`
}

// Label returns a customProperties value.
func (e *Entry) Label(name string) (any, bool) {
	for _, p := range e.Custom {
		if p.Property == name {
			return p.Value, true
		}
	}
	return nil, false
}

func (e *Entry) mapLabel(name string) map[string]any {
	v, _ := e.Label(name)
	m, _ := v.(map[string]any)
	return m
}

// Field returns one string key of a map label, "" when absent.
func (e *Entry) Field(label, key string) string {
	s, _ := e.mapLabel(label)[key].(string)
	return s
}

// Rank is the order the report uses: the operator's override when one is
// set, else the rank from phase 1c/1g. 0 when neither is readable.
func (e *Entry) Rank() int {
	p := e.mapLabel("priority")
	if o, ok := p["override"].(map[string]any); ok {
		if n, ok := o["rank"].(int); ok {
			return n
		}
	}
	n, _ := p["rank"].(int)
	return n
}

// Overridden reports a priority the operator set.
func (e *Entry) Overridden() bool {
	_, ok := e.mapLabel("priority")["override"].(map[string]any)
	return ok
}

// AppearsAs lists what the dataset would be called once it exists.
func (e *Entry) AppearsAs() (streams, tables, subjects []string) {
	m := e.mapLabel("appearsAs")
	list := func(k string) []string {
		var out []string
		l, _ := m[k].([]any)
		for _, x := range l {
			if s, ok := x.(string); ok {
				out = append(out, s)
			}
		}
		return out
	}
	return list("streams"), list("tables"), list("subjectsLike")
}

// Watched is how many names check compares the entry against; 0 means check
// cannot see the dataset arrive and it is promoted by hand.
func (e *Entry) Watched() int {
	s, t, u := e.AppearsAs()
	return len(s) + len(t) + len(u)
}

// Load reads one entry, rejecting any key outside the subset: a source
// declaration (servers, schema, slaProperties) is a key it does not have.
func Load(p string) (*Entry, error) {
	b, err := os.ReadFile(p)
	if err != nil {
		return nil, err
	}
	var e Entry
	if err := strict.YAML(b, &e, true); err != nil {
		return nil, fmt.Errorf("%s: %w", p, err)
	}
	e.Path = p
	return &e, nil
}

// LoadAll reads every *.yaml in data-contracts/wanted/, sorted by path. A
// missing directory is no entries.
func LoadAll(dir string) ([]*Entry, error) {
	wd := filepath.Join(dir, contract.WantedDir)
	// Only a missing wanted/ is no entries; an error reading anything below it is an error.
	if _, err := os.Stat(wd); errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	var paths []string
	var errs []error
	err := filepath.WalkDir(wd, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		switch {
		case strings.HasSuffix(p, ".yaml"):
			paths = append(paths, p)
		default:
			errs = append(errs, fmt.Errorf("%s: only .yaml files are read here", p))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Strings(paths)
	root := filepath.Dir(filepath.Clean(dir))
	var out []*Entry
	for _, p := range paths {
		e, err := Load(p)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		if r, err := filepath.Rel(root, p); err == nil {
			e.RelPath = filepath.ToSlash(r)
		}
		out = append(out, e)
	}
	return out, errors.Join(errs...)
}

// Validate returns every problem with one entry.
func Validate(e *Entry) []string {
	var probs []string
	add := func(f string, a ...any) { probs = append(probs, fmt.Sprintf(f, a...)) }
	if e.APIVersion != "v3.2.0" {
		add("apiVersion %q, want v3.2.0", e.APIVersion)
	}
	if e.Kind != "DataContract" {
		add("kind %q, want DataContract", e.Kind)
	}
	for k, v := range map[string]string{"id": e.ID, "name": e.Name, "version": e.Version} {
		if v == "" {
			add("missing %s", k)
		}
	}
	if !strings.HasPrefix(e.ID, "wanted.") {
		add("id %q must start with \"wanted.\"", e.ID)
	}
	if !idShape.MatchString(e.ID) {
		add("id %q must be dot-separated words of letters, digits, - and _", e.ID)
	}
	if !nameShape.MatchString(e.Name) {
		add("name %q must be a word of letters, digits and _, starting with a letter (it is a link and a heading in REPORT.md)", e.Name)
	}
	if e.Status != StatusWanted && e.Status != StatusPriced && e.Status != StatusBought {
		add("status %q, want %s, %s or %s", e.Status, StatusWanted, StatusPriced, StatusBought)
	}
	if e.Description["purpose"] == "" {
		add("missing description.purpose")
	}
	known := map[string]bool{}
	for _, l := range Labels {
		known[l] = true
	}
	seen := map[string]bool{}
	for _, p := range e.Custom {
		if seen[p.Property] {
			add("label %s given twice", p.Property)
		}
		seen[p.Property] = true
		if !known[p.Property] {
			// measure, readers, retention...: what a held dataset has and a wanted one cannot.
			add("label %s is not a wanted label: a wanted entry has no source declaration", p.Property)
		}
	}
	for _, l := range Labels {
		v, ok := e.Label(l)
		if !ok || (contract.Empty(v) && l != "appearsAs") {
			add("missing label %s", l)
		}
	}
	probs = append(probs, e.validateShapes()...)
	return probs
}

func (e *Entry) validateShapes() []string {
	var probs []string
	add := func(f string, a ...any) { probs = append(probs, fmt.Sprintf(f, a...)) }
	// strs: the map's keys, each a non-empty string (write "unknown" when unlooked-at).
	strs := func(label string, keys ...string) {
		v, ok := e.Label(label)
		if !ok {
			return
		}
		m, isMap := v.(map[string]any)
		if !isMap {
			add("%s must be a map with %s", label, strings.Join(keys, ", "))
			return
		}
		allowed := map[string]bool{}
		for _, k := range keys {
			allowed[k] = true
			if s, _ := m[k].(string); strings.TrimSpace(s) == "" {
				add("%s.%s must be a non-empty string (write unknown when nobody has looked)", label, k)
			}
		}
		for k := range m {
			if !allowed[k] {
				add("%s has unknown key %q", label, k)
			}
		}
	}
	strs("source", "what", "where", "terms")
	strs("owner", "collector", "storage", "scoped")
	for _, l := range []string{"gate", "measurement"} {
		if v, ok := e.Label(l); ok {
			if s, isStr := v.(string); !isStr || strings.TrimSpace(s) == "" {
				add("%s must be a non-empty string", l)
			}
		}
	}
	if v, ok := e.Label("servesPlan"); ok {
		m, isMap := v.(map[string]any)
		if !isMap {
			add("servesPlan must be a map with plan")
		} else if s, _ := m["plan"].(string); strings.TrimSpace(s) == "" {
			add("servesPlan.plan must be a non-empty string")
		}
	}
	if v, ok := e.Label("backfillable"); ok {
		m, isMap := v.(map[string]any)
		ans, _ := m["answer"].(string)
		if !isMap || (ans != "yes" && ans != "no" && ans != "unknown") {
			add("backfillable must be { answer: yes|no|unknown, reason: ... }")
		} else if s, _ := m["reason"].(string); strings.TrimSpace(s) == "" {
			add("backfillable.reason must be a non-empty string")
		}
	}
	if v, ok := e.Label("cost"); ok {
		s, _ := v.(string)
		priced, bought := strings.HasPrefix(s, PricedPrefix), strings.HasPrefix(s, BoughtPrefix)
		switch {
		case s != "free" && s != "unknown" && !priced && !bought:
			add("cost %q must be free, unknown, or start with %q or %q", s, PricedPrefix, BoughtPrefix)
		case bought != (e.Status == StatusBought):
			add("status %s and a cost that starts with %q go together", StatusBought, BoughtPrefix)
		case priced && e.Status != StatusPriced:
			add("cost says %q, so status must be %s, not %q", PricedPrefix, StatusPriced, e.Status)
		case !priced && e.Status == StatusPriced:
			add("status %s needs a cost that starts with %q", StatusPriced, PricedPrefix)
		}
	}
	if v, ok := e.Label("priority"); ok {
		m, isMap := v.(map[string]any)
		if !isMap {
			add("priority must be { rank, basis, override }")
		} else {
			if n, ok := m["rank"].(int); !ok || n < 1 {
				add("priority.rank must be a whole number from 1")
			}
			if s, _ := m["basis"].(string); strings.TrimSpace(s) == "" {
				add("priority.basis must say where the rank comes from")
			}
			switch o := m["override"].(type) {
			case string:
				if o != "none" {
					add("priority.override must be none or { rank, by, date, reason }")
				}
			case map[string]any:
				if n, ok := o["rank"].(int); !ok || n < 1 {
					add("priority.override.rank must be a whole number from 1")
				}
				for _, k := range []string{"by", "date", "reason"} {
					if s, _ := o[k].(string); strings.TrimSpace(s) == "" {
						add("priority.override.%s must be a non-empty string", k)
					}
				}
			default:
				add("priority.override must be none or { rank, by, date, reason }")
			}
			for k := range m {
				if k != "rank" && k != "basis" && k != "override" {
					add("priority has unknown key %q", k)
				}
			}
		}
	}
	if v, ok := e.Label("appearsAs"); ok {
		m, isMap := v.(map[string]any)
		if !isMap {
			add("appearsAs must be { streams: [], tables: [], subjectsLike: [] }")
		} else {
			for _, k := range []string{"streams", "tables", "subjectsLike"} {
				l, isList := m[k].([]any)
				if !isList {
					add("appearsAs.%s must be a list (empty when the dataset will have no such name)", k)
				}
				for _, x := range l {
					if s, _ := x.(string); strings.TrimSpace(s) == "" {
						add("appearsAs.%s has an entry that is not a non-empty string", k)
					}
				}
			}
			for k := range m {
				if k != "streams" && k != "tables" && k != "subjectsLike" {
					add("appearsAs has unknown key %q", k)
				}
			}
			for _, t := range stringList(m["tables"]) {
				if !relationShape.MatchString(t) {
					add("appearsAs.tables %q must be schema.name, of letters, digits, _ and $", t)
				}
			}
			for _, st := range stringList(m["streams"]) {
				if !streamShape.MatchString(st) {
					add("appearsAs.streams %q must be a stream name of letters, digits, - and _", st)
				}
			}
			for _, p := range stringList(m["subjectsLike"]) {
				if err := ValidSubjectPattern(p); err != nil {
					add("appearsAs.subjectsLike %q: %v", p, err)
				}
			}
		}
	}
	return probs
}

func stringList(v any) []string {
	var out []string
	l, _ := v.([]any)
	for _, x := range l {
		if s, ok := x.(string); ok {
			out = append(out, s)
		}
	}
	return out
}

// Existing is every name that shows a dataset is held: what a wanted entry
// must not already have.
type Existing struct {
	Streams  map[string]string // stream name -> where it is seen
	Tables   map[string]string // schema.name -> where it is seen
	Subjects map[string]string // subject or physical name in a collected contract -> contract
	Names    map[string]string // a collected contract's name or id -> its file
}

// Promoted lists the entries whose dataset now exists, in the words check prints.
func Promoted(es []*Entry, ex Existing) []string {
	var out []string
	for _, e := range es {
		streams, tables, subjects := e.AppearsAs()
		hit := func(kind, name, where string) {
			out = append(out, fmt.Sprintf("%s: wanted dataset %s now exists as %s %s (%s): promote it to a collected contract and delete the wanted entry", e.RelPath, e.Name, kind, name, where))
		}
		for _, s := range streams {
			if w, ok := ex.Streams[s]; ok {
				hit("stream", s, w)
			}
		}
		for _, t := range tables {
			if w, ok := ex.Tables[t]; ok {
				hit("table or view", t, w)
			}
		}
		names := make([]string, 0, len(ex.Subjects))
		for n := range ex.Subjects {
			names = append(names, n)
		}
		sort.Strings(names)
		for _, pat := range subjects {
			for _, n := range names {
				if subjectWithin(n, pat) {
					hit("subject", n, ex.Subjects[n])
				}
			}
		}
		for _, k := range []string{e.Name, e.ID} {
			if w, ok := ex.Names[strings.ToLower(k)]; ok && k != "" {
				hit("contract", k, w)
			}
		}
	}
	sort.Strings(out)
	return out
}

// Duplicates lists entries that share an id or a name.
func Duplicates(es []*Entry) []string {
	var out []string
	ids, names := map[string]string{}, map[string]string{}
	for _, e := range es {
		if p, ok := ids[e.ID]; ok {
			out = append(out, fmt.Sprintf("%s: id %s also used by %s", e.RelPath, e.ID, p))
		}
		ids[e.ID] = e.RelPath
		if p, ok := names[strings.ToLower(e.Name)]; ok {
			out = append(out, fmt.Sprintf("%s: name %s also used by %s", e.RelPath, e.Name, p))
		}
		names[strings.ToLower(e.Name)] = e.RelPath
	}
	return append(out, sharedSignals(es)...)
}

// sharedSignals lists names that two wanted entries both watch. Promotion
// takes any one appearsAs name as proof that the dataset arrived, so a stream,
// table or subject family that carries a second dataset would promote the
// entry still waiting when the other one ships (the EDGAR stream carries
// statements and insiders, built by different phases). Each entry watches
// only names its own dataset alone produces.
func sharedSignals(es []*Entry) []string {
	var out []string
	type seen struct{ kind, name, path string }
	var all []seen
	for _, e := range es {
		streams, tables, subjects := e.AppearsAs()
		for _, n := range streams {
			all = append(all, seen{"stream", n, e.RelPath})
		}
		for _, n := range tables {
			all = append(all, seen{"table", n, e.RelPath})
		}
		for _, n := range subjects {
			all = append(all, seen{"subject", n, e.RelPath})
		}
	}
	for i, a := range all {
		for _, b := range all[i+1:] {
			if a.kind != b.kind || a.path == b.path {
				continue
			}
			same := a.name == b.name
			if a.kind == "subject" {
				same = subjectsIntersect(a.name, b.name)
			}
			if same {
				out = append(out, fmt.Sprintf("%s: appearsAs %s %s overlaps %s %s in %s: a shared name would promote both entries when either dataset ships", b.path, b.kind, b.name, a.kind, a.name, a.path))
			}
		}
	}
	return out
}

// subjectsIntersect reports whether some concrete subject matches both
// patterns (same token rules as subjectWithin): edgar.*.filing and
// edgar.statements.* both match edgar.statements.filing though neither
// contains the other.
func subjectsIntersect(a, b string) bool {
	x, y := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; ; i++ {
		inX, inY := i < len(x), i < len(y)
		switch {
		case inX && x[i] == ">":
			return inY // > needs one or more tokens: the other pattern has one here
		case inY && y[i] == ">":
			return inX
		case !inX && !inY:
			return true
		case !inX || !inY:
			return false
		case x[i] == "*" || y[i] == "*" || x[i] == y[i]:
			continue
		default:
			return false
		}
	}
}

// subjectWithin reports whether every subject the collected subject p can
// match, p being a concrete subject or a narrower pattern, lies inside the
// family w names: tokens split on dots, * is exactly one token and > (last)
// one or more. A collected pattern broader than the wanted family is routing
// (a stream that accepts events.> holds no listing data because of it), so it
// is not evidence that the dataset arrived.
func subjectWithin(p, w string) bool {
	x, y := strings.Split(p, "."), strings.Split(w, ".")
	for i := 0; ; i++ {
		switch {
		case i < len(y) && y[i] == ">":
			return i < len(x) // > takes one or more tokens, whatever they are
		case i == len(x) && i == len(y):
			return true
		case i >= len(x) || i >= len(y):
			return false
		case x[i] == ">":
			return false // p matches more than w's single token here
		case y[i] == "*" || x[i] == y[i]:
			continue
		default:
			return false
		}
	}
}

var (
	idShape       = regexp.MustCompile(`^[a-z0-9_-]+(\.[a-z0-9_-]+)*$`)
	nameShape     = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9_]*$`)
	relationShape = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_$]*\.[A-Za-z_][A-Za-z0-9_$]*$`)
	streamShape   = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
	tokenShape    = regexp.MustCompile(`^[A-Za-z0-9_-]+$`)
)

// ValidSubjectPattern checks a NATS-style subject or pattern: dot-separated
// tokens of letters, digits, - and _, where a token may instead be * (one
// token) or, last, > (one or more).
func ValidSubjectPattern(p string) error {
	toks := strings.Split(p, ".")
	for i, t := range toks {
		switch {
		case t == "":
			return errors.New("has an empty token")
		case t != "*" && t != ">" && !tokenShape.MatchString(t):
			return errors.New("a token must be letters, digits, - and _, or * or >")
		case t == ">" && i != len(toks)-1:
			return errors.New("> must be the last token")
		}
	}
	return nil
}
