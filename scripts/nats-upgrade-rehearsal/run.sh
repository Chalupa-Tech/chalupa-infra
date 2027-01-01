#!/usr/bin/env bash
# Rehearses a change of the NATS server's version on three real members, and the
# way back (platform phase 180): main.go says what it checks.
#
# Usage: scripts/nats-upgrade-rehearsal/run.sh [<git ref to upgrade from> [restart]]
# The ref defaults to origin/main; the version to go to is the working tree's.
# With `restart` each member restarts on the version it has: what a restart does
# by itself is not the upgrade's doing.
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

if [[ "${2:-}" == restart ]]; then
  rm -rf "$WORK/to" && cp -R "$WORK/from" "$WORK/to"
elif cmp -s "$WORK/from/image" "$WORK/to/image"; then
  echo "SKIP: both run $(cat "$WORK/to/image"), so there is no upgrade to rehearse"
  exit 0
fi
for side in from to; do docker pull -q "$(cat "$WORK/$side/image")"; done
cd "$ROOT/scripts/nats-upgrade-rehearsal"
go build -o "$WORK/rehearsal" .
"$WORK/rehearsal" -work "$WORK" -streams streams.json
