package snapshot

import (
	"fmt"
	"io"
	"reflect"
	"regexp"
	"time"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// Seal is the checkpoint between a snapshot and anything that writes or
// renders it, run on what collect produced and on a measured.json read
// back from disk (which may be old or edited by hand). It walks the
// snapshot and replaces whatever fails its check:
//
//   - every value.Value: valid state, kind and reason, the right shape for
//     its kind, a word in its set, a name of its kind's shape and, for
//     streams, consumers and subjects, declared by a contract (decl);
//   - every value.Fact: a key with a phrase and exactly its slots; a fact
//     that fails is dropped, since its words cannot be trusted;
//   - every source.Problem: a read id of the collector's shape and a fixed kind;
//   - the only plain strings: CollectedAt (RFC 3339), Selector, and map keys
//     (contract ids, job setting names).
//
// A value that fails becomes withheld (a name or word) or not read; Seal
// over sealed data changes nothing. It returns how many it changed, and
// logs each, original included, to log (the local log, never committed).
func Seal(s *Snapshot, decl *value.Declared, log io.Writer) int {
	sl := &sealer{names: value.Names{D: decl}, log: log}
	sl.walk(reflect.ValueOf(s), "Snapshot")
	return sl.changed
}

type sealer struct {
	names   value.Names
	log     io.Writer
	changed int
}

var (
	reSelector = regexp.MustCompile(`^[a-z0-9-]+\|[A-Za-z0-9_.,/: *>-]*\|[A-Za-z0-9_.]*$`)
	reID       = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$`)
	valueType  = reflect.TypeOf(value.Value{})
	factType   = reflect.TypeOf(value.Fact{})
	probType   = reflect.TypeOf(source.Problem{})
)

func (s *sealer) note(where, what string, orig any) {
	s.changed++
	if s.log != nil {
		fmt.Fprintf(s.log, "sealed %s: %s (%v)\n", where, what, orig)
	}
}

// fix returns v if it passes, else its replacement. A name is re-checked
// against the declarations, so a snapshot made before a contract was
// removed loses that contract's names.
func (s *sealer) fix(v value.Value, where string) value.Value {
	if ps := value.Check(v); len(ps) > 0 {
		s.note(where, fmt.Sprint(ps), v)
		k := v.Kind
		if !value.ValidKind(k) {
			k = value.Count
		}
		r := value.Unread(k, value.Missing)
		if k == value.Word || k == value.Name {
			r = value.Value{State: value.Withheld, Kind: k, Set: v.Set, Why: value.Unreviewed}
			if (k == value.Word && !validWordSet(v.Set)) || (k == value.Name && !validNameKind(v.Set)) {
				r = value.Unread(value.Count, value.Missing)
			}
		}
		if k == value.List {
			r = value.ListOf()
		}
		return r
	}
	if v.Kind == value.Name && v.State == value.Measured {
		scope := "" // consumers and subjects are checked against every stream's declarations
		if n := s.names.N(value.NameKind(v.Set), v.Text, scope); n.State != value.Measured && !s.anyStream(v) {
			s.note(where, "name not declared", v.Text)
			return n
		}
	}
	if v.Kind == value.List {
		for i, it := range v.Items {
			v.Items[i] = s.fix(it, where)
		}
	}
	return v
}

// anyStream reports a consumer or subject that some stream's contract
// declares (the snapshot does not keep which stream a name was read for
// beside it, so the offline check is the union).
func (s *sealer) anyStream(v value.Value) bool {
	d := s.names.D
	if d == nil {
		return false
	}
	var m map[string]map[string]bool
	switch value.NameKind(v.Set) {
	case value.NConsumer:
		m = d.Consumers
	case value.NSubject:
		m = d.Subjects
	default:
		return false
	}
	for _, names := range m {
		if names[v.Text] {
			return true
		}
	}
	return false
}

func validWordSet(set string) bool { _, ok := value.Words[set]; return ok }

func validNameKind(k string) bool {
	for _, x := range value.NameKinds() {
		if string(x) == k {
			return true
		}
	}
	return false
}

func (s *sealer) walk(v reflect.Value, where string) {
	for v.Kind() == reflect.Ptr || v.Kind() == reflect.Interface {
		if v.IsNil() {
			return
		}
		v = v.Elem()
	}
	switch v.Kind() {
	case reflect.Struct:
		switch v.Type() {
		case valueType:
			if v.CanSet() {
				v.Set(reflect.ValueOf(s.fix(v.Interface().(value.Value), where)))
			}
			return
		case factType:
			return // facts are handled as a slice, where one can be dropped
		case probType:
			if p := v.Interface().(source.Problem); !p.Valid() && v.CanSet() {
				s.note(where, "problem", p)
				v.Set(reflect.ValueOf(source.Problem{Read: "unknown", Kind: source.Shape}))
			}
			return
		}
		t := v.Type()
		for i := 0; i < t.NumField(); i++ {
			f := t.Field(i)
			if !f.IsExported() {
				continue
			}
			fv := v.Field(i)
			key := t.Name() + "." + f.Name
			switch {
			case fv.Kind() == reflect.String:
				s.str(fv, key)
			case fv.Kind() == reflect.Slice && fv.Type().Elem() == factType:
				s.facts(fv, key)
			case fv.Kind() == reflect.Slice:
				for j := 0; j < fv.Len(); j++ {
					s.walk(fv.Index(j).Addr(), key)
				}
			case fv.Kind() == reflect.Map:
				s.walkMap(fv, key)
			default:
				if fv.CanAddr() {
					s.walk(fv.Addr(), key)
				} else {
					s.walk(fv, key)
				}
			}
		}
	}
}

func (s *sealer) str(fv reflect.Value, key string) {
	cur := fv.String()
	ok := false
	switch key {
	case "Snapshot.CollectedAt":
		_, err := time.Parse(time.RFC3339, cur)
		ok = err == nil
	case "Dataset.Selector":
		ok = len(cur) <= 400 && reSelector.MatchString(cur)
	}
	if !ok {
		s.note(key, "string", cur)
		fv.SetString("(unreadable)")
	}
}

func (s *sealer) facts(fv reflect.Value, key string) {
	facts := fv.Interface().([]value.Fact)
	var keep []value.Fact
	for _, f := range facts {
		if ps := value.CheckFact(f); len(ps) > 0 {
			s.note(key, fmt.Sprint(ps), f.Key)
			continue
		}
		for n, a := range f.Args {
			f.Args[n] = s.fix(a, key+"."+string(f.Key))
		}
		if ps := value.CheckFact(f); len(ps) > 0 {
			s.note(key, fmt.Sprint(ps), f.Key)
			continue
		}
		keep = append(keep, f)
	}
	if len(keep) != len(facts) {
		fv.Set(reflect.ValueOf(keep))
	}
}

func (s *sealer) walkMap(mv reflect.Value, key string) {
	if mv.IsNil() {
		return
	}
	for _, k := range mv.MapKeys() {
		ks := k.String()
		okKey := false
		switch key {
		case "Snapshot.Datasets":
			okKey = reID.MatchString(ks)
		case "Job.Settings":
			okKey = value.InSet("job.setting", ks)
		}
		val := mv.MapIndex(k)
		if !okKey {
			s.note(key, "map key", ks)
			mv.SetMapIndex(k, reflect.Value{})
			continue
		}
		switch val.Type() {
		case valueType:
			mv.SetMapIndex(k, reflect.ValueOf(s.fix(val.Interface().(value.Value), key)))
		default:
			s.walk(val, key)
		}
	}
}
