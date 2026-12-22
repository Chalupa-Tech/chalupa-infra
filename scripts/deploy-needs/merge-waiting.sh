#!/usr/bin/env bash
# Merges the deploy pull requests that wait for something, once it is there.
# Runs after every push to main and every hour (.github/workflows/deploy-waiting.yml).
#
# One at a time, each checked against the newest main. A merge made with a
# workflow's own token starts no workflow, so after a merge this looks at all
# of them again, until a whole pass merges none.
#
# It touches only what the release run made: an open pull request into main,
# labelled `waiting`, from a branch ci/<service>-vX.Y.Z of this repository,
# that changes nothing but one chart's values.yaml and needs.yaml.
#
# Needs GH_TOKEN, and REPO (owner/name). Exits 1 when a pull request could
# not be judged or merged; one that still waits is not a failure.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
MERGE_TRIES="${MERGE_TRIES:-6}"
MERGE_PAUSE="${MERGE_PAUSE:-10}"
say() { echo "$*"; echo "- $*" >> "$SUMMARY"; }

# "Why this pull request is not one the release run made", or nothing.
not_ours() {
  local branch="$1" base files
  if [[ ! "$branch" =~ ^ci/[a-z0-9._-]+-v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "its branch $branch is not ci/<service>-vX.Y.Z"
    return
  fi
  base="$(git merge-base origin/main FETCH_HEAD)"
  files="$(git diff --name-only --no-renames "$base" FETCH_HEAD)"
  # No file at all is refused too: <<< gives grep one empty line.
  if grep -qvE '^k8s/.+/(values|needs)\.yaml$' <<< "$files" \
     || [[ "$(sed 's|/[^/]*$||' <<< "$files" | sort -u | wc -l)" -ne 1 ]]; then
    echo "it changes more than one chart's values.yaml and needs.yaml"
  fi
}

# GitHub works out whether a pull request can merge after main moves, and
# refuses until it has.
merge() {
  local number="$1" commit="$2" try
  for ((try = 1; try <= MERGE_TRIES; try++)); do
    if gh pr merge "$number" -R "$REPO" --squash --delete-branch --match-head-commit "$commit"; then
      return 0
    fi
    ((try == MERGE_TRIES)) || sleep "$MERGE_PAUSE"
  done
  return 1
}

DONE=" "    # merged, or given up on: not looked at again in this run
FAILED=0
while :; do
  MERGED=false
  PASS_FAILED=0
  WAITING=()
  git fetch -q origin main
  LIST="$(gh pr list -R "$REPO" --base main --state open --label waiting --limit 100 \
    --json number,headRefName,headRefOid,isCrossRepository \
    --jq 'map(select(.isCrossRepository | not)) | sort_by(.number) | .[] | [.number, .headRefName, .headRefOid] | @tsv')"
  while IFS=$'\t' read -r NUMBER BRANCH COMMIT; do
    [[ -n "$NUMBER" && "$DONE" != *" $NUMBER "* ]] || continue
    if ! git fetch -q origin "refs/pull/$NUMBER/head"; then
      echo "::error::#$NUMBER ($BRANCH) could not be fetched."
      PASS_FAILED=$((PASS_FAILED + 1))
      continue
    fi
    if [[ "$(git rev-parse FETCH_HEAD)" != "$COMMIT" ]]; then
      echo "::warning::#$NUMBER was pushed to while this ran; the next run tries it again."
      continue
    fi
    # A newer release of the service replaces it, and is about to close it.
    NEWEST="$(awk -F'\t' -v s="${BRANCH%-v*}-v" \
      'index($2, s) == 1 && substr($2, length(s) + 1) ~ /^[0-9.]+$/ { print $2 }' <<< "$LIST" | sort -V | tail -n 1)"
    if [[ -n "$NEWEST" && "$NEWEST" != "$BRANCH" ]]; then
      say "#$NUMBER ($BRANCH) is left alone: $NEWEST waits too."
      continue
    fi
    WHY="$(not_ours "$BRANCH")"
    if [[ -n "$WHY" ]]; then
      echo "::warning::#$NUMBER is labelled waiting but is left alone: $WHY."
      continue
    fi
    RC=0
    REPORT="$("$HERE/check-on-main.sh" "$COMMIT" 2>&1)" || RC=$?
    case "$RC" in
      0)
        DONE+="$NUMBER "
        if merge "$NUMBER" "$COMMIT"; then
          say "#$NUMBER ($BRANCH): merged, what it needs is on main."
          MERGED=true
          break
        fi
        echo "::error::#$NUMBER ($BRANCH) has what it needs, but GitHub refused the merge."
        FAILED=$((FAILED + 1))
        ;;
      10)
        WAITING+=("#$NUMBER ($BRANCH) still waits: $REPORT")
        ;;
      20)
        echo "::error::#$NUMBER ($BRANCH) conflicts with main. Close it, or rerun the deploy job of its release."
        PASS_FAILED=$((PASS_FAILED + 1))
        ;;
      *)
        echo "$REPORT"
        echo "::error::#$NUMBER ($BRANCH) could not be checked."
        PASS_FAILED=$((PASS_FAILED + 1))
        ;;
    esac
  done <<< "$LIST"
  [[ "$MERGED" == true ]] || break
done

for LINE in ${WAITING[@]+"${WAITING[@]}"}; do
  say "$LINE"
done
[[ $((FAILED + PASS_FAILED)) -eq 0 ]]
