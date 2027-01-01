#!/usr/bin/env bash
# Rehearses a change of the NATS server's version on three real members, and the
# way back (platform phase 180): main.go says what it checks.
#
# Usage: scripts/nats-upgrade-rehearsal/run.sh [<git ref to upgrade from> [worst|best|back|restart|restart-new]]
# The ref defaults to origin/main; the version to go to is the working tree's.
# worst (the default) and best are main.go's -leaders. `back` is best from
# the working tree to the ref's server on the working tree's chart, as the runbook
# takes the version back. With `restart` each member
# restarts on the version it has, and with `restart-new` on the one to go to: what
# a restart does by itself is not the upgrade's doing.
# Needs: docker, helm, go, python3 with PyYAML. Takes about five minutes.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
FROM=${1:-origin/main}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nats-rehearsal.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/charts/from" "$WORK/from" "$WORK/to"
git -C "$ROOT" archive "$FROM" k8s/platform/nats | tar -x -C "$WORK/charts/from"
cp -R "$ROOT/k8s/platform/nats" "$WORK/charts/to"
python3 "$ROOT/scripts/nats-upgrade-rehearsal/render.py" "$WORK/charts/from/k8s/platform/nats" "$WORK/from"
python3 "$ROOT/scripts/nats-upgrade-rehearsal/render.py" "$WORK/charts/to" "$WORK/to"

WHAT=${2:-worst}
LEADERS=worst
case "$WHAT" in
  worst | restart | restart-new) ;;
  best | back) LEADERS=best ;;
  *)
    echo "FAIL: $WHAT is not worst, best, back, restart or restart-new" >&2; exit 1
    ;;
esac
if [[ "$WHAT" == restart ]]; then
  rm -rf "$WORK/to" && cp -R "$WORK/from" "$WORK/to"
elif [[ "$WHAT" == restart-new ]]; then
  rm -rf "$WORK/from" && cp -R "$WORK/to" "$WORK/from"
elif cmp -s "$WORK/from/image" "$WORK/to/image"; then
  echo "SKIP: both run $(cat "$WORK/to/image"), so there is no upgrade to rehearse"
  exit 0
fi
if [[ "$WHAT" == back ]]; then
  OLD=$(cat "$WORK/from/image")
  rm -rf "$WORK/from" && mv "$WORK/to" "$WORK/from" && mkdir "$WORK/to"
  python3 "$ROOT/scripts/nats-upgrade-rehearsal/render.py" "$WORK/charts/to" "$WORK/to" "${OLD##*:}"
fi
for side in from to; do docker pull -q "$(cat "$WORK/$side/image")"; done
cd "$ROOT/scripts/nats-upgrade-rehearsal"
go build -o "$WORK/rehearsal" .
"$WORK/rehearsal" -work "$WORK" -streams streams.json -leaders "$LEADERS"
