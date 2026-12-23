// Package gosrc reads this module's own Go source for the tests that check
// it (collect's static check, source's export boundary), as the compiler
// sees it: through the overlay of a restored defect when there is one. A
// check that read the disk instead would pass whatever was restored.
package gosrc

import (
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strings"
)

// OverlayEnv names a go test -overlay file whose replacements the static
// check reads in place of the files on disk: a restored defect is then
// seen by the check as it is by the compiler (restore_test.go).
const OverlayEnv = "DATA_REGISTER_OVERLAY"

// ParseDir parses the non-test Go files of dir, through the overlay when
// one is named.
func ParseDir(fset *token.FileSet, dir string) ([]*ast.File, error) {
	var ov struct{ Replace map[string]string }
	if p := os.Getenv(OverlayEnv); p != "" {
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
