package source

import (
	"go/importer"
	"go/token"
	"go/types"
	"sort"
	"strings"
	"testing"
)

// Recipes in collect read a response only through what this package
// exports, so the read layer's boundary is its exported API: no exported
// function, method or field may hand out response content as a bare Go
// value (text, a number, a flag, a map or list of those) with no state.
// Each that does is listed here with why it carries no response content;
// a new one fails until it is listed, and a listed one that is gone fails
// too, so the list only shrinks (Codex review 345 #14).
var rawAllowed = map[string]string{
	"ByName":               "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"ByNamespacedName":     "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Fetcher.NATSServerID": "an identity the fetcher proved (/varz and /jsz agreed): collect only puts it in a selector and the labels a series must carry",
	"SnapshotFile":         "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"CSIHandle":            "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Call.Access":          "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Call.Args":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Call.Read":            "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Claims":               "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Copy.Server":          "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Doc.Access":           "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Doc.Detail":           "field problems for the local log only",
	"Doc.OK":               "whether the document read whole: the state, not content",
	"Families.Names":       "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Families.Read":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Fetcher.At":           "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Fetcher.LogText":      "whether the required field was there: a state, not content",
	"Fetcher.Lookback":     "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Fetcher.Moved":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Guard.OID":            "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Guard.Target":         "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Guard.TimeCol":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Index.Keys":           "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Index.Whole":          "whether the index is whole: the state, not content",
	"Kubectl.Bin":          "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Kubectl.Kubectl":      "the transport: Fetcher reads through it; collect is handed a Runner, never a body",
	"Kubectl.MaxBytes":     "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Leader":               "named says whether the copies agree on a leader not among them: a state, not content",
	"Literal":              "SQL quoting of this program's text",
	"NodeIP":               "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Problem.Read":         "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Problem.Valid":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Problem.Words":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Ref.Kind":             "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Ref.Name":             "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Ref.UID":              "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Cluster":          "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Kind":             "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Group":            "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Res.Name":             "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"SQL.Container":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"SQL.Database":         "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"SQL.Namespace":        "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"SQL.Pod":              "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Vector.By":            "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Vector.Read":          "this program's own text or state (configuration, a read id, a log line, a flag), not a response's",
	"Vector.Values":        "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
	"Vector.ValuesBy":      "identity text from a response: collect's static check treats it as response text, so it may key a lookup but not decide by comparison",
}

func TestSourceExportsNoRawRead(t *testing.T) {
	fset := token.NewFileSet()
	pkg, err := importer.ForCompiler(fset, "source", nil).Import("github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source")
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
	// whose answer the first result carries, not content
	results := func(s *types.Signature) []types.Type {
		var out []types.Type
		n := s.Results().Len()
		for i := 0; i < n; i++ {
			x := s.Results().At(i).Type()
			if b, ok := x.(*types.Basic); ok && b.Kind() == types.Bool && i == n-1 && n > 1 {
				continue
			}
			out = append(out, x)
		}
		return out
	}
	sc := pkg.Scope()
	for _, n := range sc.Names() {
		o := sc.Lookup(n)
		if !o.Exported() {
			continue
		}
		switch o := o.(type) {
		case *types.Func:
			check(n, results(o.Type().(*types.Signature))...)
		case *types.TypeName:
			named, ok := o.Type().(*types.Named)
			if !ok {
				continue
			}
			for i := 0; i < named.NumMethods(); i++ {
				m := named.Method(i)
				if m.Exported() {
					check(n+"."+m.Name(), results(m.Type().(*types.Signature))...)
				}
			}
			if st, ok := named.Underlying().(*types.Struct); ok {
				for i := 0; i < st.NumFields(); i++ {
					if f := st.Field(i); f.Exported() {
						check(n+"."+f.Name(), f.Type())
					}
				}
			}
		}
	}
	sort.Strings(got)
	seen := map[string]bool{}
	for _, g := range got {
		seen[g] = true
		if _, ok := rawAllowed[g]; !ok {
			t.Errorf("source exports %s, which hands out a bare Go value", g)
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

// raw is a type that carries a reading with no state: a basic type, or a
// map, slice, array or pointer of one. error is not one: it goes to the
// log.
func raw(x types.Type) bool {
	switch u := x.(type) {
	case *types.Basic:
		return true
	case *types.Named:
		if u.Obj().Pkg() == nil {
			return false // error
		}
		// a named type says what it is: Ident, Token, a Value
		return false
	case *types.Pointer:
		return raw(u.Elem())
	case *types.Slice:
		return raw(u.Elem())
	case *types.Array:
		return raw(u.Elem())
	case *types.Map:
		return raw(u.Key()) || raw(u.Elem())
	}
	return false
}
