#!/usr/bin/env bash
# Tests the "Download private modules" steps of .github/workflows/go-ci-reusable.yml
# (Build and Test's, and Lint's): with a token they load the package graph that
# Build, Test and lint load, the way those load it (review class R13).
#
# - A module that vendors its dependencies passes with no network: the step
#   reads vendor/, as Build does. (`go mod download` ignored vendor/ and failed.)
# - Without vendor/ the step does resolve: a dependency it cannot fetch fails it.
# - A dependency only a test imports is resolved too.
# - Build and Test's step loads Test's graph with the race build tag when
#   Test runs with -race (the input's default), and without it when not:
#   a race-only test import is resolved, a !race one is not needed.
# - Lint's step loads the graph with no build tags, as golangci-lint does.
#
# Each step's run: block is taken from the workflow and run with `bash -e`,
# offline (GOPROXY=off), with a dummy GH_PAT.
#
# Usage: scripts/ci-tests/go-ci-prefetch-test.sh
# Needs: bash, go, python3 with PyYAML. Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WF="${WF:-$ROOT/.github/workflows/go-ci-reusable.yml}"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/go-ci-prefetch-test.XXXXXX")
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
check() {
  local desc="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); echo "FAIL [$CASE] $desc"
    sed 's/^/    /' "$WORK/$CASE.log"
  fi
}

# The step's run: block, per job.
for JOB in build-and-test lint; do
  python3 - "$WF" "$JOB" > "$WORK/$JOB.sh" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
steps = [s for s in wf["jobs"][sys.argv[2]]["steps"] if s.get("name") == "Download private modules"]
assert len(steps) == 1, f"{sys.argv[2]}: {len(steps)} Download private modules steps"
print(steps[0]["run"])
PY
done

# module <dir> <vendored: yes|no> <import from main.go> [<test file build line> <import from it>]
module() {
  local dir="$WORK/$1"
  mkdir -p "$dir"
  cat > "$dir/go.mod" <<GOMOD
module example.com/app

go 1.22

require example.invalid/dep v1.0.0
GOMOD
  if [ -n "$3" ]; then
    printf 'package main\n\nimport "%s"\n\nfunc main() { dep.F() }\n' "$3" > "$dir/main.go"
  else
    printf 'package main\n\nfunc main() {}\n' > "$dir/main.go"
  fi
  if [ -n "${5:-}" ]; then
    { [ -n "$4" ] && printf '%s\n\n' "$4"
      printf 'package main\n\nimport (\n\t"testing"\n\n\t"%s"\n)\n\nfunc TestF(t *testing.T) { dep.F() }\n' "$5"
    } > "$dir/main_test.go"
  fi
  if [ "$2" = yes ]; then
    mkdir -p "$dir/vendor/example.invalid/dep"
    printf 'package dep\n\nfunc F() {}\n' > "$dir/vendor/example.invalid/dep/dep.go"
    printf '# example.invalid/dep v1.0.0\n## explicit; go 1.22\nexample.invalid/dep\n' > "$dir/vendor/modules.txt"
  fi
}

# run <job> <module dir> <race>: the step, offline, in the module.
run() {
  CASE="$2-$1-race=$3"
  set +e
  (cd "$WORK/$2" && env -u GOFLAGS GOPROXY=off GOWORK=off GOTOOLCHAIN=local GH_PAT=dummy RACE="$3" \
    bash -e "$WORK/$1.sh") > "$WORK/$CASE.log" 2>&1
  RC=$?
  set -e
}
rc_is() { [[ "$RC" == "$1" ]]; }

module vendored yes example.invalid/dep "" example.invalid/dep
module unvendored no example.invalid/dep
module test-only no "" "" example.invalid/dep
module race-test no "" "//go:build race" example.invalid/dep
module norace-test no "" "//go:build !race" example.invalid/dep

for JOB in build-and-test lint; do
  run "$JOB" vendored true
  check "a vendored module passes offline" rc_is 0
  run "$JOB" unvendored true
  check "a dependency it cannot fetch fails the step" rc_is 1
  run "$JOB" test-only true
  check "a dependency only a test imports is resolved" rc_is 1
done
run build-and-test race-test true
check "with -race, a race-only test import is resolved" rc_is 1
run build-and-test norace-test true
check "with -race, a !race test import is not needed" rc_is 0
run build-and-test norace-test false
check "without -race, a !race test import is resolved" rc_is 1
run build-and-test race-test false
check "without -race, a race-only test import is not needed" rc_is 0
run lint norace-test true
check "lint, with no tags, resolves a !race test import" rc_is 1

# Build compiles without -race even when Test uses it: a !race production
# import is in Build's graph and must be loaded too.
module norace-main no ""
printf '//go:build !race\n\npackage main\n\nimport "example.invalid/dep"\n\nvar _ = dep.F\n' > "$WORK/norace-main/dep_norace.go"
run build-and-test norace-main true
check "with -race, a !race production import is still resolved, for Build" rc_is 1

# The step's RACE is the workflow's race input, whose default is true, as Test's is.
CASE=race-wiring
python3 - "$WF" > "$WORK/$CASE.log" 2>&1 <<'PY' && RC=0 || RC=$?
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
on = wf.get("on", wf.get(True))
race = on["workflow_call"]["inputs"]["race"]
steps = {s.get("name"): s for s in wf["jobs"]["build-and-test"]["steps"]}
bad = []
if race.get("default") is not True:
    bad.append(f"race input default {race.get('default')!r}")
for name in ("Download private modules", "Test"):
    if steps[name].get("env", {}).get("RACE") != "${{ inputs.race }}":
        bad.append(f"{name}: RACE is {steps[name].get('env', {}).get('RACE')!r}")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
check "the download step and Test read RACE from the race input" rc_is 0

echo "go-ci-prefetch: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
