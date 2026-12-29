package source

import (
	"go/importer"
	"go/token"
	"go/types"
	"sort"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/gosrc"
)

// Recipes in collect read a response only through what this package
// exports, so the read layer's boundary is its exported API: no exported
// function, method or field may hand out response content as a bare Go
// value (text, a number, a flag, a map or list of those) with no state.
// Each that does is listed here with why it carries no response content;
// a new one fails until it is listed, and a listed one that is gone fails
// too, so the list only shrinks (Codex review 345 #14).
// presence is every function whose last bool says only that the result
// before it is there.
var presence = map[string]bool{"Doc.EnumMap": true, "Doc.Object": true, "Doc.One": true, "Doc.Token": true,
	"Filter": true, "Group": true, "PodOf": true, "Self": true}

var rawAllowed = map[string]string{
	"ByJoined":                 "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Decode":                   "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Doc.JoinedName":           "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Families.Sum":             "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Families.LabelBytes":      "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Families.LabelWord":       "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Fetcher.KubeSelect":       "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Fetcher.Scraped":          "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Vector.AggregateOf":       "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Vector.OneLabelOf":        "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Vector.PinnedAggregateOf": "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Vector.PinnedOneLabelOf":  "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Vector.ScalarOf":          "it reads the names, labels or bytes it is given, and writes nothing into them",
	"Answering":                "a fake cluster, for tests: it takes this program's own function",
	"Ident.String":             "a quoted name made from this program's text",
	"Problem.Kind":             "this program's own word for what went wrong, never a response's",
	"Cluster":                  "it writes kubectl's own words for a failure to this program's log",
	"Endpoint.Proxy":           "a request path to the Service proven to lead to the store's pod: collect only asks it",
	"Monitor.Container":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Monitor.Namespace":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Monitor.Pod":              "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Monitor.Port":             "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"EvalAt":                   "this program's own clock",
	"Fetcher.Log":              "where this program logs",
	"Fetcher.Rows":             "the checks' reads, which state each field's shape themselves: collect's static check refuses a call",
	"Fetcher.NATSServerID":     "an identity the fetcher proved (/varz and /jsz agreed): collect only puts it in a selector and the labels a series must carry",
	"CSIHandle":                "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Call.Access":              "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Call.Args":                "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Call.Read":                "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Claims":                   "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Copy.Server":              "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Doc.Access":               "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Doc.Detail":               "field problems for the local log only",
	"Doc.OK":                   "whether the document read whole: the state, not content",
	"Families.Names":           "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Families.Read":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Fetcher.At":               "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Fetcher.LogText":          "whether the required field was there: a state, not content",
	"Fetcher.Lookback":         "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Fetcher.Moved":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Guard.OID":                "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Guard.Target":             "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Guard.TimeCol":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Index.Keys":               "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Index.Whole":              "whether the index is whole: the state, not content",
	"Leader":                   "named says whether the copies agree on a leader not among them: a state, not content",
	"Literal":                  "SQL quoting of this program's text",
	"NodeIP":                   "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"PairByHost":               "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Problem.Read":             "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Problem.Valid":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Problem.Words":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Ref.Kind":                 "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Ref.Name":                 "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Ref.UID":                  "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Cluster":              "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Kind":                 "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Group":                "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Name":                 "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"SQL.Container":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"SQL.Database":             "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"SQL.Namespace":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"SQL.Pod":                  "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Vector.Read":              "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Vector.Values":            "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
}

func TestSourceExportsNoRawRead(t *testing.T) {
	fset := token.NewFileSet()
	files, err := gosrc.ParseDir(fset, ".")
	if err != nil {
		t.Fatal(err)
	}
	conf := types.Config{Importer: importer.ForCompiler(fset, "source", nil)}
	pkg, err := conf.Check("github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source", fset, files, nil)
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	check := func(name string, ts ...types.Type) {
		for _, x := range ts {
			if raw(x) {
				got = append(got, name)
				return
			}
		}
	}
	// a trailing bool after another result is the comma-ok presence flag
	// whose answer the first result carries, not content: of the functions
	// named here, and of no other
	flagged := map[string]bool{}
	results := func(name string, s *types.Signature) []types.Type {
		var out []types.Type
		n := s.Results().Len()
		for i := 0; i < n; i++ {
			x := s.Results().At(i).Type()
			if b, ok := x.(*types.Basic); ok && b.Kind() == types.Bool && i == n-1 && n > 1 && presence[name] {
				flagged[name] = true
				continue
			}
			out = append(out, x)
		}
		return out
	}
	// what a function takes can hand content out too: a callback given a
	// bare value, or a place to write one
	params := func(name string, sig *types.Signature) {
		for i := 0; i < sig.Params().Len(); i++ {
			if handsOut(sig.Params().At(i).Type()) {
				got = append(got, name)
				return
			}
		}
	}
	// every type reachable from the exported API, exported or not: a method
	// or field of an unexported type is there for whoever is handed one
	seenT := map[*types.Named]bool{}
	var visit func(x types.Type)
	fn := func(name string, sig *types.Signature) {
		check(name, results(name, sig)...)
		params(name, sig)
		visit(sig)
	}
	visit = func(x types.Type) {
		switch u := types.Unalias(x).(type) {
		case *types.Pointer:
			visit(u.Elem())
		case *types.Slice:
			visit(u.Elem())
		case *types.Array:
			visit(u.Elem())
		case *types.Map:
			visit(u.Key())
			visit(u.Elem())
		case *types.Chan:
			visit(u.Elem())
		case *types.Signature: // what it returns, and what a callback is given
			for _, t := range []*types.Tuple{u.Params(), u.Results()} {
				for i := 0; i < t.Len(); i++ {
					visit(t.At(i).Type())
				}
			}
		case *types.Struct:
			for i := 0; i < u.NumFields(); i++ {
				if u.Field(i).Exported() {
					visit(u.Field(i).Type())
				}
			}
		case *types.Named:
			if u.Obj().Pkg() != pkg || seenT[u] {
				return
			}
			seenT[u] = true
			n := u.Obj().Name()
			// the pointer's method set: every method, promoted ones too
			ms := types.NewMethodSet(types.NewPointer(u))
			for i := 0; i < ms.Len(); i++ {
				if m := ms.At(i).Obj(); m.Exported() {
					fn(n+"."+m.Name(), m.Type().(*types.Signature))
				}
			}
			if st, ok := u.Underlying().(*types.Struct); ok {
				for i := 0; i < st.NumFields(); i++ {
					if f := st.Field(i); f.Exported() {
						check(n+"."+f.Name(), f.Type())
						visit(f.Type())
					}
				}
			}
		}
	}
	sc := pkg.Scope()
	for _, n := range sc.Names() {
		o := sc.Lookup(n)
		if !o.Exported() {
			continue
		}
		switch o := o.(type) {
		case *types.Func:
			fn(n, o.Type().(*types.Signature))
		case *types.Var:
			check(n, o.Type())
			visit(o.Type())
		case *types.TypeName:
			visit(o.Type())
		}
	}
	sort.Strings(got)
	seen := map[string]bool{}
	for _, g := range got {
		if seen[g] {
			continue
		}
		seen[g] = true
		if _, ok := rawAllowed[g]; !ok {
			t.Errorf("source exports %s, which hands out a bare Go value", g)
		}
	}
	for k := range presence {
		if !flagged[k] {
			t.Errorf("presence lists %s, which returns no such flag", k)
		}
	}
	for k := range rawAllowed {
		if !seen[k] {
			t.Errorf("rawAllowed lists %s, which no longer hands out a bare value", k)
		}
	}
	if t.Failed() {
		t.Logf("all: %s", strings.Join(got, ", "))
	}
}

// raw is a type that carries a reading with no state: a basic type, a map,
// slice, array, channel or pointer of one, a function that returns one, or
// any of those under a name (a defined string is still text). A named
// struct says what it is, and its own exported fields are judged where it
// is declared; so does value's Value.
func raw(x types.Type) bool {
	switch u := types.Unalias(x).(type) {
	case *types.Named:
		if u.Obj().Pkg() == nil {
			return false // error: it goes to the log
		}
		if strings.HasSuffix(u.Obj().Pkg().Path(), "/internal/value") {
			return false // a reading with its state, or a word about one
		}
		if _, ok := u.Underlying().(*types.Struct); ok {
			// source's own is judged where it is declared; another's, a
			// time.Time or a struct of one of this program's packages, is
			// a place for bare text
			return !strings.HasSuffix(u.Obj().Pkg().Path(), "/internal/source")
		}
		return raw(u.Underlying())
	case *types.Basic:
		return true
	case *types.Pointer:
		return raw(u.Elem())
	case *types.Slice:
		return raw(u.Elem())
	case *types.Array:
		return raw(u.Elem())
	case *types.Chan:
		return raw(u.Elem())
	case *types.Map:
		return raw(u.Key()) || raw(u.Elem())
	case *types.Struct: // with no name, its fields are judged here
		for i := 0; i < u.NumFields(); i++ {
			if u.Field(i).Exported() && raw(u.Field(i).Type()) {
				return true
			}
		}
		return false
	case *types.Interface:
		return true // any holds whatever it is given
	case *types.Signature:
		for i := 0; i < u.Results().Len(); i++ {
			if raw(u.Results().At(i).Type()) {
				return true
			}
		}
		return handsOut(u)
	}
	return false
}

// handsOut is a parameter through which a callee can give its caller
// content: a function it calls with a bare value (its own parameters), a
// place it can fill (a pointer, slice or map of one, any), or a channel,
// under a name or not.
func handsOut(x types.Type) bool {
	if n, ok := types.Unalias(x).(*types.Named); ok {
		if _, isStruct := n.Underlying().(*types.Struct); isStruct || n.Obj().Pkg() == nil || strings.HasSuffix(n.Obj().Pkg().Path(), "/internal/value") {
			return false
		}
		return handsOut(n.Underlying())
	}
	switch u := types.Unalias(x).(type) {
	case *types.Slice:
		return raw(u.Elem())
	case *types.Map:
		return raw(u.Elem())
	case *types.Signature:
		for i := 0; i < u.Params().Len(); i++ {
			p := u.Params().At(i).Type()
			if raw(p) || handsOut(p) {
				return true
			}
		}
		return false
	case *types.Pointer:
		return raw(u.Elem())
	case *types.Chan:
		return raw(u.Elem())
	case *types.Interface:
		// one with a method that takes text (io.Writer) takes content too
		for i := 0; i < u.NumMethods(); i++ {
			if handsOut(u.Method(i).Type()) {
				return true
			}
		}
		return u.Empty()
	}
	return false
}
