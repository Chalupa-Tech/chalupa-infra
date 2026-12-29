// Package contract loads and validates the data contract files under
// data-contracts/: a subset of ODCS v3.2.0 with our labels in
// customProperties (data-contracts/README.md).
package contract

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/strict"
)

// Labels every contract must carry, in report order; replay only where
// needsReplay says so.
var Labels = []string{
	"replaceability", "replay", "producer", "transport", "readers", "clock", "policy",
	"aging", "quality", "backup", "lossSignal", "alerts", "sensitivity", "measure",
}

// needsReplay: the measure kinds that are a table, view or stream, whose rows
// a recovery could try to get back from NATS.
var needsReplay = map[string]bool{
	"hypertable": true, "table": true, "cagg": true, "view": true, "nats-stream": true,
}

// replayForm: `none`, `full` or `window <N>h|d`, then the reason in brackets.
var replayForm = regexp.MustCompile(`^(none|full|window [1-9][0-9]*[hd]) \((.*\S.*)\)$`)

var replaySource = regexp.MustCompile(`^stream ([A-Za-z0-9_-]+)\b`)

// MeasureKinds the collector knows how to read.
var MeasureKinds = map[string]bool{
	"hypertable": true, "table": true, "cagg": true, "view": true,
	"nats-stream": true, "victoriametrics": true, "victorialogs": true,
	"victoriatraces": true, "pvc": true, "cnpg-backup": true, "cronjob": true,
	"etcd-snapshots": true,
}

var replaceabilityValues = []string{"irreplaceable", "refetchable-until", "derived", "operational", "buffer"}

type Contract struct {
	Path        string            `yaml:"-"`
	RelPath     string            `yaml:"-"` // from the repository root, set by LoadAll
	APIVersion  string            `yaml:"apiVersion"`
	Kind        string            `yaml:"kind"`
	ID          string            `yaml:"id"`
	Name        string            `yaml:"name"`
	Version     string            `yaml:"version"`
	Status      string            `yaml:"status"`
	Domain      string            `yaml:"domain"`
	Description map[string]string `yaml:"description"`
	Servers     []map[string]any  `yaml:"servers"`
	Schema      []Object          `yaml:"schema"`
	SLA         []map[string]any  `yaml:"slaProperties"`
	Custom      []Prop            `yaml:"customProperties"`
	Tags        []string          `yaml:"tags"`
}

type Object struct {
	ID           string           `yaml:"id"`
	Name         string           `yaml:"name"`
	PhysicalName string           `yaml:"physicalName"`
	PhysicalType string           `yaml:"physicalType"`
	LogicalType  string           `yaml:"logicalType"`
	Description  string           `yaml:"description"`
	Tags         []string         `yaml:"tags"`
	Properties   []map[string]any `yaml:"properties"`
}

type Prop struct {
	Property string `yaml:"property"`
	Value    any    `yaml:"value"`
}

// OnDisk is an error when the contract's file cannot be found.
func (c *Contract) OnDisk() error {
	_, err := os.Stat(c.Path)
	return err
}

// Measure is the parsed `measure` label.
type Measure struct {
	Kind       string
	Target     string
	TimeColumn string
}

// Selector is the measure as one string, kept with each measured dataset.
func (m Measure) Selector() string { return m.Kind + "|" + m.Target + "|" + m.TimeColumn }

// Label returns a customProperties value.
func (c *Contract) Label(name string) (any, bool) {
	for _, p := range c.Custom {
		if p.Property == name {
			return p.Value, true
		}
	}
	return nil, false
}

// Measure returns the parsed measure label (zero if absent or malformed).
func (c *Contract) Measure() Measure {
	v, _ := c.Label("measure")
	m, _ := v.(map[string]any)
	s := func(k string) string { x, _ := m[k].(string); return x }
	return Measure{Kind: s("kind"), Target: s("target"), TimeColumn: s("timeColumn")}
}

// Retention returns the live retention from slaProperties as written.
func (c *Contract) Retention() string {
	for _, p := range c.SLA {
		if p["property"] == "retention" {
			v := fmt.Sprint(p["value"])
			if u, ok := p["unit"]; ok {
				v += " " + fmt.Sprint(u)
			}
			return v
		}
	}
	return ""
}

// Store is the directory the contract sits in (nats, timescaledb, ...).
func (c *Contract) Store() string { return filepath.Base(filepath.Dir(c.Path)) }

// Relations lists the schema.name of every database object the contract
// covers, from schema[].physicalName (default schema public).
func (c *Contract) Relations() []string {
	var out []string
	for _, o := range c.Schema {
		n := o.PhysicalName
		if n == "" {
			continue
		}
		if !strings.Contains(n, ".") {
			n = "public." + n
		}
		out = append(out, n) // case kept: a quoted mixed-case name is a different table
	}
	return out
}

// TableNames lists the schema.name of the schema objects that are a table or
// a view, which is what a database contract holds beside its indexes and
// other objects: only these name a dataset.
func (c *Contract) TableNames() []string {
	var out []string
	for _, o := range c.Schema {
		if o.PhysicalName == "" || (o.PhysicalType != "table" && o.PhysicalType != "view") {
			continue
		}
		n := o.PhysicalName
		if !strings.Contains(n, ".") {
			n = "public." + n
		}
		out = append(out, n)
	}
	return out
}

// Load reads one contract, rejecting keys outside our subset.
func Load(path string) (*Contract, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var c Contract
	if err := strict.YAML(b, &c, true); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	c.Path = path
	return &c, nil
}

// WantedDir is the directory under data-contracts/ that holds wanted
// entries; LoadAll does not read it.
const WantedDir = "wanted"

// LoadAll reads every *.yaml under dir, sorted by path, except the wanted/ directory.
func LoadAll(dir string) ([]*Contract, error) {
	var paths []string
	var ymlErrs []error
	err := filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			// Wanted entries are datasets we do not hold: package wanted loads them.
			if filepath.Clean(p) == filepath.Join(dir, WantedDir) {
				return filepath.SkipDir
			}
			return nil
		}
		switch {
		case strings.HasSuffix(p, ".yaml"):
			paths = append(paths, p)
		case strings.HasSuffix(p, ".yml"):
			ymlErrs = append(ymlErrs, fmt.Errorf("%s: a .yml file is not read; use .yaml", p))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	sort.Strings(paths)
	var out []*Contract
	errs := ymlErrs
	root := filepath.Dir(filepath.Clean(dir))
	for _, p := range paths {
		c, err := Load(p)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		if r, err := filepath.Rel(root, p); err == nil {
			c.RelPath = filepath.ToSlash(r)
		}
		out = append(out, c)
	}
	return out, errors.Join(errs...)
}

// Proposed reports a contract written ahead of its dataset: status "proposed"
// means the migration or service that creates the dataset ships in the same
// change, so collect cannot see it yet. collect skips it and check does not
// ask for a measured.json entry; the change that follows the deploy sets the
// status to active and commits a collection.
func (c *Contract) Proposed() bool { return c.Status == "proposed" }

// Validate returns every problem with one contract.
func Validate(c *Contract) []string {
	var probs []string
	add := func(f string, a ...any) { probs = append(probs, fmt.Sprintf(f, a...)) }
	if c.APIVersion != "v3.2.0" {
		add("apiVersion %q, want v3.2.0", c.APIVersion)
	}
	if c.Kind != "DataContract" {
		add("kind %q, want DataContract", c.Kind)
	}
	for k, v := range map[string]string{"id": c.ID, "name": c.Name, "version": c.Version, "status": c.Status} {
		if v == "" {
			add("missing %s", k)
		}
	}
	if c.Description["purpose"] == "" {
		add("missing description.purpose")
	}
	if len(c.Servers) == 0 {
		add("missing servers")
	}
	if len(c.Schema) == 0 {
		add("missing schema")
	}
	if c.Retention() == "" {
		add("missing slaProperties retention")
	}
	stated := 0
	for i, p := range c.SLA {
		if p["property"] == "retention" {
			// one, of the whole dataset: Retention reads the first
			if stated++; stated > 1 || p["element"] != nil {
				add("slaProperties[%d]: a second retention, or one of a single element, is not read", i)
			}
		}
		for k := range p {
			if !slaKeys[k] {
				add("slaProperties[%d]: key %q is not an ODCS SLA key", i, k)
			}
		}
	}
	for _, k := range strayKeys(c) {
		add("key %q has a space in it, no value, or is not a string, or a list entry is empty: an unquoted comma in a flow mapping? quote the value", k)
	}
	seen := map[string]bool{}
	for _, p := range c.Custom {
		if seen[p.Property] {
			add("label %s given twice", p.Property)
		}
		seen[p.Property] = true
		if p.Property != "claims" && !slices.Contains(Labels, p.Property) {
			// a misspelt label would be read as one that is not there
			add("label %s is not one the register knows", p.Property)
		}
	}
	for _, l := range Labels {
		v, ok := c.Label(l)
		if l == "replay" && !needsReplay[c.Measure().Kind] {
			if ok {
				add("label replay is only for a table, view or stream")
			}
			continue
		}
		if !ok || Empty(v) {
			add("missing label %s", l)
		}
	}
	if v, ok := c.Label("replaceability"); ok {
		// One value, or a map of part -> value when parts differ.
		vals := []any{v}
		if m, isMap := v.(map[string]any); isMap {
			vals = vals[:0]
			for _, x := range m {
				vals = append(vals, x)
			}
		}
		for _, x := range vals {
			if s, _ := x.(string); !validReplaceability(s) {
				add("replaceability %q is not one of %v", Text(x), replaceabilityValues)
			}
		}
	}
	if v, ok := c.Label("replay"); ok && needsReplay[c.Measure().Kind] {
		// One value, or a map of part -> value, as replaceability.
		vals := []any{v}
		if m, isMap := v.(map[string]any); isMap {
			vals = vals[:0]
			for _, x := range m {
				vals = append(vals, x)
			}
		}
		for _, x := range vals {
			if s, _ := x.(string); !replayForm.MatchString(s) {
				add("replay %q is not `none (why)`, `full (why)` or `window <N>h|d (why)`", Text(x))
			}
		}
	}
	if v, ok := c.Label("lossSignal"); ok {
		mv, isMap := v.(map[string]any)
		if !isMap || Empty(mv["signal"]) || Empty(mv["alert"]) {
			add("lossSignal must be { signal: ..., alert: ... }")
		}
	}
	probs = append(probs, validatePolicy(c)...)
	probs = append(probs, validateClaims(c)...)
	if v, ok := c.Label("measure"); ok {
		mm, isMap := v.(map[string]any)
		if !isMap {
			add("measure must be a map")
		}
		for k, x := range mm {
			if k != "kind" && k != "target" && k != "timeColumn" {
				add("measure has unknown key %q", k)
			}
			if _, isStr := x.(string); !isStr {
				add("measure.%s must be a string", k)
			}
		}
	}
	m := c.Measure()
	if !MeasureKinds[m.Kind] {
		add("measure kind %q unknown", m.Kind)
	}
	if m.Target == "" {
		add("measure target missing")
	}
	switch m.Kind {
	case "pvc", "cnpg-backup", "cronjob":
		if parts := strings.Split(m.Target, "/"); len(parts) != 2 || parts[0] == "" || parts[1] == "" {
			add("measure target %q must be namespace/name", m.Target)
		}
	case "hypertable", "table", "cagg", "view":
		if !strings.Contains(m.Target, ".") {
			add("measure target %q must be schema.name", m.Target)
		}
		if m.Kind == "hypertable" && m.TimeColumn == "" {
			add("hypertable measure needs timeColumn")
		}
		found := false
		for _, r := range c.Relations() {
			if r == m.Target {
				found = true
			}
		}
		if !found {
			add("measure target %s is not a schema physicalName", m.Target)
		}
	}
	return probs
}

// replayValues are the label's values: one, or one per part.
func replayValues(c *Contract) []string {
	v, ok := c.Label("replay")
	if !ok {
		return nil
	}
	vals := []any{v}
	if m, isMap := v.(map[string]any); isMap {
		vals = vals[:0]
		for _, x := range m {
			vals = append(vals, x)
		}
	}
	out := make([]string, len(vals))
	for i, x := range vals {
		out[i] = Text(x)
	}
	sort.Strings(out)
	return out
}

// replayStream is the stream a window or full value names first in its
// reason, and its length in seconds (0 for full); ok is false for `none` and
// for a malformed value.
func replayStream(value string) (name string, sec float64, ok bool) {
	form := replayForm.FindStringSubmatch(value)
	if form == nil || form[1] == "none" {
		return "", 0, false
	}
	if window, isWindow := strings.CutPrefix(form[1], "window "); isWindow {
		sec, _, _ = Seconds(window)
	}
	if m := replaySource.FindStringSubmatch(form[2]); m != nil {
		name = m[1]
	}
	return name, sec, true
}

// CheckReplay refuses a window or full that no stream offers: every one names
// a stream that has a contract with the same replay, and that the dataset's
// transport names; a stream's own is the max age it claims once, on a stream
// that is not a work queue.
func CheckReplay(cs []*Contract) []string {
	streams := map[string]*Contract{}
	for _, c := range cs {
		if m := c.Measure(); m.Kind == "nats-stream" {
			streams[m.Target] = c
		}
	}
	var probs []string
	for _, c := range cs {
		for _, v := range replayValues(c) {
			name, sec, ok := replayStream(v)
			if !ok {
				continue
			}
			add := func(f string, a ...any) {
				probs = append(probs, fmt.Sprintf("%s: replay %q: ", c.RelPath, v)+fmt.Sprintf(f, a...))
			}
			source := streams[name]
			if source == nil {
				add("the reason does not start with `stream <NAME>` of a stream contract")
				continue
			}
			if source != c {
				transport, _ := c.Label("transport")
				if !regexp.MustCompile(`stream ` + regexp.QuoteMeta(name) + `\b`).MatchString(Text(transport)) {
					add("transport does not name stream %s", name)
				}
				if !slices.ContainsFunc(replayValues(source), func(s string) bool {
					_, have, ok := replayStream(s)
					return ok && have == sec
				}) {
					add("stream %s does not offer it", name)
				}
				continue
			}
			claimed := func(measure string) (out []string) {
				claims, _ := c.Claims()
				for _, cl := range claims {
					if cl.Measure == measure {
						out = append(out, Text(cl.Equals))
					}
				}
				return out
			}
			if r := claimed("stream.config.retention"); len(r) != 1 || r[0] == "workqueue" {
				add("needs one claim of stream.config.retention, not workqueue; has %v", r)
			}
			if sec == 0 {
				continue
			}
			age := claimed("stream.config.maxAge")
			if len(age) == 1 {
				if have, unlimited, ok := Seconds(age[0]); ok && !unlimited && have == sec {
					continue
				}
			}
			add("the window is not the one claimed stream.config.maxAge; has %v", age)
		}
	}
	sort.Strings(probs)
	return probs
}

// validatePolicy checks the policy label as it is written: a plain value, or a map whose retention and compression are each
// a string or a { declared, live } map that has a live key.
func validatePolicy(c *Contract) []string {
	v, ok := c.Label("policy")
	if !ok {
		return nil
	}
	var probs []string
	switch x := v.(type) {
	case string:
	case map[string]any:
		for k, e := range x {
			if m, isMap := e.(map[string]any); isMap {
				if _, has := m["live"]; !has {
					probs = append(probs, fmt.Sprintf("policy.%s is a map without a live key", k))
				}
			}
		}
	default:
		probs = append(probs, "policy must be a string or a map with retention and compression, each with a live value")
	}
	sort.Strings(probs)
	return probs
}

var slaKeys = map[string]bool{"id": true, "property": true, "value": true, "valueExt": true, "unit": true,
	"element": true, "driver": true, "description": true, "scheduler": true, "schedule": true}

// strayKeys finds map keys with a space in them anywhere in the labels, the
// SLA and the schema properties: in our files that only happens when an
// unquoted comma splits a flow-mapping value into a new key.
func strayKeys(c *Contract) []string {
	var out []string
	var walk func(v any)
	walk = func(v any) {
		switch x := v.(type) {
		case map[string]any:
			for k, e := range x {
				if strings.Contains(k, " ") || e == nil {
					out = append(out, k)
				}
				walk(e)
			}
		case map[any]any:
			for k, e := range x {
				out = append(out, fmt.Sprintf("%v (not a string key)", k))
				walk(e)
			}
		case []any:
			for i, e := range x {
				if e == nil {
					out = append(out, fmt.Sprintf("list entry %d (empty)", i+1))
				}
				walk(e)
			}
		}
	}
	for _, p := range c.Custom {
		walk(p.Value)
	}
	for _, p := range c.SLA {
		walk(map[string]any(p))
	}
	for _, o := range c.Schema {
		for _, p := range o.Properties {
			walk(map[string]any(p))
		}
	}
	sort.Strings(out)
	return out
}

func validReplaceability(s string) bool {
	for _, r := range replaceabilityValues {
		if s == r || strings.HasPrefix(s, r+" ") {
			return true
		}
	}
	return false
}

// Empty reports a label value with nothing in it.
func Empty(v any) bool {
	switch x := v.(type) {
	case nil:
		return true
	case string:
		return strings.TrimSpace(x) == ""
	case []any:
		return len(x) == 0
	case map[string]any:
		return len(x) == 0
	}
	return false
}

// Text renders a label value on one line: lists joined by "; ",
// maps as "k: v" pairs in key order.
func Text(v any) string {
	switch x := v.(type) {
	case nil:
		return ""
	case string:
		return x
	case []any:
		parts := make([]string, 0, len(x))
		for _, e := range x {
			parts = append(parts, Text(e))
		}
		return strings.Join(parts, "; ")
	case map[string]any:
		keys := make([]string, 0, len(x))
		for k := range x {
			keys = append(keys, k)
		}
		sort.Slice(keys, func(i, j int) bool {
			ri, rj := keyRank(keys[i]), keyRank(keys[j])
			if ri != rj {
				return ri < rj
			}
			return keys[i] < keys[j]
		})
		parts := make([]string, 0, len(keys))
		for _, k := range keys {
			inner := Text(x[k])
			if _, isMap := x[k].(map[string]any); isMap {
				inner = "(" + inner + ")"
			}
			parts = append(parts, k+": "+inner)
		}
		return strings.Join(parts, ", ")
	}
	return fmt.Sprint(v)
}

// keyOrder puts the keys of our labels in reading order; others follow
// alphabetically.
var keyOrder = []string{"tier", "until", "after", "signal", "alert", "event", "receipt", "declared", "live", "retention", "compression"}

func keyRank(k string) int {
	for i, o := range keyOrder {
		if o == k {
			return i
		}
	}
	return len(keyOrder)
}

// IsNone reports a value that says there is nothing: "none" or a list
// whose only entries start with "none".
func IsNone(v any) bool {
	switch x := v.(type) {
	case string:
		return strings.HasPrefix(strings.ToLower(strings.TrimSpace(x)), "none")
	case []any:
		if len(x) == 0 {
			return true
		}
		for _, e := range x {
			if !IsNone(e) {
				return false
			}
		}
		return true
	}
	return false
}

// LossSignal returns the signal and alert parts of the lossSignal label.
func (c *Contract) LossSignal() (signal, alert any) {
	v, _ := c.Label("lossSignal")
	m, _ := v.(map[string]any)
	return m["signal"], m["alert"]
}

// IsUnknown reports a value that is, or starts with, "unknown".
func IsUnknown(v any) bool {
	s, ok := v.(string)
	return ok && strings.HasPrefix(strings.ToLower(strings.TrimSpace(s)), "unknown")
}
