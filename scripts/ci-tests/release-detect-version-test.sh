#!/usr/bin/env bash
# Tests the "Auto-promote and detect version" step of
# .github/workflows/release-reusable.yml against throwaway git repos.
#
# The step's shell is extracted from the workflow (so the test runs what
# CI runs) and executed with a stub `gh`, a local bare repo as `origin`,
# and temp files for GITHUB_OUTPUT / GITHUB_STEP_SUMMARY.
#
# Usage: scripts/ci-tests/release-detect-version-test.sh
# Needs: bash, git, python3 with PyYAML. Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WF="${WF:-$ROOT/.github/workflows/release-reusable.yml}"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/release-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

python3 - "$WF" > "$WORK/step.sh" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
steps = [s for s in wf["jobs"]["release"]["steps"] if s.get("id") == "detect_version"]
if len(steps) != 1:
    sys.exit("expected exactly one step with id detect_version")
print(steps[0]["run"])
PY

mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
case "$1 $2" in
  "pr list")
    if [[ "$*" == *"--head"* ]]; then
      # GH_OTHER_BASE_PR: an open PR for the head branch that targets another
      # base. Only a lookup that does not pass `--base main` can see it.
      if [[ -n "${GH_OTHER_BASE_PR:-}" && "$*" != *"--base main"* ]]; then
        echo "$GH_OTHER_BASE_PR"
      else
        echo "${GH_EXISTING_PR:-}"
      fi
    fi ;;
  "api repos/o/r")
    # GH_ALLOW_AUTO: the repository's allow_auto_merge; GH_API_FAIL: no answer.
    [[ -z "${GH_API_FAIL:-}" ]] || { echo "HTTP 502" >&2; exit 1; }
    echo "${GH_ALLOW_AUTO-true}" ;;
  "pr create") echo "https://github.com/o/r/pull/42" ;;
  "pr merge")
    # GH_AUTO_ERR: what `--auto` is refused with; a direct merge succeeds.
    if [[ "$*" == *"--auto"* && -n "${GH_AUTO_ERR:-}" ]]; then
      echo "$GH_AUTO_ERR" >&2; exit 1
    fi ;;
esac
exit 0
EOF
chmod +x "$WORK/bin/gh"

PASS=0
FAIL=0
CASE_DIR=""

# new_case <name>: fresh repo with v0.13.0 tagged and an empty [Unreleased].
new_case() {
  CASE_DIR="$WORK/$1"
  mkdir -p "$CASE_DIR"
  git init -q --bare "$CASE_DIR/origin.git"
  git init -q -b main "$CASE_DIR/repo"
  cd "$CASE_DIR/repo"
  git config user.email t@example.com
  git config user.name test
  git remote add origin "$CASE_DIR/origin.git"
  tools
  changelog "" "## [0.13.0] - 2026-05-18
- old"
  git add -A
  git commit -qm "release: v0.13.0"
  git tag -a v0.13.0 -m v0.13.0
}

# The changelog script where the workflow checks it out, left out of `git add -A`.
tools() {
  mkdir -p .ci-tools/scripts/ci
  cp "$ROOT/scripts/ci/changelog.py" .ci-tools/scripts/ci/
  echo .ci-tools >> .git/info/exclude
}

# changelog <unreleased body> <rest>
changelog() {
  printf '# Changelog\n\n## [Unreleased]\n%s\n\n%s\n' "$1" "$2" > CHANGELOG.md
}

commit() { git add -A; git commit -q --allow-empty -m "$1"; }

run_step() {
  : > "$CASE_DIR/out"; : > "$CASE_DIR/sum"; : > "$CASE_DIR/gh"
  set +e
  GITHUB_OUTPUT="$CASE_DIR/out" GITHUB_STEP_SUMMARY="$CASE_DIR/sum" \
    GH_LOG="$CASE_DIR/gh" REPO=o/r PATH="$WORK/bin:$PATH" \
    bash -e "$WORK/step.sh" > "$CASE_DIR/log" 2>&1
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
has() { grep -qF -- "$2" "$CASE_DIR/$1"; }
lacks() { ! grep -qF -- "$2" "$CASE_DIR/$1"; }
rc_is() { [[ "$RC" == "$1" ]]; }

# 1. Untyped squash subject with [Unreleased] entries: warn, no release.
new_case untyped
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "session 176: strategy-research phase-3b (#90)"
run_step
check "exit 0" rc_is 0
check "skip" has out "skip=true"
check "warning annotation" has log "::warning title=Unreleased changes not released::"
check "summary says why" has sum "None of the 1 commit(s) since v0.13.0"

# 2. feat commit: promote through a PR, never push main.
new_case feat
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
run_step
check "exit 0" rc_is 0
check "this run cuts nothing" has out "skip=true"
check "PR created" has gh "gh pr create -R o/r --title chore: promote Unreleased to v0.14.0"
check "auto-merge" has gh "--squash --auto --delete-branch"
check "branch pushed" bash -c "git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/heads/ci/promote-v0.14.0 >/dev/null"
check "main not pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/heads/main"
check "changelog promoted on branch" bash -c \
  "git --git-dir='$CASE_DIR/origin.git' show ci/promote-v0.14.0:CHANGELOG.md | grep -q '^## \[0.14.0\] - '"

# 3. Existing open promotion PR is reused, not duplicated.
new_case reuse
changelog "- fix" "## [0.13.0] - 2026-05-18"
commit "fix: thing (#92)"
GH_EXISTING_PR=https://github.com/o/r/pull/7 run_step
check "exit 0" rc_is 0
check "no second PR" lacks gh "gh pr create"
check "merges the existing PR" has gh "gh pr merge https://github.com/o/r/pull/7"

# 4. The squash-merged promotion commit releases its version.
new_case promoted
changelog "" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
commit "chore: promote Unreleased to v0.14.0 (#42)"
run_step
check "exit 0" rc_is 0
check "release" has out "skip=false"
check "version" has out "version=0.14.0"
check "no gh calls" lacks gh "gh pr"

# 5. Promotion subject without its changelog section fails loudly.
new_case promoted-missing
commit "chore: promote Unreleased to v0.14.0 (#42)"
run_step
check "exit 1" rc_is 1
check "error annotation" has log "::error::HEAD is 'chore: promote Unreleased to v0.14.0 (#42)'"

# 6. Tier 1 explicit version is unchanged.
new_case tier1
printf '# Changelog\n\n## [0.15.0] - 2026-11-16\n- x\n' > CHANGELOG.md
commit "release: v0.15.0"
run_step
check "exit 0" rc_is 0
check "release" has out "skip=false"
check "version" has out "version=0.15.0"

# 7. A merge after the promotion commit, before its tag: no double promotion.
new_case after-promotion
changelog "" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
commit "feat: thing (#91)"
commit "chore: promote Unreleased to v0.14.0 (#42)"
changelog "- later" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
commit "fix: later (#93)"
run_step
check "exit 0" rc_is 0
check "skip" has out "skip=true"
check "no PR" lacks gh "gh pr create"
check "says already promoted" has sum "v0.14.0 is promoted in CHANGELOG.md and waits for its tag"

# 7b. A stronger bump after a pending promotion: a feat after a promoted
# (untagged) fix must not open a second promotion for v0.14.0.
new_case stronger-after-promotion
changelog "" "## [0.13.1] - 2026-11-16
- fix

## [0.13.0] - 2026-05-18"
commit "fix: thing (#91)"
commit "chore: promote Unreleased to v0.13.1 (#42)"
changelog "- new" "## [0.13.1] - 2026-11-16
- fix

## [0.13.0] - 2026-05-18"
commit "feat: new (#94)"
run_step
check "exit 0" rc_is 0
check "skip" has out "skip=true"
check "no PR" lacks gh "gh pr create"
check "names the pending version" has sum "v0.13.1 is promoted in CHANGELOG.md and waits for its tag"

# 7c. No tags yet, CHANGELOG already has numbered sections, no promotion
# commit: the first Tier-2 release must still be promoted.
CASE_DIR="$WORK/tagless"; mkdir -p "$CASE_DIR"
git init -q --bare "$CASE_DIR/origin.git"
git init -q -b main "$CASE_DIR/repo"; cd "$CASE_DIR/repo"
git config user.email t@example.com; git config user.name test
git remote add origin "$CASE_DIR/origin.git"
tools
changelog "- new" "## [0.1.0] - 2026-01-01
- old"
commit "feat: first (#1)"
run_step
check "exit 0" rc_is 0
check "promotion PR opened" has gh "gh pr create"
check "no deferral" lacks sum "waits for its tag"

# 8. No commits since the tag, and the tagged version sits under an empty
# [Unreleased]: HEAD is the tagged commit, so this is a rerun of the run that
# tagged it. Hand the version on; 'Check if Tag Exists' resumes it if it has
# no GitHub release and otherwise releases nothing.
new_case nothing
run_step
check "exit 0" rc_is 0
check "hands on the tagged version" has out "version=0.13.0"
check "not skipped here" has out "skip=false"

# 8b. No commits since the tag, with entries under [Unreleased]: notice only.
new_case nothing-with-entries
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
git add -A; git commit -q --amend --no-edit; git tag -f -a v0.13.0 -m v0.13.0 >/dev/null
run_step
check "exit 0" rc_is 0
check "skip" has out "skip=true"
check "notice" has log "No commits since v0.13.0."

# 9. Empty [Unreleased] above an untagged version, untyped subject.
new_case orphan-untyped
changelog "" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
commit "release: v0.14.0 — thing (#17)"
run_step
check "exit 0" rc_is 0
check "release" has out "skip=false"
check "version" has out "version=0.14.0"
check "summary says header was empty" has sum "empty"

# 9b. Same changelog, feat subject (go-market-store #19): no promotion PR.
new_case orphan-feat
changelog "" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
commit "feat: thing (0.14.0) (#19)"
run_step
check "exit 0" rc_is 0
check "release" has out "skip=false"
check "version" has out "version=0.14.0"
check "no PR" lacks gh "gh pr create"

# 9c. Empty [Unreleased] above a TAGGED version stays "no release"
# (go-schwab-auth today), even with a later commit.
new_case empty-above-tagged
commit "docs: later (#5)"
run_step
check "exit 0" rc_is 0
check "skip" has out "skip=true"
check "no PR" lacks gh "gh pr create"

# 9d. A commit without a changelog entry lands after a promotion commit,
# before its tag: the promoted version is released from the newer HEAD.
new_case unstick
changelog "" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
commit "chore: promote Unreleased to v0.14.0 (#42)"
commit "docs: later (#95)"
run_step
check "exit 0" rc_is 0
check "release" has out "skip=false"
check "version" has out "version=0.14.0"
check "no PR" lacks gh "gh pr create"

# 9e. A branch named like the version does not count as its tag.
new_case branch-not-tag
changelog "" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
git branch v0.14.0
commit "release: v0.14.0 — thing (#17)"
run_step
check "release despite same-named branch" has out "version=0.14.0"

# 10. Promotion PR already clean: --auto refused, merge directly.
CLEAN_ERR="GraphQL: Pull request Pull request is in clean status (enablePullRequestAutoMerge)"
new_case promote-clean
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
GH_AUTO_ERR="$CLEAN_ERR" run_step
check "exit 0" rc_is 0
check "direct merge" has gh "gh pr merge https://github.com/o/r/pull/42 -R o/r --squash --delete-branch"

# 11. Promotion PR: any other --auto refusal fails the step.
new_case promote-other-err
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
GH_AUTO_ERR="GraphQL: Resource not accessible by personal access token (enablePullRequestAutoMerge)" run_step
check "exit 1" rc_is 1
check "error shown" has log "Resource not accessible by personal access token"
check "no direct merge" lacks gh "--squash --delete-branch"
check "only the --auto attempt" bash -c "[[ \$(grep -c 'gh pr merge' '$CASE_DIR/gh') == 1 ]]"

# 11b. Auto-merge is off in the repo: the PR waits for /release. The stub's
# `gh pr merge` would succeed, as the real one does for a mergeable PR, so the
# step must not call it. A setting that cannot be read (null) merges nothing.
for pair in "false:notice:Auto-merge is off in this repository" \
  "null:warning:The auto-merge setting of this repository could not be read"; do
  IFS=: read -r setting level why <<< "$pair"
  new_case "promote-auto-$setting"
  changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
  commit "feat(book): thing (#91)"
  GH_ALLOW_AUTO="$setting" run_step
  check "exit 0" rc_is 0
  check "this run cuts nothing" has out "skip=true"
  check "reads the setting" has gh "gh api repos/o/r --jq .allow_auto_merge"
  check "no merge attempt" lacks gh "gh pr merge"
  check "annotation names the PR" has log "::$level title=Promotion PR waits for a merge::$why. Merge https://github.com/o/r/pull/42 with /release."
  check "summary says it waits" has sum "$why, so the PR waits for \`/release\`."
  check "summary names the PR" has sum "https://github.com/o/r/pull/42"
done

# 11c. The setting's request fails: the step fails and merges nothing.
new_case promote-setting-error
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
GH_API_FAIL=1 run_step
check "exit 1" rc_is 1
check "no merge attempt" lacks gh "gh pr merge"
check "no PR opened" lacks gh "gh pr create"
check "no branch pushed" bash -c "! git --git-dir='$CASE_DIR/origin.git' rev-parse -q --verify refs/heads/ci/promote-v0.14.0 >/dev/null"

# 12. Promotion lookup: an open PR from the promotion branch that targets
# another base is not reused or merged; a PR into main is created instead.
new_case promote-other-base
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
GH_OTHER_BASE_PR=https://github.com/o/r/pull/9 run_step
check "exit 0" rc_is 0
check "looks for the branch's open PR into main only" has gh "gh pr list -R o/r --head ci/promote-v0.14.0 --base main --state open"
check "creates its own PR" has gh "gh pr create -R o/r --title chore: promote Unreleased to v0.14.0"
check "never merges the other-base PR" lacks gh "gh pr merge https://github.com/o/r/pull/9"
check "merges the PR into main" has gh "gh pr merge https://github.com/o/r/pull/42 -R o/r --squash --auto --delete-branch"

# No tag at all: Tier 2 numbers from 0.0.0 over the whole history.
new_case no-tags
git tag -d v0.13.0 >/dev/null
changelog "### Added
- thing" ""
commit "feat: first (#1)"
run_step
check "exit 0" rc_is 0
check "says there is no prior tag" has log "No prior tags. Scanning full history."
check "promotes to v0.1.0" has gh "--title chore: promote Unreleased to v0.1.0"

# git describe failing for another reason is not "no tag" (review class E1):
# the step stops instead of numbering the release from 0.0.0.
new_case describe-fails
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
mkdir -p "$CASE_DIR/bin"
cat > "$CASE_DIR/bin/git" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == describe ]]; then
  echo "fatal: detected dubious ownership in repository at '\$PWD'" >&2
  exit 128
fi
exec $(command -v git) "\$@"
EOF
chmod +x "$CASE_DIR/bin/git"
PATH="$CASE_DIR/bin:$PATH" run_step
check "exit 1" rc_is 1
check "says the last release is not known" has log "::error::No release tag is reachable from HEAD, yet the repository has some (v0.13.0 )"
check "no PR from 0.0.0" lacks gh "gh pr create"

# git's own "no tag" answer is not enough when the tags cannot be listed
# (a broken tag object): only an empty, successful listing means no tag.
new_case tags-unlistable
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
mkdir -p "$CASE_DIR/bin"
cat > "$CASE_DIR/bin/git" <<EOF
#!/usr/bin/env bash
case "\$1" in
  describe) echo "fatal: No tags can describe HEAD." >&2; exit 128 ;;
  tag) echo "error: bad tag object" >&2; exit 128 ;;
esac
exec $(command -v git) "\$@"
EOF
chmod +x "$CASE_DIR/bin/git"
PATH="$CASE_DIR/bin:$PATH" run_step
check "exit 1" rc_is 1
check "no PR from 0.0.0" lacks gh "gh pr create"

# A tag ref git cannot read, with real git: describe and `tag --merged` skip
# it without a word and exit as if there were no tag; `tag -l` lists it.
new_case broken-tag-ref
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
git tag -d v0.13.0 >/dev/null
echo 1234567890123456789012345678901234567890 > .git/refs/tags/v0.13.0
run_step
check "exit 1" rc_is 1
check "names the tag that does not resolve" has log "::error::Release tag v0.13.0 does not resolve to a commit"
check "no PR from 0.0.0" lacks gh "gh pr create"

# Tags that HEAD cannot reach are not "no prior tag" either.
new_case tag-unreachable
git checkout -q --orphan other
git rm -rq --cached . >/dev/null
changelog "### Added
- thing" ""
commit "feat: on a branch the tag is not on (#2)"
run_step
check "exit 1" rc_is 1
check "no PR from 0.0.0" lacks gh "gh pr create"

# Only vX.Y.Z tags are releases (review class R13). A prerelease tag nearer
# than the last release is not the base: a feat after v0.13.0 is v0.14.0.
new_case prerelease-nearer
commit "fix: something (#92)"
git tag -a v0.14.0-rc.1 -m rc
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#93)"
run_step
check "exit 0" rc_is 0
check "base is the last release, not the prerelease" has log "Last tag: v0.13.0"
check "promotes v0.14.0" has gh "--title chore: promote Unreleased to v0.14.0"

# The stray tags some repositories carry ('v', 'vUnreleased') are not the base.
new_case stray-tags
commit "fix: something (#92)"
git tag v
git tag vUnreleased
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#93)"
run_step
check "exit 0" rc_is 0
check "base is v0.13.0" has log "Last tag: v0.13.0"
check "promotes v0.14.0" has gh "--title chore: promote Unreleased to v0.14.0"

# A prerelease tag on a branch is no reason to refuse a first release.
new_case prerelease-only
git tag -d v0.13.0 >/dev/null
git checkout -q -b rc-branch
commit "feat: candidate (#1)"
git tag -a v0.1.0-rc.1 -m rc
git checkout -q main
changelog "### Added
- thing" ""
commit "feat: first (#2)"
run_step
check "exit 0" rc_is 0
check "first release from 0.0.0" has log "No prior tags. Scanning full history."
check "promotes v0.1.0" has gh "--title chore: promote Unreleased to v0.1.0"

# A readable older release cannot hide a newer one git cannot read (review
# class R8): every release tag must resolve before any is the base.
new_case newer-tag-unreadable
changelog "### Added
- thing" "## [0.13.0] - 2026-05-18"
commit "feat(book): thing (#91)"
echo 1234567890123456789012345678901234567890 > .git/refs/tags/v0.14.0
run_step
check "exit 1" rc_is 1
check "names the tag that does not resolve" has log "::error::Release tag v0.14.0 does not resolve to a commit"
check "no PR from the older tag" lacks gh "gh pr create"

# --- Entries that are files (platform phase 174) ------------------------------

entry() { mkdir -p changes; printf '%s\n' "$2" > "changes/$1.md"; }
promoted() { git --git-dir="$CASE_DIR/origin.git" show "ci/promote-v$1:CHANGELOG.md"; }
today=$(date -u +%Y-%m-%d)
same() { diff "$CASE_DIR/want" "$CASE_DIR/got"; }

# F1. Two branches cut from the same main, each with an entry, merge one after
# the other with no conflict; the promotion holds both and deletes the files.
new_case files-two-branches
git switch -qc one; entry one "### Added

- one"; commit "one"
git switch -q main; git switch -qc two; entry two "### Fixed

- two"; commit "two"
git switch -q main
for b in one two; do
  check "$b merges" git merge -q --squash "$b"
  commit "feat: $b"
done
run_step
check "exit 0" rc_is 0
check "this run tags nothing" has out "skip=true"
promoted 0.14.0 > "$CASE_DIR/got"
cat > "$CASE_DIR/want" <<EOF2
# Changelog

## [Unreleased]

## [0.14.0] - $today

### Added

- one

### Fixed

- two

## [0.13.0] - 2026-05-18
- old
EOF2
check "the changelog is what lines under [Unreleased] would have given" same
check "the files are gone" bash -c "! git --git-dir='$CASE_DIR/origin.git' cat-file -e ci/promote-v0.14.0:changes 2>/dev/null"
check "nothing else changed" bash -c "[[ \$(git diff --name-only HEAD~1 | sort | tr '\n' ' ') == 'CHANGELOG.md changes/one.md changes/two.md ' ]]"

# F2. The promotion merged: its version is tagged.
git switch -q main; git merge -q --squash ci/promote-v0.14.0 >/dev/null
commit "chore: promote Unreleased to v0.14.0 (#42)"
run_step
check "exit 0" rc_is 0
check "releases it" has out "version=0.14.0"

# F3. An entry merged after the promotion was made and before it merged: no
# tag, since the notes do not have it. Moving it under the version releases.
new_case files-left-behind
entry late "### Added

- late"
changelog "" "## [0.14.0] - 2026-11-16
- thing

## [0.13.0] - 2026-05-18"
commit "chore: promote Unreleased to v0.14.0 (#42)"
run_step
check "exit 1" rc_is 1
check "hands on no version" lacks out "version="
check "names the entry" has log "changes/late.md"
commit "docs: later"
run_step
check "the next push stops too" rc_is 1
check "hands on no version" lacks out "version="
git rm -qr changes
changelog "" "## [0.14.0] - 2026-11-16
- thing

### Added

- late

## [0.13.0] - 2026-05-18"
commit "docs: move the entry under 0.14.0"
run_step
check "released once it is moved" has out "version=0.14.0"

# F4. The same for a version cut by hand.
new_case files-explicit-version
entry late "### Added

- late"
printf '# Changelog\n\n## [0.15.0] - 2026-11-16\n- x\n' > CHANGELOG.md
commit "release: v0.15.0"
run_step
check "exit 1" rc_is 1
check "hands on no version" lacks out "version="

# F5. Both forms at once: the lines under [Unreleased] first.
new_case files-both-forms
entry new "### Fixed

- new form"
changelog "- old form" "## [0.13.0] - 2026-05-18
- old"
commit "fix: both"
run_step
check "exit 0" rc_is 0
promoted 0.13.1 | sed -n '3,12p' > "$CASE_DIR/got"
cat > "$CASE_DIR/want" <<EOF2
## [Unreleased]

## [0.13.1] - $today

- old form

### Fixed

- new form

EOF2
check "holds both" same

# F6. Anything in changes/ that is no plain entry stops the release.
bad_entry() {
  new_case "files-bad-$1"
  entry good "### Added

- good"
  eval "$2"
  commit "feat: thing"
  run_step
  check "exit 1" rc_is 1
  check "hands on no version" lacks out "version="
  check "opens no promotion" lacks gh "pr create"
  check "says which file" has log "$3"
}
bad_entry not-text 'printf "### Added\n\n- \xff\n" > changes/bad.md' "changes/bad.md is not UTF-8"
bad_entry link 'ln -s good.md changes/bad.md' "changes/bad.md"
bad_entry folder 'mkdir changes/bad; echo x > changes/bad/x.md' "changes/bad"
bad_entry empty ': > changes/bad.md' "changes/bad.md is empty"
bad_entry name 'echo x > changes/bad.txt' "changes/bad.txt"

# F7. Entries wait, and nothing since the tag cuts a release: a warning.
new_case files-untyped
entry one "### Added

- one"
commit "chore: thing"
run_step
check "exit 0" rc_is 0
check "warns" has log "0 line(s) under [Unreleased] and 1 file(s) in changes/"

# F8. The last release left no [Unreleased] heading: the next one adds it.
new_case files-no-heading
printf '# Changelog\n\n## [0.13.0] - 2026-05-18\n- old\n' > CHANGELOG.md
entry one "### Added

- one"
commit "feat: thing"
run_step
check "exit 0" rc_is 0
promoted 0.14.0 | grep '^#' > "$CASE_DIR/got"
cat > "$CASE_DIR/want" <<EOF2
# Changelog
## [Unreleased]
## [0.14.0] - $today
### Added
## [0.13.0] - 2026-05-18
EOF2
check "promotes" same

echo "release-detect-version: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
