#!/usr/bin/env bash
# Puts one observability store on a new, smaller Longhorn volume, since Longhorn
# cannot shrink one (platform phase 191). The new size is the one in git, so
# merge it first and let ArgoCD read it. Run for one store at a time.
#
#   logs, grafana  the files are copied to the new volume and compared by hash
#                  first. The old volume is kept, and the last line printed is
#                  the command that deletes it. Log lines written while the
#                  store is down (a few minutes) are lost: Vector drops them.
#   traces         starts EMPTY: the StatefulSet and its claim are deleted, and
#                  ArgoCD makes both again. The old volume goes with its claim;
#                  its nightly backups in MinIO stay.
#
# The app's auto-sync is paused meanwhile. If a step fails, it is resumed and the
# store comes back on the claim it has, except between the old claim and the new
# one: there ArgoCD would make an empty one, so the script leaves the pause on
# and prints the commands that finish.
#
# Usage, from an up-to-date checkout:
#   [KUBECTL="sudo -u <admin> kubectl --kubeconfig=<file>"] \
#     scripts/longhorn/shrink-store.sh logs|traces|grafana
set -euo pipefail

read -ra KUBECTL_CMD <<<"${KUBECTL:-kubectl}"
TICK="${TICK:-5}"
TRIES="${TRIES:-120}"
ns=observability
root="$(cd "$(dirname "$0")/../.." && pwd)"
case "${1:-}" in
  logs)    app=victoria-logs   claim=server-volume-victoria-logs-victoria-logs-single-server-0 owner=statefulset/victoria-logs-victoria-logs-single-server pods=app.kubernetes.io/name=victoria-logs-single group=backup-7d size=3Gi
           probe='test -d partitions' as='runAsUser: 1000, fsGroup: 2000' ;;
  traces)  app=victoria-traces claim=server-volume-victoria-traces-vt-single-server-0 owner=statefulset/victoria-traces-vt-single-server pods=app.kubernetes.io/name=vt-single group=backup-7d size=3Gi probe='' as='' ;;
  grafana) app=observability   claim=observability-grafana owner=deployment/observability-grafana pods=app.kubernetes.io/name=grafana group=backup-14d size=2Gi
           probe='test -s grafana.db' as='runAsUser: 472, runAsGroup: 472, fsGroup: 472' ;;
  *) echo "usage: $0 logs|traces|grafana" >&2; exit 2 ;;
esac
store="$1"
k() { "${KUBECTL_CMD[@]}" "$@"; }
kn() { k -n "$ns" "$@"; }
refuse() { echo "REFUSED, nothing changed: $*" >&2; exit 1; }
say() { echo "== $*"; }
# wait_for <what> <command...>: until the command succeeds.
wait_for() {
  local what="$1"; shift
  for _ in $(seq "$TRIES"); do if "$@" >/dev/null 2>&1; then return 0; fi; sleep "$TICK"; done
  echo "gave up waiting for: $what" >&2; return 1
}
# An error reading is not "gone".
gone() { local out; out="$(k "$@" --ignore-not-found -o name)" && [[ -z "$out" ]]; }
claim_is() { [[ "$(kn get pvc "$claim" -o jsonpath='{.status.phase} {.status.capacity.storage}')" == "Bound $size" ]]; }
volume_healthy() {
  local v; v="$(kn get pvc "$claim" -o jsonpath='{.spec.volumeName}')"
  [[ -n "$v" && "$(k -n longhorn-system get volumes.longhorn.io "$v" -o jsonpath='{.status.state} {.status.robustness}')" == "attached healthy" ]]
}

# --- before anything changes -------------------------------------------------
old="$(kn get pvc "$claim" -o jsonpath='{.spec.volumeName} {.spec.resources.requests.storage} {.status.phase}')" || refuse "cannot read the claim $claim"
read -r old_pv old_size phase <<<"$old"
[[ "$phase" == Bound ]] || refuse "the claim $claim is $phase"
[[ "$old_size" != "$size" ]] || refuse "$claim is $size already"
volume_healthy || refuse "the volume of $claim is not attached and healthy"
bad="$(k -n longhorn-system get volumes.longhorn.io -o jsonpath='{range .items[*]}{.status.state}{" "}{.status.robustness}{" "}{.metadata.name}{"\n"}{end}')" || refuse "cannot read Longhorn's volumes"
[[ -n "$bad" ]] || refuse "Longhorn lists no volumes"
if bad="$(grep -E ' (degraded|faulted) ' <<<"$bad")"; then refuse "a volume is not healthy: $bad"; fi

last="$(k -n longhorn-system get volumes.longhorn.io "$old_pv" -o jsonpath='{.status.lastBackupAt}')" || refuse "cannot read the last backup"
python3 -I -c '
import datetime, sys
at = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
sys.exit(datetime.datetime.now(datetime.timezone.utc) - at > datetime.timedelta(hours=30))' "$last" 2>/dev/null \
  || refuse "no backup of $claim in the last 30 hours (last: ${last:-none})"

app_state="$(k -n argocd get application "$app" -o jsonpath='{.status.sync.revision} operation={.operation} phase={.status.operationState.phase} enabled={.spec.syncPolicy.automated.enabled}')" || refuse "cannot read the app $app"
rev="${app_state%% *}"
[[ "$app_state" != *"enabled=false"* ]] || refuse "$app is paused already; somebody is working on it"
[[ "$app_state" == *" operation= "* && "$app_state" != *"phase=Running"* ]] || refuse "$app is syncing; try again in a minute"
in_git="$(git -C "$root" show "$rev:k8s/platform/$app/values.yaml" 2>/dev/null)" || refuse "this checkout does not have the commit ArgoCD is at ($rev): git fetch"
grep -qE "^ +size: $size\$" <<<"$in_git" || refuse "ArgoCD is at $rev, which does not have size: $size for $app yet"

if [[ -n "$probe" ]]; then what="its files are copied, and the old volume $old_pv is kept"; else what="it starts EMPTY, and the old volume $old_pv is DELETED (last backup $last)"; fi
echo "$claim goes from $old_size to $size: $what."
read -r -p "Type $store to go on: " answer || true
[[ "${answer:-}" == "$store" ]] || refuse "not confirmed"

# --- pause, and always resume unless it would make an empty claim ------------
paused="" between=""
resume() {
  k -n argocd patch application "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":{"enabled":true}}}}'
  k -n argocd annotate application "$app" argocd.argoproj.io/refresh=normal --overwrite
  paused=""
}
finish() {
  local code=$?
  if [[ -n "$between" ]]; then
    echo "STOPPED between the two claims; $app stays paused so that no empty claim is made. Both volumes still exist." >&2
    echo "$between" >&2
  elif [[ -n "$paused" ]]; then
    echo "STOPPED: resuming $app; the store comes back on the claim it has" >&2
    if [[ -n "$probe" ]]; then kn delete job "$store-shrink" --ignore-not-found || true; fi
    if [[ "$store" == grafana ]]; then kn scale "$owner" --replicas=1 || true; fi
    resume || echo "resume FAILED: see docs/runbooks/argocd-pause-app.md" >&2
  fi
  exit "$code"
}
trap finish EXIT
say "pausing $app"
paused=1
k -n argocd patch application "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":{"enabled":false}}}}'
k -n argocd annotate application "$app" argocd.argoproj.io/refresh=normal --overwrite
pods_gone() { local out; out="$(kn get pods -l "$pods" -o name)" && [[ -z "$out" ]]; }
[[ -n "$(kn get pods -l "$pods" -o name)" ]] || { echo "no pod has the label $pods" >&2; exit 1; }
idle() { [[ "$(k -n argocd get application "$app" -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/refresh}|{.operation}|{.status.operationState.phase}|{.spec.syncPolicy.automated.enabled}')" =~ ^\|\|(Succeeded|Failed|Error)?\|false$ ]]; }
wait_for "$app to be paused and idle" idle

say "stopping the store"
if [[ "$store" == grafana ]]; then kn scale "$owner" --replicas=0; else kn delete "$owner"; fi
wait_for "the store's pod to go" pods_gone

if [[ -z "$probe" ]]; then
  say "deleting the old claim, and its volume with it"
  kn delete pvc "$claim"
  wait_for "the old volume to go" gone get pv "$old_pv"
else
  tmp="$store-shrink"
  gone -n "$ns" get pvc "$tmp" || { echo "a claim $tmp is left from an earlier run: look at it, then delete it" >&2; exit 1; }
  class="$(kn get pvc "$claim" -o jsonpath='{.spec.storageClassName}')"
  # Any image with a shell and sha256sum; this one is on the nodes already.
  image="$(kn get deployment/observability-grafana -o jsonpath='{.spec.template.spec.containers[?(@.name=="grafana")].image}')"
  [[ -n "$class" && -n "$image" ]]
  say "copying the files"
  kn delete job "$tmp" --ignore-not-found
  kn create -f - <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $tmp}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: $class
  resources: {requests: {storage: $size}}
---
apiVersion: batch/v1
kind: Job
metadata: {name: $tmp}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      nodeSelector: {topology.kubernetes.io/zone: site-dpi, compute-class: pi5}
      securityContext: {runAsNonRoot: true, $as}
      containers:
        - name: copy
          image: $image
          command: [/bin/sh, -ec]
          args:
            - |
              list() {
                cd "\$1"
                find . -path ./lost+found -prune -o -print | sort
                find . -path ./lost+found -prune -o -type f -exec sha256sum {} + | sort -k2
              }
              cd /old
              $probe
              for f in * .[!.]*; do
                if [ "\$f" = lost+found ] || [ ! -e "\$f" ]; then continue; fi
                cp -a "\$f" /new/
              done
              list /old >/tmp/old; list /new >/tmp/new
              cmp /tmp/old /tmp/new
              echo "copied and compared: \$(grep -c "^[0-9a-f]\{64\} " /tmp/old) files"
          resources: {requests: {cpu: 100m, memory: 64Mi}, limits: {memory: 256Mi}}
          volumeMounts:
            - {name: old, mountPath: /old, readOnly: true}
            - {name: new, mountPath: /new}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: old, persistentVolumeClaim: {claimName: $claim}}
        - {name: new, persistentVolumeClaim: {claimName: $tmp}}
        - {name: tmp, emptyDir: {}}
YAML
  job_over() { [[ -n "$(kn get job "$tmp" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')" ]]; }
  wait_for "the copy to end" job_over
  kn logs "job/$tmp" --tail=20 || true
  if [[ "$(kn get job "$tmp" -o jsonpath='{.status.succeeded}')" != 1 ]]; then
    echo "the copy FAILED; the store goes back to its old volume. Then delete the claim $tmp." >&2
    exit 1
  fi
  new_pv="$(kn get pvc "$tmp" -o jsonpath='{.spec.volumeName}')"
  [[ -n "$new_pv" && "$new_pv" != "$old_pv" ]]
  # The class of the logs deletes a volume with its claim: keep both volumes.
  for pv in "$old_pv" "$new_pv"; do
    k patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
    [[ "$(k get pv "$pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}')" == Retain ]]
  done
  manifest="$(mktemp "${TMPDIR:-/tmp}/$store-claim.XXXXXX")"
  kn get pvc "$claim" -o json | python3 -I -c '
import json, sys
old, pv, size = json.load(sys.stdin), sys.argv[1], sys.argv[2]
m = old["metadata"]
keep = {a: v for a, v in m.get("annotations", {}).items() if a.startswith("argocd.argoproj.io/")}
json.dump({"apiVersion": "v1", "kind": "PersistentVolumeClaim",
  "metadata": {"name": m["name"], "namespace": m["namespace"], "labels": m["labels"], "annotations": keep},
  "spec": {"accessModes": ["ReadWriteOnce"], "storageClassName": old["spec"]["storageClassName"], "volumeName": pv,
           "resources": {"requests": {"storage": size}}}}, sys.stdout)' "$new_pv" "$size" >"$manifest"
  chmod 644 "$manifest"
  # Bound to this claim's name beforehand, so that no other claim can take it.
  ref="{\"spec\":{\"claimRef\":{\"apiVersion\":\"v1\",\"kind\":\"PersistentVolumeClaim\",\"namespace\":\"$ns\",\"name\":\"$claim\",\"uid\":null,\"resourceVersion\":null}}}"
  say "swapping the claims"
  kn delete job "$tmp"
  kn delete pvc "$tmp"
  start=""
  if [[ "$store" == grafana ]]; then start="
  ${KUBECTL_CMD[*]} -n $ns scale $owner --replicas=1"; fi
  between="Finish with these, in order (the first may say NotFound):
  ${KUBECTL_CMD[*]} -n $ns delete pvc $claim
  ${KUBECTL_CMD[*]} patch pv $new_pv --type=merge -p '$ref'
  ${KUBECTL_CMD[*]} create -f $manifest$start
then resume $app: docs/runbooks/argocd-pause-app.md"
  kn delete pvc "$claim"
  k patch pv "$new_pv" --type=merge -p "$ref"
  k create -f "$manifest"
  wait_for "the new claim to be bound" claim_is
  between=""
fi
say "starting the store and resuming $app"
if [[ "$store" == grafana ]]; then kn scale "$owner" --replicas=1; fi
resume
wait_for "$owner to be there" kn get "$owner"

# --- after -------------------------------------------------------------------
wait_for "$claim to be bound at $size" claim_is
kn rollout status "$owner" --timeout=10m
wait_for "the new volume to be healthy" volume_healthy
[[ "$(kn get pvc "$claim" -o jsonpath="{.metadata.labels.recurring-job-group\.longhorn\.io/$group}")" == enabled ]] \
  || { echo "$claim is not in $group: see docs/runbooks/longhorn-backups.md" >&2; exit 1; }
say "a first backup of the new volume, so that LonghornBackupMissing stays quiet"
k -n longhorn-system create job "shrink-$store-$(date +%s)" --from="cronjob/backup-daily-${group#backup-}"
echo "DONE: $claim is $size, bound and healthy."
if [[ -n "$probe" ]]; then
  echo "Look at the store in Grafana. The old volume still holds its promised space; this deletes it for good:"
  echo "  ${KUBECTL_CMD[*]} patch pv $old_pv --type=merge -p '{\"spec\":{\"persistentVolumeReclaimPolicy\":\"Delete\"}}'"
fi
