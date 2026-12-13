#!/usr/bin/env bash
# Tests the "Download private modules" steps of .github/workflows/go-ci-reusable.yml
# (Build and Test's, and Lint's): with a token they load the package graph that
# Build, Test and lint load, the way those load it (review class R13).
#
# - A module that vendors its dependencies passes with no network: the step
#   reads vendor/, as Build does. (`go mod download` ignored vendor/ and failed.)
# - Without vendor/ the step does resolve: a dependency it cannot fetch fails it.
# - A dependency only a test imports is resolved too.
# - The two steps load the graph with the same commands.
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

# module <dir> <vendored: yes|no> <import from main.go> <import from main_test.go>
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
  if [ -n "$4" ]; then
    printf 'package main\n\nimport (\n\t"testing"\n\n\t"%s"\n)\n\nfunc TestF(t *testing.T) { dep.F() }\n' "$4" > "$dir/main_test.go"
  fi
  if [ "$2" = yes ]; then
    mkdir -p "$dir/vendor/example.invalid/dep"
    printf 'package dep\n\nfunc F() {}\n' > "$dir/vendor/example.invalid/dep/dep.go"
    printf '# example.invalid/dep v1.0.0\n## explicit; go 1.22\nexample.invalid/dep\n' > "$dir/vendor/modules.txt"
  fi
}

# run <case> <job> <module dir>: the step, offline, in the module.
run() {
  CASE="$1-$2"
  set +e
  (cd "$WORK/$3" && env -u GOFLAGS GOPROXY=off GOWORK=off GOTOOLCHAIN=local GH_PAT=dummy \
    bash -e "$WORK/$2.sh") > "$WORK/$CASE.log" 2>&1
  RC=$?
  set -e
}
rc_is() { [[ "$RC" == "$1" ]]; }

module vendored yes example.invalid/dep example.invalid/dep
module unvendored no example.invalid/dep ""
module test-only no "" example.invalid/dep

for JOB in build-and-test lint; do
  run vendored "$JOB" vendored
  check "a vendored module passes offline" rc_is 0
  run unvendored "$JOB" unvendored
  check "a dependency it cannot fetch fails the step" rc_is 1
  run test-only "$JOB" test-only
  check "a dependency only a test imports is resolved" rc_is 1
done

CASE=same
sed -n '/export GIT_CONFIG_COUNT/,$p' "$WORK/build-and-test.sh" > "$WORK/a"
sed -n '/export GIT_CONFIG_COUNT/,$p' "$WORK/lint.sh" > "$WORK/b"
diff "$WORK/a" "$WORK/b" > "$WORK/$CASE.log" 2>&1 && RC=0 || RC=$?
check "both steps load the graph with the same commands" rc_is 0

echo "go-ci-prefetch: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
