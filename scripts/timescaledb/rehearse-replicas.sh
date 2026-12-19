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
#   4. cut the primary's pod off the network while it still runs, with a
#      session open inside it that goes on writing, and check that nothing it
#      acknowledged is missing from the promoted replica;
#   5. kill the replica, then cut it off while its node still probes it as
#      well: how long writes stall, and that deleting its pod ends it;
#   6. a 290 s read on the replica while the primary locks and vacuums the
#      table it reads;
#   7. a report with a verdict; on a pass the namespace and its volumes go.
#
# A row counts as acknowledged only if psql reported the insert and no warning:
# a commit whose wait for the replica is cancelled returns a warning, not an
# error. Live is only read: its backup list and the backup Secret.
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
WORK="$(mktemp -d "${TMPDIR:-/tmp}/replica-rehearsal.XXXXXX")"

[[ "$NS" =~ ^db-replicas-[a-z0-9-]+$ ]] || { echo "NS must start with db-replicas-" >&2; exit 2; }
[[ "$ROUNDS" =~ ^[1-9]$ ]] || { echo "ROUNDS must be 1 to 9" >&2; exit 2; }

kc() { "${KUBECTL_CMD[@]}" "$@"; }
k() { kc -n "$NS" "$@"; }
now() { date +%s; }
ms() { echo $(( $(now) * 1000 )); }
nap() { [[ "$TICK" == 0 ]] || sleep "$1"; }
log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
rep() { printf '%s\n' "$*" >>"$REPORT"; }
failed=()
# check <name> <result text> <command...>: the command decides pass or fail.
check() { local name="$1" result="$2"; shift 2
  if "$@"; then rep "| $name | pass | $result |"; log "pass: $name: $result"
  else rep "| $name | **FAIL** | $result |"; failed+=("$name"); log "FAIL: $name: $result"; fi; }
note() { rep "| $1 | measured | $2 |"; log "$1: $2"; }
die() { log "STOP: $*"; rep ""; rep "**Stopped:** $*"; exit 1; }

ours="" gone=""
finish() {
  # Background jobs of a run that stopped early.
  jobs -p | xargs kill 2>/dev/null || true
  [[ -n "$ours" && -z "$gone" ]] || return 0
  k delete secret "$S3_SECRET" --ignore-not-found >/dev/null 2>&1 || true
  rep ""; rep "Still there for a look: namespace \`$NS\`. \`kubectl delete ns $NS\` removes it, and its volumes with it."
  log "left running: namespace $NS (report: $REPORT)"
}
trap finish EXIT

# --- the two specs, from the chart's own render -----------------------------
helm template t "$CHART" >"$WORK/render.yaml"
backup="$(kc -n "$LIVE_NS" get backups.postgresql.cnpg.io --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{range .items[*]}{.spec.cluster.name} {.status.phase} {.status.backupId}{"\n"}{end}' \
  | awk -v c="$LIVE" '$1 == c && $2 == "completed" && $3 != "" {id = $3} END {print id}')"
[[ -n "$backup" ]] || { echo "live has no completed backup to restore" >&2; exit 1; }
# spec before|after: `before` is one instance on dpi3 with the settings live
# has today; `after` is what the chart renders.
spec() { WORK="$WORK" python3 -I - "$1" "$NS" "$C" "$SIZE" "$backup" "$LIVE" "$DB" "$S3_SECRET" <<'PY'
import json, os, sys, yaml
which, ns, name, size, backup, live_name, db, secret = sys.argv[1:]
live = [d for d in yaml.safe_load_all(open(os.environ["WORK"] + "/render.yaml")) if d and d["kind"] == "Cluster"][0]["spec"]
store = live["backup"]["barmanObjectStore"]
assert store["s3Credentials"]["accessKeyId"]["name"] == secret, "the chart names another backup Secret"
spec = {k: live[k] for k in ("postgresql", "resources", "enableSuperuserAccess", "imageName",
                             "instances", "affinity", "smartShutdownTimeout")}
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

# --- helpers ----------------------------------------------------------------
q() { local pod="$1"; shift; k exec "$pod" -c postgres -- psql -X -v ON_ERROR_STOP=1 -At -d "$DB" "$@"; }
primary() { k get cluster "$C" -o jsonpath='{.status.currentPrimary}'; }
replica() { k get pod -l "cnpg.io/cluster=$C,cnpg.io/instanceRole=replica" -o jsonpath='{.items[0].metadata.name}'; }
node_of() { k get pod "$1" -o jsonpath='{.spec.nodeName}'; }
uid_of() { k get pod "$1" -o jsonpath='{.metadata.uid}'; }
started() { q "$1" -c 'SELECT pg_postmaster_start_time()'; }
# wait_for <seconds> <what> <command...>: sets `took`, the seconds it took.
took=0
wait_for() { local limit="$1" what="$2" start; shift 2; start=$(now)
  until "$@" >/dev/null 2>&1; do
    (( $(now) - start < limit )) || die "$what: not after ${limit}s"
    sleep "$TICK"
  done; took=$(( $(now) - start )); }
healthy() { [[ "$(k get cluster "$C" -o jsonpath='{.status.phase}/{.status.readyInstances}')" == "Cluster in healthy state/$1" ]]; }
in_sync() { [[ "$(q "$(primary)" -c "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND sync_state IN ('quorum', 'sync')")" == 1 ]]; }
# Failover is allowed only once the primary has filled this in (again).
quorum_known() { [[ "$(k get failoverquorum "$C" -o jsonpath='{.status.standbyNumber}')" == 1 ]]; }
settled() { healthy 2 && in_sync && quorum_known; }
promoted_from() { local p; p="$(primary)"; [[ -n "$p" && "$p" != "$1" && "$(q "$p" -c 'SELECT pg_is_in_recovery()')" == f ]]; }

# The writer: one new connection and one row at a time through the -rw
# service, logged as `<epoch ms> ok|no <n> [why]`. On dpi1, away from both instances.
writer_up() { local image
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
            if out=\$(timeout 5 psql -X -At -c "INSERT INTO rehearsal_writes (src, n) VALUES ('svc', \$n)" 2>&1) && [ "\$out" = "INSERT 0 1" ]
            then echo "\$(date +%s%3N) ok \$n"; else echo "\$(date +%s%3N) no \$n \$(echo \$out | head -c 200)"; fi
            sleep 0.1
          done
YAML
  for _ in $(seq 60); do if writer_ok 0 2>/dev/null; then return 0; fi; nap 2; done
  die "the writer has saved no row; its last try: $(writes 2>&1 | tail -n 1)"; }
# The whole log each time: a run is some thousands of short lines.
writes() { k logs writer --tail=-1; }
# writer_ok <ms>: a row was acknowledged after that time.
writer_ok() { writes >"$WORK/now" && awk -v s="$1" '$1 > s && $2 == "ok" {f = 1} END {exit !f}' "$WORK/now"; }
# gap <from ms>: the longest time between two acknowledged rows since then.
gap() { writes | awk -v s="$1" '$2 == "ok" {if (p && $1 >= s && $1 - p > m) m = $1 - p; p = $1} END {printf "%.1f s", m / 1000}'; }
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
  lost="$(LC_ALL=C comm -23 "$WORK/acked" "$WORK/stored" | wc -l | tr -d ' ')"; }

# net_up <pod>: adds a container with NET_ADMIN to the pod's own network.
net_up() { local pod="$1"
  k get pod "$pod" -o json | NET_IMAGE="$NET_IMAGE" python3 -I -c '
import json, os, sys
p = json.load(sys.stdin)
p["spec"].setdefault("ephemeralContainers", []).append({
    "name": "net", "image": os.environ["NET_IMAGE"], "command": ["sh", "-c", "trap \"exit 0\" TERM; sleep 7200 & wait"],
    "securityContext": {"runAsUser": 0, "runAsNonRoot": False, "capabilities": {"add": ["NET_ADMIN"]}}})
print(json.dumps(p))' | kc replace --raw "/api/v1/namespaces/$NS/pods/$pod/ephemeralcontainers" -f - >/dev/null
  wait_for 120 "the network tool in $pod" net "$pod" ip route; }
net() { local pod="$1"; shift; k exec "$pod" -c net -- "$@" </dev/null; }
# port <pod> <host> <port>: `open` or `closed`, seen from the pod; fails when
# the tool did not run, which says nothing about the port.
port() { local o; o="$(net "$1" sh -c "nc -w 3 -z $2 $3 2>/dev/null && echo open || echo closed" | tr -d '\r')" || return 1
  [[ "$o" == open || "$o" == closed ]] && echo "$o"; }
# isolate <pod> <the other instance>: takes away the pod's routes beyond its
# own node's bridge. The kubelet's probes still reach it, and `kubectl exec`
# does not use its network.
routes=""
isolate() { local pod="$1" peer r left
  peer="$(k get pod "$2" -o jsonpath='{.status.podIP}')"
  routes="$(net "$pod" ip route | tr -d '\r' | grep ' via ')" || die "$pod has no routes to cut"
  [[ "$(port "$pod" "$API" 443)/$(port "$pod" "$peer" 5432)" == open/open ]] || die "$pod does not reach the API server and $2 before the cut, so the cut would prove nothing"
  while IFS= read -r r; do net "$pod" ip route del "${r%% *}"; done <<<"$routes"
  left="$(net "$pod" ip route)" || die "cannot read the routes of $pod after the cut"
  ! grep -q ' via ' <<<"$left" || die "$pod still has a way out after the cut"
  [[ "$(port "$pod" "$API" 443)/$(port "$pod" "$peer" 5432)" == closed/closed ]] || die "$pod is not shown to be cut off"; }
# still_cut <pod> <uid>: the same pod, and still without a way out.
still_cut() { local left; [[ "$(uid_of "$1")" == "$2" ]] && left="$(net "$1" ip route)" && ! grep -q ' via ' <<<"$left"; }
# cannot_write <pod>: passes only on something seen, never on a failed look.
# Sets `how`.
how=""
cannot_write() { local s l
  s="$(k exec "$1" -c postgres -- psql -X -At -d "$DB" -c 'SELECT pg_is_in_recovery()' 2>/dev/null)" || s=""
  case "$s" in t) how="it is in recovery"; return 0;; f) how="it takes writes"; return 1;; esac
  l="$(net "$1" netstat -ltn)" || { how="unknown: neither postgres nor the pod's sockets could be read"; return 1; }
  [[ "$l" == *"Local Address"* ]] || { how="unknown: netstat printed no table"; return 1; }
  if grep -Eq ':5432[[:space:]]' <<<"$l"; then how="unknown: postgres listens and did not answer"; return 1; fi
  how="postgres is not running there: nothing listens on 5432"; }
# heal <pod>: gives them back; a pod that was replaced has its own already.
heal() { local pod="$1" r dst gw
  net "$pod" true 2>/dev/null || { log "$pod was replaced while cut off"; return 0; }
  while IFS= read -r r; do read -r dst _ gw _ <<<"$r"
    net "$pod" ip route add "$dst" via "$gw"; done <<<"$routes"; }

# ---------------------------------------------------------------------------
before="$(spec before)"; after="$(spec after)"
API="$(kc -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')"
[[ -n "$API" ]] || { echo "cannot read the API server's address" >&2; exit 1; }
: >"$REPORT"
rep "# Replica rehearsal, $(date -u +%Y-%m-%dT%H:%MZ)"; rep ""
rep "Namespace \`$NS\`, backup \`$backup\`, $ROUNDS rounds."; rep ""
rep "| What | Result | Detail |"; rep "|---|---|---|"
log "report: $REPORT"

kc create ns "$NS" >/dev/null || die "cannot create $NS (it must not exist yet)"
ours=1
# From one Secret to the other through the pipe, never printed.
kc -n "$LIVE_NS" get secret "$S3_SECRET" -o json | NS="$NS" python3 -I -c '
import json, os, sys
s = json.load(sys.stdin)
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "metadata": {"name": s["metadata"]["name"], "namespace": os.environ["NS"]},
                  "data": {k: s["data"][k] for k in ("ACCESS_KEY_ID", "ACCESS_SECRET_KEY")}}))' | k apply -f - >/dev/null
log "restoring the backup (about 5 minutes)"
k apply -f - >/dev/null <<<"$before"
wait_for 1800 "the restore" healthy 1
note "Restore to one healthy instance" "$took s"
k delete secret "$S3_SECRET" >/dev/null
# Volumes of this class are Retain; the scratch ones are to go with the namespace.
drop_volumes() { local pv
  for pv in $(kc get pv -o jsonpath="{range .items[?(@.spec.claimRef.namespace=='$NS')]}{.metadata.name}{' '}{end}"); do
    kc patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' >/dev/null; done; }
drop_volumes
P="$(primary)"
q "$P" -c "CREATE TABLE rehearsal_writes (src text, n bigint, at timestamptz DEFAULT clock_timestamp(), PRIMARY KEY (src, n))" >/dev/null
writer_up

# --- 2. the live change -----------------------------------------------------
log "applying the chart's replica settings"
uid="$(uid_of "$P")"; pm="$(started "$P")"; t="$(ms)"
: >"$WORK/top"
(while sleep 10; do kc top node dpi3 --no-headers || true; done >"$WORK/top" 2>/dev/null) & top=$!
k apply -f - >/dev/null <<<"$after" || die "the operator refused the chart's settings"
wait_for 1800 "two healthy instances, in sync" settled
kill "$top" 2>/dev/null || true; wait "$top" 2>/dev/null || true
drop_volumes
note "Settings applied, to two instances in sync" "$took s; dpi3 CPU peak $(awk '{sub("%", "", $3); if ($3 + 0 > m) m = $3 + 0} END {print m + 0}' "$WORK/top")%"
P="$(primary)"
if [[ "$(uid_of "$P")" != "$uid" ]]; then how="its pod was replaced"
elif [[ "$(started "$P")" != "$pm" ]]; then how="postgres restarted in place"
else how="it did not restart"; fi
note "The primary during that change" "$how; longest gap in writes $(gap "$t")"
nodes="$( (node_of "$P"; echo; node_of "$(replica)"; echo) | sort | xargs)"
check "One instance on each of dpi2 and dpi3" "$nodes" test "$nodes" = "dpi2 dpi3"

# --- 3. the primary dies ----------------------------------------------------
for i in $(seq "$ROUNDS"); do
  wait_for 900 "settled before round $i" settled
  old="$(primary)"; t="$(ms)"; start=$(now)
  k delete pod "$old" --grace-period=0 --force >/dev/null 2>&1
  wait_for 600 "a promoted replica" promoted_from "$old"; up=$took
  wait_for 300 "writes after the failover" writer_ok "$(ms)"
  count_lost
  check "Round $i: no acknowledged row lost" "$lost of $acked missing; promoted after $up s; gap in writes $(gap "$t")" test "$lost" = 0
  wait_for 900 "the old primary back as a replica" settled
  note "Round $i: two instances in sync again" "$(( $(now) - start )) s after the kill"
done

# --- 4. the primary is cut off but still runs -------------------------------
old="$(primary)"; uid="$(uid_of "$old")"; net_up "$old"
# One session, opened before the cut over the pod's own socket. `inside|n` is
# printed after that row's INSERT returned; anything else printed before it (a
# commit that did not reach the replica, an error) means it was not
# acknowledged.
(for n in $(seq 8000); do
   printf 'INSERT INTO rehearsal_writes (src, n) VALUES (%s, %s);\n\\echo inside|%s\nSELECT pg_sleep(0.1);\n' "'inside'" "$n" "$n"
 done) | (exec "${KUBECTL_CMD[@]}" -n "$NS" exec -i "$old" -c postgres -- sh -c "exec psql -X -q -At -d $DB 2>&1") >"$WORK/inside" 2>/dev/null & inside=$!
wait_for 60 "the inside session's first row" grep -q '^inside|' "$WORK/inside"
# inside_acked: the rows of that session that were acknowledged.
inside_acked() { awk '/^inside\|/ {if (!bad) print; bad = 0; next} NF {bad = 1}' "$WORK/inside"; }
t="$(ms)"; isolate "$old" "$(replica)"; log "$old is cut off"
at_cut="$(inside_acked | wc -l | tr -d ' ')"
wait_for 900 "a promoted replica while the old primary is cut off" promoted_from "$old"; up=$took
at_promotion="$(inside_acked | wc -l | tr -d ' ')"
wait_for 300 "writes on the new primary" writer_ok "$(ms)"
g="$(gap "$t")"
nap 60
if cannot_write "$old"; then fenced=1; else fenced=""; fi
check "Cut off: it was the same pod, without a network, all along" "$old" still_cut "$old" "$uid"
inside_acked >"$WORK/inside.acked"; at_end="$(wc -l <"$WORK/inside.acked" | tr -d ' ')"
count_lost
check "Cut off: no acknowledged row lost, the inside session's included" "$lost of $acked missing; promoted after $up s; gap in writes $g" test "$lost" = 0
check "Cut off: the old primary acknowledged nothing after the promotion" "$at_cut rows acknowledged inside by the cut, $at_promotion by the promotion, $at_end a minute later" test "$at_end" = "$at_promotion"
check "Cut off: the old primary is not writable a minute after the promotion" "$how" test -n "$fenced"
heal "$old"
wait_for 900 "the cut-off primary back as a replica" settled
note "Cut off: two instances in sync after the network came back" "$took s"
# Not waited for: if the session outlived the cut, it ended with its postgres.
kill "$inside" 2>/dev/null || true; disown -a
inside_acked >"$WORK/inside.acked"; at_end="$(wc -l <"$WORK/inside.acked" | tr -d ' ')"
count_lost
check "Cut off: nor did it acknowledge anything while it rejoined, and no row is missing" "$at_end rows acknowledged inside; $lost of $acked missing" test "$at_end/$lost" = "$at_promotion/0"

# --- 5. the replica goes ----------------------------------------------------
r="$(replica)"; t="$(ms)"; k delete pod "$r" --grace-period=0 --force >/dev/null 2>&1
nap 5; wait_for 600 "writes with the replica gone" writer_ok "$(ms)"
wait_for 900 "the replica back" settled
note "Replica killed: longest gap in writes" "$(gap "$t")"
r="$(replica)"; uid="$(uid_of "$r")"; net_up "$r"; t="$(ms)"; isolate "$r" "$(primary)"
nap 120
if writer_ok "$(( $(ms) - 30000 ))"; then st="writes were going on"; else st="writes were stalled"; fi
still_cut "$r" "$uid" || die "the replica was replaced while cut off, so what writes did says nothing about the cut"
note "Replica cut off for 120 s, its node still reporting it ready" "$st at the end of it"
t2="$(ms)"; k delete pod "$r" --grace-period=0 --force >/dev/null 2>&1
wait_for 300 "writes after the cut-off replica's pod was deleted" writer_ok "$(( t2 + 1000 ))"; up=$took
wait_for 900 "a new replica" settled
check "Replica cut off: deleting its pod lets writes go on" "$up s after it; longest gap in writes $(gap "$t")" test "$up" -le 120

# --- 6. a long read on the replica ------------------------------------------
P="$(primary)"; r="$(replica)"
q "$P" -c "CREATE TABLE rehearsal_read AS SELECT g AS n FROM generate_series(1, 200000) g" >/dev/null
nap 5; start=$(now)
# One statement: it holds its snapshot, and its lock on the table, throughout.
q "$r" -c "SELECT count(*), max(length(s.x::text)) FROM rehearsal_read, (SELECT pg_sleep(290) AS x OFFSET 0) s" >"$WORK/read" 2>&1 & rd=$!
nap 10
q "$P" -c "DELETE FROM rehearsal_read WHERE n % 2 = 0" -c "VACUUM rehearsal_read" -c "ALTER TABLE rehearsal_read ADD COLUMN x int" >/dev/null
nap 60; lag="$(q "$r" -c "SELECT coalesce(extract(epoch FROM now() - pg_last_xact_replay_timestamp())::int, 0)")"
if wait "$rd"; then ok=1; else ok=""; fi
check "A 290 s read on the replica finishes while the primary locks and vacuums its table" "${ok:+finished} $(head -n 1 "$WORK/read" | tr '|' '/' | head -c 120) after $(( $(now) - start )) s; the replica was $lag s behind a minute in" test -n "$ok"
check "That read met the lock: replay was held back" "$lag s" test "${lag:-0}" -ge 30
note "Writes during the long read" "longest gap $(gap "$(( start * 1000 ))")"

# --- 7. what else a promoted instance must do -------------------------------
SCHED="SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'TimescaleDB Background Worker Scheduler'"
on_p="$(q "$P" -c "$SCHED")"; on_r="$(q "$r" -c "$SCHED")"
check "TimescaleDB's scheduler runs on the promoted primary, not on the replica" "primary $on_p, replica $on_r" test "$on_p" -ge 1 -a "$on_r" = 0
count_lost; check "At the end: no acknowledged row missing" "$lost of $acked" test "$lost" = 0

if (( ${#failed[@]} )); then verdict="**FAIL**: $(printf '%s; ' "${failed[@]}")"; else verdict="**PASS**"; fi
rep ""; rep "## Verdict: $verdict"
if [[ -z "${KEEP:-}" ]] && (( ${#failed[@]} == 0 )); then
  drop_volumes
  if kc delete ns "$NS" --wait=true --timeout=10m >/dev/null; then gone=1
    rep ""; rep "Namespace \`$NS\` deleted, its volumes with it."; fi
  # Not deleted in time: `finish` says what is left.
fi
log "verdict: $verdict"
log "report: $REPORT"
(( ${#failed[@]} == 0 ))
