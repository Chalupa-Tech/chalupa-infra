package collect

import (
	"cmp"
	"fmt"
	"go/ast"
	"go/constant"
	"go/importer"
	"go/token"
	"go/types"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/gosrc"
)

// The static check (brief 2026-12-read-layer-primitives, "The static
// check"). Recipes decide through the primitives in source and value.
//
// A raw read is refused by the compiler: source exports no accessor that
// hands out response text or a number without its state
// (TestSourceExportsNoRawRead holds that). This test refuses the plain-Go
// decisions the primitives replace, wherever they appear in this
// package's non-test code: function bodies, package initialisers and range
// expressions alike. It type-checks the package, so a call is matched by
// the function it resolves to (through an alias, a dot import or a
// method), not by its spelling, and a constructor taken as a function
// value is refused because no call through it can be checked.
// TestStaticCheckFlagsBadCode runs it over testdata/lintbad, code written
// to each bypass the review found, and requires every marked line flagged.
//
// A finding is allowed only through lintAllow, each entry with its reason;
// an entry that no longer matches anything fails the test, so the list
// only shrinks.

const (
	sourcePkg = "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	valuePkg  = "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// knownCtors make a value that reads as known.
var knownCtors = map[string]bool{"Of": true, "W": true, "Bool": true, "ListOf": true, "At": true, "Est": true, "Prov": true}

type lintFinding struct {
	file, fn, rule string
	line           int
}

func (f lintFinding) key() string { return f.file + ":" + f.fn + ":" + f.rule }

// lintAllow: "file:function:rule" -> how many findings and why they are
// allowed. The count must match exactly, so a new finding in an allowed
// function fails too.
var lintAllow = map[string]allowed{
	"inventory.go:Collector.ownerOf:text-compare":    {1, "an exact API kind: only a ReplicaSet is followed to its Deployment, and any other kind goes to the declared-name check, which withholds what the repository does not declare"},
	"inventory.go:Collector.longhornOf:text-compare": {1, "an exact CSI driver name: any other driver is not Longhorn, so Longhorn's own records do not apply to the volume"},
}

type allowed struct {
	n   int
	why string
}

// wantRe marks a line of testdata/lintbad the check must flag, with every
// rule it must report there.
var wantRe = regexp.MustCompile(`// want ([a-z -]+)$`)

func TestStaticCheckFlagsBadCode(t *testing.T) {
	t.Parallel()
	dir := filepath.Join("testdata", "lintbad")
	got, err := lint(dir)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]bool{}
	b, err := os.ReadFile(filepath.Join(dir, "bad.go"))
	if err != nil {
		t.Fatal(err)
	}
	for i, line := range strings.Split(string(b), "\n") {
		if m := wantRe.FindStringSubmatch(strings.TrimSpace(line)); m != nil {
			for _, r := range strings.Fields(m[1]) {
				want[fmt.Sprintf("bad.go:%d %s", i+1, r)] = true
			}
		}
	}
	if len(want) < 15 {
		t.Fatalf("only %d marked findings: the fixture did not parse", len(want))
	}
	seen := map[string]bool{}
	for _, f := range got {
		k := fmt.Sprintf("%s:%d %s", f.file, f.line, f.rule)
		seen[k] = true
		if !want[k] {
			t.Errorf("flagged, not marked: %s (%s)", k, f.fn)
		}
	}
	for k := range want {
		if !seen[k] {
			t.Errorf("marked, not flagged: %s", k)
		}
	}
}

func TestStaticCheck(t *testing.T) {
	t.Parallel()
	got, err := lint(".")
	if err != nil {
		t.Fatal(err)
	}
	used := map[string]int{}
	var bad []string
	for _, f := range got {
		if _, ok := lintAllow[f.key()]; ok {
			used[f.key()]++
			continue
		}
		bad = append(bad, fmt.Sprintf("%s:%d %s (%s)", f.file, f.line, f.rule, f.fn))
	}
	for k, a := range lintAllow {
		if used[k] != a.n {
			bad = append(bad, fmt.Sprintf("allowlist entry %s: %d findings, allowed %d", k, used[k], a.n))
		}
	}
	sort.Strings(bad)
	for _, b := range bad {
		t.Error(b)
	}
	if len(bad) > 0 {
		t.Logf("%d findings", len(bad))
	}
}

// lint type-checks the package in dir and returns every finding.
func lint(dir string) ([]lintFinding, error) {
	fset := token.NewFileSet()
	files, err := gosrc.ParseDir(fset, dir)
	if err != nil {
		return nil, err
	}
	sort.Slice(files, func(i, j int) bool { return fset.File(files[i].Pos()).Name() < fset.File(files[j].Pos()).Name() })
	info := &types.Info{
		Types:      map[ast.Expr]types.TypeAndValue{},
		Uses:       map[*ast.Ident]types.Object{},
		Defs:       map[*ast.Ident]types.Object{},
		Selections: map[*ast.SelectorExpr]*types.Selection{},
	}
	conf := types.Config{Importer: importer.ForCompiler(fset, "source", nil)}
	if _, err := conf.Check(filepath.Base(dir), fset, files, info); err != nil {
		return nil, err
	}
	l := &linter{fset: fset, info: info, lens: map[types.Object]bool{}}
	for _, f := range files {
		for _, im := range f.Imports {
			if p, err := strconv.Unquote(im.Path.Value); err != nil || !importAllowed(p) {
				l.fn = "import"
				l.report(im, "import")
			}
		}
		for _, d := range f.Decls {
			switch d := d.(type) {
			case *ast.FuncDecl:
				if d.Body == nil {
					continue
				}
				l.fn = d.Name.Name
				if d.Recv != nil && len(d.Recv.List) == 1 {
					l.fn = types.ExprString(d.Recv.List[0].Type) + "." + l.fn
					l.fn = strings.TrimPrefix(l.fn, "*")
				}
				l.function(d.Body)
			case *ast.GenDecl:
				// a package initialiser decides as a function body does
				l.fn = "init"
				l.function(d)
			}
		}
	}
	sort.Slice(l.out, func(i, j int) bool {
		if l.out[i].file != l.out[j].file {
			return l.out[i].file < l.out[j].file
		}
		return l.out[i].line < l.out[j].line
	})
	return l.out, nil
}

type linter struct {
	fset *token.FileSet
	info *types.Info
	fn   string
	out  []lintFinding
	lens map[types.Object]bool // variables that hold a len
}

func (l *linter) report(n ast.Node, rule string) {
	p := l.fset.Position(n.Pos())
	l.out = append(l.out, lintFinding{file: filepath.Base(p.Filename), fn: l.fn, rule: rule, line: p.Line})
}

// method is the package-local type name and method of a method call.
func (l *linter) method(call *ast.CallExpr) (pkg, typ, name string) {
	sel, ok := ast.Unparen(call.Fun).(*ast.SelectorExpr)
	if !ok {
		return
	}
	s, ok := l.info.Selections[sel]
	if !ok || s.Kind() != types.MethodVal {
		return
	}
	recv := s.Recv()
	if p, ok := recv.(*types.Pointer); ok {
		recv = p.Elem()
	}
	named, ok := recv.(*types.Named)
	if !ok || named.Obj().Pkg() == nil {
		return
	}
	return named.Obj().Pkg().Path(), named.Obj().Name(), sel.Sel.Name
}

// funcOf is the package function an expression names, however it is
// spelt: qualified, through an alias or a dot import. A method is not one.
func (l *linter) funcOf(e ast.Expr) (pkg, name string) {
	e = ast.Unparen(e)
	var id *ast.Ident
	switch x := e.(type) {
	case *ast.Ident:
		id = x
	case *ast.SelectorExpr:
		id = x.Sel
	default:
		return
	}
	f, ok := l.info.Uses[id].(*types.Func)
	if !ok || f.Pkg() == nil || f.Type().(*types.Signature).Recv() != nil {
		return
	}
	return f.Pkg().Path(), f.Name()
}

// pkgFunc is the package path and name of a call to a package function.
func (l *linter) pkgFunc(call *ast.CallExpr) (pkg, name string) { return l.funcOf(call.Fun) }

// fromResponse reports an expression whose value is response text: a
// Value's Text; text source hands out as an identity (a call into source,
// or a field of one of its structs, whose type holds a plain string); a
// variable assigned from one (tainted); or plain text made from one. It
// follows only plain strings: a Value or a Doc looked up by a name is not
// that name's text.
func (l *linter) fromResponse(e ast.Expr, tainted map[types.Object]bool) bool {
	e = ast.Unparen(e)
	if tv, ok := l.info.Types[e]; !ok || !holdsString(tv.Type) {
		return false
	}
	switch x := e.(type) {
	case *ast.Ident:
		o := l.info.Uses[x]
		return o != nil && tainted[o]
	case *ast.SelectorExpr:
		if x.Sel.Name == "Text" {
			if tv, ok := l.info.Types[x.X]; ok && isValueType(tv.Type) {
				return true
			}
		}
		if s, ok := l.info.Selections[x]; ok && s.Kind() == types.FieldVal {
			return fromSource(s.Recv()) && !ourText[typeName(s.Recv())]
		}
	case *ast.CallExpr:
		if l.intoSource(x.Fun) {
			return !ourText[l.calleeName(x.Fun)]
		}
		// text made from response text: a conversion, strings.ToLower, a
		// Sprintf
		for _, a := range x.Args {
			if l.fromResponse(a, tainted) {
				return true
			}
		}
	case *ast.BinaryExpr:
		return l.fromResponse(x.X, tainted) || l.fromResponse(x.Y, tainted)
	case *ast.IndexExpr:
		return l.fromResponse(x.X, tainted)
	case *ast.SliceExpr:
		return l.fromResponse(x.X, tainted)
	}
	return false
}

// ourText are the types and calls of source whose text is this program's
// own (read ids, configuration, log lines, quoting), not a response's.
var ourText = map[string]bool{
	"Ident.String": true,
	"Problem":      true, "Call": true, "SQL": true, "Guard": true, "Kubectl": true, "Fetcher": true,
	"Literal": true, "Problem.Words": true, "Doc.Detail": true, "Families.Read": true, "Vector.Read": true,
}

func typeName(t types.Type) string {
	if p, ok := t.(*types.Pointer); ok {
		t = p.Elem()
	}
	if n, ok := t.(*types.Named); ok {
		return n.Obj().Name()
	}
	return ""
}

// calleeName is a source call target as Type.Method or Function.
func (l *linter) calleeName(fun ast.Expr) string {
	fun = ast.Unparen(fun)
	if sel, ok := fun.(*ast.SelectorExpr); ok {
		if s, ok := l.info.Selections[sel]; ok {
			return typeName(s.Recv()) + "." + sel.Sel.Name
		}
		return sel.Sel.Name
	}
	if id, ok := fun.(*ast.Ident); ok {
		return id.Name
	}
	return ""
}

// intoSource reports a call target in package source: a function, or a
// method of one of its types.
func (l *linter) intoSource(fun ast.Expr) bool {
	fun = ast.Unparen(fun)
	var id *ast.Ident
	switch x := fun.(type) {
	case *ast.Ident:
		id = x
	case *ast.SelectorExpr:
		id = x.Sel
	default:
		return false
	}
	f, ok := l.info.Uses[id].(*types.Func)
	return ok && f.Pkg() != nil && f.Pkg().Path() == sourcePkg
}

func fromSource(t types.Type) bool {
	if p, ok := t.(*types.Pointer); ok {
		t = p.Elem()
	}
	n, ok := t.(*types.Named)
	return ok && n.Obj().Pkg() != nil && n.Obj().Pkg().Path() == sourcePkg
}

// holdsString reports a type that is or carries a plain string: a string,
// a slice or map of them, or a tuple with one.
func holdsString(t types.Type) bool {
	switch u := t.(type) {
	case nil:
		return false
	case *types.Tuple:
		for i := 0; i < u.Len(); i++ {
			if holdsString(u.At(i).Type()) {
				return true
			}
		}
		return false
	case *types.Named:
		return false // Ident, Token, a Value: a type that says what it is
	case *types.Basic:
		return u.Info()&types.IsString != 0
	case *types.Slice:
		return holdsString(u.Elem())
	case *types.Map:
		return holdsString(u.Key()) || holdsString(u.Elem())
	}
	return false
}

func isValueType(t types.Type) bool {
	if p, ok := t.(*types.Pointer); ok {
		t = p.Elem()
	}
	n, ok := t.(*types.Named)
	return ok && n.Obj().Pkg() != nil && n.Obj().Pkg().Path() == valuePkg && n.Obj().Name() == "Value"
}

func isString(t types.Type) bool {
	b, ok := t.Underlying().(*types.Basic)
	return ok && b.Info()&types.IsString != 0
}

func isDocSlice(t types.Type) bool {
	s, ok := t.Underlying().(*types.Slice)
	if !ok {
		return false
	}
	p, ok := s.Elem().(*types.Pointer)
	if !ok {
		return false
	}
	n, ok := p.Elem().(*types.Named)
	return ok && n.Obj().Pkg() != nil && n.Obj().Pkg().Path() == sourcePkg && n.Obj().Name() == "Doc"
}

func (l *linter) function(body ast.Node) {
	tainted := map[types.Object]bool{}
	// first definitions with a known value, by the expression assigned
	knownInit := map[string]bool{}
	// the identifiers called, so that any other use of a function is a
	// function value
	called := map[*ast.Ident]bool{}
	var walk func(n ast.Node, inRange bool)
	walk = func(n ast.Node, inRange bool) {
		ast.Inspect(n, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.Ident:
				if !called[x] {
					if pkg, _ := l.funcOf(x); pkg == valuePkg {
						l.report(x, "func-value")
					}
				}
			case *ast.SelectorExpr:
				// a method of source taken as a value (f.Query) or as an
				// expression ((*source.Fetcher).Query) is called where no
				// rule sees it
				if s, ok := l.info.Selections[x]; ok && s.Kind() != types.FieldVal && fromSource(s.Recv()) && (s.Kind() == types.MethodExpr || !called[x.Sel]) {
					l.report(x, "func-value")
				}
			case *ast.CompositeLit:
				if tv, ok := l.info.Types[x]; ok && isValueType(tv.Type) && len(x.Elts) > 0 {
					l.report(x, "value-literal")
				}
			case *ast.RangeStmt:
				if l.fromResponse(x.X, tainted) {
					for _, kv := range []ast.Expr{x.Key, x.Value} {
						if id, ok := kv.(*ast.Ident); ok {
							o := l.info.Defs[id]
							if o == nil {
								o = l.info.Uses[id]
							}
							if o != nil && holdsString(o.Type()) {
								tainted[o] = true
							}
						}
					}
				}
				if tv, ok := l.info.Types[x.X]; ok && isDocSlice(tv.Type) {
					walk(x.X, inRange)
					if x.Key != nil {
						walk(x.Key, inRange)
					}
					if x.Value != nil {
						walk(x.Value, inRange)
					}
					walk(x.Body, true)
					return false
				}
			case *ast.FuncLit:
				return true
			case *ast.CallExpr:
				switch f := ast.Unparen(x.Fun).(type) {
				case *ast.Ident:
					called[f] = true
				case *ast.SelectorExpr:
					called[f.Sel] = true
				}
				l.call(x)
				if l.textDecision(x, tainted) {
					l.report(x, "text-compare")
				}
			case *ast.AssignStmt:
				for _, lhs := range x.Lhs {
					// a field of a Value set by hand has no constructor
					if sel, ok := ast.Unparen(lhs).(*ast.SelectorExpr); ok {
						if tv, ok := l.info.Types[sel.X]; ok && isValueType(tv.Type) {
							l.report(x, "value-literal")
						}
					}
				}
				l.assign(x, tainted, knownInit, inRange)
			case *ast.ValueSpec:
				for i, name := range x.Names {
					if i < len(x.Values) {
						if o := l.info.Defs[name]; o != nil && holdsString(o.Type()) && l.fromResponse(x.Values[i], tainted) {
							tainted[o] = true
						}
						if l.known(x.Values[i]) {
							knownInit[name.Name] = true
						}
					}
				}
			case *ast.BinaryExpr:
				if compares[x.Op] && (l.fromResponse(x.X, tainted) || l.fromResponse(x.Y, tainted)) {
					if tv, ok := l.info.Types[x.X]; ok && isString(tv.Type) {
						l.report(x, "text-compare")
					}
				}
				if compares[x.Op] && (l.lenOfText(x.X, tainted) || l.lenOfText(x.Y, tainted)) {
					l.report(x, "text-compare")
				}
			case *ast.SwitchStmt:
				if x.Tag != nil {
					if tv, ok := l.info.Types[x.Tag]; ok && isString(tv.Type) {
						if l.fromResponse(x.Tag, tainted) {
							l.report(x, "text-compare")
						}
						hasDefault := false
						for _, c := range x.Body.List {
							if cc, ok := c.(*ast.CaseClause); ok && cc.List == nil {
								hasDefault = true
							}
						}
						if !hasDefault {
							l.report(x, "switch-default")
						}
					}
				}
			}
			return true
		})
	}
	walk(body, false)
}

// known reports an expression that makes a value reading as known: a
// known constructor from value, or a bool or string literal.
func (l *linter) known(e ast.Expr) bool {
	switch x := ast.Unparen(e).(type) {
	case *ast.CallExpr:
		pkg, name := l.pkgFunc(x)
		return pkg == valuePkg && knownCtors[name]
	case *ast.BasicLit:
		return x.Kind == token.STRING
	case *ast.Ident:
		// false is where an accumulator starts (found = found || ...), not
		// a verdict
		return l.info.Uses[x] == types.Universe.Lookup("true")
	}
	return false
}

// boolLit is the constant true or false itself, not a variable of that
// name.
func (l *linter) boolLit(e ast.Expr) bool {
	id, ok := ast.Unparen(e).(*ast.Ident)
	return ok && (l.info.Uses[id] == types.Universe.Lookup("true") || l.info.Uses[id] == types.Universe.Lookup("false"))
}

func isFloat(t types.Type) bool {
	b, ok := t.Underlying().(*types.Basic)
	return ok && b.Info()&types.IsFloat != 0
}

// textDecision is a call that compares or searches response text and
// answers yes or no, or where: what == is refused for.
func (l *linter) textDecision(x *ast.CallExpr, tainted map[types.Object]bool) bool {
	pkg, name := l.pkgFunc(x)
	switch pkg {
	case "strings", "bytes", "slices", "regexp":
	default:
		if mpkg, typ, _ := l.method(x); mpkg != "regexp" || typ != "Regexp" {
			return false
		}
		name = "Contains"
	}
	if !textAsks[name] && !strings.HasPrefix(name, "Contains") && !strings.HasPrefix(name, "Index") && !strings.HasPrefix(name, "LastIndex") {
		return false
	}
	for _, a := range x.Args {
		if l.fromResponse(a, tainted) {
			return true
		}
	}
	return false
}

var textAsks = map[string]bool{"EqualFold": true, "Equal": true, "Compare": true, "Contains": true, "ContainsAny": true, "HasPrefix": true, "HasSuffix": true,
	"Index": true, "LastIndex": true, "Count": true, "MatchString": true, "BinarySearch": true,
	"CutPrefix": true, "CutSuffix": true}

// compares are the operators that decide between two texts.
var compares = map[token.Token]bool{token.EQL: true, token.NEQ: true, token.LSS: true, token.GTR: true, token.LEQ: true, token.GEQ: true}

// lenOfText is the length of one response text; a list's is a count.
func (l *linter) lenOfText(e ast.Expr, tainted map[types.Object]bool) bool {
	c, ok := ast.Unparen(e).(*ast.CallExpr)
	if !ok || !l.isLen(c) || len(c.Args) != 1 {
		return false
	}
	tv, ok := l.info.Types[c.Args[0]]
	return ok && isString(tv.Type) && l.fromResponse(c.Args[0], tainted)
}

// collectImports are the packages the collector may use: none reads a
// cluster, a file, the network or memory behind the read layer's back.
var collectImports = map[string]bool{"fmt": true, "io": true, "math": true, "net/url": true, "slices": true, "sort": true, "strconv": true, "strings": true, "time": true,
	"errors": true, "maps": true}

func importAllowed(path string) bool {
	return collectImports[path] || strings.HasPrefix(path, "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/")
}

// isLen is a call of the builtin len.
func (l *linter) isLen(e ast.Expr) bool {
	c, ok := ast.Unparen(e).(*ast.CallExpr)
	if !ok {
		return false
	}
	f, ok := ast.Unparen(c.Fun).(*ast.Ident)
	return ok && l.info.Uses[f] == types.Universe.Lookup("len")
}

func (l *linter) assign(x *ast.AssignStmt, tainted map[types.Object]bool, knownInit map[string]bool, inRange bool) {
	for i, lhs := range x.Lhs {
		var rhs ast.Expr
		if len(x.Rhs) == len(x.Lhs) {
			rhs = x.Rhs[i]
		} else if len(x.Rhs) == 1 {
			rhs = x.Rhs[0]
		}
		if id, ok := lhs.(*ast.Ident); ok && rhs != nil && l.isLen(rhs) {
			if o := cmp.Or(l.info.Defs[id], l.info.Uses[id]); o != nil {
				l.lens[o] = true
			}
		}
		key := types.ExprString(lhs)
		if _, isIdent := lhs.(*ast.Ident); !isIdent {
			// a field or map entry set on a fault is not a verdict variable
			key = "_"
		}
		if id, ok := lhs.(*ast.Ident); ok && rhs != nil && l.fromResponse(rhs, tainted) {
			o := l.info.Defs[id]
			if o == nil {
				o = l.info.Uses[id]
			}
			if o != nil && holdsString(o.Type()) {
				tainted[o] = true
			}
		}
		if ix, ok := lhs.(*ast.IndexExpr); ok && inRange {
			if tv, ok := l.info.Types[ix.X]; ok {
				if _, isMap := tv.Type.Underlying().(*types.Map); isMap {
					l.report(x, "map-write")
				}
			}
		}
		if key == "_" || rhs == nil {
			continue
		}
		switch {
		case x.Tok == token.DEFINE:
			// only a definition sets a default
			if l.known(rhs) {
				knownInit[key] = true
			}
		case knownInit[key] && (x.Tok == token.ASSIGN || x.Tok == token.ADD_ASSIGN):
			l.report(x, "verdict-default")
			delete(knownInit, key) // one report per variable
		}
	}
	if x.Tok == token.ADD_ASSIGN || x.Tok == token.SUB_ASSIGN {
		return
	}
}

func (l *linter) call(x *ast.CallExpr) {
	pkg, name := l.pkgFunc(x)
	if pkg == valuePkg && name == "Bool" {
		if len(x.Args) != 1 || !l.boolLit(x.Args[0]) {
			l.report(x, "lossy-flag")
		}
	}
	// the checks' reads hand out what a row holds
	if mpkg, typ, m := l.method(x); mpkg == sourcePkg && typ == "Fetcher" && m == "Rows" {
		l.report(x, "raw-rows")
	}
	// float64(len(...))
	if tv, ok := l.info.Types[ast.Unparen(x.Fun)]; ok && tv.IsType() && isFloat(tv.Type) && len(x.Args) == 1 {
		if id, ok := ast.Unparen(x.Args[0]).(*ast.Ident); ok && l.lens[l.info.Uses[id]] {
			l.report(x, "len-count")
		}
		if l.isLen(x.Args[0]) {
			l.report(x, "len-count")
		}
	}
	// query text: no coalesce, both bounds on a time window
	if mpkg, typ, m := l.method(x); mpkg == sourcePkg && typ == "Fetcher" && m == "Query" && len(x.Args) == 4 {
		q, ok := l.queryText(x.Args[3])
		if !ok {
			l.report(x, "query-not-constant")
			return
		}
		if reCoalesce.MatchString(q) {
			l.report(x, "query-coalesce")
		}
		if reClock.MatchString(q) {
			l.report(x, "query-clock")
		}
		// Every now() is one end of a window on one column, written
		// "a > now() - interval '...' and a <= now()", so that the bounds
		// are of one predicate: take those out, and no now() is left.
		// A window beside an "or", or under a "not", bounds nothing.
		if strings.Contains(q, "now()") && reOr.MatchString(strings.ReplaceAll(q, "is not null", "")) {
			l.report(x, "query-one-bound")
			return
		}
		for _, m := range reWindow.FindAllStringSubmatch(q, -1) {
			if m[1] == m[2] {
				q = strings.Replace(q, m[0], " ", 1)
			}
		}
		if strings.Contains(q, "now()") {
			l.report(x, "query-one-bound")
		}
	}
}

var (
	reCoalesce = regexp.MustCompile(`\b(coalesce|ifnull|nullif|greatest|least)\s*\(`)
	// a window that ends now on a column, in either spelling of the
	// interval; the column is the text before each operator, and the end is
	// now() itself: "<= now() + interval '1 day'" lets in what has not
	// happened. reClock is the other ways to ask the time or bound a
	// range, which the rule does not read
	reWindow = regexp.MustCompile(`(\{[^}]+\}|(?:[a-z0-9_.]|"[^"]*")+)\s*>=?\s*now\(\)\s*-\s*(?:interval\s*'[^']*'|'[^']*'\s*::\s*interval)` +
		`\s+and\s+(\{[^}]+\}|(?:[a-z0-9_.]|"[^"]*")+)\s*<=?\s*now\(\)(?:\s*(?:$|[),;]|and\b|group\b|order\b|limit\b))`)
	reOr      = regexp.MustCompile(`\b(or|not|true|false|unknown)\b`)
	reClock   = regexp.MustCompile(`\b(current_timestamp|localtimestamp|current_date|current_time|localtime|clock_timestamp|statement_timestamp|transaction_timestamp|timeofday|between|age\s*\()|'(now|today|yesterday)'`)
	reComment = regexp.MustCompile(`--[^\n]*|(?s:/\*.*?\*/)`)
	reVerb    = regexp.MustCompile(`%(\[\d+\])?[sdvq%]`)
	reSpace   = regexp.MustCompile(`\s+`)
)

// queryText is the text of a query as it is sent, lowercased with its
// white space folded. Only these pieces make one: a string constant; a
// source.Ident (a quoted name), rendered {expression} so that two bounds
// on one column match and bounds on two do not; a number; fmt.Sprintf of
// a constant format over pieces; and pieces joined with +. A string
// variable is not a piece: what it holds is not checkable.
func (l *linter) queryText(e ast.Expr) (string, bool) {
	s, ok := l.piece(e)
	s = reComment.ReplaceAllString(s, " ") // a comment is not a bound
	// "A" and "a" are two columns, A and a are one
	parts := strings.Split(s, `"`)
	for i := 0; i < len(parts); i += 2 {
		parts[i] = strings.ToLower(parts[i])
	}
	return reSpace.ReplaceAllString(strings.Join(parts, `"`), " "), ok
}

func (l *linter) piece(e ast.Expr) (string, bool) {
	e = ast.Unparen(e)
	tv, ok := l.info.Types[e]
	if !ok {
		return "", false
	}
	if tv.Value != nil && tv.Value.Kind() == constant.String {
		return constant.StringVal(tv.Value), true
	}
	if n, ok := tv.Type.(*types.Named); ok && n.Obj().Pkg() != nil && n.Obj().Pkg().Path() == sourcePkg && n.Obj().Name() == "Ident" {
		return "{" + types.ExprString(e) + "}", true
	}
	if b, ok := tv.Type.Underlying().(*types.Basic); ok && b.Info()&types.IsNumeric != 0 {
		return "{" + types.ExprString(e) + "}", true
	}
	if b, ok := e.(*ast.BinaryExpr); ok && b.Op == token.ADD {
		x, ok1 := l.piece(b.X)
		y, ok2 := l.piece(b.Y)
		return x + y, ok1 && ok2
	}
	c, ok := e.(*ast.CallExpr)
	if !ok || len(c.Args) == 0 {
		return "", false
	}
	if pkg, name := l.pkgFunc(c); pkg != "fmt" || name != "Sprintf" {
		return "", false
	}
	ft, ok := l.info.Types[c.Args[0]]
	if !ok || ft.Value == nil || ft.Value.Kind() != constant.String {
		return "", false
	}
	args := make([]string, len(c.Args)-1)
	for i, a := range c.Args[1:] {
		p, ok := l.piece(a)
		if !ok {
			return "", false
		}
		args[i] = p
	}
	tv = ft
	next, bad := 0, false
	out := reVerb.ReplaceAllStringFunc(constant.StringVal(tv.Value), func(v string) string {
		if v == "%%" {
			return "%"
		}
		i := next
		if strings.HasPrefix(v, "%[") {
			n, err := strconv.Atoi(v[2:strings.Index(v, "]")])
			if err != nil {
				bad = true
				return v
			}
			i = n - 1
		}
		next = i + 1
		if i < 0 || i >= len(args) {
			bad = true
			return v
		}
		return args[i]
	})
	if bad {
		return "", false
	}
	return out, true
}
