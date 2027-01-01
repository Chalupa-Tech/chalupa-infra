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
  command -v "$tool" >/dev/null || {
    echo "python-ci-test: $tool is not on PATH" >&2; exit 2
  }
done

PASS=0
FAIL=0

json() { python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

# new_case <name>: an empty repository for the case.
new_case() {
  CASE_DIR="$WORK/$1"
  mkdir -p "$CASE_DIR/repo" "$CASE_DIR/runner"
}

# run_job <job id> <inputs JSON object> [--skip NAME]...: runs the job in the
# case's repository; sets RC.
run_job() {
  local job="$1" inputs="$2"; shift 2
  cat >"$CASE_DIR/ctx.json" <<EOF
{"inputs": $inputs,
 "github": {"event_name": "${EVENT:-pull_request}", "head_ref": "${HEAD_REF:-feat/x}", "run_attempt": "${ATTEMPT:-1}", "event": {"action": "${ACTION:-synchronize}", "label": {"name": "${LABEL:-}"}, "pull_request": {"labels": ${LABELS:-[]}}}},
 "matrix": {"part": "${PART:-1}"},
 "needs": {"test-part": {"result": "${PARTS_RESULT:-skipped}"}, "scope": {"result": "success", "outputs": {"tests": "", "lint": "", "config": "${CONFIG-c0nf1g}"}}, "tests": {"result": "${TESTS_RESULT:-success}", "outputs": {"full": "${FULL:-}", "ran": "${RAN:-}"}}, "db-tests": {"result": "${DB_RESULT:-skipped}"}},
 "runner": {"temp": $(json "$CASE_DIR/runner")},
 "job": {"workflow_repository": "Chalupa-Tech/chalupa-infra", "workflow_sha": "0000000000000000000000000000000000000000"}}
EOF
  set +e
  (cd "$CASE_DIR/repo" && JOB_OUTPUTS="$CASE_DIR/outputs" RUNNER_TEMP="$CASE_DIR/runner" GITHUB_PATH="$CASE_DIR/github-path" \
    python3 "$RUNNER" "$WF" "$job" "$CASE_DIR/ctx.json" "$@") >"$CASE_DIR/log" 2>&1
  RC=$?
  set -e
}

# tests_case <name> <test_command> <check_command>
tests_case() {
  new_case "$1"
  git init -q "$CASE_DIR/repo"
  git -C "$CASE_DIR/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m first
  if [ -n "${SEED_MAP:-}" ]; then echo '{}' >"$CASE_DIR/runner/test-map.json"; fi
  run_job "${JOB:-tests}" "{\"python_version\": \"3.13\", \"test_command\": $(json "$2"), \"check_command\": $(json "$3"), \"test_map\": ${TEST_MAP:-false}, \"fixed_release\": ${FIXED:-false}, \"test_parts\": ${PARTS:-1}}"
}

# lint_case <name> <python_version>: the case's
# repository must hold its files first (write them under $CASE_DIR/repo).
# The guard against a caller's own .shared-rules is skipped, since the test
# makes that directory itself where the checkout would; the shared-rules-dir
# case runs it.
lint_case() {
  # Where the shared-rules checkout puts lint/.
  mkdir -p "$CASE_DIR/repo/.shared-rules"
  cp -R "$ROOT/lint" "$CASE_DIR/repo/.shared-rules/lint"
  run_job lint "{\"python_version\": $(json "$2"), \"fixed_release\": false}" \
    --skip "Install ruff and Semgrep" --skip "The shared rules' checkout directory is not the caller's"
}

# db_case <name> <timescaledb_image> <db_test_command>: the Database Tests
# job's checks before it starts anything (the rest needs docker).
db_case() {
  new_case "$1"
  run_job db-tests "{\"python_version\": \"3.13\", \"timescaledb_image\": $(json "$2"), \"db_test_command\": $(json "$3"), \"fixed_release\": false}" \
    --skip "Start TimescaleDB" --skip "Database tests" --skip "Move the migrations out of the workspace"
}

# job_if <job id> <inputs JSON object>: whether the job's own `if:` lets it
# run (the harness does not evaluate it), printed as true or false.
job_if() {
  python3 -I -B - "$RUNNER" "$WF" "$1" "$2" <<'PY'
import importlib.util, json, sys
import yaml
spec = importlib.util.spec_from_file_location("workflow_job", sys.argv[1])
wj = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wj)
job = yaml.safe_load(open(sys.argv[2]))["jobs"][sys.argv[3]]
print("true" if wj.Ctx({"inputs": {"test_map": False, "fixed_release": False, **json.loads(sys.argv[4])}, "github": {"head_ref": "feat/x", "run_attempt": "1", "event": {"label": {"name": ""}}}}).condition(job.get("if")) else "false")
PY
}

check() {
  local desc="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1))
    echo "FAIL [$(basename "$CASE_DIR")] $desc"
    sed 's/^/    /' "$CASE_DIR/log"
  fi
}
has() { grep -qF -- "$1" "$CASE_DIR/log"; }
# has_word <text>: in the log with its line breaks and spaces removed, for
# Semgrep's report, which wraps a long rule id over lines by terminal width.
has_word() { tr -d ' \n' <"$CASE_DIR/log" | grep -F -- "$1" >/dev/null; }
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

# step_outputs: the names of what the Tests step put out.
step_outputs() {
  python3 -I -c 'import json, sys; steps = json.load(open(sys.argv[1])); print(*sorted(steps["tests"]["outputs"]))' "$CASE_DIR/outputs"
}
# Tests a change reaches (test_map): what the command is told, and what of its
# answer is recorded. A tree is recorded only when everything ran on it.
SAY='echo "select=$CI_TEST_SELECT map=$(basename "$CI_TEST_MAP")"'
tests_case no-map-input 'echo "map=${CI_TEST_MAP:-none}"' ''
check "without test_map the command is told of no map" has "map=none"
check "  and its tree is recorded" has "ci-tested-tree::tests tree="
tests_case own-env 'echo "own=$(env | grep -cE "^(CI_WF_|CONFIG=|LABELS=|EVENT=|HEAD_REF=|ATTEMPT=|TEST_MAP=)")"' ''
check "without test_map the command sees none of the workflow's own variables" has "own=0"
TEST_MAP=true tests_case own-env-map 'echo "own=$(env | grep -cE "^(CI_WF_|CONFIG=|LABELS=)")"' ''
check "  nor with test_map" has "own=0"

TEST_MAP=true tests_case map-full "$SAY; echo full > \"\$CI_TEST_RAN\"" ''
check "with test_map the command may select" has "select=1 map=test-map.json"
check "  and a run that says full is recorded" has "ci-tested-tree::tests tree="

TEST_MAP=true tests_case map-selected "$SAY; echo 'selected 3 of 9 tests' > \"\$CI_TEST_RAN\"" 'echo checks-ran'
check "a selected run passes the job" rc_is 0
check "  and the checks still run" has "checks-ran"
check "  is not recorded" lacks "::notice title=ci-tested-tree"
TEST_MAP=true tests_case map-shouts "echo FULL > \"\$CI_TEST_RAN\"" ''
check "a word that is not exactly full is not recorded" lacks "::notice title=ci-tested-tree"
TEST_MAP=true tests_case map-two-words "printf 'full\\nselected 3 of 9 tests\\n' > \"\$CI_TEST_RAN\"" ''
check "nor is full with anything after it" lacks "::notice title=ci-tested-tree"
TEST_MAP=true tests_case map-own-output "echo full=true >> \"\$GITHUB_OUTPUT\"; echo 'selected 3 of 9 tests' > \"\$CI_TEST_RAN\"" ''
check "a command's own output is not the verdict" lacks "::notice title=ci-tested-tree"
check "  and it may write one" rc_is 0
TEST_MAP=true CONFIG='' tests_case map-no-config "$SAY" ''
check "without Change Scope's configuration everything runs" has "select=0"
MOVES='git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m second; echo x > f; git add f; git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm third'
tests_case tree-before "$MOVES" ''
check "the tree recorded is the one checked out, not one the command made" \
  has "ci-tested-tree::tests tree=4b825dc642cb6eb9a060e54bf8d69288fbee4904 "

TEST_MAP=true tests_case map-silent "$SAY" ''
check "a command that does not say what ran is not recorded" lacks "::notice title=ci-tested-tree"

TEST_MAP=true tests_case map-full-fails "echo full > \"\$CI_TEST_RAN\"; false" ''
check "a failing command fails the job" rc_is 1
check "  and is not recorded" lacks "::notice title=ci-tested-tree"

TEST_MAP=true ACTION=labeled LABELS='[{"name": "other"}]' tests_case map-other-label "$SAY" ''
check "another label still selects" has "select=1"
FULL_LABEL='[{"name": "other"}, {"name": "full-tests"}]'
for action in labeled opened edited reopened unlabeled; do
  TEST_MAP=true ACTION=$action LABELS="$FULL_LABEL" tests_case "map-label-$action" "$SAY" ''
  check "the label full-tests runs everything ($action)" has "select=0"
done
TEST_MAP=true ACTION=synchronize LABELS="$FULL_LABEL" tests_case map-label-push "$SAY" ''
check "  but not on a later push, which it was not put on" has "select=1"
TEST_MAP=true ACTION=synchronize ATTEMPT=2 LABELS="$FULL_LABEL" tests_case map-label-push-rerun "$SAY" ''
check "  whose re-run runs everything" has "select=0"
TEST_MAP=true ACTION=unlabeled LABEL=full-tests tests_case map-label-off "$SAY" ''
check "taking the label off runs everything too: its run can cancel the one that puts it on again" has "select=0"
TEST_MAP=true ACTION=unlabeled LABEL=other tests_case map-other-label-off "$SAY" ''
check "  but not another label" has "select=1"
TEST_MAP=true ATTEMPT=2 tests_case map-rerun "$SAY" ''
check "a re-run runs everything" has "select=0"
TEST_MAP=true EVENT=push tests_case map-push "$SAY" ''
check "a run that is no pull request's runs everything" has "select=0"
for action in opened synchronize labeled edited; do
  TEST_MAP=true HEAD_REF=ci/promote-v1.2.3 ACTION=$action LABEL="$([ "$action" != labeled ] || echo other)" LABELS="$FULL_LABEL" SEED_MAP=1 \
    tests_case "map-promote-$action" 'echo command-ran' 'echo checks-ran'
  check "a release pull request nobody asked to test runs no test ($action)" lacks "command-ran"
  check "  and is not recorded" lacks "::notice title=ci-tested-tree"
  check "  and the repository's checks run" has "checks-ran"
  check "  and pass" rc_is 0
  check "  and says that nothing ran" test "$(step_outputs)" = ran
done
for action in labeled unlabeled; do
  TEST_MAP=true HEAD_REF=ci/promote-v1.2.3 ACTION=$action LABEL=full-tests tests_case "map-promote-asked-$action" "$SAY; echo full > \"\$CI_TEST_RAN\"" ''
  check "the label full-tests, $action, runs everything on a release pull request" has "select=0"
  check "  and it is recorded" has "ci-tested-tree::tests tree="
done
TEST_MAP=true HEAD_REF=ci/promote-v1.2.3 ATTEMPT=2 tests_case map-promote-rerun "$SAY" ''
check "  and so does a re-run" has "select=0"
# A release of one commit: tested when it is opened, on the commit it releases.
fixed_case() {
  new_case "$1"
  mkdir -p "$CASE_DIR/repo"
  git init -q "$CASE_DIR/repo"
  local g=(git -C "$CASE_DIR/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false)
  echo released >"$CASE_DIR/repo/which"
  "${g[@]}" add which
  "${g[@]}" commit -q -m released
  mkdir "$CASE_DIR/repo/changes"
  echo x >"$CASE_DIR/repo/CHANGELOG.md"
  "${g[@]}" add .
  if [ -n "${BESIDES:-}" ]; then echo besides >"$CASE_DIR/repo/which"; fi
  "${g[@]}" commit -qa -m notes -m "Release-Commit: ${NAMES:-$("${g[@]}" rev-parse HEAD)}"
  run_job tests "{\"python_version\": \"3.13\", \"test_command\": $(json 'echo "on=$(cat which)$(ls CHANGELOG.md 2>/dev/null) select=$CI_TEST_SELECT"; echo full > "$CI_TEST_RAN"'), \"check_command\": \"\", \"test_map\": true, \"fixed_release\": $2, \"test_parts\": 1}"
}
HEAD_REF=ci/promote-v1.2.3 ACTION=opened fixed_case fixed-release true
check "a release of one commit is tested when it is opened, on that commit, whole" has "on=released select=0"
check "  and it is recorded" has "ci-tested-tree::tests tree=$(git -C "$CASE_DIR/repo" rev-parse 'HEAD^{tree}')"
HEAD_REF=feat/x ACTION=opened fixed_case fixed-other-branch true
check "  and another pull request of that caller is tested as it is" has "on=releasedCHANGELOG.md select=1"
HEAD_REF=ci/promote-v1.2.3 ACTION=labeled LABEL=full-tests fixed_case fixed-off false
check "  and so is the release of a caller without it" has "on=releasedCHANGELOG.md select=0"
BESIDES=1 HEAD_REF=ci/promote-v1.2.3 ACTION=opened fixed_case fixed-with-code true
check "a branch named as a release that changes code is refused, not tested without it" rc_is 1
check "  and no test runs" lacks "on="
NAMES=$(printf 'a%.0s' {1..40}) HEAD_REF=ci/promote-v1.2.3 ACTION=opened fixed_case fixed-rebased true
check "  and so is a release moved onto another commit" rc_is 1
HEAD_REF=ci/promote-v1.2.3 tests_case no-map-promote 'echo command-ran' ''
check "a caller without test_map tests its release pull requests as before" has "command-ran"
TEST_MAP=true HEAD_REF=feat/ci/promote-v1 tests_case map-not-promote "$SAY" ''
check "  another branch that names one selects" has "select=1"
TEST_MAP=true SEED_MAP=1 tests_case map-stale '[ -e "$CI_TEST_MAP" ] && echo stale-map || echo no-map' ''
check "a map another run left on the runner is not read" has "no-map"

# The tests in parts (test_parts): what a part is told, and what Tests makes of the parts.
# Two steps: bash 5 refuses ${X##*/} of an unset X under set -u, and the Mac's bash 3.2 does not.
TOLD='r=${CI_TEST_REPORT:-} j=${CI_TEST_JOIN:-}; echo "part=${CI_TEST_PART:-no} report=${r##*/} join=${j##*/}:${CI_TEST_PARTS:-} select=${CI_TEST_SELECT:-unset}"'
REPORT='echo r > "$CI_TEST_REPORT"; ls "$(dirname "$CI_TEST_REPORT")"'
JOB=test-part PARTS=3 PART=2 TEST_MAP=true tests_case part "$TOLD; $REPORT" ''
check "a part is told which it is, where its report goes, and whether to select" has "part=2/3 report=part-2.json join=: select=1"
check "  and passes" rc_is 0
check "  and says nothing of what ran: it is not the whole suite" test "$(step_outputs)" = tree
JOB=test-part PARTS=3 PART=2 TEST_MAP=true ACTION=labeled LABELS="$FULL_LABEL" tests_case part-label "$TOLD" ''
check "the label full-tests reaches a part" has "part=2/3 report=part-2.json join=: select=0"
JOB=test-part PARTS=2 PART=1 tests_case part-no-map "$TOLD" ''
check "a part of a caller without test_map is told which it is" has "part=1/2 report=part-1.json join=: select=unset"
JOB=test-part PARTS=3 tests_case part-fails 'false' ''
check "a failing part fails its job" rc_is 1
JOB=test-part PARTS=3 tests_case part-empty '' ''
check "an empty test command fails a part" has "test_command is empty"

PARTS=3 PARTS_RESULT=success TEST_MAP=true tests_case join "$TOLD; echo full > \"\$CI_TEST_RAN\"" 'echo checks-ran'
check "Tests joins the parts that passed" has "part=no report= join=test-parts:3"
check "  and records the tree when the join says full" has "ci-tested-tree::tests tree="
check "  and the repository's checks run" has "checks-ran"
PARTS=3 PARTS_RESULT=success TEST_MAP=true tests_case join-selected "echo 'selected 3 of 9 tests' > \"\$CI_TEST_RAN\"" ''
check "a selected run in parts passes" rc_is 0
check "  says what ran" test "$(step_outputs)" = "ran tree"
check "  and is not recorded" lacks "::notice title=ci-tested-tree"
PARTS=3 PARTS_RESULT=success TEST_MAP=true tests_case join-refused 'false' ''
check "Tests fails when the join refuses the parts" rc_is 1
check "  and records nothing" lacks "::notice title=ci-tested-tree"
for result in failure cancelled ''; do
  for map in true false; do
    PARTS=3 PARTS_RESULT="${result:-none}" TEST_MAP=$map tests_case "join-${result:-none}-$map" 'echo command-ran' 'echo checks-ran'
    check "Tests fails when a part ended '${result:-none}' (test_map $map)" rc_is 1
    check "  without running the command" lacks "command-ran"
    check "  and records nothing" lacks "::notice title=ci-tested-tree"
    check "  and the repository's checks still run" has "checks-ran"
  done
done
for map in true false; do
  CI_WF_PART=1 CI_WF_PARTS=2 CI_TEST_PART=1/2 CI_TEST_REPORT=/tmp/r CI_TEST_JOIN=/tmp/j CI_TEST_PARTS=2 TEST_MAP=$map \
    tests_case "one-job-runner-env-$map" "$TOLD; if [ -n \"\${CI_TEST_RAN:-}\" ]; then echo full > \"\$CI_TEST_RAN\"; fi" ''
  check "a caller without parts runs whole, whatever the runner's environment holds (test_map $map)" has "part=no report= join=: "
  check "  and is recorded" has "ci-tested-tree::tests tree="
done
PARTS=3 PARTS_RESULT=skipped ATTEMPT=2 TEST_MAP=true tests_case join-skipped "$TOLD; echo full > \"\$CI_TEST_RAN\"" ''
check "Tests runs the whole suite itself when no part ran" has "part=no report= join=: select=0"
check "  and records it" has "ci-tested-tree::tests tree="

# call_name <case> <job> <python version>: what the job names its call's reports by.
call_name() {
  new_case "$1"
  git init -q "$CASE_DIR/repo"
  git -C "$CASE_DIR/repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m first
  PARTS_RESULT=success run_job "$2" "{\"python_version\": \"$3\", \"test_command\": \"true\", \"check_command\": \"\", \"test_map\": false, \"fixed_release\": false, \"test_parts\": 2}"
  NAME=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["call"]["outputs"]["id"])' "$CASE_DIR/outputs")
}
call_name call-part test-part 3.13
ONE=$NAME
call_name call-join tests 3.13
TWO=$NAME
call_name call-other tests 3.12
OTHER=$NAME
check "a part and Tests name their call alike" test "$ONE" = "$TWO"
check "  by a hash" grep -qE '^[0-9a-f]{16}$' <<<"$ONE"
check "  and a call with other inputs otherwise" test "$ONE" != "$OTHER"

new_case parts-matrix
check "test_parts names as many parts as it says" python3 -I - "$WF" <<'PY'
import json, re, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
m = re.fullmatch(r"\$\{\{ fromJSON\('(.*)'\)\[inputs\.test_parts\] \}\}", wf["jobs"]["test-part"]["strategy"]["matrix"]["part"])
lists = json.loads(m[1])
sys.exit(0 if len(lists) == 5 and all(l == list(range(1, n + 1)) for n, l in enumerate(lists))
         and wf[True]["workflow_call"]["inputs"]["test_parts"]["default"] == 1 else 1)
PY

# full_case <name> <tests result> <what ran>: the check a merge waits for.
full_case() {
  new_case "$1"
  TESTS_RESULT="$2" FULL="$([ "$3" != full ] || echo true)" RAN="$3" run_job full-suite \
    "{\"test_map\": true, \"fixed_release\": false, \"timescaledb_image\": \"${DB:-}\", \"db_test_command\": \"${DB:-}\"}"
}
full_case full-suite-no-db success full
check "Full Test Suite needs no Database Tests from a caller without them" rc_is 0
DB=x DB_RESULT=failure full_case full-suite-db-failed success full
check "Full Test Suite fails with the Database Tests job" rc_is 1
DB=x DB_RESULT=skipped full_case full-suite-db-skipped success full
check "  and when it was wanted and did not run" rc_is 1
DB=x DB_RESULT=success full_case full-suite success full
check "Full Test Suite passes when everything ran" rc_is 0
full_case full-suite-selected success 'selected 3 of 9 tests'
check "Full Test Suite fails on a selected run" rc_is 1
check "  and names the label" has "add the label full-tests"
check "  and says what to do when it is on already" has "take it off and add it again"
full_case full-suite-unknown success unknown
check "Full Test Suite fails when the command did not say" rc_is 1
check "  and does not claim a selection" has "did not say what it ran"
for event in "1 " "2 waits"; do
  HEAD_REF=ci/promote-v1.2.3 ATTEMPT=${event%% *} DB=x DB_RESULT=skipped full_case "full-suite-waits-${event%% *}" success "${event#* }"
  check "Full Test Suite fails on a release pull request nobody asked to test (attempt ${event%% *})" rc_is 1
  check "  and says how to ask" has "add the label full-tests"
done
HEAD_REF=ci/promote-v1.2.3 DB=x DB_RESULT=skipped full_case full-suite-waits-passed success full
check "  also when Change Scope found an earlier pass: the Database Tests did not run" rc_is 1
HEAD_REF=ci/promote-v1.2.3 LABEL=full-tests ACTION=labeled DB=x DB_RESULT=success full_case full-suite-asked success full
check "Full Test Suite passes on one that was asked and ran everything" rc_is 0
full_case full-suite-failed failure full
check "Full Test Suite fails with the Tests job" rc_is 1

tests_case empty-tests '' 'echo checks-ran'
check "an empty test command fails the job" rc_is 1
check "  with a message naming the input" has "test_command is empty"

tests_case blank-tests $' \n\t ' ''
check "a test command of only whitespace fails the job" rc_is 1
check "  with a message naming the input" has "test_command is empty"

tests_case comment-tests $'# python3 run_tests.py\n  # off for now\n' ''
check "a test command of only comments fails the job" rc_is 1
check "  with a message naming the input" has "test_command is empty"

tests_case blank-checks 'echo tests-ran' $'\n  \n'
check "a check command of only whitespace fails the job" rc_is 1
check "  with a message naming the input" has "check_command has no command"

tests_case comment-checks 'echo tests-ran' $'# python3 rig/precommit.py\n'
check "a check command of only comments fails the job" rc_is 1

tests_case indented-hash 'echo "a # b" && echo hash-ok' ''
check "a command containing # still runs" has "hash-ok"

# --- Database Tests job ------------------------------------------------------

new_case db-if
check "Database Tests is skipped when neither input is given" \
  test "$(job_if db-tests '{"timescaledb_image": "", "db_test_command": ""}')" = false
check "  and runs when only db_test_command is given (to fail, not skip)" \
  test "$(job_if db-tests '{"timescaledb_image": "", "db_test_command": "x"}')" = true
check "  and runs when only timescaledb_image is given" \
  test "$(job_if db-tests '{"timescaledb_image": "img", "db_test_command": ""}')" = true

db_case db-no-image '' 'python3 -m unittest'
check "db_test_command without timescaledb_image fails" rc_is 1
check "  with a message naming the input" has "timescaledb_image is empty"

db_case db-no-command 'timescale/timescaledb:2.19.3-pg16' $' \n# later\n'
check "timescaledb_image without a db_test_command fails" rc_is 1
check "  with a message naming the input" has "db_test_command is empty"

db_case db-both 'timescale/timescaledb:2.19.3-pg16' 'true'
check "both inputs given: the checks before the database pass" rc_is 0

new_case db-migrations-dir
mkdir -p "$CASE_DIR/repo/.infra-migrations"
run_job db-tests '{"python_version": "3.13", "timescaledb_image": "img", "db_test_command": "true", "fixed_release": false}' \
  --skip "Start TimescaleDB" --skip "Database tests" --skip "Move the migrations out of the workspace"
check "a caller with its own .infra-migrations is refused" rc_is 1
check "  with a message naming the directory" has ".infra-migrations exists"

# --- Lint job ----------------------------------------------------------------

clean_py() {
  mkdir -p "$CASE_DIR/repo/pkg"
  cat >"$CASE_DIR/repo/pkg/ok.py" <<'EOF'
def pairs(a, b):
    return list(zip(a, b, strict=True))
EOF
}

new_case lint-clean
clean_py
lint_case lint-clean 3.13
check "clean code passes Lint" rc_is 0
check "  ruff ran" has "--- run: ruff"
check "  Semgrep ran" has "--- run: Semgrep (shared rules)"

new_case bare-except
clean_py
cat >"$CASE_DIR/repo/pkg/bad.py" <<'EOF'
def f():
    try:
        return 1
    except:
        return 0
EOF
lint_case bare-except 3.13
check "a bare except fails Lint" rc_is 1
check "  reported as E722" has "E722"
check "  and Semgrep still runs after the ruff failure" has "--- run: Semgrep (shared rules)"

# B905 applies only from Python 3.10, and ruff's default target is 3.10: the
# 3.9 case passing is what shows python_version reaches ruff.
new_case zip-old-target
mkdir -p "$CASE_DIR/repo/pkg"
printf 'def pairs(a, b):\n    return list(zip(a, b))\n' >"$CASE_DIR/repo/pkg/z.py"
lint_case zip-old-target 3.9
check "python_version reaches ruff: B905 is not reported at 3.9" rc_is 0

new_case zip-strict
mkdir -p "$CASE_DIR/repo/pkg"
printf 'def pairs(a, b):\n    return list(zip(a, b))\n' >"$CASE_DIR/repo/pkg/z.py"
lint_case zip-strict 3.13
check "zip() without strict= fails Lint at 3.13" rc_is 1
check "  reported as B905" has "B905"

new_case patch-version
mkdir -p "$CASE_DIR/repo/pkg"
printf 'def pairs(a, b):\n    return list(zip(a, b))\n' >"$CASE_DIR/repo/pkg/z.py"
lint_case patch-version 3.13.1
check "a 3.N.M python_version reaches ruff as py3N" has "B905"

new_case bad-version
clean_py
lint_case bad-version 'pypy3.10'
check "a python_version ruff cannot target fails Lint" rc_is 1
check "  with a message naming the input" has "python_version 'pypy3.10'"

# The repository's own ruff.toml selecting nothing does not turn the shared
# selection off.
new_case own-config
clean_py
printf '[lint]\nselect = []\nignore = ["E722"]\n' >"$CASE_DIR/repo/ruff.toml"
printf 'try:\n    pass\nexcept:\n    pass\n' >"$CASE_DIR/repo/pkg/bad.py"
lint_case own-config 3.13
check "the repository's own ruff.toml is not read" rc_is 1
check "  E722 reported despite it" has "E722"

# What ruff skips is lint/ruff.toml's alone: any directory named tests.
new_case exclude
clean_py
mkdir -p "$CASE_DIR/repo/tests" "$CASE_DIR/repo/pkg/tests" "$CASE_DIR/repo/scripts"
printf 'try:\n    pass\nexcept:\n    pass\n' >"$CASE_DIR/repo/tests/t.py"
printf 'try:\n    pass\nexcept:\n    pass\n' >"$CASE_DIR/repo/pkg/tests/t.py"
printf 'try:\n    pass\nexcept:\n    pass\n' >"$CASE_DIR/repo/scripts/s.py"
lint_case exclude 3.13
check "code outside tests/ is checked" rc_is 1
check "  the script is reported" has "scripts/s.py"
check "  tests/ is not" lacks "tests/t.py"

# Every input is one a caller may set without weakening a check; a new one
# is argued for here. (Removed: lint, which skipped a job; ruff_extend_exclude,
# which narrowed the scan; ruff_version, which pip could resolve to a project
# in the caller's checkout. test_map lets a run test less, and adds the check
# Full Test Suite, which fails until everything has run on the commit; fixed_release
# tests a release pull request on the commit it releases, sooner and not less; test_parts
# runs the same tests in several jobs, and Tests fails unless they add up.)
new_case inputs-exact
check "the workflow's inputs are exactly the known ones" python3 -I - "$WF" <<'PY'
import sys, yaml
inputs = yaml.safe_load(open(sys.argv[1]))[True]["workflow_call"]["inputs"]
sys.exit(0 if set(inputs) == {"python_version", "test_command", "check_command", "timescaledb_image",
                             "db_test_command", "changelog_files", "changelog_release_gate", "test_map", "fixed_release", "test_parts"} else 1)
PY

new_case no-exclude-input
check "the workflow has no input that narrows the ruff scan" python3 -I - "$WF" <<'PY'
import sys, yaml
inputs = yaml.safe_load(open(sys.argv[1]))[True]["workflow_call"]["inputs"]
sys.exit(1 if any("exclude" in k for k in inputs) else 0)
PY

new_case semgrep-error
clean_py
printf 'def count(d, k):\n    return d.get(k, 0)\n' >"$CASE_DIR/repo/pkg/counts.py"
lint_case semgrep-error 3.13
check "a shared Semgrep ERROR rule fails Lint" rc_is 1
check "  ruff passed first" has "--- run: Semgrep (shared rules)"
check "  reported by the rule" has_word "dict-get-zero-default"

# The shared rules' own test cases are moved out of the workspace before
# either tool scans it: lint/semgrep/rules.py has a finding on every rule.
new_case rules-moved
clean_py
lint_case rules-moved 3.13
check "the shared rules' test cases are not scanned" rc_is 0
check "  and are gone from the workspace" test ! -e "$CASE_DIR/repo/.shared-rules"

# A caller's own .shared-rules would be replaced by the checkout.
new_case shared-rules-dir
clean_py
mkdir -p "$CASE_DIR/repo/.shared-rules"
run_job lint '{"python_version": "3.13"}' --skip "Install ruff and Semgrep"
check "a caller with its own .shared-rules is refused" rc_is 1
check "  with a message naming the directory" has ".shared-rules exists"

# A tracked file that .gitignore names is still checked, by both tools.
new_case gitignored
clean_py
printf 'pkg/ignored.py\npkg/ignored_sg.py\n' >"$CASE_DIR/repo/.gitignore"
printf 'try:\n    pass\nexcept:\n    pass\n' >"$CASE_DIR/repo/pkg/ignored.py"
printf 'def count(d, k):\n    return d.get(k, 0)\n' >"$CASE_DIR/repo/pkg/ignored_sg.py"
git -C "$CASE_DIR/repo" init -q && git -C "$CASE_DIR/repo" add -f . >/dev/null
lint_case gitignored 3.13
check "ruff checks a file .gitignore names" rc_is 1
check "  reported" has "pkg/ignored.py"
check "Semgrep scans a tracked file .gitignore names" has_word "pkg/ignored_sg.py"

# Semgrep's default skips files over 1 MB without failing.
new_case large-file
clean_py
{
  printf 'def count(d, k):\n    return d.get(k, 0)\n'
  head -c 1100000 /dev/zero | tr '\0' '#'
  printf '\n'
} >"$CASE_DIR/repo/pkg/big.py"
lint_case large-file 3.13
check "a Python file over 1 MB is still scanned by Semgrep" rc_is 1
check "  reported by the rule" has_word "dict-get-zero-default"

# The Lint job's tools run on a fixed interpreter: Semgrep needs 3.10 or
# later, whatever the caller's python_version.
new_case tools-python
check "the Lint job's setup-python does not take the caller's version" python3 -I - "$WF" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["lint"]["steps"]
versions = [s["with"]["python-version"] for s in steps if str(s.get("uses", "")).startswith("actions/setup-python")]
sys.exit(0 if versions and all("inputs." not in str(v) for v in versions) else 1)
PY

# Lint has no switch: a skipped job would pass a required check. Only Change
# Scope skips it, when it already passed on the same tree and rules
# (ci-change-scope-test.sh); no input does.
new_case lint-always
check "the Lint job's only if: is Change Scope's and the workflow has no lint input" python3 -I - "$WF" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
cond = wf["jobs"]["lint"].get("if")
sys.exit(0 if cond == "${{ !cancelled() && (needs.scope.result != 'success' || needs.scope.outputs.lint != 'skip' || github.run_attempt != '1') }}"
         and "lint" not in wf[True]["workflow_call"]["inputs"] else 1)
PY

# --- The harness's status functions ------------------------------------------

new_case harness
cat >"$CASE_DIR/wf.yml" <<'YML'
jobs:
  j:
    steps:
      - name: fail
        run: exit 1
      - name: quoted
        if: "'failure()' == 'failure()'"
        run: echo quoted-ran
      - name: upper
        if: ${{ !CANCELLED() }}
        run: echo upper-ran
      - name: spaced
        if: ${{ !cancelled( ) }}
        run: echo spaced-ran
      - name: plain
        run: echo plain-ran
YML
printf '{}' >"$CASE_DIR/ctx.json"
set +e
python3 "$RUNNER" "$CASE_DIR/wf.yml" j "$CASE_DIR/ctx.json" >"$CASE_DIR/log" 2>&1
RC=$?
set -e
check "harness: the failed step fails the job" rc_is 1
check "harness: a status function named in a string is not a call" lacks "quoted-ran"
check "harness: function names are case-insensitive" has "upper-ran"
check "harness: a step with no condition is skipped after a failure" lacks "plain-ran"
check "harness: a call may have spaces inside its parentheses" has "spaced-ran"

new_case harness-coe
printf 'jobs:\n  j:\n    steps:\n      - name: t\n        continue-on-error: true\n        run: exit 1\n' >"$CASE_DIR/wf.yml"
printf '{}' >"$CASE_DIR/ctx.json"
set +e
python3 "$RUNNER" "$CASE_DIR/wf.yml" j "$CASE_DIR/ctx.json" >"$CASE_DIR/log" 2>&1
RC=$?
set -e
check "harness: continue-on-error is refused as a harness error" rc_is 2

# `!` binds tighter than `==` on GitHub: !'' == true is (!'') == true, true.
# harness_eval <expression>: the harness's value of it, with inputs.a = ''.
harness_eval() {
  python3 -I -B - "$RUNNER" "$1" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("workflow_job", sys.argv[1])
wj = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wj)
print(str(wj.Ctx({"inputs": {"a": ""}}).evaluate(sys.argv[2])).lower())
PY
}
new_case harness-not
check "harness: ! binds tighter than ==" test "$(harness_eval '!inputs.a == true' 2>&1)" = true
new_case harness-syntax
set +e
harness_eval 'success() failure()' >"$CASE_DIR/log" 2>&1
RC=$?
set -e
check "harness: an expression that does not parse is a harness error (2), not a step failure" rc_is 2
new_case harness-chained
set +e
harness_eval 'false == false == true' >"$CASE_DIR/log" 2>&1
RC=$?
set -e
check "harness: a chained comparison (Python chains, GitHub does not) is a harness error" rc_is 2
new_case harness-empty-group
set +e
harness_eval 'success() && ()' >"$CASE_DIR/log" 2>&1
RC=$?
set -e
check "harness: empty parentheses are a harness error" rc_is 2
new_case harness-adjacent
set +e
harness_eval 'always() || (false)(true)' >"$CASE_DIR/log" 2>&1
RC=$?
set -e
check "harness: adjacent groups are a harness error, even in a branch Python would short-circuit" rc_is 2
new_case harness-grouped
check "harness: a grouped comparison compared again is fine" test "$(harness_eval "(inputs.a == '') == true" 2>&1)" = true

echo "python-ci: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
