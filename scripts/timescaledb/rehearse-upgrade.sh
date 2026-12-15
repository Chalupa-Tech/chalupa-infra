#!/usr/bin/env bash
# Rehearses a TimescaleDB update of the market database on a copy, never on
# the live cluster (steps 4 to 7 of chalupa-brain
# workstreams/platform/briefs/2026-12-database-upgrades.md):
#
#   1. restore the newest backup into a scratch namespace, on the new image,
#      pinned to a Longhorn node, with no backup section (so nothing is
#      archived over the live cluster's backups);
#   2. pre-flight: the checks a newer TimescaleDB refuses to update past;
#   3. ALTER EXTENSION timescaledb UPDATE as a session's first command, timed;
#      a job run before and after the instance restart that follows it;
#   4. after it: row counts per hypertable unchanged, one compression and one
#      retention job run by hand, every continuous aggregate refreshed, the
#      pending migration in a transaction that rolls back, newest times
#      compared with live;
#   5. with TRIXIE_IMAGE, the copy then moved onto the next Debian release's
#      image (the one whose packages start after the old version), timed;
#   6. with DATABASE_RESOURCE=1, a second fresh restore updated through a
#      CloudNativePG Database resource's `extensions:` instead;
#   7. a report, then the scratch clusters are deleted.
#
# Every live query is a read (extversion, max(time) per hypertable).
# Volumes of class longhorn-database are Retain: the PVs and Longhorn volumes
# the copies leave are listed at the end, for the operator to delete.
#
# Usage: IMAGE=<repo>:<tag>@sha256:<digest> [TRIXIE_IMAGE=<same form>] [MIGRATION=<file.sql>] \
#          [NODE=dpi2] [NS=db-upgrade-scratch] [DATABASE_RESOURCE=1] \
#          [KEEP=1] [REPORT=<file>] scripts/timescaledb/rehearse-upgrade.sh
# Needs kubectl on the cluster, python3, and rights to create a namespace,
# Clusters, Databases and a Secret in it.
set -euo pipefail

: "${IMAGE:?IMAGE=<repo>:<tag>@sha256:<digest> of the new image}"
NS="${NS:-db-upgrade-scratch}"
NODE="${NODE:-dpi2}"
LIVE_NS=schwab-ddowell
LIVE_POD=timescaledb-1
DB=market
SIZE="${SIZE:-20Gi}"
REPORT="${REPORT:-${TMPDIR:-/tmp}/timescaledb-rehearsal-$(date -u +%Y%m%dT%H%M%SZ).md}"
MIGRATION="${MIGRATION:-}"

[[ "$IMAGE" =~ ^[a-z0-9./_-]+:[0-9]+[A-Za-z0-9._-]*@sha256:[0-9a-f]{64}$ ]] \
  || { echo "IMAGE must be <repo>:<tag starting with the major>@sha256:<digest>, the form CloudNativePG accepts" >&2; exit 2; }
[[ -z "${TRIXIE_IMAGE:-}" || "$TRIXIE_IMAGE" =~ ^[a-z0-9./_-]+:[0-9]+[A-Za-z0-9._-]*@sha256:[0-9a-f]{64}$ ]] \
  || { echo "TRIXIE_IMAGE must be <repo>:<tag starting with the major>@sha256:<digest>" >&2; exit 2; }
[[ "$NS" != "$LIVE_NS" ]] || { echo "NS must not be the live namespace" >&2; exit 2; }
case "$NODE" in dpi1|dpi2|dpi3) ;; *) echo "NODE must be dpi1, dpi2 or dpi3 (Longhorn does not place strict-local replicas on tpi1)" >&2; exit 2 ;; esac
[[ -z "$MIGRATION" || -f "$MIGRATION" ]] || { echo "MIGRATION $MIGRATION is not a file" >&2; exit 2; }

T0=$(date +%s)
now() { date +%s; }
log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
rep() { printf '%s\n' "$*" >>"$REPORT"; }
step() { rep "| $1 | $2 s |"; log "$1: $2 s"; }
die() { log "STOP: $*"; rep ""; rep "**Stopped:** $*"; exit 1; }

# psql in a pod. -X and one -c per call: each call is its own session.
q() { local ns="$1" pod="$2"; shift 2
  kubectl -n "$ns" exec "$pod" -c postgres -- psql -X -v ON_ERROR_STOP=1 -At -d "$DB" "$@"; }
live() { q "$LIVE_NS" "$LIVE_POD" -c "$1"; }

# Waits until the Cluster reports healthy; prints the seconds taken.
wait_healthy() { local name="$1" limit="${2:-1800}" start; start=$(now)
  while :; do
    phase="$(kubectl -n "$NS" get cluster "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == "Cluster in healthy state" ]] && break
    (( $(now) - start < limit )) || die "$name not healthy after ${limit}s (phase: $phase)"
    sleep 3
  done
  echo $(( $(now) - start ))
}
wait_pod_running() { local pod="$1" limit="${2:-900}" start; start=$(now)
  until [[ "$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)" == Running ]]; do
    (( $(now) - start < limit )) || die "$pod not running after ${limit}s"
    sleep 2
  done
  echo $(( $(now) - start ))
}

cluster_yaml() { cat <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $1
  namespace: $NS
  labels: {app.kubernetes.io/part-of: timescaledb-rehearsal}
spec:
  instances: 1
  imageName: $IMAGE
  enableSuperuserAccess: true
  primaryUpdateMethod: restart
  postgresql:
    shared_preload_libraries: [timescaledb]
  affinity:
    nodeSelector:
      kubernetes.io/hostname: $NODE
  storage:
    size: $SIZE
    storageClass: longhorn-database
  resources:
    requests: {cpu: 100m, memory: 512Mi}
    limits: {memory: 1Gi}
  bootstrap:
    recovery:
      source: live
      database: $DB
      owner: marketstore
  # No backup section: the copy archives nothing.
  externalClusters:
    - name: live
      barmanObjectStore:
        destinationPath: s3://cnpg-backups/
        endpointURL: http://192.168.2.51:9000
        serverName: timescaledb
        s3Credentials:
          accessKeyId: {name: timescaledb-backup-s3, key: ACCESS_KEY_ID}
          secretAccessKey: {name: timescaledb-backup-s3, key: ACCESS_SECRET_KEY}
        wal: {compression: gzip, maxParallel: 4}
EOF
}

# Restores a copy named $1 and records its timings.
restore() { local name="$1" start; start=$(now)
  cluster_yaml "$name" | kubectl apply -f - >/dev/null
  # The recovery pod first, then the instance.
  local t_pod=""
  for _ in $(seq 300); do
    pod="$(kubectl -n "$NS" get pod -l "cnpg.io/cluster=$name" -o name 2>/dev/null | head -n 1)"
    if [[ -n "$pod" ]]; then t_pod=$(wait_pod_running "${pod#pod/}"); break; fi
    sleep 2
  done
  [[ -n "$t_pod" ]] || die "$name: no pod after 10 minutes"
  step "$name: apply to first pod running" "$(( $(now) - start ))"
  wait_healthy "$name" >/dev/null
  step "$name: apply to cluster healthy (restore and WAL replay)" "$(( $(now) - start ))"
}

ext() { q "$NS" "$1" -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'"; }

# Hypertables and their time column, user tables only.
hypertables() { q "$NS" "$1" -c "SELECT format('%I.%I|%I', hypertable_schema, hypertable_name, column_name) FROM timescaledb_information.dimensions WHERE dimension_number = 1 AND hypertable_schema = 'public' ORDER BY 1"; }
counts() { local pod="$1" line t c
  while IFS= read -r line; do t="${line%|*}"; c="${line#*|}"
    printf '%s|%s\n' "$t" "$(q "$NS" "$pod" -c "SELECT count(*) || '|' || coalesce(max($c)::text, '') FROM $t")"
  done < <(hypertables "$pod")
}

# ---------------------------------------------------------------------------
: >"$REPORT"
rep "# TimescaleDB update rehearsal, $(date -u +%Y-%m-%dT%H:%MZ)"
rep ""
rep "- Image: \`$IMAGE\`"
rep "- Copy: namespace \`$NS\`, node \`$NODE\`, volume $SIZE \`longhorn-database\`"
rep "- Live: \`$(live "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")\` on $(live "SELECT current_setting('server_version')")"
newest_backup="$(kubectl -n "$LIVE_NS" get backups.postgresql.cnpg.io --sort-by=.metadata.creationTimestamp -o jsonpath='{range .items[*]}{.metadata.name} {.status.phase} {.status.stoppedAt}{"\n"}{end}' | awk '$2 == "completed"' | tail -n 1)"
rep "- Newest completed backup: \`$newest_backup\`"
rep ""

log "namespace $NS and the backup credentials"
kubectl get ns "$NS" >/dev/null 2>&1 || kubectl create ns "$NS" >/dev/null
[[ -z "$(kubectl -n "$NS" get clusters.postgresql.cnpg.io -o name)" ]] || die "$NS already holds a Cluster; delete it first"
# The values go from one Secret to the other through the pipe, never printed.
kubectl -n "$LIVE_NS" get secret timescaledb-backup-s3 -o json | python3 -I -c '
import json, sys
s = json.load(sys.stdin)
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": s.get("type", "Opaque"),
                  "metadata": {"name": s["metadata"]["name"], "namespace": sys.argv[1]},
                  "data": {k: s["data"][k] for k in ("ACCESS_KEY_ID", "ACCESS_SECRET_KEY")}}))' "$NS" \
  | kubectl apply -f - >/dev/null

rep "## Timings"
rep ""
rep "| Step | Time |"
rep "|---|---|"

C=rehearsal
P="$C-1"
restore "$C"
installed="$(ext "$P")"
target="$(q "$NS" "$P" -c "SELECT default_version FROM pg_available_extensions WHERE name = 'timescaledb'")"
log "copy at $installed; the image's default is $target"
[[ "$installed" != "$target" ]] || die "the copy is already at $target"

# Pre-flight: hypercore tables (2.22 refuses the update while any exist),
# unfinalized continuous aggregates (2.25 removed the old format), bloom
# sparse indexes (2.27 refuses one on an int2 column).
hypercore="$(q "$NS" "$P" -c "SELECT count(*) FROM pg_class c JOIN pg_am a ON a.oid = c.relam WHERE a.amname = 'hypercore'")"
unfinal="$(q "$NS" "$P" -c "SELECT count(*) FROM timescaledb_information.continuous_aggregates WHERE NOT finalized")"
bloom="$(q "$NS" "$P" -c "SELECT count(*) FROM pg_attribute WHERE attname LIKE '\_ts\_meta\_v2\_bloom%' AND NOT attisdropped")"
shape="$(q "$NS" "$P" -c "SELECT (SELECT count(*) FROM timescaledb_information.hypertables) || ' hypertables, ' || (SELECT count(*) FROM timescaledb_information.chunks) || ' chunks (' || (SELECT count(*) FROM timescaledb_information.chunks WHERE is_compressed) || ' compressed), ' || (SELECT count(*) FROM timescaledb_information.continuous_aggregates) || ' continuous aggregates, ' || (SELECT count(*) FROM timescaledb_information.jobs) || ' jobs'")"

# Migration on the old version, expected to be refused (the reason for the update).
mig_before="n/a"
if [[ -n "$MIGRATION" ]]; then
  if out="$( { echo 'BEGIN;'; cat "$MIGRATION"; echo 'ROLLBACK;'; } | kubectl -n "$NS" exec -i "$P" -c postgres -- psql -X -v ON_ERROR_STOP=1 -q -d "$DB" 2>&1)"; then
    mig_before="applies (rolled back)"
  else
    mig_before="refused: $(grep -m1 -E 'ERROR' <<<"$out" || tail -n 1 <<<"$out")"
  fi
fi

log "row counts before the update"
counts "$P" >"$REPORT.before"

# A blocked or failing update leaves the version in place: ALTER EXTENSION is
# one transaction (brief, "Phase 132 must measure", item 4).
start=$(now)
if out="$(q "$NS" "$P" -c "ALTER EXTENSION timescaledb UPDATE TO '$target'" 2>&1)"; then upd=ok; else upd="failed: $out"; fi
t_update=$(( $(now) - start ))
step "ALTER EXTENSION timescaledb UPDATE TO '$target'" "$t_update"
after_update="$(ext "$P")"
[[ "$upd" == ok ]] || die "the update failed ($upd); the copy is at $after_update"
[[ "$after_update" == "$target" ]] || die "the update returned but the copy is at $after_update"

# Before the restart: a new session, and the background workers still running
# the old library. Run the cheapest real job and read the log for errors.
light_job="$(q "$NS" "$P" -c "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name = 'policy_refresh_continuous_aggregate' ORDER BY schedule_interval LIMIT 1")"
if out="$(q "$NS" "$P" -c "CALL run_job($light_job)" 2>&1)"; then pre_restart="job $light_job ran"; else pre_restart="job $light_job failed: $out"; fi
pre_restart_log="$(kubectl -n "$NS" logs "$P" -c postgres --since=10m 2>/dev/null | grep -ciE '"error_severity":"(ERROR|FATAL|PANIC)"' || true)"

started() { q "$NS" "$P" -c "SELECT pg_postmaster_start_time()" 2>/dev/null || true; }
was="$(started)"
start=$(now)
kubectl -n "$NS" annotate cluster "$C" --overwrite "kubectl.kubernetes.io/restartedAt=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null
# CloudNativePG restarts the instance (a new pod, or postgres in place): wait
# for the postmaster's start time to change, then for the cluster to be healthy.
until s="$(started)"; [[ -n "$s" && "$s" != "$was" ]]; do
  (( $(now) - start < 600 )) || die "$P did not restart within 600 s"
  sleep 1
done
wait_healthy "$C" >/dev/null
step "instance restart after the update (annotate to healthy)" "$(( $(now) - start ))"

log "post-update checks"
counts "$P" >"$REPORT.after"
rows_same=yes
if ! diff <(cut -d'|' -f1,2 "$REPORT.before") <(cut -d'|' -f1,2 "$REPORT.after") >"$REPORT.diff"; then rows_same=no; fi

comp_job="$(q "$NS" "$P" -c "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' ORDER BY job_id LIMIT 1")"
ret_job="$(q "$NS" "$P" -c "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name LIKE '%retention%' ORDER BY job_id LIMIT 1")"
run() { local id="$1" s; s=$(now)
  if out="$(q "$NS" "$P" -c "CALL run_job($id)" 2>&1)"; then echo "ok in $(( $(now) - s )) s"; else echo "failed: $(tail -n 1 <<<"$out")"; fi; }
comp_res="$(run "$comp_job")"
ret_res="$(run "$ret_job")"
cagg_res=""
while IFS= read -r v; do
  s=$(now)
  if out="$(q "$NS" "$P" -c "CALL refresh_continuous_aggregate('$v', now() - INTERVAL '3 days', now())" 2>&1)"; then
    cagg_res+="$v ok in $(( $(now) - s )) s; "
  else
    cagg_res+="$v failed: $(tail -n 1 <<<"$out"); "
  fi
done < <(q "$NS" "$P" -c "SELECT format('%I.%I', view_schema, view_name) FROM timescaledb_information.continuous_aggregates ORDER BY 1")
job_errors="$(q "$NS" "$P" -c "SELECT count(*) FROM timescaledb_information.job_errors WHERE start_time > now() - INTERVAL '30 minutes'")"

mig_after="n/a"
if [[ -n "$MIGRATION" ]]; then
  if out="$( { echo 'BEGIN;'; cat "$MIGRATION"; echo 'ROLLBACK;'; } | kubectl -n "$NS" exec -i "$P" -c postgres -- psql -X -v ON_ERROR_STOP=1 -q -d "$DB" 2>&1)"; then
    mig_after="applies (rolled back)"
  else
    mig_after="refused: $(grep -m1 -E 'ERROR' <<<"$out" || tail -n 1 <<<"$out")"
  fi
fi

# The second image change: once the copy is at the target, onto the image for
# the next Debian release (whose packages do not reach back to the old version).
trixie_res="not tried (TRIXIE_IMAGE unset)"
if [[ -n "${TRIXIE_IMAGE:-}" ]]; then
  was="$(started)"
  start=$(now)
  kubectl -n "$NS" patch cluster "$C" --type merge -p "{\"spec\":{\"imageName\":\"$TRIXIE_IMAGE\"}}" >/dev/null
  until s="$(started)"; [[ -n "$s" && "$s" != "$was" ]]; do
    (( $(now) - start < 900 )) || die "$P did not restart onto $TRIXIE_IMAGE within 900 s"
    sleep 1
  done
  t_switch=$(( $(now) - start ))
  wait_healthy "$C" >/dev/null
  step "image change to the next release (patch to postgres up; healthy)" "$t_switch; $(( $(now) - start ))"
  running="$(kubectl -n "$NS" get pod "$P" -o jsonpath='{.status.containerStatuses[?(@.name=="postgres")].imageID}')"
  counts "$P" >"$REPORT.trixie"
  same=yes; diff <(cut -d'|' -f1,2 "$REPORT.after") <(cut -d'|' -f1,2 "$REPORT.trixie") >/dev/null || same=no
  trixie_res="extension at $(ext "$P"), $(q "$NS" "$P" -c "SELECT current_setting('server_version')"); row counts unchanged: $same; compression job $comp_job: $(run "$comp_job"); running ${running##*@}"
fi

# Newest time per hypertable, the copy against live. The copy is a restore of
# the archive, so up to one WAL segment (archive_timeout 5 min) behind.
lag_rows=""
while IFS='|' read -r t n newest; do
  c="$(grep -F "$t|" < <(hypertables "$P") | head -n 1 | cut -d'|' -f2)"
  lnew="$(live "SELECT coalesce(max($c)::text, '') FROM $t")"
  lag_rows+="| \`$t\` | $n | $newest | $lnew |"$'\n'
done <"$REPORT.after"

# ---------------------------------------------------------------------------
db_res="not tried (DATABASE_RESOURCE unset)"
if [[ -n "${DATABASE_RESOURCE:-}" ]]; then
  C2=rehearsal-db
  P2="$C2-1"
  restore "$C2"
  [[ "$(ext "$P2")" == "$installed" ]] || die "$C2 is not at $installed"
  start=$(now)
  kubectl apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata: {name: $C2-market, namespace: $NS}
spec:
  cluster: {name: $C2}
  name: $DB
  owner: postgres
  ensure: present
  databaseReclaimPolicy: retain
  extensions:
    - name: timescaledb
      ensure: present
      version: '$target'
EOF
  applied=""
  for _ in $(seq 100); do
    applied="$(kubectl -n "$NS" get database "$C2-market" -o jsonpath='{.status.applied}' 2>/dev/null || true)"
    [[ -n "$applied" ]] && break
    sleep 3
  done
  t_db=$(( $(now) - start ))
  msg="$(kubectl -n "$NS" get database "$C2-market" -o jsonpath='{.status.message}{" "}{.status.extensions}' 2>/dev/null || true)"
  v2="$(ext "$P2")"
  step "Database resource: apply to status.applied=$applied" "$t_db"
  db_res="applied=$applied, extension at $v2 after ${t_db} s; status: ${msg:-none}"
fi

# ---------------------------------------------------------------------------
rep "| **Total** | **$(( $(now) - T0 )) s** |"
rep ""
rep "## Checks"
rep ""
rep "| Check | Result |"
rep "|---|---|"
rep "| Copy at | $installed; the image's default version $target |"
rep "| Shape | $shape |"
rep "| Pre-flight: hypercore tables | $hypercore |"
rep "| Pre-flight: unfinalized continuous aggregates | $unfinal |"
rep "| Pre-flight: bloom sparse-index columns | $bloom |"
rep "| Migration $(basename "${MIGRATION:-none}") at $installed | $mig_before |"
rep "| Update | $upd, ${t_update} s; extension at $after_update |"
rep "| Before the restart | $pre_restart; ERROR/FATAL lines in the instance log: $pre_restart_log |"
rep "| Row count per hypertable unchanged by the update | $rows_same |"
rep "| Compression job $comp_job | $comp_res |"
rep "| Retention job $ret_job | $ret_res |"
rep "| Continuous aggregates refreshed (3 days) | $cagg_res |"
rep "| Job errors in the last 30 min | $job_errors |"
rep "| Migration $(basename "${MIGRATION:-none}") at $target | $mig_after |"
rep "| Image change to \`${TRIXIE_IMAGE:-none}\` after the update | $trixie_res |"
rep "| Database resource \`extensions:\` (second copy) | $db_res |"
rep ""
rep "## Per hypertable: rows on the copy, newest on the copy, newest on live"
rep ""
rep "| Hypertable | Rows | Newest (copy) | Newest (live) |"
rep "|---|---|---|---|"
rep "$lag_rows"

if [[ -z "${KEEP:-}" ]]; then
  log "deleting the scratch clusters"
  pvs="$(kubectl get pv -o jsonpath="{range .items[?(@.spec.claimRef.namespace=='$NS')]}{.metadata.name}{' '}{end}")"
  kubectl -n "$NS" delete databases.postgresql.cnpg.io --all --wait=true >/dev/null 2>&1 || true
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io --all --wait=true >/dev/null
  rep "## Left for the operator"
  rep ""
  rep "The copies are deleted; their volumes are Retain. Namespace \`$NS\`, PVs: \`$pvs\` (and the Longhorn volume of each)."
else
  rep "KEEP set: the copies are still running in \`$NS\`."
fi
log "report: $REPORT"
