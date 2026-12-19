#!/usr/bin/env bash
# Delete Sharadar data for good (storage design, section 11).
#
#   delete.sh scratch   the scratch database: the drill, and the clean-up after a rebuild
#   delete.sh all       every copy in the cluster: both databases, the pull files, their volumes
#
# `all` is for a breach of the licence (30 days) and cannot be undone. It asks
# for the word, and needs the ApplicationSet out of git first, or ArgoCD would
# make the database again. Prints what it removed, the bytes and the seconds.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/sharadar/lib.sh
. "$here/lib.sh"
start=$(date +%s)

case "${1:-}" in
  scratch) claims=(-l cnpg.io/cluster=sharadar-scratch) ;;
  all)
    claims=()
    [ -z "$(kc -n argocd get applicationset sharadar --ignore-not-found -o name)" ] \
      || die "ArgoCD still has ApplicationSet sharadar: merge a PR removing k8s/bootstrap/sharadar-appset.yaml, then run this again"
    [ -z "$(kc -n argocd get applications -o name | grep -E '/sharadar(-db|-jobs)?$' || true)" ] \
      || die "ArgoCD still has a Sharadar Application"
    read -r -p "This deletes every Sharadar copy in the cluster. Type DELETE SHARADAR to go on: " word
    [ "$word" = "DELETE SHARADAR" ] || die "not confirmed"
    ;;
  *) echo "usage: delete.sh scratch|all" >&2; exit 2 ;;
esac

# The volumes by name, before their claims go: "<pv> <longhorn volume>" a line.
volumes=$(kc get pv -o json | python3 -c '
import json, sys
ns, mode = sys.argv[1], sys.argv[2]
for pv in json.load(sys.stdin)["items"]:
    ref = pv["spec"].get("claimRef") or {}
    if ref.get("namespace") != ns or (mode == "scratch" and not ref["name"].startswith("sharadar-scratch-")):
        continue
    csi = pv["spec"].get("csi") or {}
    if csi.get("driver") != "driver.longhorn.io":
        sys.exit("a volume that is not Longhorn\x27s: " + pv["metadata"]["name"])
    print(pv["metadata"]["name"], csi["volumeHandle"])' "$NS" "$1")
if [ -z "$volumes" ]; then echo "no volumes found for $1"; fi

bytes=0
while read -r _pv handle <&3; do
  [ -n "$handle" ] || continue
  size=$(kc -n longhorn-system get volumes.longhorn.io "$handle" -o jsonpath='{.status.actualSize}')
  bytes=$((bytes + ${size:-0}))
done 3<<< "$volumes"

if [ "$1" = scratch ]; then
  kc -n "$NS" delete clusters.postgresql.cnpg.io sharadar-scratch --ignore-not-found --wait
  kc -n "$NS" delete job sharadar-scratch-migrate --ignore-not-found --wait
  for kind in externalsecrets.external-secrets.io configmaps secrets; do
    while read -r name <&3; do
      kc -n "$NS" delete "$name" --ignore-not-found --wait
    done 3< <(kc -n "$NS" get "$kind" -o name | grep '/sharadar-scratch-' || true)
  done
else
  kc -n "$NS" delete cronjobs,jobs --all --wait
  kc -n "$NS" delete clusters.postgresql.cnpg.io --all --wait
  kc -n "$NS" delete externalsecrets.external-secrets.io --all --wait
fi
kc -n "$NS" delete pvc "${claims[@]:---all}" --ignore-not-found --wait

while read -r pv handle <&3; do
  [ -n "$handle" ] || continue
  kc delete pv "$pv" --ignore-not-found --wait
  # The volume's snapshots go with it.
  kc -n longhorn-system delete volumes.longhorn.io "$handle" --ignore-not-found --wait
done 3<<< "$volumes"

left=0
while read -r pv handle <&3; do
  [ -n "$handle" ] || continue
  if [ -n "$(kc get pv "$pv" --ignore-not-found -o name)$(kc -n longhorn-system get volumes.longhorn.io "$handle" --ignore-not-found -o name)" ]; then
    echo "STILL THERE: $handle"; left=1
  fi
  if [ -n "$(kc -n longhorn-system get backupvolumes.longhorn.io -o json | grep -F "\"$handle\"" || true)" ]; then
    echo "A LONGHORN BACKUP EXISTS of $handle: delete its BackupVolume, and its copy off site"; left=1
  fi
done 3<<< "$volumes"
echo "deleted $(grep -c . <<< "$volumes" || true) volumes, $bytes bytes, in $(($(date +%s) - start)) seconds"
if [ "$1" = all ]; then
  echo "Still to do by hand: ~/sharadar-data on the operator's laptop; secret/sharadar in OpenBao;"
  echo "py-ranking-rig's \`rig delete-subscription sharadar <id>\` for derived data."
fi
exit "$left"
