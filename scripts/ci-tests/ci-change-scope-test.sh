#!/usr/bin/env bash
# Tests the change scope of the shared CI workflows (platform phase-126): what
# each kind of diff runs, in three parts.
#
# 1. change_scope_test.py: scripts/ci/change_scope.py's classes (a version
#    heading, anything else) and its decision (a heavy job is skipped only
#    when its latest created and latest completed runs passed on the same tree
#    and configuration, and none is unfinished), on real git repositories and
#    a fake GitHub behind the script's own paging.
# 2. The wiring of go-ci-reusable.yml, python-ci-reusable.yml and
#    image-check-reusable.yml, read as YAML: each job Change Scope can skip
#    depends on it with !cancelled() (a failed or skipped Change Scope runs
#    it) and records the tree it tests under the key the script is given;
#    each job's (or gated step's) whole condition is evaluated with
#    workflow-job.py over every Change Scope result, answer and input switch
#    and must skip only on `skip` from a Change Scope that succeeded; Change
#    Scope runs the script and rules of the workflow's own commit, from a
#    cleared directory, with the call's configuration and the full history;
#    the jobs that read more than the change never read Change Scope; Change
#    Scope inherits the caller's permissions, and every other job of the
#    Python and image workflows reads contents only, the two that
#    report the title and the changelog nothing (the Go jobs keep the
#    caller's, as before).
# 3. Each workflow's Change Scope and the Python Tests job, run through
#    workflow-job.py on a test merge commit: Change Scope answers "run" for
#    every job when it cannot read GitHub, even with a stale scope directory
#    left in RUNNER_TEMP, and a changed input changes its configuration; the
#    Tests job skips only its test command, never check_command.
#
# The live check is a caller's pull requests (platform phase-126, item 7).
#
# Usage: scripts/ci-tests/ci-change-scope-test.sh
# Needs: bash, git, python3 with PyYAML.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
RUNNER="$ROOT/scripts/ci-tests/workflow-job.py"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ci-change-scope-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "ok: $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1"
}

echo "== 1. change_scope.py"
if python3 "$ROOT/scripts/ci-tests/change_scope_test.py"; then
  ok "change_scope_test.py"
else
  bad "change_scope_test.py"
fi

echo "== 2. workflow wiring"
if python3 -B - "$ROOT" <<'PY'
import importlib.util, itertools, re, shlex, sys, yaml
root = sys.argv[1]
spec = importlib.util.spec_from_file_location("workflow_job", f"{root}/scripts/ci-tests/workflow-job.py")
wj = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wj)
# The inputs that gate a job beside Change Scope.
INPUT_GATES = {("go-ci-reusable.yml", "build"): ["run_build"], ("go-ci-reusable.yml", "lint"): ["run_build", "lint"]}


def gate_errors(wf, where, cond, key, inputs):
    """Evaluates a condition over every Change Scope result and answer, run
    attempt and value of the inputs that gate it: it must hold exactly when
    those inputs are on and Change Scope succeeded with `skip` on attempt 1."""
    out = []
    for result, answer, attempt, *vals in itertools.product(("success", "failure", "skipped"), ("skip", "run", ""),
                                                           ("1", "2"), *[(True, False)] * len(inputs)):
        ctx = wj.Ctx({"needs": {"scope": {"result": result, "outputs": {key: answer}}},
                      "inputs": dict(zip(inputs, vals)), "github": {"run_attempt": attempt}})
        got = ctx.condition(cond)
        want = all(vals) and not (result == "success" and answer == "skip" and attempt == "1")
        if got != want:
            out.append(f"{wf}: {where} {'runs' if got else 'is skipped'} when Change Scope ended {result} "
                       f"with {key}={answer!r} on attempt {attempt} and {dict(zip(inputs, vals))}")
    return out
# The jobs that only report what Change Scope's last step found
# (changelog_test.py tests them): they read no repository.
REPORTS = {"pr-title", "check-changelog"}
# workflow: (scope keys -> job id, the jobs that must never read Change Scope)
WORKFLOWS = {
    "go-ci-reusable.yml": ({"build": "build-and-test", "lint": "lint"}, []),
    "python-ci-reusable.yml": ({"tests": "tests", "lint": "lint"}, ["db-tests"]),
    "image-check-reusable.yml": ({"image": "image-check"}, []),
}
# Jobs whose command can run less than everything (test_map): only they know
# after it whether the whole suite ran, so their record comes after it.
SAYS_WHAT_RAN = {("python-ci-reusable.yml", "tests"): "steps.tests.outputs.full == 'true'"}
NEEDS = {("python-ci-reusable.yml", "tests"): ["scope", "test-part"]}
errors = []
def err(wf, msg): errors.append(f"{wf}: {msg}")

for wf, (keys, always) in WORKFLOWS.items():
    path = f"{root}/.github/workflows/{wf}"
    text = open(path).read()
    doc = yaml.safe_load(text)
    jobs = doc["jobs"]
    scope = jobs.get("scope")
    if not scope:
        err(wf, "no scope job"); continue
    if scope.get("name") != "Change Scope":
        err(wf, "the scope job is not named Change Scope")
    if "permissions" in scope:
        err(wf, "Change Scope sets permissions: a caller without checks: read could not start the workflow")
    if "permissions" in doc:
        err(wf, "a workflow-level permissions key limits Change Scope too; set it per job")
    for jid, job in jobs.items():
        if jid != "scope" and wf != "go-ci-reusable.yml" and job.get("permissions") != ({} if jid in REPORTS else {"contents": "read"}):
            err(wf, f"{jid} does not set permissions: contents: read")
    decide = next((s for s in scope["steps"] if s.get("id") == "scope"), None)
    if not decide:
        err(wf, "Change Scope has no step with id scope"); continue
    line = decide["run"].replace("\\\n", " ")
    args = shlex.split(line[line.index("python3 -I "):])
    given = dict(args[i + 1].split("=", 1) for i, a in enumerate(args) if a == "--job")
    rules_paths = [args[i + 1] for i, a in enumerate(args) if a == "--rules-path"]
    if f".github/workflows/{wf}" not in rules_paths:
        err(wf, "the rules do not include the workflow's own file")
    if "lint" in keys and "lint" not in rules_paths:
        err(wf, "the rules do not include lint/, which the Lint job reads")
    denv = decide.get("env", {})
    # A third-party runner is named by go-ci-reusable's `runner` input, which
    # only a caller without GH_PAT passes (platform phase-127). Every place
    # that reads CI_RUNNER has to read the input first.
    label = "${{ inputs.runner || vars.CI_RUNNER || 'ubuntu-latest' }}" if wf == "go-ci-reusable.yml" \
        else "${{ vars.CI_RUNNER || 'ubuntu-latest' }}"
    # The one job that asks for a runner with more cores, by a variable of its
    # own (fw-infra phase 22); Change Scope records both labels.
    # Tests in parts needs no such runner: the parts and their join run on the other label.
    large = {"python-ci-reusable.yml": {"tests": "${{ vars.CI_RUNNER_LARGE || vars.CI_RUNNER || 'ubuntu-latest' }}"}}.get(wf, {})
    runs_on = {jid: l.replace("${{ ", "${{ inputs.test_parts == 1 && ", 1) for jid, l in large.items()}
    if wf == "go-ci-reusable.yml":
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        if code.count("vars.CI_RUNNER") != code.count("inputs.runner || vars.CI_RUNNER"):
            err(wf, "a reader of CI_RUNNER ignores the runner input")
        # The context by any spelling (secrets.X, secrets['X'], toJSON(secrets),
        # any case), anywhere in the jobs.
        if re.search(r"\bsecrets\b", yaml.safe_dump(jobs, width=10**6), re.I):
            err(wf, "a job reads a secret: a runner the caller names must hold none")
    want_env = {"SCOPE_INPUTS": "${{ toJSON(inputs) }}",
                "SCOPE_RUNNER": " ".join([*large.values(), label]),
                "SCOPE_CHECK_RUN_ID": "${{ job.check_run_id }}",
                "SCOPE_HAS_TOKEN": "${{ secrets.GH_PAT != '' }}" if wf == "image-check-reusable.yml" else "false"}
    for k, v in want_env.items():
        if str(denv.get(k)) != v:
            err(wf, f"Change Scope's {k} is {denv.get(k)!r}, want {v!r}")
    for jid, job in jobs.items():
        if job.get("runs-on") != runs_on.get(jid, label):
            err(wf, f"{jid} runs on {job.get('runs-on')!r}, not the label SCOPE_RUNNER records for it")
    if scope["steps"][0].get("with", {}).get("fetch-depth") != 0:
        err(wf, "Change Scope's checkout is not the full history (it counts the pull request's commits)")
    guard = scope["steps"][1]
    if guard.get("name") != "The scope checkout directory is not the caller's" or "if" in guard \
            or not re.search(r'if \[ -e \.ci-scope \]; then\n.*\n\s*exit 1\n\s*fi', guard.get("run", "")):
        err(wf, "Change Scope does not refuse a caller repository that has its own .ci-scope before checking out there")
    pinned = scope["steps"][2].get("with", {})
    if (pinned.get("repository"), pinned.get("ref"), pinned.get("path")) != \
            ("${{ job.workflow_repository }}", "${{ job.workflow_sha }}", ".ci-scope"):
        err(wf, "the scope script and rules are not checked out from this workflow's own commit into .ci-scope")
    # A directory left at the destination would take the checkout inside it
    # and leave its own script and rules to run.
    commands = [l.strip() for l in decide["run"].splitlines() if l.strip() and not l.strip().startswith("#")]
    if commands[:2] != ['rm -rf "$RUNNER_TEMP/ci-scope"', 'mv .ci-scope "$RUNNER_TEMP/ci-scope"'] or 'python3 -I "$RUNNER_TEMP/ci-scope/scripts/ci/change_scope.py"' not in decide["run"] \
            or '--rules-dir "$RUNNER_TEMP/ci-scope"' not in decide["run"]:
        err(wf, "Change Scope does not clear its destination, move the checkout there and run and hash from it")
    sparse = pinned.get("sparse-checkout", "").split()
    for p in rules_paths + ["scripts/ci"]:
        if not any(p == s or p.startswith(s + "/") for s in sparse):
            err(wf, f"{p} is not in the scope checkout")
    if set(given) != set(keys):
        err(wf, f"Change Scope decides {sorted(given)}, the wiring expects {sorted(keys)}")
    outputs = scope.get("outputs", {})
    for key in list(keys) + ["config"]:
        if outputs.get(key) != f"${{{{ steps.scope.outputs.{key} }}}}":
            err(wf, f"Change Scope does not output {key}")
    for key, jid in keys.items():
        job = jobs[jid]
        if given.get(key) != job.get("name"):
            err(wf, f"--job {key} names {given.get(key)!r}, the job is named {job.get('name')!r}")
        if job.get("needs") != NEEDS.get((wf, jid), "scope"):
            err(wf, f"{jid} does not need scope")
        cond = str(job.get("if", ""))
        # workflow-job.py does not model a failed need, so the status function
        # GitHub needs to start a job after one is checked by name.
        if not (cond == "${{ !cancelled() }}" or cond.startswith("${{ !cancelled() && ")):
            err(wf, f"{jid}: without !cancelled() first a failed or skipped Change Scope would skip it")
        # A re-run of failed jobs reuses this run's Change Scope answer, so a
        # later attempt always does the work.
        gate = f"(needs.scope.result != 'success' || needs.scope.outputs.{key} != 'skip' || github.run_attempt != '1')"
        step_gate = gate[1:-1]
        step_gated = [s for s in job["steps"] if str(s.get("if", "")) == step_gate]
        inputs = INPUT_GATES.get((wf, key), [])
        if step_gated:
            # The job itself runs whatever Change Scope says; its gated steps do not.
            if cond != "${{ !cancelled() }}":
                err(wf, f"{jid} has a job condition beside its gated steps: {cond}")
            for st in step_gated:
                errors.extend(gate_errors(wf, f"{jid} / {st.get('name')}", st["if"], key, []))
        else:
            errors.extend(gate_errors(wf, jid, cond, key, inputs))
        for s in job["steps"]:
            text = str(s.get("if", "")) + cond
            if re.search(r"needs\.scope\.outputs\.\w+ (==|!=) 'run'", text):
                err(wf, f"{jid}: a test on 'run' would skip when Change Scope gave no answer")
            if "needs.scope.outputs" in str(s.get("if", "")) and str(s.get("if", "")) != step_gate:
                err(wf, f"{jid} / {s.get('name')}: reads Change Scope other than through the gate")
        if "needs.scope.outputs" in cond and gate not in cond:
            err(wf, f"{jid}: reads Change Scope other than through the gate")
        records = [s for s in job["steps"] if "ci-tested-tree::" in str(s.get("run", ""))]
        if len(records) != 1:
            err(wf, f"{jid} has {len(records)} record steps, not 1"); continue
        rec = records[0]
        # A record made after the work names the tree read before it.
        tree = "$TREE" if (wf, key) in SAYS_WHAT_RAN else "$(git rev-parse 'HEAD^{tree}')"
        if rec["run"].strip() != f"echo \"::notice title=ci-tested-tree::{key} tree={tree} config=${{CONFIG:-none}}\"":
            err(wf, f"{jid} records under another key or format: {rec['run']}")
        if rec.get("env", {}).get("CONFIG") != "${{ needs.scope.outputs.config }}":
            err(wf, f"{jid}'s record does not carry Change Scope's config")
        steps = job["steps"]
        i = steps.index(rec)
        if not any("actions/checkout" in str(s.get("uses", "")) for s in steps[:i]):
            err(wf, f"{jid} records before its checkout")
        if (wf, key) in SAYS_WHAT_RAN:
            # A selected run recorded here would let Change Scope skip the full one.
            if str(rec.get("if", "")) != SAYS_WHAT_RAN[wf, key]:
                err(wf, f"{jid} records a tree without knowing that everything ran on it")
            if not step_gated or steps.index(step_gated[-1]) > i:
                err(wf, f"{jid} records before the work that says what ran")
            if step_gated and step_gated[-1].get("id") != "tests":
                err(wf, f"{jid}'s gated step is not the one its record reads")
        elif step_gated:
            # The record is made only when the gated work runs.
            if str(rec.get("if", "")) != step_gate:
                err(wf, f"{jid} records the tree when its tests are skipped")
            if steps.index(step_gated[-1]) < i:
                err(wf, f"{jid} records after the work it vouches for")
    for jid in always:
        if "scope" in str(jobs[jid].get("needs", "")) or "needs.scope" in yaml.safe_dump(jobs[jid]):
            err(wf, f"{jid} reads more than the change and must not depend on Change Scope")
    if wf == "python-ci-reusable.yml":
        full = jobs.get("full-suite", {})
        if full.get("name") != "Full Test Suite" or full.get("needs") != ["tests", "db-tests"] \
                or full.get("if") != "${{ !cancelled() && (inputs.test_map || inputs.fixed_release) }}":
            err(wf, "Full Test Suite does not follow the Tests job whatever its result")
        if jobs["tests"].get("outputs", {}).get("full") != \
                "${{ steps.tests.outcome == 'skipped' && 'true' || steps.tests.outputs.full }}":
            err(wf, "the Tests job does not say what ran")
        # The parts: run when asked for and Change Scope did not say skip, with the very script, map and
        # checkout Tests has, and joined by it.
        part = jobs["test-part"]
        def step(job, name):
            return next(s for s in jobs[job]["steps"] if name in (s.get("name"), str(s.get("uses", "")).split("@")[0]))
        for result, answer, attempt, n in itertools.product(("success", "failure", "skipped"), ("skip", "run", ""), ("1", "2"), (1, 2, 3)):
            got = wj.Ctx({"needs": {"scope": {"result": result, "outputs": {"tests": answer}}}, "inputs": {"test_parts": n, "test_map": True, "fixed_release": False},
                          "github": {"run_attempt": attempt, "head_ref": "feat/x", "event": {"label": {"name": ""}}}}).condition(part["if"])
            if got != (n != 1 and not (result == "success" and answer == "skip" and attempt == "1")):
                err(wf, f"the parts {'run' if got else 'are skipped'} with test_parts {n} when Change Scope ended {result} with {answer!r} on attempt {attempt}")
        # A release pull request nobody asked to test: one text wherever it is read, true for nothing else.
        waits = str(step("tests", "Tests")["env"].get("CI_WF_WAITS"))[4:-3]
        readers = {"the parts": part["if"], "Database Tests": jobs["db-tests"]["if"],
                   "a part's step": "!(" + str(step("test-part", "Tests")["env"].get("CI_WF_WAITS"))[4:-3] + ")",
                   "Full Test Suite": "!(" + str(full["steps"][0]["env"].get("WAITS"))[4:-3] + ")"}
        for who, text in readers.items():
            if str(text).count(f"!({waits})") != 1:
                err(wf, f"{who} does not wait on a release pull request as Tests does")
        # A release of one commit (fixed_release) is tested when it is opened.
        for has_map, fixed, ref, attempt, label in itertools.product((True, False), (False, True), ("ci/promote-v1.2.3", "feat/ci/promote-v1", ""), ("1", "2"), ("", "other", "full-tests")):
            ctx = wj.Ctx({"needs": {"scope": {"result": "success", "outputs": {"tests": "run"}}},
                          "inputs": {"test_map": has_map, "fixed_release": fixed, "test_parts": 3, "timescaledb_image": "x", "db_test_command": "x"},
                          "github": {"head_ref": ref, "run_attempt": attempt, "event": {"label": {"name": label}}}})
            want = has_map and not fixed and ref == "ci/promote-v1.2.3" and attempt == "1" and label != "full-tests"
            if [ctx.condition(waits), not ctx.condition(part["if"]), not ctx.condition(jobs["db-tests"]["if"])] != [want] * 3:
                err(wf, f"test_map {has_map}, fixed_release {fixed}, branch {ref!r}, attempt {attempt}, label {label!r}: the tests should {'wait' if want else 'run'}")
        if part.get("needs") != "scope" or not str(part["if"]).startswith("${{ !cancelled() && "):
            err(wf, "a failed or skipped Change Scope would skip the parts")
        if part["strategy"].get("fail-fast") is not False:
            err(wf, "a failing part would cancel the others")
        for name in ("actions/checkout", "actions/setup-python", "Clear an earlier test map", "Restore the test map", "Name this call"):
            if step("tests", name) != step("test-part", name):
                err(wf, f"a part's step {name!r} is not the one Tests has")
        whole, one = step("tests", "Tests"), step("test-part", "Tests")
        if whole["run"] != one["run"] or {k: v for k, v in whole["env"].items() if k not in ("CI_WF_PART", "CI_WF_PARTS_RESULT")} \
                != {k: v for k, v in one["env"].items() if k != "CI_WF_PART"}:
            err(wf, "a part's tests are not run as Tests runs them")
        if one["env"].get("CI_WF_PART") != "${{ matrix.part }}" or whole["env"].get("CI_WF_PART") != "" \
                or one["env"].get("CI_WF_PARTS") != "${{ inputs.test_parts }}" or whole["env"].get("CI_WF_PARTS_RESULT") != "${{ needs.test-part.result }}":
            err(wf, "a part does not know which it is, or Tests how the parts ended")
        sent, got = step("test-part", "Hand the report to Tests")["with"], step("tests", "Fetch the parts' reports")["with"]
        if sent["path"] != "${{ runner.temp }}/test-report/part-${{ matrix.part }}.json":
            err(wf, "a part hands over more, or other, than its own report")
        if sent.get("if-no-files-found") != "error" or sent["name"] != got["pattern"].rstrip("*") + "${{ matrix.part }}" \
                or "${{ steps.call.outputs.id }}" not in sent["name"]:
            err(wf, "a part without a report passes, or its report is not the one Tests fetches for this call")
        checks = next(s for s in jobs["tests"]["steps"] if s.get("name") == "Repository checks")
        if "scope" in str(checks.get("if", "")):
            err(wf, "check_command must run whatever Change Scope decides")
        last = jobs["tests"]["steps"][-1]
        if last.get("name") != "Keep the test map" or "cancelled()" in str(last["if"]) or "always()" in str(last["if"]):
            err(wf, "the test map is kept before the job is known to be green")
        for has_map, outcome, ran in itertools.product((True, False), ("success", "failure", "skipped"), ("full", "selected 3 of 9 tests", "waits")):
            ctx = wj.Ctx({"inputs": {"test_map": has_map}, "github": {"event_name": "pull_request"}, "steps": {"tests": {"outcome": outcome, "outputs": {"ran": ran}}}})
            if ctx.condition(last["if"]) != (has_map and outcome == "success" and ran != "waits"):
                err(wf, f"the test map: test_map {has_map}, Tests ended {outcome} and ran {ran!r}: kept when it should not be, or not kept")
        maps = [s["with"] for s in jobs["tests"]["steps"] if "actions/cache" in str(s.get("uses", ""))]
        if len(maps) != 2 or any("needs.scope.outputs.config" not in w["key"] for w in maps) \
                or any(not w["restore-keys"].endswith("config }}-") for w in maps if "restore-keys" in w):
            err(wf, "a test map is not bound to the configuration it was made with")
for e in errors:
    print(e)
sys.exit(1 if errors else 0)
PY
then
  ok "workflow wiring"
else
  bad "workflow wiring"
fi

echo "== 3. jobs run through workflow-job.py"
# A test merge commit, as a pull_request run checks out.
REPO="$WORK/repo"
git init -q -b main "$REPO"
git -C "$REPO" config user.name t
git -C "$REPO" config user.email t@t
git -C "$REPO" config commit.gpgsign false
echo "# Changelog" >"$REPO/CHANGELOG.md"
git -C "$REPO" add -A
git -C "$REPO" commit -qm "chore: first (#1)"
git -C "$REPO" checkout -qb pr
echo "x" >"$REPO/README.md"
git -C "$REPO" add -A
git -C "$REPO" commit -qm "docs: x"
HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
git -C "$REPO" checkout -q --detach main
git -C "$REPO" merge -q --no-ff -m merge pr

json() { python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

# run_scope <workflow> [inputs JSON] [title] [labels JSON]: Change Scope with the scope checkout put
# where its checkout step would, an API it cannot read, and a stale scope
# directory left in RUNNER_TEMP whose script would answer skip.
run_scope() {
  local wf="$1" inputs="${2:-}" labels="${4:-}"
  [ -n "$labels" ] || labels='[{"name": "a"}]'
  [ -n "$inputs" ] || inputs='{"run_build": true}'
  # GitHub gives every declared input its default; `runner` is read by runs-on.
  inputs=$(python3 -c 'import json,sys; print(json.dumps({"runner": "", "changelog_files": False, "changelog_release_gate": False, **json.loads(sys.argv[1])}))' "$inputs")
  rm -rf "$REPO/.ci-scope" "$WORK/runner"
  mkdir -p "$WORK/runner/ci-scope/scripts/ci" "$REPO/.ci-scope/.github"
  printf '%s\n' 'import os' 'print("STALE-SCRIPT-RAN")' \
    'open(os.environ["GITHUB_OUTPUT"], "a").write("build=skip\nlint=skip\ntests=skip\nimage=skip\n")' \
    >"$WORK/runner/ci-scope/scripts/ci/change_scope.py"
  cp -R "$ROOT/scripts" "$ROOT/lint" "$REPO/.ci-scope/"
  cp -R "$ROOT/.github/workflows" "$REPO/.ci-scope/.github/"
  cat >"$WORK/ctx.json" <<EOF
{"inputs": $inputs, "github": {"event_name": "pull_request", "token": "x", "base_ref": "main", "event": {"pull_request": {"head": {"sha": "$HEAD_SHA"}, "title": $(json "${3:-docs: x}"), "labels": $labels}}},
 "runner": {"temp": $(json "$WORK/runner")}, "vars": {"CI_RUNNER": "${SMALL_LABEL:-}", "CI_RUNNER_LARGE": "${LARGE_LABEL:-}"}, "secrets": {"GH_PAT": ""},
 "job": {"check_run_id": 7}}
EOF
  set +e
  (cd "$REPO" && RUNNER_TEMP="$WORK/runner" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 \
    GITHUB_EVENT_NAME=pull_request GITHUB_API_URL=file:///nonexistent-api JOB_OUTPUTS="$WORK/outputs.json" \
    python3 "$RUNNER" "${WF_FILE:-$ROOT/.github/workflows/$wf}" scope "$WORK/ctx.json" \
    --skip "The scope checkout directory is not the caller's") >"$WORK/log" 2>&1
  RC=$?
  set -e
}

for case in "go-ci-reusable.yml build lint" "python-ci-reusable.yml tests lint" "image-check-reusable.yml image"; do
  read -r wf keys <<<"$case"
  run_scope "$wf"
  want=$(for k in $keys; do printf '%s=run ' "$k"; done)
  got=$(python3 -c 'import json,sys; o=json.load(open(sys.argv[1]))["scope"]["outputs"]; print(" ".join(f"{k}={o.get(k)}" for k in sys.argv[2:]), end=" ")' "$WORK/outputs.json" $keys 2>/dev/null || true)
  # The configuration was computed (toJSON(inputs) reached the script) and the
  # API was what it could not read.
  if [ "$RC" = 0 ] && [ "$got" = "$want" ] && grep -q "Running every job: GET commits/" "$WORK/log" &&
    grep -qE "^config=[0-9a-f]{64}$" "$WORK/log" && ! grep -q STALE-SCRIPT-RAN "$WORK/log"; then
    ok "$wf: Change Scope that cannot read GitHub runs every job"
  else
    bad "$wf: Change Scope gave '$got' (rc $RC), want '$want'"
    cat "$WORK/log"
  fi
done

# A pass counts only for the runners it was made on: with everything else the
# same, another label in either variable is another configuration.
# config_on <CI_RUNNER> <CI_RUNNER_LARGE>
config_on() {
  SMALL_LABEL="$1" LARGE_LABEL="$2" run_scope python-ci-reusable.yml
  grep -oE "^config=[0-9a-f]{64}$" "$WORK/log" || echo "no config for '$1' '$2'"
}
FIRST=$(config_on any big) AGAIN=$(config_on any big) OTHER_LARGE=$(config_on any big2) OTHER_SMALL=$(config_on any2 big) NO_LARGE=$(config_on any "") SAME=$(config_on any any) SWAPPED=$(config_on big any)
if [[ "$FIRST" == config=* ]] && [ "$FIRST" = "$AGAIN" ] && [ "$NO_LARGE" = "$SAME" ] &&
  [ "$(printf '%s\n' "$FIRST" "$OTHER_LARGE" "$OTHER_SMALL" "$NO_LARGE" "$SWAPPED" | grep '^config=' | sort -u | wc -l)" -eq 5 ]; then
  ok "python-ci-reusable.yml: another label in CI_RUNNER or CI_RUNNER_LARGE is another configuration"
else
  bad "python-ci-reusable.yml: labels and configurations: $FIRST $AGAIN / $OTHER_LARGE / $OTHER_SMALL / $NO_LARGE $SAME / $SWAPPED"
fi

# The title and changelog checks, end to end: Change Scope runs, and from what
# it left the two required jobs are run or skipped as GitHub would.
# reports <workflow> <Change Scope's result> prints for each job `skipped`,
# `rejected` (it failed with Change Scope's reason), `lost` (it failed for want
# of an answer) or `PASSED`, which is never right: they run only to fail.
reports() {
  python3 -B - "$ROOT" "$1" "$2" "$WORK" <<'PY'
import importlib.util, json, os, re, subprocess, sys, yaml
root, wf, result, work = sys.argv[1:]
spec = importlib.util.spec_from_file_location("workflow_job", f"{root}/scripts/ci-tests/workflow-job.py")
wj = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wj)
path = f"{root}/.github/workflows/{wf}"
jobs = yaml.safe_load(open(path))["jobs"]
left = f"{work}/outputs.json"
steps = json.load(open(left)) if os.path.exists(left) else {}
# As GitHub does: the job's declared outputs, empty where a step left none.
outs = {}
for name, expr in jobs["scope"]["outputs"].items():
    sid, key = re.fullmatch(r"\$\{\{ steps\.(\w+)\.outputs\.(\w+) \}\}", expr).groups()
    outs[name] = steps.get(sid, {}).get("outputs", {}).get(key, "")
contexts = {"needs": {"scope": {"result": result, "outputs": outs}}, "github": {"event_name": "pull_request"}}
# The scope job's own condition, with the inputs it was run with.
if not wj.Ctx(json.load(open(f"{work}/ctx.json"))).condition(jobs["scope"]["if"]):
    sys.exit("Change Scope would not run at all")
ctx = wj.Ctx(contexts)
ctx.failed, ctx.cancelled = result == "failure", result == "cancelled"
said = []
for jid, key in (("pr-title", "title"), ("check-changelog", "changelog")):
    if not ctx.condition(jobs[jid]["if"]):
        said.append("skipped"); continue
    json.dump(contexts, open(f"{work}/report.json", "w"))
    env = {k: v for k, v in os.environ.items() if k not in ("JOB_OUTPUTS", "WHY")}
    p = subprocess.run([sys.executable, f"{root}/scripts/ci-tests/workflow-job.py", path, jid, f"{work}/report.json"],
                       text=True, capture_output=True, env=env)
    why = outs[f"{key}_why"]
    if p.returncode == 1 and why and f"\n::error::{why}\n" in p.stdout and "re-run all jobs" in p.stdout:
        said.append("rejected")
    elif p.returncode == 1 and not why and "\n::error::Change Scope left no reason here." in p.stdout:
        said.append("lost")
    else:
        said.append("PASSED" if p.returncode == 0 else f"rc {p.returncode}: {p.stdout}{p.stderr}")
print(f"title {said[0]}, changelog {said[1]}")
PY
}
want_reports() { # <what> <workflow> <Change Scope's result> <expected>
  local got ended=success
  # What Change Scope itself ended as, but for a cancel, which nothing here does.
  if [ "$3" = cancelled ]; then ended=cancelled; elif [ "$RC" != 0 ]; then ended=failure; fi
  if [ "$ended" != "$3" ]; then
    bad "$2: $1: Change Scope ended $ended (rc $RC), not $3"
    cat "$WORK/log"; return
  fi
  got=$(reports "$2" "$ended" || true)
  if [ "$got" = "$4" ]; then ok "$2: $1: $4"; else
    bad "$2: $1: got '$got', want '$4'"
    cat "$WORK/log"
  fi
}
# broken <workflow> <sed expression>: a copy whose Change Scope ends early.
broken() { sed "$2" "$ROOT/.github/workflows/$1" >"$WORK/broken.yml"; }
git -C "$REPO" update-ref refs/remotes/origin/main main
SHARED="go-ci-reusable.yml python-ci-reusable.yml"
# The test's branch changes README.md and no changelog.
for wf in $SHARED; do
  run_scope "$wf"
  want_reports "a good title, no entry" "$wf" success "title skipped, changelog rejected"
  run_scope "$wf" "" "x"
  want_reports "a bad title, no entry" "$wf" success "title rejected, changelog rejected"
done
git -C "$REPO" checkout -q pr
printf '\n## [Unreleased]\n\n- x\n' >>"$REPO/CHANGELOG.md"
git -C "$REPO" commit -qam "docs: entry"
OLD_HEAD=$HEAD_SHA
HEAD_SHA=$(git -C "$REPO" rev-parse HEAD)
git -C "$REPO" checkout -q --detach main
git -C "$REPO" merge -q --no-ff -m merge pr
for wf in $SHARED; do
  run_scope "$wf"
  want_reports "a good title and an entry" "$wf" success "title skipped, changelog skipped"
  run_scope "$wf" "" "x"
  want_reports "a bad title and an entry" "$wf" success "title rejected, changelog skipped"
  # Decide breaks after the checks (its script is gone): their answers stand.
  broken "$wf" 's|scripts/ci/change_scope.py" |scripts/ci/gone.py" |'
  WF_FILE="$WORK/broken.yml" run_scope "$wf"
  if [ "$RC" = 1 ]; then ok "$wf: Decide was made to break"; else bad "$wf: Decide did not break (rc $RC)"; fi
  want_reports "Decide broke, all in order" "$wf" failure "title skipped, changelog skipped"
  WF_FILE="$WORK/broken.yml" run_scope "$wf" "" "x"
  want_reports "Decide broke, a bad title" "$wf" failure "title rejected, changelog skipped"
  # The checks' own script is gone: no answer, though all is in order.
  broken "$wf" 's|scripts/ci/pr_checks.py|scripts/ci/gone.py|'
  WF_FILE="$WORK/broken.yml" run_scope "$wf"
  if [ "$RC" = 1 ]; then ok "$wf: the checks were made to break"; else bad "$wf: the checks did not break (rc $RC)"; fi
  want_reports "no answer, Change Scope failed" "$wf" failure "title lost, changelog lost"
  # Cancelled before a step ran. That GitHub starts them after a cancel was seen
  # on a real run (platform phase 130, go-repo-template#13).
  rm -f "$WORK/outputs.json"
  want_reports "no answer, Change Scope cancelled" "$wf" cancelled "title lost, changelog lost"
done
# The labels reach the check by name: the release gate wants `release-deferred`.
run_scope go-ci-reusable.yml '{"run_build": true, "changelog_release_gate": true}'
want_reports "release gate, another label" go-ci-reusable.yml success "title skipped, changelog rejected"
run_scope go-ci-reusable.yml '{"run_build": true, "changelog_release_gate": true}' "" '[{"name": "a"}, {"name": "release-deferred"}]'
want_reports "release gate, release-deferred" go-ci-reusable.yml success "title skipped, changelog skipped"
# A caller with nothing to build (go-repo-template) is checked and decides nothing.
run_scope go-ci-reusable.yml '{"run_build": false}' "x"
want_reports "run_build off, a bad title" go-ci-reusable.yml success "title rejected, changelog skipped"
if [ "$RC" = 0 ] && grep -q "not run (if): Decide" "$WORK/log"; then
  ok "go: run_build off, Decide does not run"
else
  bad "go: run_build off"
  cat "$WORK/log"
fi
git -C "$REPO" checkout -q pr
git -C "$REPO" reset -q --hard "$OLD_HEAD"
HEAD_SHA=$OLD_HEAD
git -C "$REPO" checkout -q --detach main
git -C "$REPO" merge -q --no-ff -m merge pr

# The configuration follows the call's inputs, through toJSON(inputs).
config_of() {
  run_scope go-ci-reusable.yml "$1"
  grep -E "^config=" "$WORK/log" | tail -1
}
one=$(config_of '{"run_build": true, "race": true}')
two=$(config_of '{"run_build": true, "race": false}')
if [ -n "$one" ] && [ -n "$two" ] && [ "$one" != "$two" ]; then
  ok "go-ci-reusable.yml: a different input gives a different configuration"
else
  bad "go-ci-reusable.yml: inputs do not reach the configuration ($one, $two)"
fi

# tests_job <decision> <result>: the Python Tests job with Change Scope's
# answer for tests and its own result; sets LOG and RC.
tests_job() {
  cat >"$WORK/ctx.json" <<EOF
{"inputs": {"python_version": "3.13", "test_command": "echo TESTS-RAN", "check_command": "echo CHECKS-RAN", "test_map": false, "fixed_release": false, "test_parts": 1},
 "needs": {"test-part": {"result": "skipped"}, "scope": {"result": $(json "$2"), "outputs": {"tests": $(json "$1"), "config": "$(printf 'a%.0s' {1..64})", "lint": ""}}},
 "github": {"event_name": "pull_request", "head_ref": "feat/x", "run_attempt": $(json "${3:-1}"), "event": {"action": "synchronize", "label": {"name": ""}, "pull_request": {"labels": []}}}, "runner": {"temp": $(json "$WORK/runner")}, "vars": {}}
EOF
  set +e
  LOG=$(cd "$REPO" && python3 "$RUNNER" "$ROOT/.github/workflows/python-ci-reusable.yml" tests "$WORK/ctx.json" 2>&1)
  RC=$?
  set -e
}

tests_job skip success
if [ "$RC" = 0 ] && ! grep -q TESTS-RAN <<<"$LOG" && grep -q CHECKS-RAN <<<"$LOG" && ! grep -q ci-tested-tree <<<"$LOG"; then
  ok "python Tests on skip: check_command runs, the tests do not, nothing is recorded"
else
  bad "python Tests on skip"
  echo "$LOG"
fi
# A failed Change Scope's outputs are not trusted, even a `skip` it wrote, and a
# later attempt (a re-run of failed jobs reuses the answer) does the work.
for answer in "run success 1" " success 1" "skip failure 1" "skip skipped 1" " failure 1" "skip success 2"; do
  read -r decision result attempt <<<"$answer" || true
  [ -z "$attempt" ] && {
    attempt="$result"
    result="$decision"
    decision=""
  }
  tests_job "$decision" "$result" "$attempt"
  if [ "$RC" = 0 ] && grep -q TESTS-RAN <<<"$LOG" && grep -q CHECKS-RAN <<<"$LOG" &&
    grep -qE "::notice title=ci-tested-tree::tests tree=[0-9a-f]{40} config=a{64}" <<<"$LOG"; then
    ok "python Tests on '${decision}' from a Change Scope that ended ${result}, attempt ${attempt}: tests and check_command run, the tree is recorded"
  else
    bad "python Tests on '${decision}' from a Change Scope that ended ${result}, attempt ${attempt}"
    echo "$LOG"
  fi
done

# The Go job: a database the tests read is new in every run, so no result is
# reused; and a file's time says its content, which is how Go knows a file.
mkdir -p "$WORK/bin"
# The stand-in go prints its arguments, and at the build the times the repository has.
cat >"$WORK/bin/go" <<'EOF'
#!/bin/sh
echo "GO $*"
env | grep -E '^(CI_WF_|DATABASE=)'
[ "$1" != build ] || python3 -I -c 'import os; print("TIMES", *(os.stat(p).st_mtime_ns for p in (".", "README.md", "CHANGELOG.md")))'
EOF
chmod +x "$WORK/bin/go"
go_job() { # <repository> <timescaledb_image> <race> [test_env]
  cat >"$WORK/go-ctx.json" <<EOF
{"inputs": {"run_build": true, "go_version": "1.26.5", "timescaledb_image": $(json "$2"), "race": $3, "test_env": $(json "${4:-}"), "runner": ""},
 "needs": {"scope": {"result": "success", "outputs": {"build": "run", "config": "c"}}}, "steps": {},
 "github": {"event_name": "pull_request", "run_attempt": "1"}, "runner": {"temp": $(json "$WORK/runner")}, "vars": {}}
EOF
  set +e
  LOG=$(cd "$1" && PATH="$WORK/bin:$PATH" GITHUB_ENV=/dev/null python3 "$RUNNER" \
    "$ROOT/.github/workflows/go-ci-reusable.yml" build-and-test "$WORK/go-ctx.json" --skip "Start TimescaleDB" 2>&1)
  RC=$?
  set -e
}
go_job "$REPO" "" false
if [ "$RC" = 0 ] && grep -qx 'GO test -v ./...' <<<"$LOG" && ! grep -q '^CI_WF_' <<<"$LOG"; then
  ok "go: without a database, results may be reused"
else
  bad "go: without a database"
  echo "$LOG"
fi
go_job "$REPO" "" false X_TEST_URL=1
if [ "$RC" = 0 ] && grep -qx 'GO test -v -count=1 ./...' <<<"$LOG"; then
  ok "go: with variables for the tests, every test runs"
else
  bad "go: with variables for the tests"
  echo "$LOG"
fi
go_job "$REPO" "timescale/x" true
if [ "$RC" = 0 ] && grep -qx 'GO test -v -race -count=1 ./...' <<<"$LOG"; then
  ok "go: with a database, every test runs"
else
  bad "go: with a database"
  echo "$LOG"
fi

A="$WORK/go-a"
B="$WORK/go-b"
git clone -q "$REPO" "$A" 2>/dev/null
git clone -q "$REPO" "$B" 2>/dev/null
touch -t 202001010000 "$B/README.md"
go_job "$A" "" false
A_TIMES=$(grep '^TIMES ' <<<"$LOG" || true)
go_job "$B" "" false
B_TIMES=$(grep '^TIMES ' <<<"$LOG" || true)
if [ -n "$A_TIMES" ] && [ "$A_TIMES" = "$B_TIMES" ]; then
  ok "go: two checkouts of one tree have the same times"
else bad "go: two checkouts of one tree differ in their times: $A_TIMES, $B_TIMES"; fi
echo "y" >"$B/README.md"
git -C "$B" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qam "docs: y"
go_job "$B" "" false
read -r _ root readme changelog <<<"$B_TIMES"
read -r _ root2 readme2 changelog2 <<<"$(grep '^TIMES ' <<<"$LOG" || true)"
if [ "$root" != "$root2" ] && [ "$readme" != "$readme2" ] && [ "$changelog" = "$changelog2" ]; then
  ok "go: other content of the same size has another time, and the rest keeps its own"
else bad "go: a changed file's time: $B_TIMES, then $LOG"; fi
# The same Git content, other bytes in the checkout (.gitattributes): the bytes are what a test reads.
printf 'Y\n' >"$B/README.md"
LOG=
go_job "$B" "" false
read -r _ _ readme3 _ <<<"$(grep '^TIMES ' <<<"$LOG" || true)"
if [ -n "$readme3" ] && [ "$readme3" != "$readme2" ]; then
  ok "go: a file's time says its bytes, not its Git hash"
else bad "go: a file's time does not say its bytes"; fi

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" = 0 ]
