#!/usr/bin/env bash
# Tests the input handling of .github/workflows/image-check-reusable.yml: the
# steps before the build refuse a path outside the repository, a missing
# Dockerfile, a build argument the build owns or gives twice, a test command
# of more than one line, and a test the platforms do not build; and they pass
# good inputs. The build itself is covered by validate-infra.yml's
# image-check-test job, which calls the workflow on scripts/ci-tests/image-check/.
#
# Jobs run through scripts/ci-tests/workflow-job.py (`uses:` steps are skipped,
# and so is the test run, which needs docker). `dpkg` is a stub that answers amd64.
#
# Usage: scripts/ci-tests/image-check-inputs-test.sh
# Needs: bash, python3 with PyYAML. Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WF="${WF:-$ROOT/.github/workflows/image-check-reusable.yml}"
RUNNER="$ROOT/scripts/ci-tests/workflow-job.py"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/image-check-inputs-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
printf '#!/bin/sh\necho amd64\n' > "$WORK/bin/dpkg"
chmod +x "$WORK/bin/dpkg"

PASS=0
FAIL=0

json() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

# case <name> <context> <dockerfile> <platforms> <build_args> <test_command>:
# a repository with app/Dockerfile and a Dockerfile outside it, linked in as
# `outside`; runs the job in it.
case_() {
  CASE_DIR="$WORK/$1"
  mkdir -p "$CASE_DIR/repo/app" "$CASE_DIR/elsewhere"
  printf 'FROM scratch\n' > "$CASE_DIR/repo/app/Dockerfile"
  printf 'FROM scratch\n' > "$CASE_DIR/elsewhere/Dockerfile"
  ln -s "$CASE_DIR/elsewhere" "$CASE_DIR/repo/outside"
  cat > "$CASE_DIR/ctx.json" <<EOF
{"inputs": {"context": $(json "$2"), "dockerfile": $(json "$3"), "platforms": $(json "$4"),
            "build_args": $(json "$5"), "test_command": $(json "$6")},
 "secrets": {"GH_PAT": ""}, "github": {}}
EOF
  set +e
  (cd "$CASE_DIR/repo" && GITHUB_WORKSPACE="$CASE_DIR/repo" JOB_OUTPUTS="$CASE_DIR/out.json" PATH="$WORK/bin:$PATH" \
    python3 "$RUNNER" "$WF" image-check "$CASE_DIR/ctx.json" --skip "Run the test command in the image") \
    > "$CASE_DIR/log" 2>&1
  RC=$?
  set -e
}

check() {
  local desc="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); echo "FAIL [$(basename "$CASE_DIR")] $desc"
    sed 's/^/    /' "$CASE_DIR/log"
  fi
}
has() { grep -qF -- "$1" "$CASE_DIR/log"; }
rc_is() { [[ "$RC" == "$1" ]]; }

refused() {  # refused <name> <expected error text> <context> <dockerfile> <platforms> <build_args> <test_command>
  local name="$1" want="$2"; shift 2
  case_ "$name" "$@"
  check "exit 1" rc_is 1
  check "says $want" has "$want"
}

ARGS=$'RIG_COMMIT=0123456789abcdef0123456789abcdef01234567\n'

case_ good app "" "linux/arm64,linux/amd64" "$ARGS" "python run_tests.py"
check "exit 0" rc_is 0
check "native platform found" grep -qF "\"native\": \"linux/amd64\"" "$CASE_DIR/out.json"

case_ good-dockerfile . app/Dockerfile "linux/amd64" "" ""
check "exit 0" rc_is 0

refused context-dotdot "::error::context" "app/../.." "" "linux/amd64" "" ""
refused context-absolute "::error::context" "/etc" "" "linux/amd64" "" ""
refused dockerfile-dotdot "::error::dockerfile" app "../Dockerfile" "linux/amd64" "" ""
refused context-symlink-outside "resolves outside the repository" outside "" "linux/amd64" "" ""
refused dockerfile-symlink-outside "resolves outside the repository" . outside/Dockerfile "linux/amd64" "" ""
refused no-dockerfile "does not exist in the repository" . "" "linux/amd64" "" ""
refused platforms-bad "::error::platforms" app "" "linux/amd64;rm" "" ""
refused args-not-kv "::error::build_args" app "" "linux/amd64" "--file=/etc/passwd" ""
refused args-targetarch "may not set TARGETARCH" app "" "linux/amd64" "TARGETARCH=arm64" ""
refused args-buildplatform "may not set BUILDPLATFORM" app "" "linux/amd64" "BUILDPLATFORM=linux/arm64" ""
refused args-pat "may not set GITHUB_PAT" app "" "linux/amd64" "GITHUB_PAT=x" ""
refused args-twice "sets A twice" app "" "linux/amd64" $'A=1\nA=2' ""
refused test-two-lines "more than one line" app "" "linux/amd64" "" $'python\n-m pytest'
refused test-not-built "does not build it" app "" "linux/arm64" "" "python run_tests.py"

# A trailing newline (a YAML block scalar) is one line.
case_ test-trailing-newline app "" "linux/amd64" "" $'python run_tests.py\n'
check "exit 0" rc_is 0

# No run: block expands an expression, and no job env is named INPUT_*:
# every value comes in through env.
CASE_DIR="$WORK/static"; mkdir -p "$CASE_DIR"
python3 - "$WF" > "$CASE_DIR/log" 2>&1 <<'PY' && RC=0 || RC=$?
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
bad = 0
for job_id, job in wf["jobs"].items():
    for step in job.get("steps", []):
        if "${{" in str(step.get("run", "")):
            print(f"{job_id} / {step.get('name')}: ${{{{ }}}} in run:")
            bad = 1
    for key in (job.get("env") or {}):
        if key.upper().startswith("INPUT_"):
            print(f"{job_id}: job env {key} is read by actions as an input")
            bad = 1
    builds = [st for st in job.get("steps", []) if st.get("uses", "").startswith("docker/build-push-action")]
    for st in builds:
        if st["with"].get("push") not in (None, False):
            print(f"{job_id} / {st.get('name')}: pushes")
            bad = 1
        if "GH_PAT" in str(st["with"].get("build-args", "")):
            print(f"{job_id} / {st.get('name')}: GH_PAT in build-args")
            bad = 1
sys.exit(bad)
PY
check "no \${{ }} in run:, no INPUT_* env, no push, no PAT build argument" rc_is 0

echo "image-check-inputs: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
