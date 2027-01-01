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
# store comes back on the claim it has. Two exceptions: between the old claim and
# the new one ArgoCD would make an empty one, so the script leaves the pause on
# and prints the commands that finish; and traces, once their claim is deleted,
# come back empty, as they would have.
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
  logs)
    app=victoria-logs at=victoria-logs-single.server.persistentVolume.size claim=server-volume-victoria-logs-victoria-logs-single-server-0 owner=statefulset/victoria-logs-victoria-logs-single-server pods=app.kubernetes.io/name=victoria-logs-single group=backup-7d size=3Gi
    probe='test -d partitions' as='runAsUser: 1000, fsGroup: 2000'
    ;;
  traces) app=victoria-traces at=victoria-traces-single.server.persistentVolume.size claim=server-volume-victoria-traces-vt-single-server-0 owner=statefulset/victoria-traces-vt-single-server pods=app.kubernetes.io/name=vt-single group=backup-7d size=3Gi probe='' as='' ;;
  grafana)
    app=observability at=victoria-metrics-k8s-stack.grafana.persistence.size claim=observability-grafana owner=deployment/observability-grafana pods=app.kubernetes.io/name=grafana group=backup-14d size=2Gi
    probe='test -s grafana.db' as='runAsUser: 472, runAsGroup: 472, fsGroup: 472'
    ;;
  *)
    echo "usage: $0 logs|traces|grafana" >&2; exit 2
    ;;
esac
store="$1"
k() { "${KUBECTL_CMD[@]}" "$@"; }
kn() { k -n "$ns" "$@"; }
refuse() {
  echo "REFUSED, nothing changed: $*" >&2; exit 1
}
say() { echo "== $*"; }
# wait_for <what> <command...>: until the command succeeds.
wait_for() {
  local what="$1"; shift
  for _ in $(seq "$TRIES"); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep "$TICK"
  done
  echo "gave up waiting for: $what" >&2; return 1
}
# An error reading is not "gone".
gone() {
  local out
  out="$(k "$@" --ignore-not-found -o name)" && [[ -z "$out" ]]
}
# Longhorn deletes a volume's claim by name while it still counts it as in use.
let_go() {
  local out
  out="$(k -n longhorn-system get volumes.longhorn.io "$old_pv" --ignore-not-found -o jsonpath='{.metadata.name}{.status.kubernetesStatus.lastPVCRefAt}')" && [[ "$out" != "$old_pv" ]]
}
claim_is() { [[ "$(kn get pvc "$claim" -o jsonpath='{.status.phase} {.status.capacity.storage}')" == "Bound $size" ]]; }
volume_healthy() {
  local v
  v="$(kn get pvc "$claim" -o jsonpath='{.spec.volumeName}')"
  [[ -n "$v" && "$(k -n longhorn-system get volumes.longhorn.io "$v" -o jsonpath='{.status.state} {.status.robustness}')" == "attached healthy" ]]
}

# --- before anything changes -------------------------------------------------
read_claim() { kn get pvc "$claim" -o jsonpath='{.spec.volumeName} {.spec.resources.requests.storage} {.status.phase} {.metadata.deletionTimestamp}'; }
old="$(read_claim)" || refuse "cannot read the claim $claim"
read -r old_pv old_size phase going <<<"$old"
[[ "$phase" == Bound && -z "$going" ]] || refuse "the claim $claim is $phase${going:+ and being deleted since $going}"
[[ "$old_size" != "$size" ]] || refuse "$claim is $size already"
# Run twice: the question below can stand for hours.
safe_now() {
  volume_healthy || refuse "the volume of $claim is not attached and healthy, or cannot be read"
  local bad last
  bad="$(k -n longhorn-system get volumes.longhorn.io -o jsonpath='{range .items[*]}{.status.state}{" "}{.status.robustness}{" "}{.metadata.name}{"\n"}{end}')" || refuse "cannot read Longhorn's volumes"
  [[ -n "$bad" ]] || refuse "Longhorn lists no volumes"
  if bad="$(grep -E ' (degraded|faulted) ' <<<"$bad")"; then refuse "a volume is not healthy: $bad"; fi

  last="$(k -n longhorn-system get volumes.longhorn.io "$old_pv" -o jsonpath='{.status.lastBackupAt}')" || refuse "cannot read the last backup"
  python3 -I -c '
import datetime, sys
at = datetime.datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
sys.exit(datetime.datetime.now(datetime.timezone.utc) - at > datetime.timedelta(hours=30))' "$last" ||
    refuse "no backup of $claim in the last 30 hours (last: ${last:-none})"
}
safe_now
read_app() { k -n argocd get application "$app" -o jsonpath='{.status.sync.revision} operation={.operation} phase={.status.operationState.phase} enabled={.spec.syncPolicy.automated.enabled}'; }
app_state="$(read_app)" || refuse "cannot read the app $app"
rev="${app_state%% *}"
[[ "$rev" =~ ^[0-9a-f]{40}$ ]] || refuse "ArgoCD names no commit for $app (${rev:-none})"
[[ "$app_state" != *"enabled=false"* ]] || refuse "$app is paused already; somebody is working on it"
# Not after a failed sync: ArgoCD does not retry that commit, so it would not make
# the store again (docs/runbooks/argocd-pause-app.md).
[[ "$app_state" == *" operation= phase=Succeeded "* ]] || refuse "$app is syncing, or its last sync did not succeed: ${app_state#* }"
in_git="$(git -C "$root" show "$rev:k8s/platform/$app/values.yaml")" || refuse "cannot read the values of $app at ArgoCD's commit $rev; if this checkout does not have it: git fetch"
# The value at that one path: another `size:` in the file is not the claim's.
git_size="$(python3 -I -c '
import re, sys
path, want = [], sys.argv[1].split(".")
for line in sys.stdin:
    m = re.match(r"( *)([\w.-]+):(?:\s+([^#\s]+))?", line)
    if not m: continue
    while path and path[-1][0] >= len(m[1]): path.pop()
    path.append((len(m[1]), m[2]))
    if [k for _, k in path] == want: print(m[3] or "")' "$at" <<<"$in_git")" || refuse "cannot read $at in the values of $app"
[[ "$git_size" == "$size" ]] || refuse "ArgoCD is at $rev, where $at is ${git_size:-not set}, not $size"

if [[ -z "$probe" ]]; then
  policy="$(k get pv "$old_pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}')" || refuse "cannot read the volume $old_pv"
  [[ "$policy" == Delete ]] || refuse "the volume $old_pv would stay when its claim goes ($policy, not Delete)"
fi
if [[ -n "$probe" ]]; then what="its files are copied, and the old volume $old_pv is kept"; else what="it starts EMPTY, and the old volume $old_pv is DELETED (its nightly backups stay)"; fi
echo "$claim goes from $old_size to $size: $what."
read -r -p "Type $store to go on: " answer || true
[[ "${answer:-}" == "$store" ]] || refuse "not confirmed"
# What was checked must still be what is there.
[[ "$(read_claim)" == "$old" && "$(read_app)" == "$app_state" ]] || refuse "the claim or the app changed while this waited, or cannot be read; run it again"
safe_now

# --- pause, and always resume unless it would make an empty claim ------------
paused="" between="" copy="" new_pv="" deleting="" old_policy=""
# The half-made copy: it was never the store's data. Never the old volume.
drop_copy() {
  local pv
  kn delete job "$copy" --ignore-not-found --timeout=5m || return 1
  # new_pv: known even when the copy's claim is gone and its volume is not.
  pv="${new_pv:-$(kn get pvc "$copy" --ignore-not-found -o jsonpath='{.spec.volumeName}')}" || return 1
  if [[ -n "$pv" && "$pv" != "$old_pv" ]]; then k patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' || return 1; fi
  kn delete pvc "$copy" --ignore-not-found --timeout=5m
}
resume() {
  # Joined: `set -e` does not hold inside a function called with `||`.
  k -n argocd patch application "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":{"enabled":true}}}}' &&
    k -n argocd annotate application "$app" argocd.argoproj.io/refresh=normal --overwrite &&
    paused=""
}
finish() {
  local code=$?
  # A closed terminal must not end this before it has resumed or saved the way on.
  set +e
  trap '' HUP INT TERM PIPE
  if [[ -n "$between" ]]; then
    echo "STOPPED between the two claims; $app stays paused so that no empty claim is made. Both volumes still exist." >&2
    echo "$between" >&2
    echo "(also in $manifest.finish)" >&2
  elif [[ -n "$paused" ]]; then
    # A delete that reported an error may have been done all the same: look.
    local left
    if [[ -z "$deleting" ]]; then
      echo "STOPPED: resuming $app; the store comes back on the claim it has" >&2
    elif ! left="$(kn get pvc "$claim" --ignore-not-found -o jsonpath='{.spec.volumeName}{.metadata.deletionTimestamp}')"; then
      echo "STOPPED while the old claim was being deleted, and it cannot be read: resuming $app; the store may come back EMPTY" >&2
    elif [[ "$left" == "$old_pv" ]]; then
      echo "STOPPED: resuming $app; the store comes back on the claim it has" >&2
    else echo "STOPPED after the old claim was deleted: resuming $app; the store comes back EMPTY" >&2; fi
    if [[ -n "$copy" ]]; then drop_copy || echo "the claim $copy and its volume are left: delete both" >&2; fi
    if [[ "$store" == grafana ]]; then kn scale "$owner" --replicas=1 || true; fi
    # The old volume is the store's again: as its class had it.
    if [[ -n "$old_policy" ]]; then k patch pv "$old_pv" --type=merge -p "{\"spec\":{\"persistentVolumeReclaimPolicy\":\"$old_policy\"}}" || echo "set the reclaim policy of $old_pv back to $old_policy" >&2; fi
    resume || echo "resume FAILED, $app may still be paused and the store down: see docs/runbooks/argocd-pause-app.md" >&2
    wait_for "$owner to be there" kn get "$owner" || echo "the store is DOWN: sync $app by hand" >&2
  fi
  exit "$code"
}
trap finish EXIT
say "pausing $app"
paused=1
k -n argocd patch application "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":{"enabled":false}}}}'
k -n argocd annotate application "$app" argocd.argoproj.io/refresh=normal --overwrite
pods_gone() {
  local out
  out="$(kn get pods -l "$pods" -o name)" && [[ -z "$out" ]]
}
[[ -n "$(kn get pods -l "$pods" -o name)" ]] || {
  echo "no pod has the label $pods, or pods cannot be read" >&2; exit 1
}
idle() { [[ "$(k -n argocd get application "$app" -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/refresh}|{.operation}|{.status.operationState.phase}|{.spec.syncPolicy.automated.enabled}')" =~ ^\|\|Succeeded\|false$ ]]; }
wait_for "$app to be paused and idle" idle
# The refresh can have moved ArgoCD to a newer commit than the one checked.
[[ "$(k -n argocd get application "$app" -o jsonpath='{.status.sync.revision}')" == "$rev" ]] ||
  {
    echo "ArgoCD moved on from $rev, or cannot be read; run it again" >&2; exit 1
  }
# Just before a claim goes: still paused, no pod back, the claim as it was.
still_stopped() {
  idle && pods_gone && [[ "$(read_claim)" == "$old" && "$(read_app)" == "$rev "* ]] && return 0
  echo "the app was resumed, a pod is back, or the claim or ArgoCD's commit changed (or one cannot be read)" >&2; return 1
}

say "stopping the store"
if [[ "$store" == grafana ]]; then kn scale "$owner" --replicas=0; else kn delete "$owner" --timeout=5m; fi
wait_for "the store's pod to go" pods_gone
still_stopped

if [[ -z "$probe" ]]; then
  say "deleting the old claim, and its volume with it"
  deleting=1
  kn delete pvc "$claim" --timeout=5m
  wait_for "the old volume to go" gone get pv "$old_pv"
  wait_for "Longhorn to let the old claim go" let_go
else
  tmp="$store-shrink"
  gone -n "$ns" get pvc "$tmp" || {
    echo "a claim $tmp is left from an earlier run, or claims cannot be read: look, and delete one that is there" >&2; exit 1
  }
  class="$(kn get pvc "$claim" -o jsonpath='{.spec.storageClassName}')"
  # Any image with a shell and sha256sum; this one is on the nodes already.
  image="$(kn get deployment/observability-grafana -o jsonpath='{.spec.template.spec.containers[?(@.name=="grafana")].image}')"
  [[ -n "$class" && -n "$image" ]]
  say "copying the files"
  kn delete job "$tmp" --ignore-not-found --timeout=5m
  copy="$tmp"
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
  activeDeadlineSeconds: 540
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
                # No pipes: the shell would not see find or sha256sum fail.
                find . -path ./lost+found -prune -o -print >/tmp/names
                find . -path ./lost+found -prune -o -type f -print >/tmp/files
                find . -path ./lost+found -prune -o -type f -exec sha256sum {} + >/tmp/sums
                test "\$(wc -l </tmp/files)" -eq "\$(wc -l </tmp/sums)"
                sort /tmp/names >"\$2"; sort -k2 /tmp/sums >>"\$2"
              }
              cd /old
              $probe
              find . -mindepth 1 -maxdepth 1 ! -name lost+found -exec cp -a {} /new/ \;
              list /old /tmp/old; list /new /tmp/new
              cmp /tmp/old /tmp/new
              echo "copied and compared: \$(wc -l </tmp/sums) files"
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
  # Complete or Failed: SuccessCriteriaMet and FailureTarget come before the end.
  job_over() { [[ " $(kn get job "$tmp" -o jsonpath='{.status.conditions[?(@.status=="True")].type}') " =~ " "(Complete|Failed)" " ]]; }
  wait_for "the copy to end" job_over
  kn logs "job/$tmp" --tail=20 || true
  if [[ "$(kn get job "$tmp" -o jsonpath='{.status.succeeded}')" != 1 ]]; then
    echo "the copy FAILED or cannot be read; the store goes back to its old volume." >&2
    exit 1
  fi
  new_pv="$(kn get pvc "$tmp" -o jsonpath='{.spec.volumeName}')"
  [[ -n "$new_pv" && "$new_pv" != "$old_pv" ]]
  # The class of the logs deletes a volume with its claim: keep both volumes.
  old_policy="$(k get pv "$old_pv" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}')"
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
  "metadata": {"name": m["name"], "namespace": m["namespace"], "annotations": keep,
    "labels": {**m["labels"], "recurring-job.longhorn.io/source": "enabled", "recurring-job-group.longhorn.io/" + sys.argv[3]: "enabled"}},
  "spec": {"accessModes": ["ReadWriteOnce"], "storageClassName": old["spec"]["storageClassName"], "volumeName": pv,
           "resources": {"requests": {"storage": size}}}}, sys.stdout)' "$new_pv" "$size" "$group" >"$manifest"
  # Bound to this claim's name beforehand, so that no other claim can take it.
  ref="{\"spec\":{\"claimRef\":{\"apiVersion\":\"v1\",\"kind\":\"PersistentVolumeClaim\",\"namespace\":\"$ns\",\"name\":\"$claim\",\"uid\":null,\"resourceVersion\":null}}}"
  say "swapping the claims"
  kn delete job "$tmp" --timeout=5m
  kn delete pvc "$tmp" --timeout=5m
  start=""
  if [[ "$store" == grafana ]]; then start="
  ${KUBECTL_CMD[*]} -n $ns scale $owner --replicas=1"; fi
  finish_with="
  ${KUBECTL_CMD[*]} patch pv $new_pv --type=merge -p '$ref'
  ${KUBECTL_CMD[*]} create -f - <$manifest$start
  ${KUBECTL_CMD[*]} -n longhorn-system label volumes.longhorn.io $old_pv recurring-job-group.longhorn.io/$group-
then resume $app: docs/runbooks/argocd-pause-app.md"
  plan="Finish with these, in order (the delete only if the claim is there and its volume is still $old_pv):
  ${KUBECTL_CMD[*]} -n $ns delete pvc $claim$finish_with"
  # On disk before the claim goes: a killed script cannot write it.
  echo "$plan" >"$manifest.finish"
  still_stopped || {
    rm -f "$manifest.finish"; exit 1
  }
  between="$plan"
  copy="" old_policy="" # the old volume stays from here, whatever fails
  kn delete pvc "$claim" --timeout=5m
  # Never again told to delete it: from here the name may be the new claim's.
  between="Finish with these, in order (if create says AlreadyExists, go on only if the claim's volume is $new_pv):$finish_with"
  echo "$between" >"$manifest.new" && mv "$manifest.new" "$manifest.finish"
  wait_for "Longhorn to let the old claim go" let_go
  k patch pv "$new_pv" --type=merge -p "$ref"
  # On stdin: another user's kubectl (sudo) cannot read this user's files.
  k create -f - <"$manifest"
  between=""
  # The old volume stays, detached: out of its groups, or the weekly trim fails
  # on it and the nightly backup goes on copying it. Its backups stay.
  k -n longhorn-system label volumes.longhorn.io "$old_pv" "recurring-job-group.longhorn.io/$group-" ||
    echo "WARNING: take the label recurring-job-group.longhorn.io/$group off the volume $old_pv before Sunday's trim" >&2
fi
say "starting the store and resuming $app"
if [[ "$store" == grafana ]]; then kn scale "$owner" --replicas=1; fi
resume
wait_for "$owner to be there" kn get "$owner" || {
  echo "the store is DOWN: ArgoCD did not make $owner again; sync $app by hand" >&2; exit 1
}

# --- after -------------------------------------------------------------------
wait_for "$claim to be bound at $size" claim_is
kn rollout status "$owner" --timeout=10m
wait_for "the new volume to be healthy" volume_healthy
# On Longhorn's volume, not the claim: that is what the backup job selects by.
in_group() { [[ "$(k -n longhorn-system get volumes.longhorn.io "$(kn get pvc "$claim" -o jsonpath='{.spec.volumeName}')" -o jsonpath="{.metadata.labels.recurring-job-group\.longhorn\.io/$group}")" == enabled ]]; }
wait_for "the volume to join $group" in_group ||
  {
    echo "$claim is not in $group: see docs/runbooks/longhorn-backups.md" >&2; exit 1
  }
# No backup now: the Job takes the whole group, and each run drops the oldest
# backup of every other volume in it.
echo "DONE: $claim is $size, bound and healthy. Its first backup is tonight's; LonghornBackupMissing fires if there is none when the volume is 30h old."
if [[ -n "$probe" ]]; then
  echo "Look at the store in Grafana. The old volume still holds its promised space; this deletes it for good:"
  echo "  ${KUBECTL_CMD[*]} patch pv $old_pv --type=merge -p '{\"spec\":{\"persistentVolumeReclaimPolicy\":\"Delete\"}}'"
fi
