#!/usr/bin/env bash
# Rehearses the market database with a replica, on a copy, never on the live
# cluster (platform phase 144):
#
#   1. restore the newest backup into a scratch namespace as one instance, with
#      no backup section (nothing is archived over the live cluster's backups);
#   2. give it the chart's own replica settings, as the live change will, and
#      time the clone, the primary's restart and what writers see;
#   3. ROUNDS times: kill the primary with no grace, time the gap in writes and
#      count acknowledged rows missing afterwards;
#      then twice with the replica just back and still short of writes that the
#      primary acknowledged alone: it must not be promoted without them;
#   4. cut the primary's pod off the network while it still runs, with a
#      session open inside it that goes on writing, and check that nothing it
#      acknowledged is missing from the promoted replica;
#   5. kill the replica, then cut it off while its node still probes it as
#      well: how long writes stall, and that replace-replica.sh restart ends it;
#      then keep it away until its slot is lost: replace-replica.sh rebuild;
#   6. a 290 s read on the replica while the primary locks and vacuums the
#      table it reads;
#   7. a report with a verdict; on a pass the namespace and its volumes go.
#
# A row counts as acknowledged if psql reported the insert, with a warning or
# without: a commit whose wait for the replica is cancelled can return one with
# its success, and a client would take that as saved. Live is only read: its
# backup list and the backup Secret. Exit 0: passed and cleaned up; 1: failed or
# stopped; 3: passed, and something is left to delete.
#
# Usage: [KUBECTL="sudo -u <admin> kubectl --kubeconfig=<file>"] [ROUNDS=3] [KEEP=1] \
#          [NS=db-replicas-<run>] [REPORT=<file>] scripts/timescaledb/rehearse-replicas.sh
# KUBECTL is the command line to reach the cluster with (split on spaces); it
# needs rights to create a namespace, a Cluster and a Secret. No file is handed
# to it, so it may run as another user. Also needs helm and python3 with PyYAML.
set -euo pipefail

read -ra KUBECTL_CMD <<<"${KUBECTL:-kubectl}"
NS="${NS:-db-replicas-$(date -u +%Y%m%d-%H%M%S)}"
ROUNDS="${ROUNDS:-3}"
REPORT="${REPORT:-${TMPDIR:-/tmp}/replica-rehearsal-$(date -u +%Y%m%dT%H%M%SZ).md}"
SIZE="${SIZE:-20Gi}"
# How fast the script polls; the stub test sets it to 0.
TICK="${TICK:-1}"
LIVE_NS=schwab-ddowell
LIVE=timescaledb
S3_SECRET=timescaledb-backup-s3
C=replicas
DB=market
# Has `ip` and `nc`, which the database's image does not.
NET_IMAGE="docker.io/library/busybox:1.37"
CHART="$(cd "$(dirname "$0")/../.." && pwd)/k8s/apps/schwab/timescaledb"
REPLACE="$(cd "$(dirname "$0")" && pwd)/replace-replica.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/replica-rehearsal.XXXXXX")"

[[ "$NS" =~ ^db-replicas-[a-z0-9-]+$ ]] || {
  echo "NS must start with db-replicas-" >&2; exit 2
}
[[ "$ROUNDS" =~ ^[1-9]$ ]] || {
  echo "ROUNDS must be 1 to 9" >&2; exit 2
}

kc() { "${KUBECTL_CMD[@]}" "$@"; }
k() { kc -n "$NS" "$@"; }
now() { date +%s; }
ms() { echo $(($(now) * 1000)); }
nap() { [[ "$TICK" == 0 ]] || sleep "$1"; }
log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
rep() { printf '%s\n' "$*" >>"$REPORT"; }
failed=()
# check <name> <result text> <command...>: the command decides pass or fail.
check() {
  local name="$1" result="$2"; shift 2
  if "$@"; then
    rep "| $name | pass | $result |"
    log "pass: $name: $result"
  else
    rep "| $name | **FAIL** | $result |"
    failed+=("$name")
    log "FAIL: $name: $result"
  fi
}
note() {
  rep "| $1 | measured | $2 |"
  log "$1: $2"
}
die() {
  log "STOP: $*"
  rep ""
  rep "**Stopped:** $*"; exit 1
}

# Volumes of this class are Retain; the scratch ones are to go with the namespace.
# drop_volumes <how many there must be at least>.
our_volumes() { kc get pv -o jsonpath="{range .items[?(@.spec.claimRef.namespace=='$NS')]}{.metadata.name}{' '}{end}"; }
drop_volumes() {
  local pv pvs
  pvs="$(our_volumes)" || die "cannot list the copy's volumes"
  (($(wc -w <<<"$pvs") >= $1)) || die "expected $1 volumes of the copy, found: $pvs"
  for pv in $pvs; do
    kc patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null || die "cannot mark $pv to be deleted"
  done
}
ours="" gone=""
finish() {
  # Background jobs of a run that stopped early.
  jobs -p | xargs kill 2>/dev/null || true
  [[ -n "$ours" && -z "$gone" ]] || return 0
  k delete secret "$S3_SECRET" --ignore-not-found >/dev/null 2>&1 || true
  local vols="its volumes with it"
  (drop_volumes 0) >/dev/null 2>&1 || vols="NOT its volumes: look for them with \`kubectl get pv | grep $NS\`"
  rep ""
  rep "Still there for a look: namespace \`$NS\`. \`kubectl delete ns $NS\` removes it, and $vols."
  log "left running: namespace $NS (report: $REPORT)"
}
trap finish EXIT

# --- the two specs, from the chart's own render -----------------------------
helm template t "$CHART" >"$WORK/render.yaml"
backup="$(kc -n "$LIVE_NS" get backups.postgresql.cnpg.io --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{range .items[*]}{.spec.cluster.name} {.status.phase} {.status.backupId}{"\n"}{end}' |
  awk -v c="$LIVE" '$1 == c && $2 == "completed" && $3 != "" {id = $3} END {print id}')"
[[ -n "$backup" ]] || {
  echo "live has no completed backup to restore" >&2; exit 1
}
# spec before|after: `before` is one instance on dpi3 with the settings live
# has today; `after` is what the chart renders.
spec() { WORK="$WORK" python3 -I - "$1" "$NS" "$C" "$SIZE" "$backup" "$LIVE" "$DB" "$S3_SECRET" <<'PY'
import json, os, sys, yaml
which, ns, name, size, backup, live_name, db, secret = sys.argv[1:]
live = [d for d in yaml.safe_load_all(open(os.environ["WORK"] + "/render.yaml")) if d and d["kind"] == "Cluster"][0]["spec"]
store = live["backup"]["barmanObjectStore"]
assert store["s3Credentials"]["accessKeyId"]["name"] == secret, "the chart names another backup Secret"
spec = {k: live[k] for k in ("postgresql", "resources", "enableSuperuserAccess", "imageName",
                             "instances", "affinity", "smartShutdownTimeout", "monitoring")}
assert spec["instances"] == 2 and spec["postgresql"].get("synchronous"), "the chart has no replica settings to rehearse"
if which == "before":
    spec["instances"] = 1
    del spec["smartShutdownTimeout"]
    spec["affinity"] = {"nodeSelector": {"kubernetes.io/hostname": "dpi3"}}
    spec["postgresql"] = {"shared_preload_libraries": live["postgresql"]["shared_preload_libraries"],
                          "parameters": {"wal_compression": "lz4"}}
spec["storage"] = {"size": size, "storageClass": live["storage"]["storageClass"]}
# The owner's Secret is the superuser's, as on live: left out, CloudNativePG
# makes a second one for the same role and sets postgres's password from it.
spec["bootstrap"] = {"recovery": {"source": "live", "database": db, "owner": "postgres",
                                  "secret": {"name": name + "-superuser"},
                                  "recoveryTarget": {"backupID": backup, "targetImmediate": True}}}
spec["externalClusters"] = [{"name": "live", "barmanObjectStore": {
    "destinationPath": store["destinationPath"], "endpointURL": store["endpointURL"], "serverName": live_name,
    "s3Credentials": store["s3Credentials"], "wal": {"compression": "gzip", "maxParallel": 4}}}]
assert "backup" not in spec
print(json.dumps({"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
                  "metadata": {"name": name, "namespace": ns}, "spec": spec}))
PY
}

# The chart's own metric for the replica's slot, as `name|lost`.
chart_query() { python3 -I -c '
import sys, yaml
cm = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])[sys.argv[2]]["query"])' "$WORK/render.yaml" "$1"; }
SLOT="$(chart_query replica_slot)"

# --- helpers ----------------------------------------------------------------
q() {
  local pod="$1"; shift
  k exec "$pod" -c postgres -- psql -X -v ON_ERROR_STOP=1 -At -d "$DB" "$@"
}
primary() { k get cluster "$C" -o jsonpath='{.status.currentPrimary}'; }
replica() { k get pod -l "cnpg.io/cluster=$C,cnpg.io/instanceRole=replica" -o jsonpath='{.items[0].metadata.name}'; }
node_of() { k get pod "$1" -o jsonpath='{.spec.nodeName}'; }
uid_of() { k get pod "$1" -o jsonpath='{.metadata.uid}'; }
started() { q "$1" -c 'SELECT pg_postmaster_start_time()'; }
# wait_for <seconds> <what> <command...>: sets `took`, the seconds it took.
took=0
wait_for() {
  local limit="$1" what="$2" start; shift 2
  start=$(now)
  until "$@" >/dev/null 2>&1; do
    (($(now) - start < limit)) || die "$what: not after ${limit}s"
    sleep "$TICK"
  done
  took=$(($(now) - start))
}
healthy() { [[ "$(k get cluster "$C" -o jsonpath='{.status.phase}/{.status.readyInstances}')" == "Cluster in healthy state/$1" ]]; }
in_sync() { [[ "$(q "$(primary)" -c "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND sync_state IN ('quorum', 'sync')")" == 1 ]]; }
# Failover is allowed only once the current primary has filled this in (again).
quorum_known() { [[ "$(k get failoverquorum "$C" -o jsonpath='{.status.standbyNumber}/{.status.primary}')" == "1/$(primary)" ]]; }
settled() { healthy 2 && in_sync && quorum_known; }
# The chart's alert metric, as the primary answers it.
slot_lost() { [[ "$(q "$(primary)" -c "$SLOT")" == "_cnpg_${1//-/_}|1" ]]; }
no_slot_lost() {
  local o
  o="$(q "$(primary)" -c "$SLOT")" && [[ -n "$o" && "$o" != *"|1"* ]]
}
# exported <pod> <metric>: its highest value as the pod's exporter serves it.
exported() {
  kc get --raw "/api/v1/namespaces/$NS/pods/$1:9187/proxy/metrics" >"$WORK/metrics" || return 1
  awk -v m="$2" '{n = $1; sub(/[{].*/, "", n)} n == m {v = $NF + 0; if (!f || v > x) x = v; f = 1} END {if (!f) exit 1; print x}' "$WORK/metrics"
}
over() {
  local v
  v="$(exported "$1" "$2")" && awk -v v="$v" -v l="$3" 'BEGIN {exit !(v > l)}'
}
# fence <pod>: stops postgres there, and keeps it stopped while its pod stays.
fence() { k annotate cluster "$C" --overwrite "cnpg.io/fencedInstances=[\"$1\"]" >/dev/null || die "cannot fence $1"; }
unfence() { k annotate cluster "$C" cnpg.io/fencedInstances- >/dev/null || die "cannot lift the fence"; }
connected() { q "$(primary)" -c "SELECT count(*) FROM pg_stat_replication"; }
gone_quiet() { [[ "$(connected)" == 0 ]]; }
come_back() { [[ "$(connected)" == 1 ]]; }
# bulk <MB>: that much WAL, without a commit that would wait for the replica.
bulk() { q "$(primary)" -c "SELECT count(pg_logical_emit_message(false, 'rehearsal', repeat(md5(g::text), 32768))) FROM generate_series(1, $1) g" >/dev/null || die "cannot write $1 MB of WAL"; }
wal_kept() { [[ "$(q "$(primary)" -c 'SHOW max_slot_wal_keep_size')" == "$1" ]]; }
keep_wal() {
  k patch cluster "$C" --type=merge -p "{\"spec\":{\"postgresql\":{\"parameters\":{\"max_slot_wal_keep_size\":\"$1\"}}}}" >/dev/null || die "cannot set max_slot_wal_keep_size"
  wait_for 180 "max_slot_wal_keep_size $1" wal_kept "$1"
}
replace_replica() { KUBECTL="${KUBECTL:-kubectl}" NS="$NS" CLUSTER="$C" "$REPLACE" "$1"; }
promoted_from() {
  local p
  p="$(primary)"
  [[ -n "$p" && "$p" != "$1" && "$(q "$p" -c 'SELECT pg_is_in_recovery()')" == f ]]
}

# The writer: one new connection and one row at a time through the -rw
# service, logged as `<epoch ms> ok|no <n> [why]`. On dpi1, away from both instances.
writer_up() {
  local image
  image="$(python3 -I -c 'import sys, yaml; print([d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] == "Cluster"][0]["spec"]["imageName"])' "$WORK/render.yaml")"
  k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: writer}
spec:
  nodeSelector: {kubernetes.io/hostname: dpi1}
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  containers:
    - name: w
      image: $image
      env:
        - {name: PGHOST, value: $C-rw}
        - {name: PGUSER, value: postgres}
        - {name: PGDATABASE, value: $DB}
        - {name: PGCONNECT_TIMEOUT, value: "2"}
        - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: $C-superuser, key: password}}}
      resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
      command: [bash, -c]
      args:
        - |
          n=0
          while :; do
            n=\$((n + 1))
            if out=\$(timeout 5 psql -X -At -c "INSERT INTO rehearsal_writes (src, n) VALUES ('svc', \$n)" 2>&1) && echo "\$out" | grep -qx "INSERT 0 1"
            then echo "\$(date +%s%3N) ok \$n"; else echo "\$(date +%s%3N) no \$n \$(echo \$out | head -c 200)"; fi
            sleep 0.1
          done
YAML
  for _ in $(seq 60); do
    if writer_ok 0 2>/dev/null; then return 0; fi
    nap 2
  done
  die "the writer has saved no row; its last try: $(writes 2>&1 | tail -n 1)"
}
# The whole log each time: a run is some thousands of short lines.
writes() { k logs writer --tail=-1; }
# writer_ok <ms>: a row was acknowledged after that time.
writer_ok() { writes >"$WORK/now" && awk -v s="$1" '$1 > s && $2 == "ok" {f = 1} END {exit !f}' "$WORK/now"; }
# gap <from ms>: sets `g`, the longest time between two acknowledged rows since
# then, or from the last one to the writer's last try.
g=""
gap() {
  writes >"$WORK/now" || die "cannot read the writer's log"
  g="$(awk -v s="$1" '$2 == "ok" {if (p && $1 >= s && $1 - p > m) m = $1 - p; if ($1 >= s) c++; p = $1} {l = $1} END {if (!c) exit 1; if (l - p > m) m = l - p; printf "%.1f s", m / 1000}' "$WORK/now")" || die "no acknowledged row to measure a gap with"
}
# count_lost: sets `lost`, the acknowledged rows (of both writers) the current
# primary does not have, and `acked`, how many were acknowledged. The log is
# read before the table, so a row still on its way is not counted.
lost=0 acked=0
: >"$WORK/inside.acked"
count_lost() {
  writes >"$WORK/log" || die "cannot read the writer's log"
  # Every try is one line, numbered from 1: a rotated log would hide rows.
  awk 'NF >= 3 && $3 != NR {exit 1}' "$WORK/log" || die "the writer's log is not whole, so a lost row could be missing from it"
  awk '$2 == "ok" && NF >= 3 {print "svc|" $3}' "$WORK/log" >"$WORK/svc.acked"
  [[ -s "$WORK/svc.acked" ]] || die "the writer has no acknowledged row to compare"
  LC_ALL=C sort "$WORK/svc.acked" "$WORK/inside.acked" >"$WORK/acked"
  q "$(primary)" -c "SELECT src || '|' || n FROM rehearsal_writes" | LC_ALL=C sort >"$WORK/stored"
  [[ -s "$WORK/stored" ]] || die "the primary has none of the writer's rows"
  acked="$(wc -l <"$WORK/acked" | tr -d ' ')"
  lost="$(LC_ALL=C comm -23 "$WORK/acked" "$WORK/stored" | wc -l | tr -d ' ')"
}

# net_up <pod>: adds a container with NET_ADMIN to the pod's own network.
net_up() {
  local pod="$1"
  k get pod "$pod" -o json | NET_IMAGE="$NET_IMAGE" python3 -I -c '
import json, os, sys
p = json.load(sys.stdin)
p["spec"].setdefault("ephemeralContainers", []).append({
    "name": "net", "image": os.environ["NET_IMAGE"], "command": ["sh", "-c", "trap \"exit 0\" TERM; sleep 7200 & wait"],
    "securityContext": {"runAsUser": 0, "runAsNonRoot": False, "capabilities": {"add": ["NET_ADMIN"]}}})
print(json.dumps(p))' | kc replace --raw "/api/v1/namespaces/$NS/pods/$pod/ephemeralcontainers" -f - >/dev/null
  wait_for 120 "the network tool in $pod" net "$pod" ip route
}
net() {
  local pod="$1"; shift
  k exec "$pod" -c net -- "$@" </dev/null
}
# port <pod> <host> <port>: `open` or `closed`, seen from the pod; fails when
# the tool did not run, which says nothing about the port.
port() {
  local o
  o="$(net "$1" sh -c "nc -w 3 -z $2 $3 2>/dev/null && echo open || echo closed" | tr -d '\r')" || return 1
  [[ "$o" == open || "$o" == closed ]] && echo "$o"
}
# isolate <pod> <the other instance>: takes away the pod's routes beyond its
# own node's bridge. The kubelet's probes still reach it, and `kubectl exec`
# does not use its network.
routes=""
isolate() {
  local pod="$1" peer r left
  peer="$(k get pod "$2" -o jsonpath='{.status.podIP}')"
  routes="$(net "$pod" ip route | tr -d '\r' | grep ' via ')" || die "$pod has no routes to cut"
  [[ "$(port "$pod" "$API" 443)/$(port "$pod" "$peer" 5432)" == open/open ]] || die "$pod does not reach the API server and $2 before the cut, so the cut would prove nothing"
  while IFS= read -r r; do net "$pod" ip route del "${r%% *}"; done <<<"$routes"
  left="$(net "$pod" ip route)" || die "cannot read the routes of $pod after the cut"
  ! grep -q ' via ' <<<"$left" || die "$pod still has a way out after the cut"
  [[ "$(port "$pod" "$API" 443)/$(port "$pod" "$peer" 5432)" == closed/closed ]] || die "$pod is not shown to be cut off"
}
# still_cut <pod> <uid>: the same pod, and still without a way out.
still_cut() {
  local left
  [[ "$(uid_of "$1")" == "$2" ]] && left="$(net "$1" ip route)" && ! grep -q ' via ' <<<"$left"
}
# cannot_write <pod>: passes only on something seen, never on a failed look.
# Sets `how`.
how=""
cannot_write() {
  local s l
  s="$(k exec "$1" -c postgres -- psql -X -At -d "$DB" -c 'SELECT pg_is_in_recovery()' 2>/dev/null)" || s=""
  case "$s" in t)
    how="it is in recovery"; return 0
    ;;
  f)
    how="it takes writes"; return 1
    ;;
  esac
  l="$(net "$1" netstat -ltn)" || {
    how="unknown: neither postgres nor the pod's sockets could be read"; return 1
  }
  [[ "$l" == *"Local Address"* ]] || {
    how="unknown: netstat printed no table"; return 1
  }
  if grep -Eq ':5432[[:space:]]' <<<"$l"; then
    how="unknown: postgres listens and did not answer"; return 1
  fi
  how="postgres is not running there: nothing listens on 5432"
}
# heal <pod> <uid>: gives them back; a pod that was replaced has its own already.
heal() {
  local pod="$1" r dst gw u
  u="$(uid_of "$pod")" || die "cannot read $pod to give its network back"
  [[ "$u" == "$2" ]] || {
    log "$pod was replaced while cut off"; return 0
  }
  while IFS= read -r r; do
    read -r dst _ gw _ <<<"$r"
    net "$pod" ip route add "$dst" via "$gw"
  done <<<"$routes"
}

# ---------------------------------------------------------------------------
before="$(spec before)"
after="$(spec after)"
API="$(kc -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')"
[[ -n "$API" ]] || {
  echo "cannot read the API server's address" >&2; exit 1
}
: >"$REPORT"
rep "# Replica rehearsal, $(date -u +%Y-%m-%dT%H:%MZ)"
rep ""
rep "Namespace \`$NS\`, backup \`$backup\`, $ROUNDS rounds."
rep ""
rep "| What | Result | Detail |"
rep "|---|---|---|"
log "report: $REPORT"

kc create ns "$NS" >/dev/null || die "cannot create $NS (it must not exist yet)"
ours=1
# From one Secret to the other through the pipe, never printed.
kc -n "$LIVE_NS" get secret "$S3_SECRET" -o json | NS="$NS" python3 -I -c '
import json, os, sys
s = json.load(sys.stdin)
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": s["metadata"]["name"], "namespace": os.environ["NS"]},
                  "data": {k: s["data"][k] for k in ("ACCESS_KEY_ID", "ACCESS_SECRET_KEY")}}))' | k apply -f - >/dev/null
python3 -I -c '
import sys, yaml
cm = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
cm["metadata"].pop("namespace", None)
print(yaml.safe_dump(cm))' "$WORK/render.yaml" | k apply -f - >/dev/null || die "cannot install the chart's metrics"
log "restoring the backup (about 5 minutes)"
k apply -f - >/dev/null <<<"$before"
wait_for 1800 "the restore" healthy 1
note "Restore to one healthy instance" "$took s"
k delete secret "$S3_SECRET" >/dev/null
drop_volumes 1
P="$(primary)"
q "$P" -c "CREATE TABLE rehearsal_writes (src text, n bigint, at timestamptz DEFAULT clock_timestamp(), PRIMARY KEY (src, n))" >/dev/null
writer_up

# --- 2. the live change -----------------------------------------------------
log "applying the chart's replica settings"
uid="$(uid_of "$P")"
pm="$(started "$P")"
t="$(ms)"
: >"$WORK/top"
(while sleep 10; do kc top node dpi3 --no-headers || true; done >"$WORK/top" 2>/dev/null) &
top=$!
k apply -f - >/dev/null <<<"$after" || die "the operator refused the chart's settings"
wait_for 1800 "two healthy instances, in sync" settled
kill "$top" 2>/dev/null || true
wait "$top" 2>/dev/null || true
drop_volumes 2
cpu="$(awk '{sub("%", "", $3); if ($3 + 0 > m) m = $3 + 0} END {if (m) print m "%"; else print "not read"}' "$WORK/top")"
note "Settings applied, to two instances in sync" "$took s; dpi3 CPU peak $cpu"
P="$(primary)"
uid2="$(uid_of "$P")"
pm2="$(started "$P")"
if [[ "$uid2" != "$uid" ]]; then
  how="its pod was replaced"
elif [[ "$pm2" != "$pm" ]]; then
  how="postgres restarted in place"
else how="it did not restart"; fi
gap "$t"
note "The primary during that change" "$how; longest gap in writes $g"
nodes="$( (
  node_of "$P"
  echo
  node_of "$(replica)"
  echo
) | sort | xargs)"
check "One instance on each of dpi2 and dpi3" "$nodes" test "$nodes" = "dpi2 dpi3"

# --- 3. the primary dies ----------------------------------------------------
for i in $(seq "$ROUNDS"); do
  wait_for 900 "settled before round $i" settled
  old="$(primary)"
  t="$(ms)"
  start=$(now)
  k delete pod "$old" --grace-period=0 --force >/dev/null 2>&1
  wait_for 600 "a promoted replica" promoted_from "$old"
  up=$took
  wait_for 300 "writes after the failover" writer_ok "$(ms)"
  count_lost
  gap "$t"
  check "Round $i: no acknowledged row lost" "$lost of $acked missing; promoted after $up s; gap in writes $g" test "$lost" = 0
  wait_for 900 "the old primary back as a replica" settled
  note "Round $i: two instances in sync again" "$(($(now) - start)) s after the kill"
done

# --- 3b. the primary dies while the replica is catching up --------------------
# The replica is away, the primary acknowledges writes alone, the replica comes
# back, and the primary is killed: first before the operator may promote it,
# then at the moment it may. Either the replica has those writes by then or the
# old primary has to come back (cloudnative-pg#12023).
for when in "before the replica caught up" "as soon as it could be promoted"; do
  wait_for 900 "settled before the returning replica's round" settled
  old="$(primary)"
  r="$(replica)"
  fence "$r"
  wait_for 180 "the fenced replica gone" gone_quiet
  t="$(ms)"
  wait_for 180 "writes without the replica" writer_ok "$t"
  nap 10
  bulk 2400
  alone="$(writes | awk -v s="$t" '$1 > s && $2 == "ok" {c++} END {print c + 0}')"
  ((alone > 0)) || die "the primary acknowledged nothing alone, so the round would prove nothing"
  lsn="$(q "$old" -c "SELECT pg_current_wal_lsn()")"
  unfence
  if [[ "$when" == before* ]]; then
    wait_for 300 "the replica connected again" come_back
  else wait_for 600 "the replica fit to be promoted" quorum_known; fi
  # Read, or the round says nothing: a failed look is not a no.
  short="$(q "$r" -c "SELECT coalesce(pg_last_wal_receive_lsn(), '0/0') < '$lsn'")" && [[ "$short" == [tf] ]] || die "cannot read what WAL $r has"
  could="$(k get failoverquorum "$C" -o jsonpath='{.status.standbyNumber}/{.status.primary}')" || die "cannot read whether $r may be promoted"
  [[ "$short" == t ]] || short=""
  [[ "$could" == "1/$old" ]] && could=1 || could=""
  [[ -z "$short" ]] || short=1
  t="$(ms)"
  k delete pod "$old" --grace-period=0 --force >/dev/null 2>&1
  wait_for 600 "writes after the primary was killed" writer_ok "$((t + 2000))"
  wait_for 900 "two instances in sync after the returning replica's round" settled
  count_lost
  gap "$t"
  if [[ "$(primary)" == "$old" ]]; then who="the old primary came back"; else who="the replica was promoted"; fi
  if [[ -n "$short" ]]; then seen="at the kill it still lacked WAL"; else seen="at the kill it had all the WAL"; fi
  if [[ -n "$could" ]]; then seen+=" and could be promoted; $who"; else seen+=" and could not be promoted; $who"; fi
  check "Primary killed $when: no acknowledged row lost" "$lost of $acked missing, $alone acknowledged without the replica; gap in writes $g" test "$lost" = 0
  if [[ "$when" == before* ]]; then want="1//$old"; else want="/1/$r"; fi
  check "Primary killed $when: the round met its moment, and the right instance went on" "$seen" test "$short/$could/$(primary)" = "$want"
done

# --- 4. the primary is cut off but still runs -------------------------------
old="$(primary)"
uid="$(uid_of "$old")"
net_up "$old"
# One session, opened before the cut over the pod's own socket. `inside|n` is
# printed after that row's INSERT returned; an error before it means the row was
# not acknowledged. How the stream ended is read too: a stream that only broke
# off would hide what came after.
(for n in $(seq 8000); do
  printf 'INSERT INTO rehearsal_writes (src, n) VALUES (%s, %s);\n\\echo inside|%s\nSELECT pg_sleep(0.1);\n' "'inside'" "$n" "$n"
done) | (exec "${KUBECTL_CMD[@]}" -n "$NS" exec -i "$old" -c postgres -- sh -c "exec psql -X -q -At -d $DB 2>&1") >"$WORK/inside" 2>"$WORK/inside.err" &
inside=$!
wait_for 60 "the inside session's first row" grep -q '^inside|' "$WORK/inside"
# inside_acked: the rows of that session that were acknowledged.
inside_acked() { awk '/^inside\|/ {if (!bad) print; bad = 0; next} /ERROR|FATAL|PANIC|connection/ {bad = 1}' "$WORK/inside"; }
# The server ended the session, or the container it ran in stopped.
inside_ended() { grep -Eq 'terminating connection|server closed the connection|connection to server was lost' "$WORK/inside" ||
  grep -q 'command terminated with exit code' "$WORK/inside.err"; }
inside_past() { (($(inside_acked | wc -l) > $1)); }
wait_for 30 "the inside session still writing just before the cut" inside_past "$(inside_acked | wc -l | tr -d ' ')"
kill -0 "$inside" 2>/dev/null || die "the inside session ended before the cut"
t="$(ms)"
isolate "$old" "$(replica)"
log "$old is cut off"
at_cut="$(inside_acked | wc -l | tr -d ' ')"
wait_for 900 "a promoted replica while the old primary is cut off" promoted_from "$old"
up=$took
at_promotion="$(inside_acked | wc -l | tr -d ' ')"
wait_for 300 "writes on the new primary" writer_ok "$(ms)"
gap "$t"
nap 60
# Twice, so that a postgres seen between two starts does not pass.
if cannot_write "$old" && nap 20 && cannot_write "$old"; then fenced=1; else fenced=""; fi
check "Cut off: it was the same pod, without a network, all along" "$old" still_cut "$old" "$uid"
inside_acked >"$WORK/inside.acked"
at_end="$(wc -l <"$WORK/inside.acked" | tr -d ' ')"
count_lost
check "Cut off: no acknowledged row lost, the inside session's included" "$lost of $acked missing; promoted after $up s; gap in writes $g" test "$lost" = 0
check "Cut off: the session inside was writing at the cut, and its end was seen" "$at_cut rows by the cut; last it said: $(grep -v '^inside|' "$WORK/inside" | cat - "$WORK/inside.err" | grep . | tail -n 1 | tr '|' '/' | head -c 120)" eval '(( at_cut > 0 )) && inside_ended'
check "Cut off: the old primary acknowledged nothing after the promotion" "$at_cut rows acknowledged inside by the cut, $at_promotion by the promotion, $at_end a minute later" test "$at_end" = "$at_promotion"
check "Cut off: the old primary is not writable a minute after the promotion" "$how" test -n "$fenced"
heal "$old" "$uid"
wait_for 900 "the cut-off primary back as a replica" settled
note "Cut off: two instances in sync after the network came back" "$took s"
# Not waited for: if the session outlived the cut, it ended with its postgres.
kill "$inside" 2>/dev/null || true
disown -a
inside_acked >"$WORK/inside.acked"
at_end="$(wc -l <"$WORK/inside.acked" | tr -d ' ')"
count_lost
check "Cut off: nor did it acknowledge anything while it rejoined, and no row is missing" "$at_end rows acknowledged inside; $lost of $acked missing" test "$at_end/$lost" = "$at_promotion/0"

# --- 5. the replica goes ----------------------------------------------------
r="$(replica)"
t="$(ms)"
k delete pod "$r" --grace-period=0 --force >/dev/null 2>&1
nap 5
wait_for 600 "writes with the replica gone" writer_ok "$(ms)"
wait_for 900 "the replica back" settled
gap "$t"
note "Replica killed: longest gap in writes" "$g"
r="$(replica)"
uid="$(uid_of "$r")"
net_up "$r"
t="$(ms)"
isolate "$r" "$(primary)"
cut="$(ms)"
nap 120
writes >"$WORK/now" || die "cannot read the writer's log"
awk -v s="$((cut + 15000))" '$1 > s && $2 == "no" {f = 1} END {exit !f}' "$WORK/now" || [[ "$(writes | tail -n 1)" == *" ok "* ]] ||
  die "the writer stopped trying, so the cut's effect on writes is unknown"
stalled=1 st="no write was acknowledged from 15 s after the cut"
if awk -v s="$((cut + 15000))" '$1 > s && $2 == "ok" {f = 1} END {exit !f}' "$WORK/now"; then stalled="" st="writes went on"; fi
ready="$(k get pod "$r" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
# The exporter answers from a cache of up to 30 s.
waits=""
for _ in $(seq 12); do
  if over "$(primary)" cnpg_sync_commit_wait_oldest_seconds 60; then
    waits=1; break
  fi
  nap 5
done
waited="$(exported "$(primary)" cnpg_sync_commit_wait_oldest_seconds)" || waited="nothing"
still_cut "$r" "$uid" || die "the replica was replaced while cut off, so what writes did says nothing about the cut"
note "Replica cut off for 120 s" "$st; its pod's Ready: $ready"
check "The primary's exporter reports commits waiting for over a minute" "oldest, in seconds: $waited" test -n "$waits"
t2="$(ms)"
replace_replica restart >"$WORK/replace" 2>&1 || die "replace-replica.sh restart: $(tail -n 1 "$WORK/replace")"
wait_for 300 "writes after the cut-off replica's pod was deleted" writer_ok "$((t2 + 1000))"
up=$took
# The stall has to have lasted until the restart: no row in between.
writes >"$WORK/now" || die "cannot read the writer's log"
if awk -v s="$((cut + 15000))" -v e="$t2" '$1 > s && $1 < e && $2 == "ok" {f = 1} END {exit !f}' "$WORK/now"; then stalled=""; fi
wait_for 900 "a new replica" settled
gap "$t"
check "Replica cut off: replace-replica.sh restart ends the stall" "$up s after it; longest gap in writes $g" test -n "$stalled" -a "$up" -le 120

# --- 5b. the replica is away for too long -----------------------------------
kept="$(q "$(primary)" -c 'SHOW max_slot_wal_keep_size')"
keep_wal 64MB
P="$(primary)"
r="$(replica)"
fence "$r"
wait_for 180 "the fenced replica gone" gone_quiet
lose_slot() {
  bulk 400
  q "$P" -c CHECKPOINT >/dev/null
  slot_lost "$r"
}
wait_for 600 "the replica's slot lost, as the chart's metric tells it" lose_slot
unfence
t="$(ms)"
nap 90
ready="$(k get pod "$r" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')"
if writer_ok "$(($(ms) - 20000))"; then st="writes go on"; else st="writes hang"; fi
note "Replica back after its slot was lost, 90 s later" "$st; its pod's Ready: $ready; connected replicas: $(connected)"
told=""
for _ in $(seq 12); do
  if over "$P" cnpg_replica_slot_lost 0; then
    told=1; break
  fi
  nap 5
done
check "The primary's exporter reports the lost slot" "${told:+yes}" test -n "$told"
check "A lost slot does not mend itself" "the chart's metric still says lost" slot_lost "$r"
if replace_replica restart >"$WORK/replace" 2>&1; then refused=""; else refused=1; fi
check "replace-replica.sh restart refuses a lost slot" "$(tail -n 1 "$WORK/replace" | head -c 160)" test -n "$refused"
start=$(now)
replace_replica rebuild >"$WORK/replace" 2>&1 || die "replace-replica.sh rebuild: $(tail -n 1 "$WORK/replace")"
wait_for 1800 "the replica rebuilt and in sync" settled
up=$(($(now) - start))
drop_volumes 2
keep_wal "$kept"
gap "$t"
count_lost
check "Slot lost: replace-replica.sh rebuild brings a replica back" "$up s to two instances in sync; longest gap in writes $g; $lost of $acked missing" eval 'no_slot_lost && test "$lost" = 0 -a "$(primary)" = "$P"'

# --- 6. a long read on the replica ------------------------------------------
P="$(primary)"
r="$(replica)"
q "$P" -c "CREATE TABLE rehearsal_read AS SELECT g AS n FROM generate_series(1, 200000) g" >/dev/null
nap 5
start=$(now)
# One statement: it holds its snapshot, and its lock on the table, throughout.
q "$r" -c "SELECT count(*), max(length(s.x::text)) FROM rehearsal_read, (SELECT pg_sleep(290) AS x OFFSET 0) s" >"$WORK/read" 2>&1 &
rd=$!
nap 10
q "$P" -c "DELETE FROM rehearsal_read WHERE n % 2 = 0" -c "VACUUM rehearsal_read" -c "ALTER TABLE rehearsal_read ADD COLUMN x int" >/dev/null
lsn="$(q "$P" -c "SELECT pg_current_wal_lsn()")"
nap 60
held="$(q "$r" -c "SELECT pg_last_wal_receive_lsn() >= '$lsn' AND pg_last_wal_replay_lsn() < '$lsn'")"
lag="$(q "$r" -c "SELECT coalesce(extract(epoch FROM now() - pg_last_xact_replay_timestamp())::int, 0)")"
if wait "$rd"; then ok=1; else ok=""; fi
check "A 290 s read on the replica finishes while the primary locks and vacuums its table" "${ok:+finished} $(head -n 1 "$WORK/read" | tr '|' '/' | head -c 120) after $(($(now) - start)) s; the replica was $lag s behind a minute in" test -n "$ok"
check "That read met the lock: a minute in, the replica had received the ALTER and not applied it" "$held" test "$held" = t
wait_for 60 "the writer, still writing at the end" writer_ok "$(ms)"
gap "$((start * 1000))"
note "Writes during the long read" "longest gap $g"

# --- 7. what else a promoted instance must do -------------------------------
SCHED="SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'TimescaleDB Background Worker Scheduler'"
on_p="$(q "$P" -c "$SCHED")"
on_r="$(q "$r" -c "$SCHED")"
check "TimescaleDB's scheduler runs on the promoted primary, not on the replica" "primary $on_p, replica $on_r" test "$on_p" -ge 1 -a "$on_r" = 0
count_lost
check "At the end: no acknowledged row missing" "$lost of $acked" test "$lost" = 0

if ((${#failed[@]})); then verdict="**FAIL**: $(printf '%s; ' "${failed[@]}")"; else verdict="**PASS**"; fi
rep ""
rep "## Verdict: $verdict"
log "verdict: $verdict"
log "report: $REPORT"
((${#failed[@]} == 0)) || exit 1
[[ -z "${KEEP:-}" ]] || exit 0
drop_volumes 2
no_volumes() {
  local v
  v="$(our_volumes)" && [[ -z "${v// /}" ]]
}
# Not deleted in time: `finish` says what is left.
kc delete ns "$NS" --wait=true --timeout=10m >/dev/null || exit 3
for _ in $(seq 60); do
  if no_volumes; then
    gone=1; break
  fi
  nap 5
done
[[ -n "$gone" ]] || {
  log "the namespace is gone and its volumes are not: kubectl get pv | grep $NS"; exit 3
}
rep ""
rep "Namespace \`$NS\` deleted, its volumes with it."
