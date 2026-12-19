#!/usr/bin/env bash
# Move the Sharadar pull files from schwab-ddowell to namespace sharadar by
# pointing their volume at the new claim (data-estate phase 3f). No byte is
# copied and the old claim's volume is the new claim's, so there is no second
# copy to clean up. Run once, after
#   - the claim in schwab-ddowell was grown to 50Gi (the volume must be as big
#     as the new claim asks), and
#   - the PR that takes the sharadar element out of user-apps-appset.yaml and
#     adds sharadar-jobs to sharadar-appset.yaml merged: the new claim is then
#     Pending on this volume.
# Afterwards run the check-p1, check-x1 and check-p2 Jobs: each reads every file
# against its manifest.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/sharadar/lib.sh
. "$here/lib.sh"
OLD=schwab-ddowell
CLAIM=sharadar-data
PV=pvc-a375ebd7-b9b2-4885-9584-4194ff17ed91

field() { kc get pv "$PV" -o "jsonpath={$1}"; }
bound() { [ "$(kc -n "$NS" get pvc "$CLAIM" -o jsonpath='{.status.phase} {.spec.volumeName}')" = "Bound $PV" ]; }

if bound; then echo "already moved"; exit 0; fi
[ "$(field .spec.persistentVolumeReclaimPolicy)" = Retain ] || die "the volume is not Retain: deleting its claim would delete the pulls"
[ "$(field .spec.capacity.storage)" = 50Gi ] || die "the volume is $(field .spec.capacity.storage), the new claim asks 50Gi"
[ -z "$(kc -n argocd get application "$OLD-sharadar" --ignore-not-found -o name)" ] || die "ArgoCD still has $OLD-sharadar: it would make the old claim again"
[ "$(kc -n "$NS" get pvc "$CLAIM" -o jsonpath='{.spec.volumeName}')" = "$PV" ] || die "$NS/$CLAIM does not name this volume"
users=$(kc -n "$OLD" get pods -o json | python3 -c '
import json, sys
for p in json.load(sys.stdin)["items"]:
    if p["status"].get("phase") in ("Pending", "Running", "Unknown") and any(
            (v.get("persistentVolumeClaim") or {}).get("claimName") == sys.argv[1] for v in p["spec"].get("volumes", [])):
        print(p["metadata"]["name"])' "$CLAIM")
[ -z "$users" ] || die "pods still use the claim: $users"

# p2 has no other copy: a snapshot first, on the volume itself.
kc apply -f - <<SNAP
apiVersion: longhorn.io/v1beta2
kind: Snapshot
metadata: {name: before-sharadar-move, namespace: longhorn-system}
spec: {volume: $PV, createSnapshot: true}
SNAP
snapped() { [ "$(kc -n longhorn-system get snapshots.longhorn.io before-sharadar-move -o jsonpath='{.status.readyToUse}')" = true ]; }
# A detached volume takes no snapshot: the replicas (two, Retain) are then the cover.
if [ "$(kc -n longhorn-system get volumes.longhorn.io "$PV" -o jsonpath='{.status.state}')" = attached ]; then
  wait_for 120 "the snapshot" snapped
else
  echo "the volume is detached: the snapshot is taken when it next attaches"
fi

if [ "$(field .spec.claimRef.namespace)" = "$OLD" ]; then
  kc -n "$OLD" delete pvc "$CLAIM" --ignore-not-found --wait --timeout=120s
fi
kc patch pv "$PV" --type json -p "[{\"op\":\"replace\",\"path\":\"/spec/claimRef\",\"value\":{\"namespace\":\"$NS\",\"name\":\"$CLAIM\"}}]"
wait_for 120 "$NS/$CLAIM to bind" bound

# What ArgoCD left of the old chart.
kc -n "$OLD" delete cronjobs sharadar-receive sharadar-digest-baselines sharadar-day4 --ignore-not-found
kc -n "$OLD" delete externalsecrets.external-secrets.io sharadar-api --ignore-not-found
kc -n "$OLD" delete secret sharadar-api --ignore-not-found
kc -n "$OLD" delete serviceaccount sharadar --ignore-not-found
echo "moved: $NS/$CLAIM holds $PV; nothing is left in $OLD"
