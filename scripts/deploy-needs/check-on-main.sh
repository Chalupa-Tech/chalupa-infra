#!/usr/bin/env bash
# Would everything this commit's versions need be there if it merged now?
# Merges the commit onto the newest origin/main in a scratch worktree, and
# runs check.py on the result, next to main as it is: a problem main already
# has in another chart does not count. Changes no branch and pushes nothing.
#
# Usage: scripts/deploy-needs/check-on-main.sh <commit>, in a chalupa-infra checkout
#
# Exit status:
#   0   yes
#   10  no: a need is not met (check.py's own code)
#   20  the commit conflicts with main
#   any other   the question could not be answered
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
COMMIT="$1"

git fetch -q origin main
WORK="$(mktemp -d "${TMPDIR:-/tmp}/deploy-needs.XXXXXX")"
clean() {
  git worktree remove --force "$WORK/tree" >/dev/null 2>&1 || true
  git worktree remove --force "$WORK/main" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap clean EXIT
MAIN="$(git rev-parse origin/main)"
git worktree add -q --detach "$WORK/main" "$MAIN"
git worktree add -q --detach "$WORK/tree" "$MAIN"

# --no-commit still wants an identity on some git versions.
if ! OUT="$(git -C "$WORK/tree" -c user.name=deploy-needs -c user.email=deploy-needs@localhost \
    merge --no-ff --no-commit "$COMMIT" 2>&1)"; then
  echo "$OUT"
  if [[ -n "$(git -C "$WORK/tree" ls-files --unmerged)" ]]; then
    exit 20
  fi
  exit 1
fi

RC=0
python3 "$HERE/check.py" "$WORK/tree" "$WORK/main" || RC=$?
exit "$RC"
