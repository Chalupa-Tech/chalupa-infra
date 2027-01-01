#!/usr/bin/env bash
# Tests scripts/deploy-needs/merge-waiting.sh and check-on-main.sh against
# throwaway git repositories (docs/deploy-needs.md).
#
# git is real. gh is a stub that keeps the pull requests in a JSON file,
# answers `pr list` from it, and does `pr merge` as GitHub does: it squashes
# the head onto origin's main, and refuses a conflict or another head commit.
#
# Usage: scripts/ci-tests/deploy-waiting-test.sh [case]...
# Without arguments, every case, several at once: each has its own folder.
# Needs bash, git, jq and python3. Set TMPDIR to a writable directory.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  CASES=("$@")
  if [[ $# -eq 0 ]]; then
    while read -r NAME; do CASES+=("$NAME"); done < <(sed -nE 's/^case_([a-z_]+)\(\) \{$/\1/p' "$0")
  fi
  JOBS="$(getconf _NPROCESSORS_ONLN)"
  # xargs exits non-zero when any of them does.
  printf '%s\n' "${CASES[@]}" | xargs -P "$((JOBS < 8 ? JOBS : 8))" -n 1 "$0"
  echo "deploy-waiting: ${#CASES[@]} cases passed"
  exit 0
fi

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MERGE="$ROOT/scripts/deploy-needs/merge-waiting.sh"
ON_MAIN="$ROOT/scripts/deploy-needs/check-on-main.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/deploy-waiting-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
git config --global user.name t
git config --global user.email t@example.com
git config --global init.defaultBranch main
MIGRATIONS=k8s/apps/schwab/timescaledb/migrations

mkdir -p "$WORK/bin"
cat >"$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "gh $*" >> "$CASE/gh"
arg() { local want="$1" prev=""; shift; for a in "$@"; do [[ "$prev" == "$want" ]] && { echo "$a"; return; }; prev="$a"; done; }
case "$1 $2" in
  "pr list")
    [[ -z "${GH_LIST_FAILS:-}" ]] || { echo "HTTP 502" >&2; exit 1; }
    [[ "$(arg --state "$@")" == open && "$(arg --base "$@")" == main && "$(arg --label "$@")" == waiting ]] || exit 9
    jq -c '[.[] | select(.state == "open" and .label == "waiting") | del(.state, .label)]' "$CASE/prs" | jq -r "$(arg --jq "$@")" ;;
  "pr merge")
    # GH_REFUSE: the first so many merges are refused, as while GitHub works
    # out whether the pull request can merge.
    n=$(grep -c "^gh pr merge" "$CASE/gh")
    if (( n <= ${GH_REFUSE:-0} )); then echo "Pull request is not mergeable" >&2; exit 1; fi
    [[ " $* " == *" --squash "* ]] || exit 9
    head=$(git --git-dir="$CASE/origin.git" rev-parse "refs/pull/$3/head")
    [[ "$(arg --match-head-commit "$@")" == "$head" ]] || { echo "Head branch was modified" >&2; exit 1; }
    d=$(mktemp -d "$CASE/merge.XXXXXX")
    git clone -q "$CASE/origin.git" "$d"
    cd "$d"
    git fetch -q origin "$head"
    git merge -q --squash "$head" >/dev/null || { echo "merge conflict" >&2; exit 1; }
    git commit -qm "merged #$3"
    git push -q origin HEAD:main
    jq "map(if .number == $3 then .state = \"merged\" else . end)" "$CASE/prs" > "$CASE/prs.new"
    mv "$CASE/prs.new" "$CASE/prs" ;;
  *) echo "stub gh: $*" >&2; exit 9 ;;
esac
STUB
chmod +x "$WORK/bin/gh"

PASS=0
FAIL=0
check() {
  local what="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1))
    echo "FAIL [$(basename "$CASE")] $what"
    sed 's/^/    /' "$CASE/log"
  fi
}
rc_is() { [[ "$RC" == "$1" ]]; }
says() { grep -qF -- "$1" "$CASE/log"; }
silent_on() { ! grep -qF -- "$1" "$CASE/log"; }
summary_says() { grep -qF -- "$1" "$CASE/summary"; }
state_is() { [[ "$(jq -r ".[] | select(.number == $1) | .state" "$CASE/prs")" == "$2" ]]; }
merges_tried() { [[ "$(grep -c '^gh pr merge' "$CASE/gh" || true)" == "$1" ]]; }
on_main() { git --git-dir="$CASE/origin.git" show "main:$1" 2>/dev/null; }
tag_is() { [[ "$(on_main "k8s/apps/schwab/$1/values.yaml")" == "tag: $2" ]]; }
no_worktree_left() { [[ "$(git -C "$CASE/repo" worktree list | wc -l)" -eq 1 ]]; }

put() {
  mkdir -p "$(dirname "$1")"
  printf '%b' "$2" >"$1"
}

# new_case <name>: an origin with charts a and b at v0.1.0, migration 001, and
# a checkout of main in $CASE/repo.
new_case() {
  CASE="$WORK/$1"
  export CASE
  mkdir -p "$CASE"
  echo '[]' >"$CASE/prs"
  : >"$CASE/gh"
  : >"$CASE/summary"
  : >"$CASE/log"
  git init -q --bare "$CASE/origin.git"
  git init -q "$CASE/dev"
  cd "$CASE/dev"
  git remote add origin "$CASE/origin.git"
  for s in a b; do
    put "k8s/apps/schwab/$s/Chart.yaml" "name: $s\n"
    put "k8s/apps/schwab/$s/values.yaml" "tag: v0.1.0\n"
    put "k8s/apps/schwab/$s/templates/w.yaml" '"needs.yaml"\n'
  done
  put "$MIGRATIONS/001_first.sql" ""
  git add -A
  git commit -qm base
  git push -q origin main
  git clone -q "$CASE/origin.git" "$CASE/repo"
  cd "$CASE/repo"
}

# deploy_pr <number> <service> <version> <migration or -> [branch] [label] [fork]
deploy_pr() {
  cd "$CASE/dev"
  git switch -q -c "pr$1" "${FROM:-origin/main}"
  # ONLY: change this file and nothing else; "-" changes none.
  [[ -n "${ONLY:-}" ]] || put "k8s/apps/schwab/$2/values.yaml" "tag: $3\n"
  [[ "${ONLY:--}" == - ]] || put "$ONLY" "x\n"
  [[ "$4" == - ]] || put "k8s/apps/schwab/$2/needs.yaml" "migrations:\n  - \"$4\"\n"
  [[ -z "${ALSO:-}" ]] || put "$ALSO" "x\n"
  git add -A
  git commit -q --allow-empty -m "deploy: $2 $3"
  git push -q origin "HEAD:refs/pull/$1/head"
  jq --arg b "${5:-ci/$2-$3}" --arg l "${6:-waiting}" --arg c "$(git rev-parse HEAD)" --argjson f "${7:-false}" \
    ". + [{number: $1, headRefName: \$b, headRefOid: \$c, isCrossRepository: \$f, state: \"open\", label: \$l}]" \
    "$CASE/prs" >"$CASE/prs.new"
  mv "$CASE/prs.new" "$CASE/prs"
  cd "$CASE/repo"
}

# land <path> <text>: somebody else's merge to main.
land() {
  cd "$CASE/dev"
  git fetch -q origin
  git switch -q --detach origin/main
  put "$1" "$2"
  git add -A
  git commit -qm "land $1"
  git push -q origin HEAD:main
  git fetch -q origin
  cd "$CASE/repo"
}

run() {
  set +e
  REPO=o/r GITHUB_STEP_SUMMARY="$CASE/summary" MERGE_PAUSE=0 PATH="$WORK/bin:$PATH" "$MERGE" >"$CASE/log" 2>&1
  RC=$?
  set -e
}

# ---------------------------------------------------------------------------
# check-on-main.sh
# ---------------------------------------------------------------------------
on_main_rc() {
  set +e
  "$ON_MAIN" "$1" >"$CASE/log" 2>&1
  RC=$?
  set -e
}

case_on_main() {
  new_case on-main
  deploy_pr 1 a v0.2.0 002_second
  HEAD1="$(git -C "$CASE/dev" rev-parse pr1)"
  git fetch -q origin "$HEAD1"
  on_main_rc "$HEAD1"
  check "unmet is 10" rc_is 10
  check "names it" says "needs migration 002_second"
  # The checkout is older than origin's main, which has the migration now.
  land "$MIGRATIONS/002_second.sql" ""
  on_main_rc "$HEAD1"
  check "met on the newest main, not on the checkout" rc_is 0
  check "the scratch worktree is gone" no_worktree_left
  check "the checkout is untouched" test -z "$(git status --porcelain)"
  land k8s/apps/schwab/a/values.yaml "tag: v0.3.0\n"
  on_main_rc "$HEAD1"
  check "a conflict is 20" rc_is 20
  check "the scratch worktree is gone after a conflict" no_worktree_left
  on_main_rc 0123456789012345678901234567890123456789
  check "a commit git does not have is none of these" test "$RC" -ne 0 -a "$RC" -ne 10 -a "$RC" -ne 20
  land k8s/apps/schwab/b/needs.yaml "migration:\n"
  deploy_pr 2 b v0.2.0 -
  git fetch -q origin "$(git -C "$CASE/dev" rev-parse pr2)"
  on_main_rc "$(git -C "$CASE/dev" rev-parse pr2)"
  check "an unreadable file is none of these" test "$RC" -ne 0 -a "$RC" -ne 10 -a "$RC" -ne 20
}

# ---------------------------------------------------------------------------
# merge-waiting.sh
# ---------------------------------------------------------------------------
case_nothing_waits() {
  new_case nothing-waits
  run
  check "exit 0" rc_is 0
  check "no merge" merges_tried 0
}

case_still_waits() {
  new_case still-waits
  deploy_pr 1 a v0.2.0 002_second
  run
  check "waiting is not a failure" rc_is 0
  check "no merge" merges_tried 0
  check "says what it waits for" summary_says "needs migration 002_second"
}

case_arrives() {
  new_case arrives
  deploy_pr 1 a v0.2.0 002_second
  land "$MIGRATIONS/002_second.sql" ""
  run
  check "exit 0" rc_is 0
  check "merged" state_is 1 merged
  check "main runs the new version" tag_is a v0.2.0
  check "its needs came with it" test "$(on_main k8s/apps/schwab/a/needs.yaml | tail -1)" = '  - "002_second"'
  check "says so" summary_says "#1 (ci/a-v0.2.0): merged"
}

# Cut from a main newer than this run's checkout, as a release right after the
# push that started the run.
case_newer_than_the_checkout() {
  new_case newer-than-the-checkout
  land "$MIGRATIONS/002_second.sql" ""
  deploy_pr 1 a v0.2.0 002_second
  run
  check "exit 0" rc_is 0
  check "merged" state_is 1 merged
}

# A deploy somebody merged by hand without its migration holds only itself.
case_main_has_a_problem() {
  new_case main-has-a-problem
  land k8s/apps/schwab/b/needs.yaml 'migrations:\n  - "009_never"\n'
  deploy_pr 1 a v0.2.0 001_first
  deploy_pr 2 b v0.3.0 009_never
  run
  check "exit 0" rc_is 0
  check "the other service deploys" state_is 1 merged
  check "its own next version waits" state_is 2 open
}

# Two released by one merge: both go, one after the other, the second onto a
# main that has the first; a third that waits for something else stays.
case_two_at_once() {
  new_case two-at-once
  deploy_pr 3 b v0.2.0 002_second
  deploy_pr 1 a v0.2.0 002_second
  land k8s/apps/schwab/c/Chart.yaml "name: c\n"
  land k8s/apps/schwab/c/templates/w.yaml '"needs.yaml"\n'
  deploy_pr 4 c v0.9.0 009_never
  land "$MIGRATIONS/002_second.sql" ""
  run
  check "a merged" tag_is a v0.2.0
  check "b merged" tag_is b v0.2.0
  check "the lowest number first" test "$(git --git-dir="$CASE/origin.git" log --format=%s -2 main | tr '\n' ' ')" = "merged #3 merged #1 "
  check "the third stays open" state_is 4 open
  check "which is no failure" rc_is 0
}

# One that cannot be judged does not hold up the others.
case_one_bad() {
  new_case one-bad
  deploy_pr 1 a v0.2.0 -
  land k8s/apps/schwab/a/values.yaml "tag: v0.1.5\n"
  deploy_pr 2 b v0.2.0 001_first
  run
  check "exit 1" rc_is 1
  check "names the conflict" says "#1 (ci/a-v0.2.0) conflicts"
  check "the other merged" state_is 2 merged
}

case_unreadable() {
  new_case unreadable
  deploy_pr 1 a v0.2.0 "001 first"
  run
  check "exit 1" rc_is 1
  check "no merge" merges_tried 0
  check "says so" says "could not be checked"
}

# Only what the release run made.
case_not_ours() {
  new_case not-ours
  deploy_pr 1 a v0.2.0 001_first feat/x
  deploy_pr 2 a v0.2.0 001_first ci/a-v0.2.0 waiting true
  deploy_pr 3 a v0.2.0 001_first ci/a-v0.2.0 other-label
  ALSO=k8s/apps/schwab/a/templates/evil.yaml deploy_pr 4 a v0.2.0 001_first
  ALSO=k8s/apps/schwab/b/values.yaml deploy_pr 5 a v0.2.0 001_first
  ALSO=.github/workflows/values.yaml deploy_pr 6 a v0.2.0 001_first
  deploy_pr 7 a v0.2.0 001_first ci/promote-0.2.0
  # In the chart's own folder, and one folder that is no chart's.
  ALSO=k8s/apps/schwab/a/notes.yaml deploy_pr 8 a v0.2.0 001_first
  ONLY=.github/workflows/values.yaml deploy_pr 9 a v0.2.0 -
  ONLY=- deploy_pr 10 a v0.2.0 -
  run
  check "no merge" merges_tried 0
  check "not a failure" rc_is 0
  check "says why: the branch" says "#1 is labelled waiting but is left alone: its branch feat/x"
  check "says why: another file" says "#4 is labelled waiting but is left alone: it changes more"
  check "says why: another chart" says "#5 is labelled waiting but is left alone: it changes more"
  check "says why: a file beside the two" says "#8 is labelled waiting but is left alone: it changes more"
  check "says why: outside k8s" says "#9 is labelled waiting but is left alone: it changes more"
  check "says why: no change" says "#10 is labelled waiting but is left alone: it changes more"
  check "a fork's is not looked at" silent_on "#2 "
}

# GitHub refuses for a while after main moves; then for good.
case_refused_twice() {
  new_case refused-twice
  deploy_pr 1 a v0.2.0 001_first
  GH_REFUSE=2 run
  check "exit 0" rc_is 0
  check "third try merged" state_is 1 merged
}

case_refused_always() {
  new_case refused-always
  deploy_pr 1 a v0.2.0 001_first
  deploy_pr 2 b v0.2.0 001_first
  MERGE_TRIES=3 GH_REFUSE=3 run
  check "exit 1" rc_is 1
  check "says so" says "#1 (ci/a-v0.2.0) has what it needs, but GitHub refused the merge"
  check "gives up on it after its tries, and merges the other" merges_tried 4
  check "the other merged" state_is 2 merged
}

case_pushed_meanwhile() {
  new_case pushed-meanwhile
  deploy_pr 1 a v0.2.0 001_first
  # The list still names the commit before the push: a real one, and mergeable.
  LISTED="$(git -C "$CASE/dev" rev-parse pr1)"
  git -C "$CASE/dev" commit -q --allow-empty -m "pushed after the list"
  git -C "$CASE/dev" push -q origin HEAD:refs/pull/1/head
  git fetch -q origin "$LISTED"
  run
  check "no merge of a commit that is no longer the head" merges_tried 0
  check "exit 0: a push is not a failure" rc_is 0
  check "says so" says "#1 was pushed to while this ran"
}

# A release replaces an older one that waits: both are labelled until it closes
# the older. Merging that one would leave the newer in conflict.
case_replaced_meanwhile() {
  new_case replaced-meanwhile
  deploy_pr 1 a v0.9.0 001_first
  deploy_pr 2 a v0.10.0 001_first
  deploy_pr 3 a-b v0.11.0 -
  # A dot is a letter here, not "any letter".
  deploy_pr 4 b v0.2.0 001_first ci/b.b-v0.2.0
  FROM=origin/main deploy_pr 5 b v0.3.0 009_never ci/b_b-v0.3.0
  run
  check "the older is left alone" state_is 1 open
  check "says why" says "#1 (ci/a-v0.9.0) is left alone: ci/a-v0.10.0 waits too"
  check "the newer is merged" tag_is a v0.10.0
  check "a longer name is another service" silent_on "ci/a-b-v0.11.0 waits too"
  check "so is a name with another sign" state_is 4 merged
}

# One that cannot be fetched does not keep the next one from its merge.
case_cannot_fetch_one() {
  new_case cannot-fetch-one
  deploy_pr 1 a v0.2.0 001_first
  deploy_pr 2 b v0.2.0 001_first
  git --git-dir="$CASE/origin.git" update-ref -d refs/pull/1/head
  run
  check "exit 1" rc_is 1
  check "says which" says "::error::#1 (ci/a-v0.2.0) could not be fetched"
  check "the other is merged" state_is 2 merged
}

case_github_is_down() {
  new_case github-is-down
  deploy_pr 1 a v0.2.0 001_first
  GH_LIST_FAILS=1 run
  check "a list that failed is not an empty list" test "$RC" -ne 0
}

"case_$1"
echo "$1: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
