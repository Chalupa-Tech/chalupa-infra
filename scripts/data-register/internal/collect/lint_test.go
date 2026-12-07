package collect

import (
	"encoding/json"
	"fmt"
	"go/ast"
	"go/importer"
	"go/parser"
	"go/token"
	"go/types"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// The static check (brief 2026-12-read-layer-primitives, "The static
// check"). Recipes decide through the primitives in source and value; this
// test refuses the raw reads and plain-Go decisions those primitives
// replace, wherever they appear in this package's non-test code. It
// type-checks the package with the standard library, so a call is matched
// by its receiver's type, not its spelling.
//
// A finding is allowed only through lintAllow, each entry with its reason;
// an entry that no longer matches anything fails the test, so the list
// only shrinks.

const (
	sourcePkg = "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"
	valuePkg  = "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// rawReads are the accessors that hand a recipe a Go value with no state.
var rawReads = map[string]map[string]bool{
	"Doc":      {"Str": true, "OptStr": true, "Bool": true, "OptBool": true, "Int": true, "OptInt": true, "Float": true, "StrMap": true, "Has": true, "SelfWord": true},
	"Vector":   {"Label": true, "Keyed": true, "KeyedBy": true},
	"Families": {"Label": true},
}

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
	"collect.go:Collector.dbPod:raw-read":           {1, "the container id is an identity token compared for equality between two reads; an empty one stops the run"},
	"recipes.go:Collector.victoriaMetrics:raw-read": {1, "the top metric name goes to the local log only, never to measured.json"},
}

type allowed struct {
	n   int
	why string
}

func TestStaticCheck(t *testing.T) {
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

// overlayEnv names a go test -overlay file whose replacements the static
// check reads in place of the files on disk: a restored defect is then
// seen by the check as it is by the compiler (restore_test.go).
const overlayEnv = "DATA_REGISTER_OVERLAY"

// parseDir parses the non-test Go files of dir, through the overlay when
// one is named.
func parseDir(fset *token.FileSet, dir string) ([]*ast.File, error) {
	var ov struct{ Replace map[string]string }
	if p := os.Getenv(overlayEnv); p != "" {
		b, err := os.ReadFile(p)
		if err != nil {
			return nil, err
		}
		if err := json.Unmarshal(b, &ov); err != nil {
			return nil, err
		}
	}
	abs, err := filepath.Abs(dir)
	if err != nil {
		return nil, err
	}
	names := map[string]bool{}
	ents, err := os.ReadDir(abs)
	if err != nil {
		return nil, err
	}
	for _, e := range ents {
		names[filepath.Join(abs, e.Name())] = true
	}
	for p := range ov.Replace {
		if filepath.Dir(p) == abs {
			names[p] = true // a file the overlay adds
		}
	}
	var files []*ast.File
	for p := range names {
		// zz_restored.go is a restored defect's helper (restore_test.go),
		// not the collector's code
		if !strings.HasSuffix(p, ".go") || strings.HasSuffix(p, "_test.go") || filepath.Base(p) == "zz_restored.go" {
			continue
		}
		src := p
		if r, ok := ov.Replace[p]; ok {
			src = r
		}
		b, err := os.ReadFile(src)
		if err != nil {
			return nil, err
		}
		f, err := parser.ParseFile(fset, p, b, 0)
		if err != nil {
			return nil, err
		}
		files = append(files, f)
	}
	return files, nil
}

// lint type-checks the package in dir and returns every finding.
func lint(dir string) ([]lintFinding, error) {
	fset := token.NewFileSet()
	files, err := parseDir(fset, dir)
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
	if _, err := conf.Check("collect", fset, files, info); err != nil {
		return nil, err
	}
	l := &linter{fset: fset, info: info}
	for _, f := range files {
		for _, d := range f.Decls {
			if fd, ok := d.(*ast.FuncDecl); ok && fd.Body != nil {
				l.fn = fd.Name.Name
				if fd.Recv != nil && len(fd.Recv.List) == 1 {
					l.fn = types.ExprString(fd.Recv.List[0].Type) + "." + l.fn
					l.fn = strings.TrimPrefix(l.fn, "*")
				}
				l.function(fd.Body)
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
}

func (l *linter) report(n ast.Node, rule string) {
	p := l.fset.Position(n.Pos())
	l.out = append(l.out, lintFinding{file: filepath.Base(p.Filename), fn: l.fn, rule: rule, line: p.Line})
}

// method is the package-local type name and method of a method call.
func (l *linter) method(call *ast.CallExpr) (pkg, typ, name string) {
	sel, ok := call.Fun.(*ast.SelectorExpr)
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

// pkgFunc is the package path and name of a call to a package function.
func (l *linter) pkgFunc(call *ast.CallExpr) (pkg, name string) {
	sel, ok := call.Fun.(*ast.SelectorExpr)
	if !ok {
		return
	}
	id, ok := sel.X.(*ast.Ident)
	if !ok {
		return
	}
	pn, ok := l.info.Uses[id].(*types.PkgName)
	if !ok {
		return
	}
	return pn.Imported().Path(), sel.Sel.Name
}

func (l *linter) isRawRead(call *ast.CallExpr) bool {
	pkg, typ, name := l.method(call)
	return pkg == sourcePkg && rawReads[typ][name]
}

// fromResponse reports an expression that carries response text: a raw
// read, a Value's Text, or a variable assigned from one (tainted).
func (l *linter) fromResponse(e ast.Expr, tainted map[types.Object]bool) bool {
	found := false
	ast.Inspect(e, func(n ast.Node) bool {
		switch x := n.(type) {
		case *ast.CallExpr:
			if l.isRawRead(x) {
				found = true
			}
		case *ast.SelectorExpr:
			if x.Sel.Name == "Text" {
				if tv, ok := l.info.Types[x.X]; ok && isValueType(tv.Type) {
					found = true
				}
			}
		case *ast.Ident:
			if o := l.info.Uses[x]; o != nil && tainted[o] {
				found = true
			}
		}
		return !found
	})
	return found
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

var reOneBound = regexp.MustCompile(`>=?\s*now\(\)\s*-\s*interval`)

func (l *linter) function(body *ast.BlockStmt) {
	tainted := map[types.Object]bool{}
	// first definitions with a known value, by the expression assigned
	knownInit := map[string]bool{}
	var walk func(n ast.Node, inRange bool)
	walk = func(n ast.Node, inRange bool) {
		ast.Inspect(n, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.RangeStmt:
				if tv, ok := l.info.Types[x.X]; ok && isDocSlice(tv.Type) {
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
				l.call(x)
			case *ast.AssignStmt:
				l.assign(x, tainted, knownInit, inRange)
			case *ast.ValueSpec:
				for i, name := range x.Names {
					if i < len(x.Values) {
						if l.fromResponse(x.Values[i], tainted) {
							tainted[l.info.Defs[name]] = true
						}
						if l.known(x.Values[i]) {
							knownInit[name.Name] = true
						}
					}
				}
			case *ast.BinaryExpr:
				if (x.Op == token.EQL || x.Op == token.NEQ) && (l.fromResponse(x.X, tainted) || l.fromResponse(x.Y, tainted)) {
					if tv, ok := l.info.Types[x.X]; ok && isString(tv.Type) {
						l.report(x, "text-compare")
					}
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
	switch x := e.(type) {
	case *ast.CallExpr:
		pkg, name := l.pkgFunc(x)
		return pkg == valuePkg && knownCtors[name]
	case *ast.BasicLit:
		return x.Kind == token.STRING
	case *ast.Ident:
		// false is where an accumulator starts (found = found || ...), not
		// a verdict
		return x.Name == "true"
	}
	return false
}

func (l *linter) assign(x *ast.AssignStmt, tainted map[types.Object]bool, knownInit map[string]bool, inRange bool) {
	for i, lhs := range x.Lhs {
		var rhs ast.Expr
		if len(x.Rhs) == len(x.Lhs) {
			rhs = x.Rhs[i]
		} else if len(x.Rhs) == 1 {
			rhs = x.Rhs[0]
		}
		key := types.ExprString(lhs)
		if _, isIdent := lhs.(*ast.Ident); !isIdent {
			// a field or map entry set on a fault is not a verdict variable
			key = "_"
		}
		if id, ok := lhs.(*ast.Ident); ok && rhs != nil && l.fromResponse(rhs, tainted) {
			if o := l.info.Defs[id]; o != nil {
				tainted[o] = true
			} else if o := l.info.Uses[id]; o != nil {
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
	if l.isRawRead(x) {
		l.report(x, "raw-read")
	}
	pkg, name := l.pkgFunc(x)
	if pkg == valuePkg && name == "Bool" {
		if id, ok := x.Args[0].(*ast.Ident); !ok || (id.Name != "true" && id.Name != "false") {
			l.report(x, "lossy-flag")
		}
	}
	// float64(len(...))
	if id, ok := x.Fun.(*ast.Ident); ok && id.Name == "float64" && len(x.Args) == 1 {
		if c, ok := x.Args[0].(*ast.CallExpr); ok {
			if f, ok := c.Fun.(*ast.Ident); ok && f.Name == "len" {
				l.report(x, "len-count")
			}
		}
	}
	// query text: no coalesce, both bounds on a time window
	if mpkg, typ, m := l.method(x); mpkg == sourcePkg && typ == "Fetcher" && m == "Query" && len(x.Args) == 4 {
		var text strings.Builder
		ast.Inspect(x.Args[3], func(n ast.Node) bool {
			if bl, ok := n.(*ast.BasicLit); ok && bl.Kind == token.STRING {
				text.WriteString(bl.Value)
			}
			return true
		})
		q := text.String()
		if strings.Contains(q, "coalesce(") {
			l.report(x, "query-coalesce")
		}
		if reOneBound.MatchString(q) && !strings.Contains(q, "<= now()") {
			l.report(x, "query-one-bound")
		}
	}
}
