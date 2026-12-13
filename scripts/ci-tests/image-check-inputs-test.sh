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
# docker answers as DOCKER_STUB says: absent (the default: no such image),
# loaded (every tag is there until an rm names exactly it; the names removed
# go to $DOCKER_STATE), down (the daemon does not answer), context (the CLI
# fails before reaching a daemon, with "no such file" in its error), stuck
# (rm fails and the image is still there). The tag is the last argument.
cat > "$WORK/bin/docker" <<'SH'
#!/bin/bash
TAG="${*: -1}"
NO="Error response from daemon: No such image: $TAG"
DOWN="Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?"
CTX="failed to read current context: open /home/runner/.docker/contexts/meta/0a1b/meta.json: no such file or directory"
case "${DOCKER_STUB:-absent} $1 $2" in
  "absent image "*) echo "$NO" >&2; exit 1 ;;
  "loaded image rm") echo "$TAG" >> "$DOCKER_STATE"; exit 0 ;;
  "loaded image inspect")
    if grep -qxF -- "$TAG" "$DOCKER_STATE" 2>/dev/null; then echo "$NO" >&2; exit 1; fi
    echo "[{}]"; exit 0 ;;
  "down image "*) echo "$DOWN" >&2; exit 1 ;;
  "context image "*) echo "$CTX" >&2; exit 1 ;;
  # flaky: the first inspect finds no daemon, later ones say the tag is gone.
  "flaky image rm") exit 0 ;;
  "flaky image inspect")
    echo inspect >> "$DOCKER_STATE"
    if [ "$(grep -c . "$DOCKER_STATE")" = 1 ]; then echo "$DOWN" >&2; exit 1; fi
    echo "$NO" >&2; exit 1 ;;
  "stuck image rm") echo "Error response from daemon: conflict" >&2; exit 1 ;;
  "stuck image inspect") echo "[{}]"; exit 0 ;;
esac
echo "docker stub: unexpected call: $*" >&2
exit 2
SH
chmod +x "$WORK/bin/docker"
# The removal retries after a pause; the tests need not wait for it.
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/sleep"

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
  # With CASE_MODES, a Git checkout of app/ as umask 077 leaves it, plus what
  # must not change: .git/config (where checkout keeps its credentials), an
  # untracked file, a tracked link to a file outside, a tracked file with a
  # second hard link outside, and a file named to inject a runner command. The
  # context may also be given through `alias`, an in-repository link to app/.
  if [ -n "${CASE_MODES:-}" ]; then
    mkdir -p "$CASE_DIR/repo/app/sub"
    printf 'x\n' > "$CASE_DIR/repo/app/sub/data"
    printf '#!/bin/sh\n' > "$CASE_DIR/repo/app/run.sh"
    printf 'y\n' > "$CASE_DIR/repo/app/shared"
    printf 'z\n' > "$CASE_DIR/repo/app/$(printf 'evil\n::add-mask::umask')"
    printf 'h\n' > "$CASE_DIR/elsewhere/hard"
    ln "$CASE_DIR/elsewhere/hard" "$CASE_DIR/repo/app/hard"
    ln -s "$CASE_DIR/elsewhere/Dockerfile" "$CASE_DIR/repo/app/link-out"
    ln -s app "$CASE_DIR/repo/alias"
    chmod 600 "$CASE_DIR/repo/app/Dockerfile" "$CASE_DIR/repo/app/sub/data" "$CASE_DIR/elsewhere/Dockerfile" \
      "$CASE_DIR/elsewhere/hard"
    chmod 700 "$CASE_DIR/repo/app" "$CASE_DIR/repo/app/sub" "$CASE_DIR/repo/app/run.sh"
    chmod 664 "$CASE_DIR/repo/app/shared"
  fi
  # A checkout, as every runner has: the modes step reads what Git tracks.
  GIT_CONFIG_GLOBAL=/dev/null git -C "$CASE_DIR/repo" init -q
  GIT_CONFIG_GLOBAL=/dev/null git -C "$CASE_DIR/repo" add -f -A
  if [ -n "${CASE_MODES:-}" ]; then
    chmod 600 "$CASE_DIR/repo/.git/config"
    printf 'u\n' > "$CASE_DIR/repo/app/untracked"
    chmod 600 "$CASE_DIR/repo/app/untracked"
  fi
  cat > "$CASE_DIR/ctx.json" <<EOF
{"inputs": {"context": $(json "$2"), "dockerfile": $(json "$3"), "platforms": $(json "$4"),
            "build_args": $(json "$5"), "test_command": $(json "$6")},
 "secrets": {"GH_PAT": $(json "${CASE_PAT:-}")}, "github": {"run_id": "1", "run_attempt": "1"},
 "needs": {"scope": {"result": "success", "outputs": {"config": "", "image": ""}}}}
EOF
  set +e
  # The runner's temp directory, holding what the export would have written.
  mkdir -p "$CASE_DIR/temp"
  # With CASE_PAT, an OCI-shaped archive with the secret in a blob, so the
  # scan fails on it.
  if [ -n "${CASE_PAT:-}" ]; then
    python3 - "$CASE_DIR/temp/image.tar" "$CASE_PAT" <<'PY'
import io, sys, tarfile
data = ("token=" + sys.argv[2]).encode()
with tarfile.open(sys.argv[1], "w") as tar:
    info = tarfile.TarInfo("blobs/sha256/a"); info.size = len(data)
    tar.addfile(info, io.BytesIO(data))
PY
  fi
  (cd "$CASE_DIR/repo" && GITHUB_WORKSPACE="$CASE_DIR/repo" JOB_OUTPUTS="$CASE_DIR/out.json" PATH="$WORK/bin:$PATH" \
    RUNNER_TEMP="$CASE_DIR/temp" \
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

refused context-dotdot "is not a path inside the repository" "app/../.." "" "linux/amd64" "" ""
refused context-absolute "is not a path inside the repository" "/etc" "" "linux/amd64" "" ""
refused dockerfile-dotdot "::error::dockerfile" app "../Dockerfile" "linux/amd64" "" ""
refused context-symlink-outside "resolves outside the repository" outside "" "linux/amd64" "" ""
refused dockerfile-symlink-outside "resolves outside the repository" . outside/Dockerfile "linux/amd64" "" ""
refused no-dockerfile "does not exist in the repository" . "" "linux/amd64" "" ""
case_ platforms-spaced app "" "linux/amd64, linux/arm64" "" "python run_tests.py"
check "spaces after the commas pass" rc_is 0
refused platforms-bad "is not a comma-separated list of os/arch" app "" "linux/amd64;rm" "" ""
refused args-not-kv "is not KEY=VALUE" app "" "linux/amd64" "--file=/etc/passwd" ""
refused args-targetarch "may not set TARGETARCH" app "" "linux/amd64" "TARGETARCH=arm64" ""
refused args-buildplatform "may not set BUILDPLATFORM" app "" "linux/amd64" "BUILDPLATFORM=linux/arm64" ""
refused args-pat "may not set GITHUB_PAT" app "" "linux/amd64" "GITHUB_PAT=x" ""
refused args-twice "sets A twice" app "" "linux/amd64" $'A=1\nA=2' ""
refused context-flag "is not a path inside the repository" "--help" "" "linux/amd64" "" ""
refused args-quote "double quote or a carriage return" app "" "linux/amd64" 'A="x,B=y"' ""
refused args-proxy "may not set HTTPS_PROXY" app "" "linux/amd64" "HTTPS_PROXY=http://elsewhere" ""
refused args-proxy-lower "may not set no_proxy" app "" "linux/amd64" "no_proxy=*" ""
refused args-cr "double quote or a carriage return" app "" "linux/amd64" $'A=1\rTARGETARCH=arm64' ""
for key in TARGETPLATFORM TARGETOS TARGETOSVERSION TARGETARCH TARGETVARIANT BUILDPLATFORM BUILDOS BUILDOSVERSION \
           BUILDARCH BUILDVARIANT BUILDKIT_SYNTAX BUILDKIT_INLINE_CACHE GITHUB_PAT TARGETSTAGE HTTP_PROXY \
           HTTPS_PROXY FTP_PROXY NO_PROXY ALL_PROXY http_proxy https_proxy; do
  refused "args-reserved-$key" "may not set $key" app "" "linux/amd64" "$key=x" ""
done
case_ dockerfile-symlink app "" "linux/amd64" "" ""
rm "$CASE_DIR/repo/app/Dockerfile"; printf 'FROM scratch\n' > "$CASE_DIR/repo/real.Dockerfile"
ln -s ../real.Dockerfile "$CASE_DIR/repo/app/Dockerfile"
(cd "$CASE_DIR/repo" && GITHUB_WORKSPACE="$CASE_DIR/repo" JOB_OUTPUTS="$CASE_DIR/out.json" PATH="$WORK/bin:$PATH" \
  python3 "$RUNNER" "$WF" image-check "$CASE_DIR/ctx.json" --skip "Run the test command in the image") \
  > "$CASE_DIR/log" 2>&1 && RC=0 || RC=$?
check "a symlinked Dockerfile is refused" rc_is 1
check "says why" has "a symlink is refused"
refused test-two-lines "more than one line" app "" "linux/amd64" "" $'python\n-m pytest'
refused test-not-built "does not build it" app "" "linux/arm64" "" "python run_tests.py"

# With a GH_PAT and no test command, the secret scan still runs (review round 5):
# here it reaches the scan and fails there, as no image was exported.
CASE_PAT=dummy case_ scan-without-test app "" "linux/amd64" "" ""
check "the scan ran" has "--- run: Check the secret is in no layer"
check "the scan failed on the archive holding the secret" has "--- failed (1): Check the secret is in no layer"
check "for the reason it exists" has "::error::the secret is in the image: image.tar"
check "the archive removal ran after that failure" has "--- run: Remove the exported images"
check "the exported images are removed after a failed scan" test ! -e "$CASE_DIR/temp/image.tar"
case_ no-pat-no-scan app "" "linux/amd64" "" ""
check "without a PAT the scan does not run" has "--- not run (if): Check the secret is in no layer"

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
    # Change Scope (scripts/ci-tests/ci-change-scope-test.sh tests it) builds nothing.
    if job_id == "scope":
        continue
    builds = [st for st in job.get("steps", []) if st.get("uses", "").startswith("docker/build-push-action")]
    # Two builds: every release platform with no push, then the runner's loaded for the test.
    shapes = [(st["with"].get("platforms"), st["with"].get("load"), st["with"].get("push"), st["with"].get("outputs"))
              for st in builds]
    # Three builds: every platform with no push; the runner's, loaded for the
    # test; every platform again, exported to a file for the secret scan.
    if shapes != [("${{ inputs.platforms }}", None, False, None), ("${{ steps.inputs.outputs.native }}", True, None, None),
                  ("${{ inputs.platforms }}", None, None, "type=oci,dest=${{ runner.temp }}/image.tar")]:
        print(f"{job_id}: builds are {shapes}")
        bad = 1
    # The build for every platform always runs; the load, the scan and the test
    # run exactly when there is a test command (review round 3: a condition
    # added to either would leave the fixture passing with the step skipped).
    conds = {st.get("name"): st.get("if") for st in job.get("steps", [])}
    want = {"Build every platform (no push)": None,
            "Load the runner's platform": "${{ inputs.test_command != '' }}",
            "Export every platform for the secret scan": "${{ env.HAS_PAT == 'true' }}",
            "Check the secret is in no layer": "${{ env.HAS_PAT == 'true' }}",
            "Run the test command in the image": "${{ inputs.test_command != '' }}",
            "Remove the loaded image": "${{ always() && inputs.test_command != '' && steps.tag.outputs.local != '' }}"}
    for name, cond in want.items():
        if name not in conds or conds[name] != cond:
            print(f"{job_id} / {name}: condition {conds.get(name, 'missing step')!r}, want {cond!r}")
            bad = 1
    if job.get("outputs") != {"built": "${{ steps.build.outcome }}", "tested": "${{ steps.test.outcome }}"}:
        print(f"{job_id}: outputs {job.get('outputs')}")
        bad = 1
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

# The build_args check is one block, the same text in all three workflows that
# hand build_args to a build, so a fix to one is a fix to all (review class reserved-build-arg-override).
CASE_DIR="$WORK/same-check"; mkdir -p "$CASE_DIR"
python3 - "$WF" "$ROOT/.github/workflows/release-reusable.yml" "$ROOT/.github/workflows/build-push-reusable.yml" \
  > "$CASE_DIR/log" 2>&1 <<'PY' && RC=0 || RC=$?
import sys
def block(path, first, last):
    text = open(path).read()
    start = text.index(first)
    return text[start:text.index(last, start)]
bad = 0
CHECKS = (("build_args", "          # One line per KEY=VALUE.", 'done <<< "$BUILD_ARGS"', sys.argv[1:]),
          ("path", "          # A repository-relative path:", "          }\n", sys.argv[1:]),
          ("on-disk path", "          # The context and its Dockerfile on disk", "(a symlink is refused).\"\n", sys.argv[1:]),
          # release takes no platforms input.
          ("platforms", "          # Buildx platforms:", "          fi\n", [sys.argv[1], sys.argv[3]]),
          # release builds nothing itself: it calls build-push.
          ("default modes", "      # COPY keeps each file's mode", "          # default-modes: end\n", [sys.argv[1], sys.argv[3]]))
for what, first, last, paths in CHECKS:
    blocks = [block(p, first, last) for p in paths]
    if len(set(blocks)) != 1:
        print(f"the {what} checks differ between the workflows")
        bad = 1
sys.exit(bad)
PY
check "image-check, release and build-push check build_args, paths and platforms with the same blocks" rc_is 0

# The modes step runs after the context is checked on disk and before any
# build, in both workflows that build.
CASE_DIR="$WORK/modes-order"; mkdir -p "$CASE_DIR"
python3 - "$WF" "$ROOT/.github/workflows/build-push-reusable.yml" > "$CASE_DIR/log" 2>&1 <<'PY' && RC=0 || RC=$?
import sys, yaml
bad = 0
for path in sys.argv[1:]:
    for job_id, job in yaml.safe_load(open(path))["jobs"].items():
        steps = job.get("steps", [])
        names = [s.get("name") for s in steps]
        builds = [i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith("docker/build-push-action@")]
        if not builds:
            continue
        if "Give the build context a default checkout's modes" not in names:
            print(f"{path} / {job_id}: builds without the modes step"); bad = 1; continue
        m = names.index("Give the build context a default checkout's modes")
        checked = [i for i, n in enumerate(names) if n in ("Resolve the context and Dockerfile", "Check the build context")]
        if not checked or m < checked[0] or m > builds[0]:
            print(f"{path} / {job_id}: the modes step is not between the on-disk check and the first build"); bad = 1
        # It always runs, and on the directory every build reads.
        extra = set(steps[m]) - {"name", "run"}
        if extra:
            print(f"{path} / {job_id}: the modes step has {sorted(extra)}"); bad = 1
        if job.get("env", {}).get("BUILD_CONTEXT") != "${{ inputs.context }}":
            print(f"{path} / {job_id}: BUILD_CONTEXT is not the context input"); bad = 1
        for i in builds:
            if steps[i].get("with", {}).get("context") != "${{ inputs.context }}":
                print(f"{path} / {job_id} / {names[i]}: builds another context"); bad = 1
sys.exit(bad)
PY
check "every job that builds sets default modes, unconditionally, after the on-disk check and before the build, on the context it builds" rc_is 0

# The modes step, run as the workflow runs it, on a Git checkout made under
# umask 077: tracked files 644, tracked executables and the directories holding
# them 755; nothing else changes, and no file name reaches the log.
mode_of() { python3 -c 'import os,sys; print(format(os.lstat(sys.argv[1]).st_mode & 0o777, "o"))' "$1"; }
no_mask_in() { ! grep -qF "::add-mask::" "$1"; }
modes_case() {  # modes_case <name> <context> [<dockerfile>]
  CASE_MODES=1 case_ "$1" "$2" "${3:-}" "linux/amd64" "" "python run_tests.py"
  local d="$CASE_DIR"
  check "the job passes" rc_is 0
  check "prints the umask it found" has "umask 0"
  check "says what it set" has "files and"
  check "no file name reaches the runner's command parser" no_mask_in "$d/log"
  check "the context directory is 755" test "$(mode_of "$d/repo/app")" = 755
  check "a 600 file is 644" test "$(mode_of "$d/repo/app/Dockerfile")" = 644
  check "a 700 directory is 755" test "$(mode_of "$d/repo/app/sub")" = 755
  check "a 600 file in it is 644" test "$(mode_of "$d/repo/app/sub/data")" = 644
  check "a 700 script is 755" test "$(mode_of "$d/repo/app/run.sh")" = 755
  check "a 664 file is 644" test "$(mode_of "$d/repo/app/shared")" = 644
  check ".git/config keeps 600" test "$(mode_of "$d/repo/.git/config")" = 600
  check "an untracked file keeps 600" test "$(mode_of "$d/repo/app/untracked")" = 600
  check "a file outside, linked from the context, keeps 600" test "$(mode_of "$d/elsewhere/Dockerfile")" = 600
  check "a file with a second hard link outside keeps 600" test "$(mode_of "$d/elsewhere/hard")" = 600
}
modes_case modes app
modes_case modes-alias alias
# The default context, `.`, holds .git: its config keeps 600.
modes_case modes-root . app/Dockerfile

# The secret scan, run as the workflow runs it, on images a docker save could
# produce: it finds the secret in a gzipped layer's file and in the config,
# and passes an image without it.
CASE_DIR="$WORK/secret-scan"; mkdir -p "$CASE_DIR"
python3 - "$WF" "$CASE_DIR" > "$CASE_DIR/log" 2>&1 <<'PY' && RC=0 || RC=$?
import gzip, io, json, os, subprocess, sys, tarfile, yaml
wf = yaml.safe_load(open(sys.argv[1]))
step = next(st for st in wf["jobs"]["image-check"]["steps"] if st.get("name") == "Check the secret is in no layer")
run = step["run"]
script = run[run.index("# secret-scan: begin"):run.index("# secret-scan: end")]
def tar_of(files):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in files.items():
            info = tarfile.TarInfo(name); info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()
SECRET = "s3cret-value-for-the-scan"
cases = {
    "clean": (tar_of({"blobs/sha256/a": gzip.compress(tar_of({"etc/x": b"nothing"})),
                      "blobs/sha256/c": json.dumps({"history": [{"created_by": "RUN true"}]}).encode()}), 0),
    "in a gzipped layer": (tar_of({"blobs/sha256/a": gzip.compress(tar_of({"etc/x": b"k=" + SECRET.encode()}))}), 1),
    "in the config": (tar_of({"blobs/sha256/c": json.dumps({"history": [{"created_by": "RUN echo " + SECRET}]}).encode()}), 1),
    "a zstd layer": (tar_of({"blobs/sha256/z": b"\x28\xb5\x2f\xfd" + bytes(64)}), 1),
    "a zstd file in a layer": (tar_of({"blobs/sha256/a": gzip.compress(tar_of({"usr/x.zst": b"\x28\xb5\x2f\xfd" + bytes(64)}))}), 0),
}
bad = 0
for name, (blob, want) in cases.items():
    path = os.path.join(sys.argv[2], name.replace(" ", "-") + ".tar")
    open(path, "wb").write(blob)
    rc = subprocess.run([sys.executable, "-c", script, path], env={**os.environ, "SECRET": SECRET}).returncode
    if (rc != 0) != bool(want):
        print(f"{name}: exit {rc}")
        bad = 1
sys.exit(bad)
PY
check "the secret scan finds a leak in a layer or the config, and passes a clean image" rc_is 0

# The tested image's tag is this job's own: two jobs of one run attempt (matrix
# legs, or two calls of the workflow) get different tags (review class R2).
tag_of() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tag"]["outputs"]["local"])' "$1/out.json"; }
case_ tag-first app "" "linux/amd64" "" "python run_tests.py"
FIRST=$(tag_of "$CASE_DIR")
case_ tag-second app "" "linux/amd64" "" "python run_tests.py"
SECOND=$(tag_of "$CASE_DIR")
check "the tag names the run and attempt ($SECOND)" grep -qE '^image-check-local:1-1-[0-9a-f]{16}$' <<< "$SECOND"
check "two jobs of one attempt get different tags ($FIRST, $SECOND)" test "$FIRST" != "$SECOND"

# Removing the image is done only when Docker says the tag does not exist
# (review class E1): a daemon that does not answer, or an image that stays,
# fails the job after the retries.
case_ remove-absent app "" "linux/amd64" "" "python run_tests.py"
check "the removal ran" has "--- run: Remove the loaded image"
check "an image already gone passes" rc_is 0
DOCKER_STUB=loaded DOCKER_STATE="$WORK/loaded.state" case_ remove-loaded app "" "linux/amd64" "" "python run_tests.py"
check "an image removed passes" rc_is 0
check "the tag removed is the job's own" grep -qxF "$(tag_of "$CASE_DIR")" "$WORK/loaded.state"
DOCKER_STUB=context case_ remove-context-broken app "" "linux/amd64" "" "python run_tests.py"
check "a CLI error mentioning 'no such file' is not taken for removal" rc_is 1
DOCKER_STUB=flaky DOCKER_STATE="$WORK/flaky.state" case_ remove-flaky app "" "linux/amd64" "" "python run_tests.py"
check "a daemon that answers on the retry passes" rc_is 0
check "it took the retry" test "$(grep -c . "$WORK/flaky.state")" = 2

# The archive goes before anything that waits on Docker, and the Docker
# removal has a time limit of its own (review class R10).
CASE_DIR="$WORK/cleanup-order"; mkdir -p "$CASE_DIR"
python3 - "$WF" > "$CASE_DIR/log" 2>&1 <<'PY' && RC=0 || RC=$?
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["image-check"]["steps"]
names = [s.get("name") for s in steps]
a, d = names.index("Remove the exported images"), names.index("Remove the loaded image")
bad = []
if a > d:
    bad.append("the archive is removed after the Docker image")
if steps[d].get("timeout-minutes") != 5:
    bad.append(f"Docker removal timeout {steps[d].get('timeout-minutes')!r}")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
check "the archive goes first, and the Docker removal has a time limit" rc_is 0
DOCKER_STUB=down case_ remove-daemon-down app "" "linux/amd64" "" "python run_tests.py"
check "a daemon that does not answer fails" rc_is 1
check "says what Docker answered" has "Docker answered: Cannot connect to the Docker daemon"
DOCKER_STUB=stuck case_ remove-stuck app "" "linux/amd64" "" "python run_tests.py"
check "an image that stays fails" rc_is 1
check "says the image is still there" has "the image is still there"
case_ remove-after-failure app "" "linux/arm64" "" "python run_tests.py"
check "the removal runs after a failed step" has "--- run: Remove the loaded image"
case_ remove-no-test app "" "linux/amd64" "" ""
check "no test command, no removal" has "--- not run (if): Remove the loaded image"

echo "image-check-inputs: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
