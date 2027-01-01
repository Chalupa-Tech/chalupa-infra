#!/usr/bin/env bash
# Tests the deploy job and the tag push of .github/workflows/release-reusable.yml,
# and the input handling of .github/workflows/build-push-reusable.yml, against
# throwaway git repos.
#
# Jobs run through scripts/ci-tests/workflow-job.py, which expands ${{ }} into
# run: blocks the way GitHub does, so an input that reaches shell source runs
# here too. `gh` and `curl` are stubs; `git` is the real one behind a wrapper
# that logs each push and the credentials it would carry.
#
# Usage: scripts/ci-tests/release-deploy-test.sh [group]...
# The cases are in groups, the functions group_* below. Without arguments every
# group runs, several at once: each has its own folder.
# Needs: bash, git, jq, yq, python3 with PyYAML. Set TMPDIR to a writable dir.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  GROUPS_TO_RUN=("$@")
  if [[ $# -eq 0 ]]; then
    while read -r NAME; do GROUPS_TO_RUN+=("$NAME"); done < <(sed -nE 's/^group_([a-z_]+)\(\) \{$/\1/p' "$0")
  fi
  JOBS="$(getconf _NPROCESSORS_ONLN)"
  # xargs exits non-zero when any of them does.
  printf '%s\n' "${GROUPS_TO_RUN[@]}" | xargs -P "$((JOBS < 8 ? JOBS : 8))" -n 1 "$0"
  echo "release-deploy: all ${#GROUPS_TO_RUN[@]} groups passed"
  exit 0
fi

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WF="${WF:-$ROOT/.github/workflows/release-reusable.yml}"
WF_BUILD="${WF_BUILD:-$ROOT/.github/workflows/build-push-reusable.yml}"
RUNNER="$ROOT/scripts/ci-tests/workflow-job.py"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-deploy-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

REAL_GIT=$(command -v git)
export REAL_GIT
mkdir -p "$WORK/bin"

cat >"$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
case "$1 $2" in
  "pr list")
    # Open PRs for the head branch: always a fork PR of the same branch name,
    # plus GH_EXISTING_PR from this repository. The caller's --jq picks.
    json='[{"url":"https://github.com/fork/r/pull/99","isCrossRepository":true}'
    [[ -n "${GH_EXISTING_PR:-}" ]] && json+=',{"url":"'"$GH_EXISTING_PR"'","isCrossRepository":false}'
    json+=']'
    # Deploys that wait (--label waiting): a fork's, plus GH_WAITING, as
    # "number:branch ...".
    if [[ " $* " == *" --label waiting "* ]]; then
      json='[{"number":99,"headRefName":"ci/go-notify-v9.9.9","isCrossRepository":true}'
      for w in ${GH_WAITING:-}; do
        json+=',{"number":'"${w%%:*}"',"headRefName":"'"${w#*:}"'","isCrossRepository":false}'
      done
      json+=']'
    fi
    # Like gh, return only the fields --json asks for, then apply --jq.
    args=("$@"); q="." fields=""
    for ((i = 0; i < ${#args[@]}; i++)); do
      [[ "${args[i]}" == --jq ]] && q="${args[i+1]}"
      [[ "${args[i]}" == --json ]] && fields="${args[i+1]}"
    done
    # gh refuses a field `gh pr list --json` does not have.
    known=" additions assignees author autoMergeRequest baseRefName baseRefOid body changedFiles closed closedAt closingIssuesReferences comments commits createdAt deletions files fullDatabaseId headRefName headRefOid headRepository headRepositoryOwner id isCrossRepository isDraft labels latestReviews maintainerCanModify mergeCommit mergeStateStatus mergeable mergedAt mergedBy milestone number potentialMergeCommit projectCards projectItems reactionGroups reviewDecision reviewRequests reviews state statusCheckRollup title updatedAt url "
    for f in ${fields//,/ }; do
      [[ "$known" == *" $f "* ]] || { echo "Unknown JSON field: \"$f\"" >&2; exit 1; }
    done
    proj=$(sed 's/[^,][^,]*/"&": .&/g' <<< "$fields")
    set -o pipefail
    jq -c "map({$proj})" <<< "$json" | jq -r "$q" || exit 1 ;;
  "pr create") echo "https://github.com/o/r/pull/42" ;;
  "pr edit")
    # GH_LABEL_HOOK: a command run as the label goes on (main moving then).
    if [[ "$*" == *"--add-label"* && -n "${GH_LABEL_HOOK:-}" ]]; then bash -c "$GH_LABEL_HOOK"; fi ;;
  "api repos/"*)
    # GH_RELEASE_MISSING: the release lookup answers 404.
    if [[ "$2" == */releases/tags/* && -n "${GH_RELEASE_MISSING:-}" ]]; then
      echo "gh: Not Found (HTTP 404)" >&2; exit 1
    fi
    echo '{}' ;;
  "pr merge")
    if [[ "$*" == *"--auto"* && -n "${GH_AUTO_ERR:-}" ]]; then
      echo "$GH_AUTO_ERR" >&2; exit 1
    fi ;;
esac
exit 0
EOF

# curl: answers a registry manifest GET with $FAKE_STATUS and the bytes of
# $FAKE_MANIFEST, and logs the URL.
cat >"$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
out="" fmt="" url="" hdr=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -D) hdr="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    -u|-H) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "curl $url" >> "$CURL_LOG"
# CURL_HOOK: a command run during the registry check (main moving meanwhile).
[[ -n "${CURL_HOOK:-}" ]] && bash -c "$CURL_HOOK"
[[ -n "$out" ]] && cat "$FAKE_MANIFEST" > "$out"
# -D: the registry's Docker-Content-Digest header, $FAKE_HEADER_DIGEST.
[[ -n "$hdr" ]] && printf 'HTTP/2 200\r\ndocker-content-digest: %s\r\n\r\n' "${FAKE_HEADER_DIGEST:-}" > "$hdr"
[[ -n "$fmt" ]] && printf '%s' "${FAKE_STATUS:-200}"
exit 0
EOF

# git: logs each push with the github.com auth headers it would send, which
# are the repo's http.https://github.com/.extraheader values unless a `-c`
# on the command line resets them.
cat >"$WORK/bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${GIT_LOG:-}" && " $* " == *" push "* ]]; then
  cargs=()
  while [[ "${1:-}" == -c ]]; do cargs+=(-c "$2"); shift 2; done
  {
    echo "push: $*"
    # Every value of the key actions/checkout writes (all are sent), and the
    # value git picks for a github.com URL (empty when the scope is wrong).
    echo "sent-headers: $("$REAL_GIT" "${cargs[@]}" config --get-all http.https://github.com/.extraheader 2>/dev/null | tr '\n' '|')"
    echo "github-header: $("$REAL_GIT" "${cargs[@]}" config --get-urlmatch http.extraheader https://github.com/Chalupa-Tech/go-notify.git 2>/dev/null)"
  } >> "$GIT_LOG"
  exec "$REAL_GIT" "${cargs[@]}" "$@"
fi
exec "$REAL_GIT" "$@"
EOF
chmod +x "$WORK/bin/"*

# On macOS, give run: blocks the GNU `sed -i` the runner has (BSD sed reads
# the next argument as a backup suffix).
if ! sed --version >/dev/null 2>&1; then
  cat >"$WORK/bin/sed" <<'EOF'
#!/usr/bin/env bash
args=()
for a in "$@"; do if [[ "$a" == -i ]]; then args+=(-i ''); else args+=("$a"); fi; done
exec /usr/bin/sed "${args[@]}"
EOF
  chmod +x "$WORK/bin/sed"
fi

if ! command -v sha256sum >/dev/null; then
  printf '#!/usr/bin/env bash\nexec shasum -a 256 "$@"\n' >"$WORK/bin/sha256sum"
  chmod +x "$WORK/bin/sha256sum"
fi

FAKE_MANIFEST="$WORK/manifest.json"
printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}' >"$FAKE_MANIFEST"
export FAKE_MANIFEST
BUILT_DIGEST="sha256:$(PATH="$WORK/bin:$PATH" sha256sum "$FAKE_MANIFEST" | cut -d' ' -f1)"
OTHER_DIGEST="sha256:$(printf other | PATH="$WORK/bin:$PATH" sha256sum | cut -d' ' -f1)"
CLEAN_ERR="GraphQL: Pull request Pull request is in clean status (enablePullRequestAutoMerge)"
VALUES=k8s/apps/schwab/go-notify/values.yaml
NEEDS=k8s/apps/schwab/go-notify/needs.yaml
MIGRATIONS=k8s/apps/schwab/timescaledb/migrations
JOB_TOKEN=ghs_jobtoken
PAT_HEADER="AUTHORIZATION: basic cGF0OnBhdA=="

PASS=0
FAIL=0
CASE_DIR=""

json() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1"; }

# ctx <image_name> <values_path> <version> [digest] [repository]
ctx() {
  cat >"$CASE_DIR/ctx.json" <<EOF
{
  "inputs": {"image_name": $(json "$1"), "values_path": $(json "$2"), "version": $(json "$3"),
             "platforms": $(json "${CTX_PLATFORMS:-linux/arm64}"), "build_args": $(json "${CTX_BUILD_ARGS:-}"),
             "context": $(json "${CTX_CONTEXT:-.}"), "extra_tag": $(json "${CTX_EXTRA_TAG:-}"),
             "commit": $(json "${CTX_COMMIT:-}"), "fixed_commit": false},
  "secrets": {"TS_OAUTH_CLIENT_ID": "id", "TS_OAUTH_CLIENT_SECRET": "s", "GH_PAT": "pat",
              "GITEA_REGISTRY_USER": "u", "GITEA_REGISTRY_PASSWORD": "p"},
  "needs": {"release": {"outputs": {"version": $(json "$3"), "new_release": "true"}},
            "build-push": {"outputs": {"digest": $(json "${4:-$BUILT_DIGEST}")}}},
  "github": {"repository": $(json "${5:-Chalupa-Tech/go-notify}"), "token": "$JOB_TOKEN",
             "sha": "0123456789abcdef0123456789abcdef01234567"}
}
EOF
}

# run_job <workflow> <job>: run it in the current directory.
run_job() {
  : >"$CASE_DIR/gh"
  : >"$CASE_DIR/git"
  : >"$CASE_DIR/curl"
  : >"$CASE_DIR/sum"
  set +e
  GH_LOG="$CASE_DIR/gh" GIT_LOG="$CASE_DIR/git" CURL_LOG="$CASE_DIR/curl" \
    GITHUB_STEP_SUMMARY="$CASE_DIR/sum" JOB_OUTPUTS="$CASE_DIR/outputs.json" RUNNER_TEMP="$CASE_DIR" \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_RUN_ID=4242 \
    PATH="$WORK/bin:$PATH" \
    python3 "$RUNNER" "$1" "$2" "$CASE_DIR/ctx.json" --skip "Add Gitea to /etc/hosts" \
    >"$CASE_DIR/log" 2>&1
  RC=$?
  set -e
}

# new_infra <name> <tag on main> [repository]: a chalupa-infra clone whose
# main runs chalupa-tech/<repository, default go-notify>:<tag>.
new_infra() {
  CASE_DIR="$WORK/$1"
  mkdir -p "$CASE_DIR"
  git init -q --bare -b main "$CASE_DIR/origin.git"
  git init -q -b main "$CASE_DIR/repo"
  cd "$CASE_DIR/repo"
  git config user.email t@example.com
  git config user.name test
  git remote add origin "$CASE_DIR/origin.git"
  mkdir -p "$(dirname "$VALUES")"
  printf 'image:\n  registry: gitea.tailbecff0.ts.net\n  repository: chalupa-tech/%s\n  tag: %s\n  pullPolicy: IfNotPresent\n' "${3:-go-notify}" "$2" >"$VALUES"
  # The build-push cases run in this checkout too, and check its Dockerfile on disk.
  printf 'FROM scratch\n' >Dockerfile
  # What holds a deploy until its migrations are there, and a chart that uses it.
  mkdir -p scripts "$(dirname "$VALUES")/templates" "$MIGRATIONS"
  cp -R "$ROOT/scripts/deploy-needs" scripts/
  echo 'name: go-notify' >"$(dirname "$VALUES")/Chart.yaml"
  echo '{{ .Files.Get "needs.yaml" }}' >"$(dirname "$VALUES")/templates/wait.yaml"
  : >"$MIGRATIONS/001_first.sql"
  git add -A
  git commit -qm base
  git push -q origin main
  # The released version, which actions/checkout puts in source/. Excluded, so
  # a case's own `git add -A` leaves it out; group_needs takes that away.
  git init -q source
  echo source/ >>.git/info/exclude
}

# new_service <name>: a service repo at v0.13.0 whose CHANGELOG names 0.14.0,
# with the PAT header actions/checkout stores.
new_service() {
  CASE_DIR="$WORK/$1"
  mkdir -p "$CASE_DIR"
  git init -q --bare -b main "$CASE_DIR/origin.git"
  git init -q -b main "$CASE_DIR/repo"
  cd "$CASE_DIR/repo"
  git config user.email t@example.com
  git config user.name test
  git remote add origin "$CASE_DIR/origin.git"
  # The changelog script where the workflow checks it out.
  mkdir -p .ci-tools/scripts/ci
  cp "$ROOT/scripts/ci/changelog.py" .ci-tools/scripts/ci/
  echo .ci-tools >>.git/info/exclude
  printf '# Changelog\n\n## [0.13.0] - 2026-05-18\n- old\n' >CHANGELOG.md
  mkdir -p services/rig
  printf 'FROM scratch\n' >Dockerfile
  printf 'FROM scratch\n' >services/rig/Dockerfile
  git add -A
  git commit -qm "release: v0.13.0"
  git tag -a v0.13.0 -m v0.13.0
  printf '# Changelog\n\n## [0.14.0] - 2026-12-06\n- new\n\n## [0.13.0] - 2026-05-18\n- old\n' >CHANGELOG.md
  git add -A
  git commit -qm "release: v0.14.0 (#5)"
  git push -q origin main refs/tags/v0.13.0
  git config --local http.https://github.com/.extraheader "$PAT_HEADER"
}

check() {
  local desc="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1))
    echo "FAIL [$(basename "$CASE_DIR")] $desc"
    sed 's/^/    /' "$CASE_DIR/log"
  fi
}
has() { grep -qF -- "$2" "$CASE_DIR/$1"; }
lacks() { ! grep -qF -- "$2" "$CASE_DIR/$1"; }
rc_is() { [[ "$RC" == "$1" ]]; }
no_file() { [[ ! -e "$1" ]]; }
main_tag_is() { git --git-dir="$CASE_DIR/origin.git" show "main:$VALUES" | grep -x "  tag: $1" >/dev/null; }
branch_tag_is() { git --git-dir="$CASE_DIR/origin.git" show "$1:$VALUES" | grep -x "  tag: $2" >/dev/null; }
no_branch() { ! git --git-dir="$CASE_DIR/origin.git" rev-parse -q --verify "refs/heads/$1" >/dev/null; }
origin_has_tag() { git --git-dir="$CASE_DIR/origin.git" rev-parse -q --verify "refs/tags/$1" >/dev/null; }

# One list for both workflows below (review round 3: build-push's direct cases had fallen behind).
# <build_args>|<the refusal it must give>: each case names its own reason, so
# one refusal cannot stand in for another (sweep after review round 3).
REFUSED_ARGS=($'TARGETARCH=amd64|may not set TARGETARCH' $'BUILDPLATFORM=linux/amd64|may not set BUILDPLATFORM'
  $'TARGETOSVERSION=1|may not set TARGETOSVERSION' $'TARGETSTAGE=prod|may not set TARGETSTAGE'
  $'BUILDKIT_SYNTAX=x|may not set BUILDKIT_SYNTAX' $'GITHUB_PAT=x|may not set GITHUB_PAT'
  $'HTTPS_PROXY=http://x|may not set HTTPS_PROXY' $'all_proxy=x|may not set all_proxy'
  $'A=1\nA=2|sets A twice' 'A="x,B=y"|double quote or a carriage return'
  $'A=1\rB=2|double quote or a carriage return' $'--file=/etc/passwd|is not KEY=VALUE')

# The cases, in groups that share nothing but what is above. The bodies are not
# indented: some hold text whose line starts matter.

# ---------------------------------------------------------------------------
# Problem 1: a rerun of an older release's deploy job lowers the deployed tag.
# ---------------------------------------------------------------------------
group_deployed_tag() {

  # 1. Main runs v0.6.0, this release is 0.7.0: bump, open the PR, merge it.
  new_infra deploy-newer-release v0.6.0
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "branch carries v0.7.0" branch_tag_is ci/go-notify-v0.7.0 v0.7.0
  check "PR created" has gh "gh pr create"
  check "PR body names the digest" has gh "$BUILT_DIGEST"
  check "auto merge" has gh "gh pr merge https://github.com/o/r/pull/42 --squash --auto"

  # 2. Main already runs v0.8.0 (a later release deployed), and v0.7.0's deploy
  # job is rerun: no PR, main keeps v0.8.0, the run says why and passes.
  new_infra deploy-rerun-superseded v0.8.0
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "no PR" lacks gh "gh pr create"
  check "no merge" lacks gh "gh pr merge"
  check "no deploy branch" no_branch ci/go-notify-v0.7.0
  check "main keeps v0.8.0" main_tag_is v0.8.0
  check "summary names the newer tag" has sum "v0.8.0"

  # 3. Versions compare as numbers: v0.10.0 is newer than 0.9.0.
  new_infra deploy-numeric-superseded v0.10.0
  ctx go-notify "$VALUES" 0.9.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "no PR" lacks gh "gh pr create"

  # 4. ...and 0.10.0 is newer than v0.9.0.
  new_infra deploy-numeric-newer v0.9.0
  ctx go-notify "$VALUES" 0.10.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "branch carries v0.10.0" branch_tag_is ci/go-notify-v0.10.0 v0.10.0

  # 5. Main already runs this version (the PR merged, a later step failed, the
  # job is rerun): nothing to change, the run passes.
  new_infra deploy-already-deployed v0.7.0
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "no PR" lacks gh "gh pr create"

  # 6. A tag on main that is not vX.Y.Z (set by hand, or a pre-release) has no
  # order against this release: stop and say so.
  for t in latest v1.0.0-rc.1; do
    new_infra "deploy-unordered-main-$t" "$t"
    ctx go-notify "$VALUES" 0.7.0
    run_job "$WF" deploy
    check "exit 1" rc_is 1
    check "says why" has log "cannot tell whether v0.7.0 is newer"
    check "no deploy branch" no_branch ci/go-notify-v0.7.0
  done

  # 6b. A newer tag written with an explicit YAML type is still read as v0.8.0.
  new_infra deploy-typed-newer '!!str v0.8.0'
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "no deploy branch" no_branch ci/go-notify-v0.7.0
  check "summary names the newer tag" has sum "v0.8.0"

  # 6c. Components longer than a 64-bit integer still compare correctly.
  new_infra deploy-huge-component v0.9223372036854775808.0
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "no deploy branch" no_branch ci/go-notify-v0.7.0

  # 6e. A tag whose parsed string ends in a newline is not vX.Y.Z.
  new_infra deploy-newline-tag '"v0.6.0\n"'
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 1" rc_is 1
  check "no deploy branch" no_branch ci/go-notify-v0.7.0

  # 6f. Main moves to v0.8.0 while the job verifies the image: stop before the
  # PR, so a rerun compares again.
  new_infra deploy-main-moves v0.6.0
  ctx go-notify "$VALUES" 0.7.0
  CURL_HOOK="set -e; d=\$(mktemp -d \"$CASE_DIR/mv.XXXXXX\"); git clone -q '$CASE_DIR/origin.git' \"\$d\";
  cd \"\$d\"; git -c user.email=t@e -c user.name=t commit -qam x --allow-empty;
  sed -i.bak 's|^  tag:.*|  tag: v0.8.0|' '$VALUES'; git -c user.email=t@e -c user.name=t commit -qam 'deploy v0.8.0'; git push -q origin HEAD:main" \
    run_job "$WF" deploy
  check "exit 1" rc_is 1
  check "says main moved" has log "changed on chalupa-infra main during this job (now image.tag v0.8.0)"
  check "no deploy branch" no_branch ci/go-notify-v0.7.0
  check "no PR" lacks gh "gh pr create"

  # 6d. A values file whose chart runs another image: stop before any change.
  new_infra deploy-other-chart v0.6.0 go-event-feed
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 1" rc_is 1
  check "names the chart's image" has log "chalupa-tech/go-event-feed"
  check "no deploy branch" no_branch ci/go-notify-v0.7.0

  # 7. A values file with two two-space 'tag:' lines: stop before any change.
  new_infra deploy-two-tag-lines v0.6.0
  printf 'sidecar:\n  tag: v1.0.0\n' >>"$VALUES"
  git add -A
  git commit -qm "second tag"
  git push -q origin main
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 1" rc_is 1
  check "says why" has log "tag:"
  check "no PR" lacks gh "gh pr create"
  check "no deploy branch" no_branch ci/go-notify-v0.7.0
}

# ---------------------------------------------------------------------------
# Problem 2: caller inputs reach shell source.
# ---------------------------------------------------------------------------
group_release_inputs() {

  # 8. An image_name carrying a command substitution never runs it.
  new_infra deploy-image-name-injection v0.6.0
  ctx 'go-notify$(touch pwned)' "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "command not run" no_file "$CASE_DIR/repo/pwned"
  check "exit 1" rc_is 1
  check "rejected by validation" has log "::error::image_name"
  check "no PR" lacks gh "gh pr create"

  # 9. A values_path that closes the quote never runs what follows.
  new_infra deploy-values-path-injection v0.6.0
  ctx go-notify "$VALUES\"; touch pwned; echo \"" 0.7.0
  run_job "$WF" deploy
  check "command not run" no_file "$CASE_DIR/repo/pwned"
  check "exit 1" rc_is 1
  check "rejected by validation" has log "::error::values_path"
  check "no PR" lacks gh "gh pr create"

  # 10. The release job checks both inputs before it tags anything.
  new_service release-bad-image-name
  ctx 'Go-Notify; touch pwned' "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "rejected by validation" has log "::error::image_name"
  check "command not run" no_file "$CASE_DIR/repo/pwned"
  check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"

  new_service release-bad-values-path
  ctx go-notify "k8s/../../etc/passwd.yaml" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "rejected by validation" has log "::error::values_path"
  check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"

  # 10a. The release job checks the build context and build arguments too.
  new_service release-bad-context
  CTX_CONTEXT="../other-repo" ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused: not a path inside the repository" has log "is not a path inside the repository"
  check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"

  new_service release-bad-build-args
  CTX_BUILD_ARGS=$'RIG_COMMIT=0123\n--file=/etc/passwd' ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused: not KEY=VALUE" has log "is not KEY=VALUE"
  check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"
}

group_release_refused_args() {
  for case in "${REFUSED_ARGS[@]}"; do
    args="${case%|*}"
    reason="${case##*|}"
    new_service "release-refused-build-args-$(printf '%s' "$args" | tr -c 'A-Za-z0-9' '-')"
    CTX_BUILD_ARGS="$args" ctx go-notify "$VALUES" ""
    run_job "$WF" release
    check "exit 1" rc_is 1
    check "refused: $reason" has log "$reason"
  done
}

group_release_context() {
  new_service release-missing-context
  CTX_CONTEXT="services/nothing-here" ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused before the tag" has log "::error::'services/nothing-here' does not exist"
  check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"

  new_service release-context-outside
  mkdir -p "$CASE_DIR/elsewhere" && printf 'FROM scratch\n' >"$CASE_DIR/elsewhere/Dockerfile"
  ln -s "$CASE_DIR/elsewhere" linked
  CTX_CONTEXT="linked" ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused before the tag" has log "resolves outside the repository"
  check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"

  new_service release-dockerfile-is-a-directory
  rm Dockerfile
  mkdir Dockerfile
  touch Dockerfile/x
  CTX_CONTEXT="." ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused before the tag" has log "is not a regular file"
  check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"

  new_service release-context-flag
  CTX_CONTEXT="--help" ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused: not a path inside the repository" has log "is not a path inside the repository"

  new_service release-dockerfile-linked-inside
  mv Dockerfile real.Dockerfile
  ln -s real.Dockerfile Dockerfile
  CTX_CONTEXT="." ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused: a symlink, though inside the repository" has log "(a symlink is refused)"

  # Buildx's default name order: Dockerfile, else dockerfile (review round 3).
  new_service release-lowercase-dockerfile
  git mv -q Dockerfile dockerfile 2>/dev/null || mv Dockerfile dockerfile
  CTX_CONTEXT="." ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "a lowercase dockerfile passes the check" lacks log "is not a regular file"
  check "past the build-context check" has log "First changelog section"

  # A dangling uppercase link is Buildx's choice: refused, not passed over for the lowercase file.
  # (Two names differing only in case need a case-sensitive filesystem: CI's
  # Linux runner; skipped on a case-insensitive disk.)
  new_service release-dangling-uppercase-link
  mv Dockerfile dockerfile
  if [[ -e Dockerfile ]]; then
    echo "skip [release-dangling-uppercase-link]: case-insensitive filesystem"
  else
    ln -s gone.Dockerfile Dockerfile
    CTX_CONTEXT="." ctx go-notify "$VALUES" ""
    run_job "$WF" release
    check "exit 1" rc_is 1
    check "refused: a dangling link" has log "is a dangling link"
    check "no tag pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/tags/v0.14.0"
  fi

  new_service release-dangling-link
  rm Dockerfile
  ln -s gone.Dockerfile Dockerfile
  CTX_CONTEXT="." ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "refused: a dangling link" has log "is a dangling link"

  new_service release-lowercase-dockerfile-symlink
  rm Dockerfile
  printf 'FROM scratch\n' >"$CASE_DIR/real"
  ln -s "$CASE_DIR/real" dockerfile
  CTX_CONTEXT="." ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 1" rc_is 1
  check "a linked lowercase dockerfile is refused" has log "resolves outside the repository"

  new_service release-good-build-args
  CTX_BUILD_ARGS=$'RIG_COMMIT=0123456789abcdef0123456789abcdef01234567\n' CTX_CONTEXT="services/rig" \
    ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "context accepted" lacks log "::error::context"
  check "build_args accepted" lacks log "::error::build_args"
  check "past validation" has log "First changelog section"
}

group_build_inputs() {
  # 10b. build-push-reusable.yml, called directly, refuses the same build args.
  for case in "${REFUSED_ARGS[@]}"; do
    args="${case%|*}"
    reason="${case##*|}"
    new_service "build-push-refused-$(printf '%s' "$args" | tr -c 'A-Za-z0-9' '-')"
    CTX_BUILD_ARGS="$args" ctx go-notify "$VALUES" 0.7.0
    run_job "$WF_BUILD" build-push
    check "exit 1" rc_is 1
    check "refused: $reason" has log "$reason"
  done
}

group_build_platforms_and_tags() {
  for platforms in "linux/amd64 --push" "--load" "linux/amd64,"; do
    new_service "build-push-refused-platforms-$(printf '%s' "$platforms" | tr -c 'A-Za-z0-9' '-')"
    CTX_PLATFORMS="$platforms" ctx go-notify "$VALUES" 0.7.0
    run_job "$WF_BUILD" build-push
    check "exit 1" rc_is 1
    check "refused: not os/arch" has log "is not a comma-separated list of os/arch"
  done

  # extra_tag: one lowercase Docker tag (Gitea folds case), never one the build sets itself.
  n=0
  for tag in "a,b" "-x" "latest" "0123456" "1.0 2.0" "LATEST" "Latest" "16.16-TS2.32.3" "v0.7.0" "v1" "vbeta" "sha256-abc.sig"; do
    n=$((n + 1)) # in the case name: LATEST and latest are one directory on a case-insensitive disk
    new_service "build-push-refused-extra-tag-$n-$(printf '%s' "$tag" | tr -c 'A-Za-z0-9' '-')"
    CTX_EXTRA_TAG="$tag" ctx go-notify "$VALUES" 0.7.0
    run_job "$WF_BUILD" build-push
    check "exit 1" rc_is 1
    check "refused: extra_tag $tag" has log "::error::extra_tag"
  done

  new_service build-push-extra-tag
  CTX_EXTRA_TAG="16.16-ts2.32.3-trixie" ctx go-notify "$VALUES" ""
  FAKE_HEADER_DIGEST="$OTHER_DIGEST" run_job "$WF_BUILD" build-push
  check "extra_tag accepted" lacks log "::error::extra_tag"
  check "the extra tag's digest is compared with the build's" has log "names $OTHER_DIGEST, not this build's"
  check "extra_tag in the tag list" has log "Tags: gitea.tailbecff0.ts.net/chalupa-tech/go-notify:0123456,gitea.tailbecff0.ts.net/chalupa-tech/go-notify:latest,gitea.tailbecff0.ts.net/chalupa-tech/go-notify:16.16-ts2.32.3-trixie"

  # On disk, after checkout, before the network: a context linked out of the
  # repository, and a Dockerfile linked to a file inside it.
  new_service build-push-context-outside
  mkdir -p "$CASE_DIR/elsewhere" && printf 'FROM scratch\n' >"$CASE_DIR/elsewhere/Dockerfile"
  ln -s "$CASE_DIR/elsewhere" linked
  CTX_CONTEXT="linked" ctx go-notify "$VALUES" 0.7.0
  run_job "$WF_BUILD" build-push
  check "exit 1" rc_is 1
  check "refused: resolves outside" has log "resolves outside the repository"
  check "before the network" lacks log "tailscale"

  new_service build-push-dockerfile-linked-inside
  mv Dockerfile real.Dockerfile
  ln -s real.Dockerfile Dockerfile
  CTX_CONTEXT="." ctx go-notify "$VALUES" 0.7.0
  run_job "$WF_BUILD" build-push
  check "exit 1" rc_is 1
  check "refused: a symlink" has log "(a symlink is refused)"

  # ... and the same contexts, before any network or registry step (review round 3).
  for context in "--help" "../other-repo" "/etc" "a/../../b"; do
    new_service "build-push-refused-context-$(printf '%s' "$context" | tr -c 'A-Za-z0-9' '-')"
    CTX_CONTEXT="$context" ctx go-notify "$VALUES" 0.7.0
    run_job "$WF_BUILD" build-push
    check "exit 1" rc_is 1
    check "refused: not a path inside the repository" has log "is not a path inside the repository"
  done
}

group_build() {
  # 11. No run: block in either workflow expands an expression: every value
  # comes in through env.
  CASE_DIR="$WORK/static"
  mkdir -p "$CASE_DIR"
  python3 - "$WF" "$WF_BUILD" >"$CASE_DIR/log" 2>&1 <<'PY' && RC=0 || RC=$?
import sys, yaml
bad = 0
for path in sys.argv[1:]:
    wf = yaml.safe_load(open(path))
    for job_id, job in wf["jobs"].items():
        for step in job.get("steps", []):
            if "${{" in str(step.get("run", "")):
                print(f"{path.rsplit('/', 1)[-1]}: {job_id} / {step.get('name')}: ${{{{ }}}} in run:")
                bad = 1
        # An action reads its input <name> from env INPUT_<NAME>, so a job
        # env INPUT_VERSION would reach setup-buildx-action as `version`.
        for key in (job.get("env") or {}):
            if key.upper().startswith("INPUT_"):
                print(f"{path.rsplit('/', 1)[-1]}: {job_id}: job env {key} is read by actions as an input")
                bad = 1

# What the job runner does not run: job conditions, needs, outputs and the
# build action. Check their wiring as written.
rel = yaml.safe_load(open(sys.argv[1]))
bld = yaml.safe_load(open(sys.argv[2]))
def expect(desc, got, want):
    global bad
    if got != want:
        print(f"{desc}: {got!r}, want {want!r}")
        bad = 1
call = bld[True]["workflow_call"]  # PyYAML reads the key `on` as True
expect("build-push-reusable exports the digest", call.get("outputs", {}).get("digest", {}).get("value"),
       "${{ jobs.build-push.outputs.digest }}")
bjob = bld["jobs"]["build-push"]
expect("build-push job output", (bjob.get("outputs") or {}).get("digest"), "${{ steps.build.outputs.digest }}")
build = [st for st in bjob["steps"] if st.get("id") == "build"]
expect("step id build is the build action", [st.get("uses", "").split("@")[0] for st in build], ["docker/build-push-action"])
if build:
    expect("the build pushes", build[0]["with"].get("push"), True)
    expect("the build pushes the tag list", build[0]["with"].get("tags"), "${{ steps.tags.outputs.tags }}")
expect("release reports a new release", rel["jobs"]["release"].get("outputs", {}).get("new_release"),
       "${{ (steps.detect_version.outputs.skip || steps.fixed.outputs.skip) == 'false' && steps.check_tag.outputs.exists == 'false' }}")
# Validation comes first, before checkout, network enrollment or login.
expect("release job's first step validates inputs", rel["jobs"]["release"]["steps"][0].get("name"), "Validate inputs")
first = bjob["steps"][0]
expect("build-push's first step resolves and validates the version", (first.get("id"), "uses" in first), ("meta", False))
bp = rel["jobs"]["build-push"]
expect("release calls build-push-reusable", bp.get("uses"), "Chalupa-Tech/chalupa-infra/.github/workflows/build-push-reusable.yml@main")
# The whole mapping, so neither `inherit` nor a token under another name passes.
expect("release passes the image build only its tailnet and registry secrets", bp.get("secrets"),
       {n: "${{ secrets.%s }}" % n for n in ("TS_OAUTH_CLIENT_ID", "TS_OAUTH_CLIENT_SECRET",
                                             "GITEA_REGISTRY_USER", "GITEA_REGISTRY_PASSWORD")})
expect("release builds its version", bp.get("with", {}).get("version"), "${{ needs.release.outputs.version }}")
expect("release passes its build arguments", bp.get("with", {}).get("build_args"),
       "${{ inputs.fixed_commit && needs.release.outputs.build_args || inputs.build_args }}")
expect("release passes its build context", bp.get("with", {}).get("context"), "${{ inputs.context }}")
expect("build-push runs on a new release", bp.get("if"), "needs.release.outputs.new_release == 'true'")
dep = rel["jobs"]["deploy"]
expect("deploy needs", sorted(dep.get("needs", [])), ["build-push", "release"])
expect("deploy runs on a new release", dep.get("if"), "needs.release.outputs.new_release == 'true'")
expect("deploy reads the built digest", dep.get("env", {}).get("DIGEST"), "${{ needs.build-push.outputs.digest }}")
co = dep["steps"][0]
expect("deploy checks out chalupa-infra's default branch",
       (co.get("uses", "").split("@")[0], co.get("with", {}).get("repository"), co.get("with", {}).get("ref")),
       ("actions/checkout", "Chalupa-Tech/chalupa-infra", None))
sys.exit(bad)
PY
  check "no \${{ }} in run: blocks, no INPUT_* job env, jobs wired as written" rc_is 0

  # 12. build-push-reusable: an image_name carrying a command never runs it.
  new_infra build-image-name-injection v0.6.0
  ctx 'go-notify$(touch pwned)' "$VALUES" 0.7.0
  run_job "$WF_BUILD" build-push
  check "command not run" no_file "$CASE_DIR/repo/pwned"
  check "exit 1" rc_is 1
  check "rejected by validation" has log "::error::image_name"

  # 13. ...nor a version that carries one.
  new_infra build-version-injection v0.6.0
  ctx go-notify "$VALUES" '0.7.0$(touch pwned)'
  run_job "$WF_BUILD" build-push
  check "command not run" no_file "$CASE_DIR/repo/pwned"
  check "exit 1" rc_is 1
  check "rejected by validation" has log "::error::Version"

  # 14. A valid explicit version still builds the v-tag, and checks it landed.
  new_infra build-version-ok v0.6.0
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF_BUILD" build-push
  check "exit 0" rc_is 0
  check "v-tag in tag list" bash -c "grep -qF 'chalupa-tech/go-notify:v0.7.0' '$CASE_DIR/outputs.json'"
  check "sha tag in tag list" bash -c "grep -qF 'chalupa-tech/go-notify:0123456' '$CASE_DIR/outputs.json'"
  check "checks the v-tag" has curl "/v2/chalupa-tech/go-notify/manifests/v0.7.0"

  # 15. A tag push with no version input takes the version from the ref.
  new_infra build-tag-ref v0.6.0
  ctx go-notify "$VALUES" ""
  GITHUB_REF=refs/tags/v0.7.1 run_job "$WF_BUILD" build-push
  check "exit 0" rc_is 0
  check "v-tag from the ref" bash -c "grep -qF 'chalupa-tech/go-notify:v0.7.1' '$CASE_DIR/outputs.json'"

  # 15b. A tag ref that would not make one valid Docker tag stops before the build.
  for ref in 'refs/tags/v0.7.1,other' 'refs/tags/v0.7.1/preview'; do
    new_infra "build-bad-ref-${ref//[^a-z0-9]/-}" v0.6.0
    ctx go-notify "$VALUES" ""
    GITHUB_REF="$ref" run_job "$WF_BUILD" build-push
    check "exit 1" rc_is 1
    check "rejected by validation" has log "::error::Version"
    check "no registry check" lacks curl "manifests"
  done

  # 15b2. A bare 'v' tag names no version.
  new_infra build-bare-v v0.6.0
  for v in "" 0.7.0; do
    ctx go-notify "$VALUES" "$v"
    GITHUB_REF=refs/tags/v run_job "$WF_BUILD" build-push
    check "exit 1 (version input '$v')" rc_is 1
    check "says why" has log "names no version"
  done

  # 15c. A branch dispatch with no version builds the sha and latest tags only.
  new_infra build-branch-dispatch v0.6.0
  ctx go-notify "$VALUES" ""
  GITHUB_REF=refs/heads/main run_job "$WF_BUILD" build-push
  check "exit 0" rc_is 0
  check "no v-tag" bash -c "! grep -qF 'go-notify:v' '$CASE_DIR/outputs.json'"
  check "latest tag" bash -c "grep -qF 'chalupa-tech/go-notify:latest' '$CASE_DIR/outputs.json'"
  check "no version check" lacks curl "manifests"

  # 15d. Docker-valid names and versions that are not X.Y.Z still build.
  new_infra build-loose-inputs v0.6.0
  ctx go__notify "$VALUES" 0.7
  run_job "$WF_BUILD" build-push
  check "exit 0" rc_is 0
  check "v-tag" bash -c "grep -qF 'chalupa-tech/go__notify:v0.7' '$CASE_DIR/outputs.json'"
}

# ---------------------------------------------------------------------------
# Problem 3: two workflows build the same version.
# ---------------------------------------------------------------------------
group_tag_push() {

  # 16. The release job pushes its tag with the job's GITHUB_TOKEN, not the PAT
  # the checkout stored: a push made with GITHUB_TOKEN starts no workflow run,
  # so the caller's tag-triggered build-push.yml does not build it again.
  new_service release-tag-push
  ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 0" rc_is 0
  check "tag pushed" origin_has_tag v0.14.0
  JOB_HEADER="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$JOB_TOKEN" | base64 | tr -d '\n')"
  check "the push sends the job token and nothing else" has git "sent-headers: $JOB_HEADER|"
  check "the job token is scoped to github.com" has git "github-header: $JOB_HEADER"
  check "the PAT header is not sent" lacks git "$PAT_HEADER"
  check "Create Release will run" bash -c "grep -qF '\"exists\": \"false\"' '$CASE_DIR/outputs.json'"

  # 16b. Rerun after an attempt that pushed the tag and stopped before the
  # GitHub release: resume (release, build, deploy) without pushing the tag again.
  new_service release-resume
  git tag -a v0.14.0 -m "Release v0.14.0" -m "release-run: 4242"
  git push -q origin refs/tags/v0.14.0
  ctx go-notify "$VALUES" ""
  GH_RELEASE_MISSING=1 run_job "$WF" release
  check "exit 0" rc_is 0
  check "resumes" bash -c "grep -qF '\"tagged\": \"true\"' '$CASE_DIR/outputs.json' && grep -qF '\"exists\": \"false\"' '$CASE_DIR/outputs.json'"
  check "no second tag push" lacks git "push:"

  # 16d. The same resume when the CHANGELOG keeps an empty [Unreleased] above
  # the version (the hand-written release PR shape).
  new_service release-resume-empty-unreleased
  printf '# Changelog\n\n## [Unreleased]\n\n## [0.14.0] - 2026-12-06\n- new\n\n## [0.13.0] - 2026-05-18\n- old\n' >CHANGELOG.md
  git add -A
  git commit -qm "release: v0.14.0 (#6)"
  git tag -a v0.14.0 -m "Release v0.14.0" -m "release-run: 4242"
  git push -q origin refs/tags/v0.14.0
  ctx go-notify "$VALUES" ""
  GH_RELEASE_MISSING=1 run_job "$WF" release
  check "exit 0" rc_is 0
  check "resumes" bash -c "grep -qF '\"tagged\": \"true\"' '$CASE_DIR/outputs.json' && grep -qF '\"exists\": \"false\"' '$CASE_DIR/outputs.json'"

  # 16e. A tag on this commit that a person pushed (no release-run line for this
  # run) is not resumed: it started build-push.yml, and a second build would
  # race it.
  new_service release-manual-tag
  git tag -a v0.14.0 -m "v0.14.0"
  git push -q origin refs/tags/v0.14.0
  ctx go-notify "$VALUES" ""
  GH_RELEASE_MISSING=1 run_job "$WF" release
  check "exit 0" rc_is 0
  check "no release, no build" bash -c "grep -qF '\"exists\": \"true\"' '$CASE_DIR/outputs.json'"
  check "no tag push" lacks git "push:"

  # 16f. The tag this run pushes names the run.
  new_service release-tag-names-run
  ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 0" rc_is 0
  check "tag names the run" bash -c "git --git-dir='$CASE_DIR/origin.git' tag -l --format='%(contents)' v0.14.0 | grep -qxF 'release-run: 4242'"

  # 16c. The tag and its release exist: nothing to do.
  new_service release-done
  git tag -a v0.14.0 -m v0.14.0
  git push -q origin refs/tags/v0.14.0
  ctx go-notify "$VALUES" ""
  run_job "$WF" release
  check "exit 0" rc_is 0
  check "no release" bash -c "grep -qF '\"exists\": \"true\"' '$CASE_DIR/outputs.json'"
  check "no tag push" lacks git "push:"
}

group_deploy_pr() {
  # 17. The registry tag points at an image this run did not build (a second
  # build replaced it): stop before the PR.
  new_infra deploy-digest-moved v0.6.0
  ctx go-notify "$VALUES" 0.7.0 "$OTHER_DIGEST"
  run_job "$WF" deploy
  check "exit 1" rc_is 1
  check "names both digests" has log "$OTHER_DIGEST"
  check "no PR" lacks gh "gh pr create"

  # 18. The tag is missing from the registry: stop before the PR.
  new_infra deploy-image-missing v0.6.0
  ctx go-notify "$VALUES" 0.7.0
  FAKE_STATUS=404 run_job "$WF" deploy
  check "exit 1" rc_is 1
  check "no PR" lacks gh "gh pr create"

  # 19. The release notes link points at the calling repo, which is not always
  # named after its image (go-paper-trader is built by
  # go-schwab-accounts-and-trading).
  new_infra deploy-link-repo v0.6.0
  ctx go-notify "$VALUES" 0.7.0 "$BUILT_DIGEST" Chalupa-Tech/go-schwab-accounts-and-trading
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "links the caller's release" has gh "https://github.com/Chalupa-Tech/go-schwab-accounts-and-trading/releases/tag/v0.7.0"

  # ---------------------------------------------------------------------------
  # Rerun and merge handling of the deploy PR.
  # ---------------------------------------------------------------------------

  # 20. Deploy PR already clean: --auto refused, merge directly.
  new_infra deploy-clean v0.6.0
  ctx go-notify "$VALUES" 0.7.0
  GH_AUTO_ERR="$CLEAN_ERR" run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "direct merge of the pushed head only" has gh "gh pr merge https://github.com/o/r/pull/42 --squash --delete-branch --match-head-commit $(git --git-dir="$CASE_DIR/origin.git" rev-parse ci/go-notify-v0.7.0)"
  check "the fork PR is never touched" lacks gh "fork/r/pull/99"

  # 21. Any other --auto refusal fails the job.
  new_infra deploy-other-err v0.6.0
  ctx go-notify "$VALUES" 0.7.0
  GH_AUTO_ERR="GraphQL: Resource not accessible by personal access token" run_job "$WF" deploy
  check "exit 1" rc_is 1
  check "error shown" has log "Resource not accessible"
  check "no direct merge" lacks gh "--delete-branch"

  # stale_deploy_branch: leave a diverged ci/go-notify-v0.7.0 on origin, as a
  # failed earlier run does (it pushed the branch, then died before the merge).
  stale_deploy_branch() {
    git switch -q -c ci/go-notify-v0.7.0
    sed -i.bak 's|^  tag:.*|  tag: v0.7.0 # stale attempt|' "$VALUES"
    rm -f "$VALUES.bak"
    git add -A
    git commit -qm "deploy: go-notify v0.7.0 (earlier attempt)"
    git push -q origin ci/go-notify-v0.7.0
    git switch -q main
    git branch -q -D ci/go-notify-v0.7.0
  }

  # 22. Rerun after a failed run: the branch is already on origin.
  new_infra deploy-existing-branch v0.6.0
  stale_deploy_branch
  ctx go-notify "$VALUES" 0.7.0
  run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "branch on origin holds this run's tag" branch_tag_is ci/go-notify-v0.7.0 v0.7.0
  check "auto merge" has gh "gh pr merge https://github.com/o/r/pull/42 --squash --auto"

  # 23. Rerun after a failed run: the PR for the branch is still open.
  new_infra deploy-existing-pr v0.6.0
  ctx go-notify "$VALUES" 0.7.0
  GH_EXISTING_PR=https://github.com/o/r/pull/7 run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "looks for the branch's open PR into main only" has gh "gh pr list --head ci/go-notify-v0.7.0 --base main --state open"
  check "no second PR" lacks gh "gh pr create"
  check "rewrites its body for this image" has gh "gh pr edit https://github.com/o/r/pull/7 --body"
  check "merges the existing PR" has gh "gh pr merge https://github.com/o/r/pull/7 --squash --auto"
  check "only at the pushed head" has gh "--match-head-commit $(git --git-dir="$CASE_DIR/origin.git" rev-parse ci/go-notify-v0.7.0)"
  check "the fork PR is never touched" lacks gh "fork/r/pull/99"

  # 24. Both at once, and the existing PR is already clean.
  new_infra deploy-rerun-clean v0.6.0
  stale_deploy_branch
  ctx go-notify "$VALUES" 0.7.0
  GH_EXISTING_PR=https://github.com/o/r/pull/7 GH_AUTO_ERR="$CLEAN_ERR" run_job "$WF" deploy
  check "exit 0" rc_is 0
  check "no second PR" lacks gh "gh pr create"
  check "direct merge of the existing PR" has gh "gh pr merge https://github.com/o/r/pull/7 --squash --delete-branch"
}

# ---------------------------------------------------------------------------
# A deploy waits for the migrations its version needs (docs/deploy-needs.md).
# ---------------------------------------------------------------------------
group_needs() {
  # needs <text>: the released version's deploy/needs.yaml.
  needs() {
    mkdir -p source/deploy
    printf '%b' "$1" >source/deploy/needs.yaml
  }
  # on_branch <path>: the file as the deploy branch has it.
  on_branch() { git --git-dir="$CASE_DIR/origin.git" show "ci/go-notify-v0.7.0:$1"; }
  changed() { git --git-dir="$CASE_DIR/origin.git" diff --name-only main ci/go-notify-v0.7.0 | tr '\n' ' '; }
  # land <path> [text]: a command that merges a new file to origin's main.
  land() {
    echo "set -e; d=\$(mktemp -d '$CASE_DIR/land.XXXXXX'); git clone -q '$CASE_DIR/origin.git' \"\$d\"; cd \"\$d\";
    printf '%s' '${2:-}' > '$1'; git add -A; git -c user.email=t@e -c user.name=t commit -qm land; git push -q origin HEAD:main"
  }
  release() {
    ctx go-notify "$VALUES" 0.7.0
    run_job "$WF" deploy
  }
  order() { [[ "$(grep -nF -- "$1" "$CASE_DIR/gh" | head -1 | cut -d: -f1)" -lt "$(grep -nF -- "$2" "$CASE_DIR/gh" | head -1 | cut -d: -f1)" ]]; }

  # 25. What it needs is there: the file goes along, and it merges as before.
  new_infra needs-met v0.6.0
  : >.git/info/exclude
  needs 'migrations:\n  - "001_first"\n'
  release
  check "exit 0" rc_is 0
  check "the commit holds the version and its needs, and nothing of source/" test "$(changed)" = "$NEEDS $VALUES "
  check "the file as the service has it" test "$(on_branch "$NEEDS")" = "$(cat source/deploy/needs.yaml)"
  check "merges" has gh "gh pr merge https://github.com/o/r/pull/42 --squash --auto"
  check "no label" lacks gh "--add-label"
  check "no comment" lacks gh "gh pr comment"

  # 26. A service without the file deploys as before, and an older version's file
  # does not stay behind.
  new_infra needs-none v0.6.0
  release
  check "exit 0" rc_is 0
  check "only the version" test "$(changed)" = "$VALUES "
  check "merges" has gh "gh pr merge"
  new_infra needs-no-longer v0.6.0
  printf 'migrations:\n  - "001_first"\n' >"$NEEDS"
  git add -A
  git commit -qm needs
  git push -q origin main
  release
  check "exit 0" rc_is 0
  check "the old file is gone" test "$(changed)" = "$NEEDS $VALUES "

  # 27. The migration is not merged: the pull request waits, and the run is green.
  new_infra needs-unmet v0.6.0
  needs 'migrations:\n  - "001_first"\n  - "002_second"\n'
  release
  check "exit 0" rc_is 0
  check "PR created" has gh "gh pr create"
  check "the label exists before it is used" order "gh label create waiting --force" "gh pr edit https://github.com/o/r/pull/42 --add-label waiting"
  check "a comment" has gh "gh pr comment https://github.com/o/r/pull/42"
  check "says what it waits for" has gh "needs migration 002_second"
  check "and not what is there" lacks gh "needs migration 001_first"
  check "no merge" lacks gh "gh pr merge"
  check "the summary says so" has sum "needs migration 002_second"

  # 28. The migration lands between the look and the label. No push to main
  # follows, so nothing else would merge this.
  new_infra needs-lands-meanwhile v0.6.0
  needs 'migrations:\n  - "002_second"\n'
  GH_LABEL_HOOK="$(land "$MIGRATIONS/002_second.sql")" release
  check "exit 0" rc_is 0
  check "merges" has gh "gh pr merge https://github.com/o/r/pull/42 --squash --auto"
  check "the label stays until it is merged" lacks gh "--remove-label"
  check "no comment" lacks gh "gh pr comment"

  # 28b. The same while the image is checked, before the first look.
  new_infra needs-lands-before v0.6.0
  needs 'migrations:\n  - "002_second"\n'
  CURL_HOOK="$(land "$MIGRATIONS/002_second.sql")" release
  check "exit 0" rc_is 0
  check "merges" has gh "gh pr merge"
  check "never labelled" lacks gh "--add-label"

  # 29. A file that cannot be read fails the run before there is a pull request.
  for bad in '' 'migration:\n  - "001_first"\n' 'migrations:\n  - 001_first\n'; do
    new_infra "needs-unreadable-${#bad}" v0.6.0
    needs "$bad"
    release
    check "exit 1" rc_is 1
    check "names the file" has log "cannot read $NEEDS"
    check "no PR" lacks gh "gh pr create"
    check "no branch" no_branch ci/go-notify-v0.7.0
  done

  # 30. A file that would not be read at all, or not from the version.
  new_infra needs-misnamed v0.6.0
  needs 'migrations:\n  - "001_first"\n'
  mv source/deploy/needs.yaml source/deploy/needs.yml
  release
  check "exit 1" rc_is 1
  check "says the right name" has log "must be named deploy/needs.yaml"
  new_infra needs-folder-in-capitals v0.6.0
  needs 'migrations:\n  - "001_first"\n'
  mv source/deploy source/d
  mv source/d source/Deploy
  release
  check "exit 1" rc_is 1
  check "says the right name" has log "has Deploy/needs.yaml; the file must be named deploy/needs.yaml"
  new_infra needs-at-the-top v0.6.0
  needs 'migrations:\n  - "001_first"\n'
  mv source/deploy/needs.yaml source/needs.yaml
  release
  check "exit 1" rc_is 1
  check "says the right name" has log "has needs.yaml; the file must be named deploy/needs.yaml"
  new_infra needs-in-a-subfolder v0.6.0
  printf 'migrations:\n  - "001_first"\n' >"$NEEDS"
  git add -A
  git commit -qm needs
  git push -q origin main
  needs 'migrations:\n  - "001_first"\n'
  mkdir source/deploy/migrations
  mv source/deploy/needs.yaml source/deploy/migrations/
  release
  check "exit 1" rc_is 1
  check "says the right name" has log "has deploy/migrations/needs.yaml; the file must be named deploy/needs.yaml"
  new_infra needs-in-a-misspelled-folder v0.6.0
  needs '{"migrations": ["001_first"]}\n'
  mv source/deploy source/deploys
  release
  check "exit 1" rc_is 1
  check "says the right name" has log "has deploys/needs.yaml; the file must be named deploy/needs.yaml"
  new_infra needs-link v0.6.0
  mkdir -p source/deploy
  ln -s ../nowhere source/deploy/needs.yaml
  release
  check "exit 1" rc_is 1
  check "says why" has log "not a regular file"
  new_infra needs-folder-link v0.6.0
  needs 'migrations:\n  - "001_first"\n'
  mv source/deploy source/real
  ln -s real source/deploy
  release
  check "exit 1" rc_is 1
  check "says why" has log "is a symbolic link"
  new_infra needs-copy-is-a-link v0.6.0
  ln -s values.yaml "$NEEDS"
  git add -A
  git commit -qm link
  git push -q origin main
  needs 'migrations:\n  - "001_first"\n'
  release
  check "exit 1" rc_is 1
  check "says why" has log "is a symbolic link"
  new_infra needs-no-checkout v0.6.0
  rm -rf source
  release
  check "exit 1" rc_is 1
  check "no PR" lacks gh "gh pr create"

  # 31. An older deploy of this service still waits: this one replaces it. Another
  # service's, one with a longer name and a fork's are left alone.
  new_infra needs-replaces-older v0.6.0
  GH_WAITING="7:ci/go-notify-v0.6.5 8:ci/go-notify-extra-v0.1.0 9:ci/go-event-feed-v0.6.5" release
  check "exit 0" rc_is 0
  check "the older one is closed" has gh "gh pr close 7 --delete-branch"
  check "no other" test "$(grep -c 'gh pr close' "$CASE_DIR/gh")" = 1
  check "after its replacement exists" order "gh pr create" "gh pr close 7"
  check "merges" has gh "gh pr merge"
  # When this one waits too, one of the two is labelled at every moment.
  new_infra needs-replaces-and-waits v0.6.0
  needs 'migrations:\n  - "002_second"\n'
  GH_WAITING="7:ci/go-notify-v0.6.5" release
  check "exit 0" rc_is 0
  check "labelled before the older one is closed" order "--add-label waiting" "gh pr close 7"

  # 32. A newer one waits, and an older release's job is run again: it must not
  # go in front. v0.10.0 is newer than v0.7.0.
  new_infra needs-newer-waits v0.6.0
  GH_WAITING="7:ci/go-notify-v0.10.0" release
  check "exit 0" rc_is 0
  check "no PR" lacks gh "gh pr create"
  check "no branch" no_branch ci/go-notify-v0.7.0
  check "the newer one stays" lacks gh "gh pr close"
  check "says why" has sum "go-notify v0.10.0, newer than v0.7.0, already waits"

  # 33. The same version waits already, and its job is run again.
  new_infra needs-same-waits v0.6.0
  needs 'migrations:\n  - "002_second"\n'
  GH_WAITING="42:ci/go-notify-v0.7.0" GH_EXISTING_PR=https://github.com/o/r/pull/42 release
  check "exit 0" rc_is 0
  check "it does not close itself" lacks gh "gh pr close"
  check "it still waits" lacks gh "gh pr merge"
  check "it was looked at again" has gh "gh pr edit https://github.com/o/r/pull/42 --add-label waiting"

  # 34. Main changes the chart's needs while the image is checked: the commit
  # conflicts, and a rerun compares again.
  new_infra needs-conflict v0.6.0
  needs 'migrations:\n  - "001_first"\n'
  CURL_HOOK="$(land "$NEEDS" 'migrations: # by hand')" release
  check "exit 1" rc_is 1
  check "says why" has log "conflicts with chalupa-infra main; rerun"
  check "no PR" lacks gh "gh pr create"

  # 35. Main already has an unreadable file in another chart: not this deploy's.
  new_infra needs-other-chart-broken v0.6.0
  needs 'migrations:\n  - "001_first"\n'
  CURL_HOOK="$(land k8s/apps/needs.yaml)" release
  check "exit 0" rc_is 0
  check "merges" has gh "gh pr merge"
}

"group_$1"
echo "release-deploy $1: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
