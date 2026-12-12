#!/usr/bin/env bash
# Tests .github/workflows/python-ci-reusable.yml's Tests and Lint jobs: a
# failing test command or repository check fails Tests, and the checks run
# after a test failure; ruff with lint/ruff.toml (never the repository's own
# ruff.toml) at the caller's Python version, with its excludes, and the
# shared Semgrep rules each fail Lint, and Semgrep runs after a ruff failure.
# The live check is a caller's pull request (py-ranking-rig, platform 114e).
#
# Jobs run through scripts/ci-tests/workflow-job.py: `uses:` steps are skipped,
# so the test puts the shared rules where their checkout would, and the
# install step is skipped: ruff and semgrep come from PATH, at the versions
# the workflow pins (validate-infra.yml installs them).
#
# Usage: scripts/ci-tests/python-ci-test.sh
# Needs: bash, git, python3 with PyYAML, ruff and semgrep on PATH.
# Set TMPDIR to a writable dir; semgrep writes under $HOME.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WF="${WF:-$ROOT/.github/workflows/python-ci-reusable.yml}"
RUNNER="$ROOT/scripts/ci-tests/workflow-job.py"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/python-ci-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

for tool in ruff semgrep; do
  command -v "$tool" >/dev/null || { echo "python-ci-test: $tool is not on PATH" >&2; exit 2; }
done

PASS=0
FAIL=0

json() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

# new_case <name>: an empty repository for the case.
new_case() {
  CASE_DIR="$WORK/$1"
  mkdir -p "$CASE_DIR/repo" "$CASE_DIR/runner"
}

# run_job <job id> <inputs JSON object> [--skip NAME]...: runs the job in the
# case's repository; sets RC.
run_job() {
  local job="$1" inputs="$2"; shift 2
  cat > "$CASE_DIR/ctx.json" <<EOF
{"inputs": $inputs,
 "github": {"event_name": "pull_request"},
 "runner": {"temp": $(json "$CASE_DIR/runner")},
 "job": {"workflow_repository": "Chalupa-Tech/chalupa-infra", "workflow_sha": "0000000000000000000000000000000000000000"}}
EOF
  set +e
  (cd "$CASE_DIR/repo" && RUNNER_TEMP="$CASE_DIR/runner" GITHUB_PATH="$CASE_DIR/github-path" \
    python3 "$RUNNER" "$WF" "$job" "$CASE_DIR/ctx.json" "$@") > "$CASE_DIR/log" 2>&1
  RC=$?
  set -e
}

# tests_case <name> <test_command> <check_command>
tests_case() {
  new_case "$1"
  run_job tests "{\"python_version\": \"3.13\", \"test_command\": $(json "$2"), \"check_command\": $(json "$3")}"
}

# lint_case <name> <python_version> <ruff_extend_exclude>: the case's
# repository must hold its files first (write them under $CASE_DIR/repo).
lint_case() {
  # Where the shared-rules checkout puts lint/.
  mkdir -p "$CASE_DIR/repo/.shared-rules"
  cp -R "$ROOT/lint" "$CASE_DIR/repo/.shared-rules/lint"
  run_job lint "{\"python_version\": $(json "$2"), \"ruff_extend_exclude\": $(json "$3")}" \
    --skip "Install ruff and Semgrep"
}

check() {
  local desc="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); echo "FAIL [$(basename "$CASE_DIR")] $desc"
    sed 's/^/    /' "$CASE_DIR/log"
  fi
}
has() { grep -qF -- "$1" "$CASE_DIR/log"; }
lacks() { ! has "$1"; }
rc_is() { [ "$RC" -eq "$1" ]; }

# --- Tests job ---------------------------------------------------------------

tests_case pass 'echo tests-ran' 'echo checks-ran'
check "passing tests and checks pass the job" rc_is 0
check "the test command ran" has "tests-ran"
check "the check command ran" has "checks-ran"

tests_case test-fails 'echo tests-ran; exit 3' 'echo checks-ran'
check "a failing test command fails the job" rc_is 1
check "the checks still run after a test failure" has "checks-ran"

tests_case check-fails 'echo tests-ran' 'echo checks-ran; false'
check "a failing check command fails the job" rc_is 1

tests_case pipefail 'false | true' ''
check "a failure inside a pipeline is not hidden by its last command" rc_is 1

tests_case shell-syntax 'test "a b" = "a b" && echo quoted-ok' ''
check "the test command is shell source: quoting and && work" rc_is 0
check "  and it ran" has "quoted-ok"

tests_case no-checks 'echo tests-ran' ''
check "no check command: the job passes" rc_is 0
check "  and the checks step is not run" has "--- not run (if): Repository checks"

tests_case empty-tests '' 'echo checks-ran'
check "an empty test command fails the job" rc_is 1
check "  with a message naming the input" has "test_command is empty"

# --- Lint job ----------------------------------------------------------------

clean_py() {
  mkdir -p "$CASE_DIR/repo/pkg"
  cat > "$CASE_DIR/repo/pkg/ok.py" <<'EOF'
def pairs(a, b):
    return list(zip(a, b, strict=True))
EOF
}

new_case lint-clean; clean_py; lint_case lint-clean 3.13 ''
check "clean code passes Lint" rc_is 0
check "  ruff ran" has "--- run: ruff"
check "  Semgrep ran" has "--- run: Semgrep (shared rules)"

new_case bare-except; clean_py
cat > "$CASE_DIR/repo/pkg/bad.py" <<'EOF'
def f():
    try:
        return 1
    except:
        return 0
EOF
lint_case bare-except 3.13 ''
check "a bare except fails Lint" rc_is 1
check "  reported as E722" has "E722"
check "  and Semgrep still runs after the ruff failure" has "--- run: Semgrep (shared rules)"

# B905 applies only from Python 3.10, and ruff's default target is 3.10: the
# 3.9 case passing is what shows python_version reaches ruff.
new_case zip-old-target
mkdir -p "$CASE_DIR/repo/pkg"
printf 'def pairs(a, b):\n    return list(zip(a, b))\n' > "$CASE_DIR/repo/pkg/z.py"
lint_case zip-old-target 3.9 ''
check "python_version reaches ruff: B905 is not reported at 3.9" rc_is 0

new_case zip-strict
mkdir -p "$CASE_DIR/repo/pkg"
printf 'def pairs(a, b):\n    return list(zip(a, b))\n' > "$CASE_DIR/repo/pkg/z.py"
lint_case zip-strict 3.13 ''
check "zip() without strict= fails Lint at 3.13" rc_is 1
check "  reported as B905" has "B905"

new_case patch-version
mkdir -p "$CASE_DIR/repo/pkg"
printf 'def pairs(a, b):\n    return list(zip(a, b))\n' > "$CASE_DIR/repo/pkg/z.py"
lint_case patch-version 3.13.1 ''
check "a 3.N.M python_version reaches ruff as py3N" has "B905"

new_case bad-version; clean_py; lint_case bad-version 'pypy3.10' ''
check "a python_version ruff cannot target fails Lint" rc_is 1
check "  with a message naming the input" has "python_version 'pypy3.10'"

# The repository's own ruff.toml selecting nothing does not turn the shared
# selection off.
new_case own-config; clean_py
printf '[lint]\nselect = []\nignore = ["E722"]\n' > "$CASE_DIR/repo/ruff.toml"
printf 'try:\n    pass\nexcept:\n    pass\n' > "$CASE_DIR/repo/pkg/bad.py"
lint_case own-config 3.13 ''
check "the repository's own ruff.toml is not read" rc_is 1
check "  E722 reported despite it" has "E722"

new_case exclude; clean_py
mkdir -p "$CASE_DIR/repo/tests" "$CASE_DIR/repo/scripts"
printf 'try:\n    pass\nexcept:\n    pass\n' > "$CASE_DIR/repo/tests/t.py"
printf 'try:\n    pass\nexcept:\n    pass\n' > "$CASE_DIR/repo/scripts/s.py"
lint_case exclude 3.13 'tests,scripts'
check "ruff_extend_exclude skips every listed path" rc_is 0

new_case exclude-one; clean_py
mkdir -p "$CASE_DIR/repo/tests" "$CASE_DIR/repo/scripts"
printf 'try:\n    pass\nexcept:\n    pass\n' > "$CASE_DIR/repo/tests/t.py"
printf 'try:\n    pass\nexcept:\n    pass\n' > "$CASE_DIR/repo/scripts/s.py"
lint_case exclude-one 3.13 'tests'
check "a path not in ruff_extend_exclude is still checked" rc_is 1
check "  the unexcluded file is the one reported" has "scripts/s.py"
check "  the excluded file is not" lacks "tests/t.py"

new_case semgrep-error; clean_py
printf 'def count(d, k):\n    return d.get(k, 0)\n' > "$CASE_DIR/repo/pkg/counts.py"
lint_case semgrep-error 3.13 ''
check "a shared Semgrep ERROR rule fails Lint" rc_is 1
check "  ruff passed first" has "--- run: Semgrep (shared rules)"
check "  reported by the rule" has "dict-get-zero-default"

# The shared rules' own test cases are moved out of the workspace before
# either tool scans it: lint/semgrep/rules.py has a finding on every rule.
new_case rules-moved; clean_py; lint_case rules-moved 3.13 ''
check "the shared rules' test cases are not scanned" rc_is 0
check "  and are gone from the workspace" test ! -e "$CASE_DIR/repo/.shared-rules"

echo "python-ci: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
