package collect

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/gosrc"
)

// A test is credited with a defect only after it fails with that defect
// restored at the site named (phase 1h; memory
// feedback_verification_must_hit_failure_mode). Each restoration below is
// an edit to the module's source, applied with go test -overlay so the
// checkout is never touched, and the named tests must fail on it.

// restoration is one known defect put back.
type restoration struct {
	id    string            // the finding, or the review's name for the broken collector
	edits []srcEdit         // replacements; each old text must occur exactly once
	add   map[string]string // files added, path from the module root -> content
	pkg   string            // package to test, from the module root
	run   string            // go test -run pattern that must fail
}

type srcEdit struct{ file, old, new string }

// moduleRoot is scripts/data-register, from this package's directory.
func moduleRoot(t *testing.T) string {
	r, err := filepath.Abs("../..")
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func goTool() string {
	if p, err := exec.LookPath("go"); err == nil {
		return p
	}
	return filepath.Join(runtime.GOROOT(), "bin", "go")
}

// patched is the files r edits, with its edits made in order; each edit's
// old text must be there exactly once.
func (r restoration) patched(root string) (map[string]string, error) {
	out := map[string]string{}
	for _, e := range r.edits {
		path := filepath.Join(root, e.file)
		src, ok := out[path]
		if !ok {
			b, err := os.ReadFile(path)
			if err != nil {
				return nil, err
			}
			src = string(b)
		}
		if n := strings.Count(src, e.old); n != 1 {
			return nil, fmt.Errorf("%s: %s: the defect's site occurs %d times, not once: the restoration no longer matches the code:\n%s", r.id, e.file, n, e.old)
		}
		out[path] = strings.Replace(src, e.old, e.new, 1)
	}
	return out, nil
}

// Every restoration still names its site: found here in a second, where
// running them all takes minutes and is not part of every run.
func TestRestorationsMatchTheCode(t *testing.T) {
	root := moduleRoot(t)
	all := append([]restoration{}, brokenCollectors...)
	for _, d := range restoredDefects {
		r := d.restoration
		r.id = strings.Join(d.ids, ", ") + " (" + d.what + ")"
		all = append(all, r)
	}
	for _, r := range all {
		if _, err := r.patched(root); err != nil {
			t.Error(err)
		}
	}
}

// restoreAndRun applies r through an overlay and runs its tests. It
// returns whether they failed, and their output.
func restoreAndRun(t *testing.T, r restoration) (failed bool, out string) {
	t.Helper()
	root := moduleRoot(t)
	dir := t.TempDir()
	replace := map[string]string{}
	patched, err := r.patched(root)
	if err != nil {
		t.Fatal(err)
	}
	for path, src := range patched {
		tmp := filepath.Join(dir, fmt.Sprintf("%d-%s", len(replace), filepath.Base(path)))
		if err := os.WriteFile(tmp, []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		replace[path] = tmp
	}
	for rel, src := range r.add {
		tmp := filepath.Join(dir, fmt.Sprintf("%d-%s", len(replace), filepath.Base(rel)))
		if err := os.WriteFile(tmp, []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		replace[filepath.Join(root, rel)] = tmp
	}
	ov, _ := json.Marshal(map[string]any{"Replace": replace})
	ovPath := filepath.Join(dir, "overlay.json")
	if err := os.WriteFile(ovPath, ov, 0o644); err != nil {
		t.Fatal(err)
	}
	// -short: the restored run does not itself restore defects
	// and it is neither vetted nor linked with symbols: the matrix is
	// mostly builds, and neither changes what a test says
	cmd := exec.Command(goTool(), "test", "-short", "-count=1", "-vet=off", "-ldflags=-s -w", "-timeout=5m", "-overlay", ovPath, "-run", r.run, "./"+r.pkg)
	cmd.Dir = root
	for _, e := range os.Environ() {
		if !strings.HasPrefix(e, "DATA_REGISTER_RESTORE=") && !strings.HasPrefix(e, gosrc.OverlayEnv+"=") {
			cmd.Env = append(cmd.Env, e)
		}
	}
	// a test that reads source files itself (the static check) reads them
	// through the same overlay
	cmd.Env = append(cmd.Env, gosrc.OverlayEnv+"="+ovPath)
	b, err := cmd.CombinedOutput()
	out = string(b)
	if err != nil && !strings.Contains(out, "--- FAIL") {
		// a build failure is not the test catching the defect
		t.Fatalf("%s: the restored code did not build or run:\n%s", r.id, out)
	}
	if strings.Contains(out, "\npanic: ") || strings.Contains(out, "panic: test timed out") || strings.Contains(out, "\nfatal error: ") {
		// a panic or a timeout is not the test catching the defect: the
		// restored code never reached the wrong answer the row credits
		// (Codex review 466 #8)
		t.Fatalf("%s: the restored code panicked or hung, which credits nothing:\n%s", r.id, out)
	}
	return err != nil, out
}

// firstWinsFile restores first-row-wins: of several items with one key,
// the first is taken and the rest dropped unseen.
var firstWinsFile = map[string]string{"internal/collect/zz_restored.go": `package collect

import "github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/source"

func firstWins(items []*source.Doc) []*source.Doc { return firstWinsBy(items, "name") }

func firstWinsBy(items []*source.Doc, path string) []*source.Doc {
	seen := map[source.Token]bool{}
	var out []*source.Doc
	for _, it := range items {
		n, _ := it.Token(path)
		if seen[n] {
			continue
		}
		seen[n] = true
		out = append(out, it)
	}
	return out
}
`}

// brokenCollectors are the collectors Codex review 345 #15 built to show
// the old oracle passing wrong answers: the generator must fail on each.
var brokenCollectors = []restoration{
	{
		id:  "first-row-wins for duplicate consumers",
		pkg: "internal/collect", run: "^TestGenerator$",
		edits: []srcEdit{
			{"internal/collect/inventory.go",
				`kidx[i] = source.IndexBy(cp.D.OptItems("consumer_detail"), cp.D.OK(), source.ByField("name"))`,
				`kidx[i] = source.IndexBy(firstWins(cp.D.OptItems("consumer_detail")), cp.D.OK(), source.ByField("name"))`},
			{"internal/collect/inventory.go",
				`mine := source.IndexBy(s.OptItems("consumer_detail"), s.OK(), source.ByField("name"))`,
				`mine := source.IndexBy(firstWins(s.OptItems("consumer_detail")), s.OK(), source.ByField("name"))`},
		},
		add: firstWinsFile,
	},
	{
		// Codex review 369 #3: stopping where an answer was expected is a
		// change the generator must see
		id:  "every warning stops the run",
		pkg: "internal/collect", run: "^TestGenerator$",
		edits: []srcEdit{{"internal/collect/collect.go",
			"\treturn c.s, nil\n}",
			"\tif len(c.s.Warnings) > 0 {\n\t\treturn nil, fmt.Errorf(\"warned\")\n\t}\n\treturn c.s, nil\n}"}},
	},
	{
		id:  "the VictoriaMetrics status gate off",
		pkg: "internal/collect", run: "^TestGenerator$",
		edits: []srcEdit{{"internal/collect/recipes.go",
			`if !value.Is(t.Enum("status", "api.status"), "success").True() {`,
			`if false {`}},
	},
}

func TestBrokenCollectors(t *testing.T) {
	if testing.Short() {
		t.Skip("runs go test on restored code")
	}
	for _, r := range brokenCollectors {
		r := r
		t.Run(r.id, func(t *testing.T) {
			t.Parallel()
			failed, out := restoreAndRun(t, r)
			if !failed || !citedFailed(r.run, failures(out)) {
				t.Errorf("the generator passed a collector with %s restored", r.id)
				return
			}
			// name what caught it, for the record
			for _, l := range strings.Split(out, "\n") {
				if strings.Contains(l, "generator_test.go") && strings.Contains(l, "call ") {
					t.Logf("caught by %s", strings.TrimSpace(l))
					break
				}
			}
		})
	}
}
