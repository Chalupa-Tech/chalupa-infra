#!/usr/bin/env bash
# Rehearses a TimescaleDB update of the market database on a copy, never on
# the live cluster (steps 4 to 7 of chalupa-brain
# workstreams/platform/briefs/2026-12-database-upgrades.md):
#
#   1. restore the newest backup into a scratch namespace, on the new image,
#      pinned to a Longhorn node, with the chart's own postgresql settings and
#      resources and no backup section (so nothing is archived over the live
#      cluster's backups);
#   2. pre-flight: the checks a newer TimescaleDB refuses to update past, and
#      catalog-checks.sql on live and on the copy; the version record set
#      back to the installed version when live's names another (a timed hand
#      step, as on live);
#   3. ALTER EXTENSION timescaledb UPDATE as a session's first command, timed;
#      a job run before the instance restart that follows it, and the restart;
#   4. after it: row counts per hypertable unchanged, one compression and one
#      retention job run by hand, every continuous aggregate refreshed, the
#      pending migration in a transaction that rolls back, newest times
#      compared with live;
#   5. with TRIXIE_IMAGE, the copy then moved onto the next Debian release's
#      image (the one whose packages start after the old version), timed;
#   6. with DATABASE_RESOURCE=1, a second fresh restore updated through a
#      CloudNativePG Database resource's `extensions:` instead (a measurement:
#      its outcome is reported, not judged);
#   7. a report with a verdict; on a pass the scratch clusters are deleted.
#
# Every check feeds the verdict: the script exits 1 if any failed, and leaves
# the copies running for a look. Every live query is a read (extversion, the
# hypertable list, max(time) per hypertable). Volumes of class
# longhorn-database are Retain: the PVs and Longhorn volumes the copies leave
# are listed at the end, for the operator to delete.
#
# Usage: IMAGE=<repo>:<tag>@sha256:<digest> TARGET=<version> [TRIXIE_IMAGE=<same form>] \
#          [MIGRATION=<file.sql>] [NODE=dpi2] [NS=db-upgrade-<run>] [DATABASE_RESOURCE=1] \
#          [KEEP=1] [REPORT=<file>] scripts/timescaledb/rehearse-upgrade.sh
# TARGET is the version the update must reach, given here rather than read
# from the image, so an image whose default is another version fails. IMAGE
# must be a bookworm image and TRIXIE_IMAGE a trixie one (read from the
# running pod's /etc/os-release).
# Needs kubectl on the cluster, helm, python3 with PyYAML, and rights to
# create a namespace, Clusters, Databases and a Secret in it.
set -euo pipefail

: "${IMAGE:?IMAGE=<repo>:<tag>@sha256:<digest> of the new image}"
: "${TARGET:?TARGET=<the TimescaleDB version the update must reach>}"
NS="${NS:-db-upgrade-$(date -u +%Y%m%d-%H%M%S)}"
NODE="${NODE:-dpi2}"
LIVE_NS=schwab-ddowell
SIZE="${SIZE:-20Gi}"
REPORT="${REPORT:-${TMPDIR:-/tmp}/timescaledb-rehearsal-$(date -u +%Y%m%dT%H%M%SZ).md}"
MIGRATION="${MIGRATION:-}"
CHART="$(cd "$(dirname "$0")/../.." && pwd)/k8s/apps/schwab/timescaledb"

# Only the database's own image (base-images/cnpg-timescaledb) runs beside the
# copied archive credentials.
ref_re='^gitea\.tailbecff0\.ts\.net/chalupa-tech/cnpg-timescaledb:[0-9]+[a-z0-9._-]*@sha256:[0-9a-f]{64}$'
[[ "$IMAGE" =~ $ref_re ]] ||
  {
    echo "IMAGE must be gitea.tailbecff0.ts.net/chalupa-tech/cnpg-timescaledb:<tag starting with the major>@sha256:<digest>" >&2; exit 2
  }
[[ -z "${TRIXIE_IMAGE:-}" || "$TRIXIE_IMAGE" =~ $ref_re ]] ||
  {
    echo "TRIXIE_IMAGE must be gitea.tailbecff0.ts.net/chalupa-tech/cnpg-timescaledb:<tag starting with the major>@sha256:<digest>" >&2; exit 2
  }
[[ "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "TARGET must be a version, e.g. 2.32.3" >&2; exit 2
}
[[ -z "${TRIXIE_IMAGE:-}" || "${TRIXIE_IMAGE%@*}" != "${IMAGE%@*}" ]] ||
  {
    echo "TRIXIE_IMAGE must be another image than IMAGE" >&2; exit 2
  }
# A namespace the run creates and owns: it must not exist yet, so everything
# the cleanup deletes in it is this run's.
[[ "$NS" =~ ^db-upgrade-[a-z0-9-]+$ ]] || {
  echo "NS must start with db-upgrade-" >&2; exit 2
}
case "$NODE" in dpi1 | dpi2 | dpi3) ;; *)
  echo "NODE must be dpi1, dpi2 or dpi3 (Longhorn does not place strict-local replicas on tpi1)" >&2; exit 2
  ;;
esac
[[ -z "$MIGRATION" || -f "$MIGRATION" ]] || {
  echo "MIGRATION $MIGRATION is not a file" >&2; exit 2
}

T0=$(date +%s)
now() { date +%s; }
log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
rep() { printf '%s\n' "$*" >>"$REPORT"; }
step() {
  rep "| $1 | $2 s |"
  log "$1: $2 s"
}
die() {
  log "STOP: $*"
  rep ""
  rep "**Stopped:** $*"; exit 1
}
# What the run leaves for the operator, said on every way out (the EXIT trap).
leftovers() {
  [[ -n "${NS_OURS:-}" ]] || return 0
  local pvs
  pvs="$(kubectl get pv -o jsonpath="{range .items[?(@.spec.claimRef.namespace=='$NS')]}{.metadata.name}{' '}{end}" 2>/dev/null || echo '(could not list)')"
  rep ""
  rep "Left for the operator: namespace \`$NS\` and what is in it; PVs \`${pvs:-none}\` (Retain, and the Longhorn volume of each)."
  log "left for the operator: namespace $NS, PVs ${pvs:-none}"
}
failed=()
# check <name> <result text> <command...>: the command decides pass or fail.
rows=""
check() {
  local name="$1" result="$2"; shift 2
  if "$@"; then
    rows+="| $name | pass | $result |"$'\n'
  else
    rows+="| $name | **FAIL** | $result |"$'\n'
    failed+=("$name")
    log "FAIL: $name: $result"
  fi
}
eq() { [[ "$1" == "$2" ]]; }
nonempty_file() { [[ -s "$1" ]]; }

# psql in a pod. -X and one -c per call: each call is its own session.
q() {
  local ns="$1" pod="$2"; shift 2
  kubectl -n "$ns" exec "$pod" -c postgres -- psql -X -v ON_ERROR_STOP=1 -At -d "$DB" "$@"
}
# mark <pod>: writes a line to the instance log and sets m to its text, the
# positive control for a log read (a quiet log is a clean one, an unread one
# is not).
mark() {
  m="rehearse-upgrade marker $(date +%s)-$RANDOM"
  q "$NS" "$1" -c "DO \$\$BEGIN RAISE WARNING '$m'; END\$\$" >/dev/null 2>&1 || die "cannot write a marker to $1's log"
}
# Live reads run in read-only transactions: a statement that would write fails.
live() { kubectl -n "$LIVE_NS" exec "$LIVE_POD" -c postgres -- env PGOPTIONS='-c default_transaction_read_only=on' \
  psql -X -v ON_ERROR_STOP=1 -At -d "$DB" -c "$1"; }

# catalog_checks <label> live|<pod>: each statement of catalog-checks.sql is a
# check that must count 0; the number of answers is the positive control.
CATALOG_SQL="$(cd "$(dirname "$0")" && pwd)/catalog-checks.sql"
[[ -f "$CATALOG_SQL" ]] || {
  echo "missing $CATALOG_SQL" >&2; exit 2
}
n_catalog="$(grep -c '^SELECT' "$CATALOG_SQL")"
catalog_checks() {
  local label="$1" where="$2" out rc=0 got what n
  if [[ "$where" == live ]]; then
    out="$(kubectl -n "$LIVE_NS" exec -i "$LIVE_POD" -c postgres -- env PGOPTIONS='-c default_transaction_read_only=on' \
      psql -X -v ON_ERROR_STOP=1 -At -d "$DB" <"$CATALOG_SQL" 2>&1)" || rc=$?
  else
    out="$(kubectl -n "$NS" exec -i "$where" -c postgres -- psql -X -v ON_ERROR_STOP=1 -At -d "$DB" <"$CATALOG_SQL" 2>&1)" || rc=$?
  fi
  got="$(grep -c '|' <<<"$out" || true)"
  if ((rc != 0)) || [[ "$got" != "$n_catalog" ]]; then
    check "catalog consistent ($label)" "answered $got of $n_catalog (exit $rc): $(tail -n 1 <<<"$out")" false
    return 0
  fi
  while IFS='|' read -r what n; do
    check "catalog ($label): no $what" "$n" eq "$n" 0
  done <<<"$out"
}

# The version record (_timescaledb_catalog.metadata, timescaledb_version)
# must name the installed version: every update script refuses otherwise.
# Live's names 2.26.1 over an installed 2.19.3, left by the 2026-04-05
# data-only restore from a 2.26.1 server (chalupa-infra #347). fix_record
# <pod> sets it back as the live procedure will, only when the copy's record
# is live's, in its own session (the update must be the first command of the
# next one). Sets record_fix.
record_fix="not needed"
fix_record() {
  local pod="$1" rec cur out start
  rec="$(q "$NS" "$pod" -c "SELECT value FROM _timescaledb_catalog.metadata WHERE key = 'timescaledb_version'")"
  cur="$(ext "$pod")"
  [[ "$rec" != "$cur" ]] || {
    record_fix="not needed (record $rec)"; return 0
  }
  [[ "$rec" == "$live_rec" && "$cur" == "$live_v" ]] ||
    die "$pod's version record is '$rec' over $cur; live's is '$live_rec' over $live_v"
  [[ "$cur" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$rec" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "unexpected versions '$rec', '$cur'"
  start=$(now)
  out="$(q "$NS" "$pod" -c "UPDATE _timescaledb_catalog.metadata SET value = '$cur' WHERE key = 'timescaledb_version' AND value = '$rec'")"
  [[ "$out" == "UPDATE 1" ]] || die "the version record update on $pod said '$out'"
  step "hand step on $pod: version record $rec set back to $cur" "$(($(now) - start))"
  record_fix="$rec set back to $cur, one row"
}

# Waits until the Cluster reports healthy; prints the seconds taken.
wait_healthy() {
  local name="$1" limit="${2:-1800}" start
  start=$(now)
  while :; do
    phase="$(kubectl -n "$NS" get cluster "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == "Cluster in healthy state" ]] && break
    (($(now) - start < limit)) || die "$name not healthy after ${limit}s (phase: $phase)"
    sleep 3
  done
  echo $(($(now) - start))
}
wait_pod_running() {
  local pod="$1" limit="${2:-900}" start
  start=$(now)
  until [[ "$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)" == Running ]]; do
    (($(now) - start < limit)) || die "$pod not running after ${limit}s"
    sleep 2
  done
  echo $(($(now) - start))
}

# The scratch Cluster: the chart's rendered Cluster for what the database runs
# with (postgresql settings, resources, update method), the copy's own name,
# image, node, volume and bootstrap, and none of what reaches outside it
# (backup, managed roles, services, monitoring).
helm template t "$CHART" >"$REPORT.render.yaml"
# The live cluster's name, database and backup Secret, from the chart.
read -r LIVE_CLUSTER DB S3_SECRET < <(RENDER="$REPORT.render.yaml" python3 -I -c '
import os, yaml
cl = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "Cluster"][0]
creds = cl["spec"]["backup"]["barmanObjectStore"]["s3Credentials"]
names = {creds["accessKeyId"]["name"], creds["secretAccessKey"]["name"]}
assert len(names) == 1, names
print(cl["metadata"]["name"], cl["spec"]["bootstrap"]["initdb"]["database"], names.pop())')
[[ -n "${S3_SECRET:-}" ]] || die "could not read the live cluster's name, database and backup Secret from the chart"
# The render is what the copy restores with: it must name the archive the
# deployed cluster writes.
deployed="$(kubectl -n "$LIVE_NS" get clusters.postgresql.cnpg.io "$LIVE_CLUSTER" -o json)" || die "cannot read the deployed cluster $LIVE_CLUSTER"
archive_diff="$(RENDER="$REPORT.render.yaml" python3 -I -c '
import json, os, sys, yaml
cl = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "Cluster"][0]
live = json.load(sys.stdin)
def pick(c):
    b = c["spec"]["backup"]["barmanObjectStore"]
    return {k: b.get(k) for k in ("destinationPath", "endpointURL", "serverName", "s3Credentials")}
r, l = pick(cl), pick(live)
print("; ".join(f"{k}: chart {r[k]!r}, deployed {l[k]!r}" for k in r if r[k] != l[k]))' <<<"$deployed")"
[[ -z "$archive_diff" ]] || die "the chart's backup settings are not the deployed cluster's: $archive_diff"
LIVE_POD="$(kubectl -n "$LIVE_NS" get pod -l "cnpg.io/cluster=$LIVE_CLUSTER,cnpg.io/instanceRole=primary" -o jsonpath='{.items[0].metadata.name}')"
[[ -n "$LIVE_POD" ]] || die "no primary pod for $LIVE_CLUSTER in $LIVE_NS"
OWNER="$(live "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()")"
[[ "$OWNER" =~ ^[a-z_][a-z0-9_]*$ ]] || die "could not read the owner of live's $DB (got '$OWNER')"
cluster_json() {
  RENDER="$REPORT.render.yaml" BACKUP_ID="$BACKUP_ID" python3 -I - "$1" "$NS" "$IMAGE" "$NODE" "$SIZE" "$DB" "$LIVE_CLUSTER" "$OWNER" <<'PY'
import json, os, sys, yaml
name, ns, image, node, size, db, live_name, owner = sys.argv[1:]
cl = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "Cluster"]
if len(cl) != 1:
    sys.exit(f"{len(cl)} Clusters in the chart's render")
live = cl[0]["spec"]
spec = {k: live[k] for k in ("postgresql", "resources", "primaryUpdateMethod", "enableSuperuserAccess") if k in live}
if "timescaledb" not in (spec.get("postgresql") or {}).get("shared_preload_libraries", []):
    sys.exit("the chart's Cluster does not preload timescaledb")
# One instance: CloudNativePG refuses one that waits for a replica.
spec["postgresql"].pop("synchronous", None)
spec.update({
    "instances": 1,
    "imageName": image,
    "affinity": {"nodeSelector": {"kubernetes.io/hostname": node}},
    "storage": {"size": size, "storageClass": live["storage"]["storageClass"]},
    # The owner live's database has: CloudNativePG grants the database to
    # the owner named here once recovery ends.
    "bootstrap": {"recovery": {"source": "live", "database": db, "owner": owner,
                               "recoveryTarget": {"backupID": os.environ["BACKUP_ID"]}}},
    "externalClusters": [{"name": "live", "barmanObjectStore": {
        "destinationPath": live["backup"]["barmanObjectStore"]["destinationPath"],
        "endpointURL": live["backup"]["barmanObjectStore"]["endpointURL"],
        "serverName": live_name,
        "s3Credentials": live["backup"]["barmanObjectStore"]["s3Credentials"],
        "wal": {"compression": "gzip", "maxParallel": 4}}}],
})
assert "backup" not in spec
print(json.dumps({"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
                  "metadata": {"name": name, "namespace": ns, "labels": {"app.kubernetes.io/part-of": "timescaledb-rehearsal"}},
                  "spec": spec}))
PY
}

# Restores a copy named $1 and records its timings.
restore() {
  local name="$1" start json
  start=$(now)
  json="$(cluster_json "$name")" || die "could not build the scratch Cluster from the chart"
  kubectl apply -f - >/dev/null <<<"$json"
  local t_pod=""
  for _ in $(seq 300); do
    pod="$(kubectl -n "$NS" get pod -l "cnpg.io/cluster=$name" -o name 2>/dev/null | head -n 1)"
    if [[ -n "$pod" ]]; then
      t_pod=$(wait_pod_running "${pod#pod/}"); break
    fi
    sleep 2
  done
  [[ -n "$t_pod" ]] || die "$name: no pod after 10 minutes"
  step "$name: apply to first pod running" "$(($(now) - start))"
  wait_healthy "$name" >/dev/null
  step "$name: apply to cluster healthy (restore and WAL replay)" "$(($(now) - start))"
}

ext() { q "$NS" "$1" -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'"; }
codename() { kubectl -n "$NS" exec "$1" -c postgres -- sh -c '. /etc/os-release && echo "$VERSION_CODENAME"'; }
image_digest() { kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.containerStatuses[?(@.name=="postgres")].imageID}' | sed -n 's/.*@\(sha256:[0-9a-f]*\)$/\1/p'; }

# Hypertables and their time column, user schemas only, from a file (so a
# failed query stops the script instead of reading as an empty list).
HT_SQL="SELECT format('%I.%I|%I', hypertable_schema, hypertable_name, column_name) FROM timescaledb_information.dimensions WHERE dimension_number = 1 AND hypertable_schema NOT LIKE '\_timescaledb%' ORDER BY 1"
counts() {
  local pod="$1" out="$2" line t c
  q "$NS" "$pod" -c "$HT_SQL" >"$out.ht"
  cmp -s "$out.ht" "$REPORT.live-ht" || die "the hypertables on $pod differ from live's (see $out.ht)"
  : >"$out"
  while IFS= read -r line; do
    t="${line%|*}"
    c="${line#*|}"
    r="$(q "$NS" "$pod" -c "SELECT count(*) || '|' || coalesce(max($c)::text, '') FROM $t")"
    printf '%s|%s\n' "$t" "$r" >>"$out"
  done <"$out.ht"
  [[ "$(wc -l <"$out")" -eq "$(wc -l <"$REPORT.live-ht")" ]] || die "counted $(wc -l <"$out") hypertables on $pod, live has $(wc -l <"$REPORT.live-ht")"
}
run_job() {
  local pod="$1" id="$2" s out
  s=$(now)
  [[ "$id" =~ ^[0-9]+$ ]] || {
    echo "no job id ('$id')"; return 1
  }
  if out="$(q "$NS" "$pod" -c "CALL run_job($id)" 2>&1)"; then
    echo "job $id ok in $(($(now) - s)) s"
  else
    echo "job $id failed: $(tail -n 1 <<<"$out")"; return 1
  fi
}
# The migration, read once; psql exits 3 on an SQL error with ON_ERROR_STOP,
# anything else (kubectl, transport) is not the database's answer.
if [[ -n "$MIGRATION" ]]; then
  MIGRATION_SQL="$(cat "$MIGRATION")"
  [[ -n "${MIGRATION_SQL//[[:space:]]/}" ]] || {
    echo "MIGRATION $MIGRATION is empty" >&2; exit 2
  }
fi
mig_rc=0
migration() {
  local out
  mig_rc=0
  out="$(printf 'BEGIN;\n%s\nROLLBACK;\n' "$MIGRATION_SQL" |
    kubectl -n "$NS" exec -i "$1" -c postgres -- psql -X -v ON_ERROR_STOP=1 -q -d "$DB" 2>&1)" || mig_rc=$?
  printf '%s' "$out"
}

# ---------------------------------------------------------------------------
: >"$REPORT"
rep "# TimescaleDB update rehearsal, $(date -u +%Y-%m-%dT%H:%MZ)"
rep ""
rep "- Image: \`$IMAGE\`"
[[ -z "${TRIXIE_IMAGE:-}" ]] || rep "- Then: \`$TRIXIE_IMAGE\`"
rep "- Copy: namespace \`$NS\`, node \`$NODE\`, volume $SIZE"
rep "- Live: \`$(live "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")\` on $(live "SELECT current_setting('server_version')")"
# The newest completed backup of the live Cluster, by its id, for both restores.
newest_backup="$(kubectl -n "$LIVE_NS" get backups.postgresql.cnpg.io --sort-by=.metadata.creationTimestamp -o jsonpath='{range .items[*]}{.metadata.name} {.spec.cluster.name} {.status.phase} {.status.backupId} {.status.stoppedAt}{"\n"}{end}' | awk -v c="$LIVE_CLUSTER" '$2 == c && $3 == "completed" && $4 != ""' | tail -n 1)"
[[ -n "$newest_backup" ]] || die "live has no completed backup to restore"
BACKUP_ID="$(awk '{print $4}' <<<"$newest_backup")"
rep "- Backup restored (both copies): \`$newest_backup\`"
rep ""
live "$HT_SQL" >"$REPORT.live-ht"
[[ -s "$REPORT.live-ht" ]] || die "live lists no hypertables"

log "namespace $NS and the backup credentials"
kubectl create ns "$NS" >/dev/null || die "cannot create $NS (it must not exist yet)"
NS_OURS=1
# The copied credentials go whatever way the run ends (they are removed
# earlier, as soon as the last restore has them).
trap 'kubectl -n "$NS" delete secret "$S3_SECRET" --ignore-not-found >/dev/null 2>&1 || true; leftovers' EXIT
# The credentials are in the namespace only while a copy restores: copied
# before each restore, removed after it. The values go from one Secret to the
# other through the pipe, never printed.
creds_in() { kubectl -n "$LIVE_NS" get secret "$S3_SECRET" -o json | python3 -I -c '
import json, sys
s = json.load(sys.stdin)
print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": s.get("type", "Opaque"),
                  "metadata": {"name": s["metadata"]["name"], "namespace": sys.argv[1]},
                  "data": {k: s["data"][k] for k in ("ACCESS_KEY_ID", "ACCESS_SECRET_KEY")}}))' "$NS" |
  kubectl apply -f - >/dev/null; }
# Confirmed gone, or the run stops and says so.
creds_out() { kubectl -n "$NS" delete secret "$S3_SECRET" --ignore-not-found --wait=true >/dev/null &&
  [[ -z "$(kubectl -n "$NS" get secret "$S3_SECRET" --ignore-not-found -o name)" ]] ||
  die "the copied backup credentials ($NS/$S3_SECRET) could not be confirmed deleted: delete them by hand"; }

rep "## Timings"
rep ""
rep "| Step | Time |"
rep "|---|---|"

C=rehearsal
P="$C-1"
creds_in
restore "$C"
creds_out
# Bookworm to trixie changes glibc; text indexes are safe across that only
# with C or POSIX collations.
coll="$(q "$NS" "$P" -c "SELECT (SELECT count(*) FROM pg_database WHERE datcollate NOT IN ('C', 'POSIX') OR datctype NOT IN ('C', 'POSIX'))
  || ' databases, ' || (SELECT count(*) FROM pg_attribute a JOIN pg_collation c ON c.oid = a.attcollation
  WHERE a.attnum > 0 AND c.collprovider = 'c' AND c.collname NOT IN ('default', 'C', 'POSIX')) || ' columns'")"
check "no libc collation but C or POSIX (safe across the glibc change)" "$coll" eq "$coll" "0 databases, 0 columns"
copy_owner="$(q "$NS" "$P" -c "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()")"
check "copy's database has live's owner" "copy $copy_owner, live $OWNER" eq "$copy_owner" "$OWNER"
check "copy runs a bookworm image" "$(codename "$P")" eq "$(codename "$P")" bookworm
check "copy runs the image's digest" "$(image_digest "$P")" eq "$(image_digest "$P")" "${IMAGE##*@}"
installed="$(ext "$P")"
target="$(q "$NS" "$P" -c "SELECT default_version FROM pg_available_extensions WHERE name = 'timescaledb'")"
live_v="$(live "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")"
log "copy at $installed; the image's default is $target"
check "copy is at live's version" "copy $installed, live $live_v" eq "$installed" "$live_v"
check "the image's default version is TARGET" "$target" eq "$target" "$TARGET"
live_rec="$(live "SELECT value FROM _timescaledb_catalog.metadata WHERE key = 'timescaledb_version'")"
copy_rec="$(q "$NS" "$P" -c "SELECT value FROM _timescaledb_catalog.metadata WHERE key = 'timescaledb_version'")"
check "the copy's version record is live's" "copy $copy_rec, live $live_rec (installed $live_v)" eq "$copy_rec" "$live_rec"
catalog_checks "live" live
catalog_checks "copy at $installed" "$P"
[[ "$installed" != "$TARGET" ]] || die "the copy is already at $TARGET: nothing to rehearse"

# Pre-flight: hypercore tables (2.22 refuses the update while any exist),
# unfinalized continuous aggregates (2.25 removed the old format), bloom
# sparse indexes (2.27 refuses one on an int2 column).
hypercore="$(q "$NS" "$P" -c "SELECT count(*) FROM pg_class c JOIN pg_am a ON a.oid = c.relam WHERE a.amname = 'hypercore'")"
unfinal="$(q "$NS" "$P" -c "SELECT count(*) FROM timescaledb_information.continuous_aggregates WHERE NOT finalized")"
bloom="$(q "$NS" "$P" -c "SELECT count(*) FROM pg_attribute WHERE attname LIKE '\_ts\_meta\_v2\_bloom%' AND NOT attisdropped")"
check "pre-flight: no hypercore tables" "$hypercore" eq "$hypercore" 0
check "pre-flight: every continuous aggregate finalized" "$unfinal not finalized" eq "$unfinal" 0
check "pre-flight: no bloom sparse-index columns" "$bloom" eq "$bloom" 0
shape="$(q "$NS" "$P" -c "SELECT (SELECT count(*) FROM timescaledb_information.hypertables) || ' hypertables, ' || (SELECT count(*) FROM timescaledb_information.chunks) || ' chunks (' || (SELECT count(*) FROM timescaledb_information.chunks WHERE is_compressed) || ' compressed), ' || (SELECT count(*) FROM timescaledb_information.continuous_aggregates) || ' continuous aggregates, ' || (SELECT count(*) FROM timescaledb_information.jobs) || ' jobs'")"

# The pending migration on the old version: refused there, the reason for the
# update. Reported, not judged.
mig_before="n/a"
if [[ -n "$MIGRATION" ]]; then
  migration "$P" >"$REPORT.mig-before"
  out="$(cat "$REPORT.mig-before")"
  ok=""
  if ((mig_rc == 0)); then
    mig_before="applies (rolled back)"
  elif ((mig_rc == 3)) && grep -q 'ERROR:' <<<"$out"; then
    mig_before="refused: $(grep -m1 'ERROR:' <<<"$out")"
    ok=1
  else mig_before="no answer from the database (exit $mig_rc): $(tail -n 1 <<<"$out")"; fi
  check "migration $(basename "$MIGRATION") is refused at $installed (the reason for the update)" "$mig_before" test -n "$ok"
fi

log "row counts before the update"
counts "$P" "$REPORT.before"

# A blocked or failing update leaves the version in place: ALTER EXTENSION is
# one transaction (brief, "Phase 132 must measure", item 4).
# Before the update: what the scheduler did on the old library under the new
# PostgreSQL minor (TimescaleDB before 2.32.1 fails every background job on
# PostgreSQL 16.16 with "cannot drop portal", upstream PR 11015). Measured.
portal_before="$(q "$NS" "$P" -c "SELECT count(*) FROM timescaledb_information.job_errors WHERE err_message LIKE 'cannot drop portal%'")"
fix_record "$P"
record_fix_main="$record_fix"
update_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
start=$(now)
if out="$(q "$NS" "$P" -c "ALTER EXTENSION timescaledb UPDATE TO '$TARGET'" 2>&1)"; then upd=ok; else upd="failed: $out"; fi
t_update=$(($(now) - start))
step "ALTER EXTENSION timescaledb UPDATE TO '$TARGET'" "$t_update"
after_update="$(ext "$P")"
[[ "$upd" == ok ]] || die "the update failed ($upd); the copy is at $after_update"
[[ "$after_update" == "$TARGET" ]] || die "the update returned but the copy is at $after_update"

# Before the restart: a new session, and the background workers still running
# the old library. Run the cheapest real job, and count error lines in the log.
light_job="$(q "$NS" "$P" -c "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name = 'policy_refresh_continuous_aggregate' ORDER BY schedule_interval LIMIT 1")"
pre_restart="$(run_job "$P" "$light_job")" && pre_ok=1 || pre_ok=""
check "a job runs after the update, before the restart" "$pre_restart" test -n "$pre_ok"
# The log since the update began: a read that fails stops the run, a clean
# log counts zero.
mark "$P"
podlog="$(kubectl -n "$NS" logs "$P" -c postgres --since-time="$update_at")" || die "cannot read $P's log"
# A positive control: an empty or unparsed log is not a clean one.
grep -qF "$m" <<<"$podlog" || die "$P's log since the update lacks this run's marker; cannot judge it"
portal_pre="$(grep -c 'cannot drop portal' <<<"$podlog" || true)"
# The update stops the old library's background workers: those FATAL lines
# are expected.
errlines="$(grep -E '"error_severity":"(ERROR|FATAL|PANIC)"' <<<"$podlog" | grep -v 'cannot drop portal' |
  grep -vE '"message":"terminating background worker [^"]*(\\"[^"]*)*due to administrator command' || true)"
pre_restart_errors="$(grep -c . <<<"$errlines" || true)"
rep_pre_errors="$(grep -oE '"message":"[^"]{0,160}' <<<"$errlines" | sort | uniq -c | head -n 5 | tr '\n' ';' || true)"
check "no ERROR, FATAL or PANIC in the instance log between the update and the restart, but the old library's 'cannot drop portal' ($portal_pre) and its workers' termination" "$pre_restart_errors ${rep_pre_errors}" eq "$pre_restart_errors" 0

started() { q "$NS" "$P" -c "SELECT pg_postmaster_start_time()" 2>/dev/null || true; }
was="$(started)"
[[ -n "$was" ]] || die "cannot read $P's postmaster start time"
start=$(now)
kubectl -n "$NS" annotate cluster "$C" --overwrite "kubectl.kubernetes.io/restartedAt=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null
# CloudNativePG restarts the instance (a new pod, or postgres in place): wait
# for the postmaster's start time to change, then for the cluster to be healthy.
until
  s="$(started)"
  [[ -n "$s" && "$s" != "$was" ]]
do
  (($(now) - start < 600)) || die "$P did not restart within 600 s"
  sleep 1
done
t_up=$(($(now) - start))
wait_healthy "$C" >/dev/null
step "instance restart after the update (annotate to postgres up; healthy)" "$t_up; $(($(now) - start))"

# The scheduler, not run_job: wait for the shortest-interval job's next
# scheduled run to finish after the restart, and require it to succeed.
restart_at="$(started)"
[[ -n "$restart_at" ]] || die "cannot read $P's postmaster start time after the restart"
sched_job="$(q "$NS" "$P" -c "SELECT job_id FROM timescaledb_information.jobs WHERE scheduled AND hypertable_name IS NOT NULL ORDER BY schedule_interval, job_id LIMIT 1")"
[[ "$sched_job" =~ ^[0-9]+$ ]] || die "no scheduled job to watch"
sched_res=""
start=$(now)
while (($(now) - start < 900)); do
  sched_res="$(q "$NS" "$P" -c "SELECT last_run_status FROM timescaledb_information.job_stats WHERE job_id = $sched_job AND last_run_started_at > '$restart_at' AND job_status <> 'Running'")"
  [[ -n "$sched_res" ]] && break
  sleep 10
done
check "scheduled job $sched_job runs and succeeds after the restart" "${sched_res:-no run in 900 s} ($(($(now) - start)) s)" eq "$sched_res" Success
mark "$P"
postlog="$(kubectl -n "$NS" logs "$P" -c postgres --since-time="$(date -u -r "$start" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$start" +%Y-%m-%dT%H:%M:%SZ)")" || die "cannot read $P's log"
grep -qF "$m" <<<"$postlog" || die "$P's log since the restart lacks this run's marker; cannot judge it"
portal_after="$(grep -c 'cannot drop portal' <<<"$postlog" || true)"
check "no 'cannot drop portal' error after the update and restart" "$portal_after" eq "$portal_after" 0
catalog_checks "copy at $TARGET" "$P"

log "post-update checks"
counts "$P" "$REPORT.after"
check "row count per hypertable unchanged by the update and restart" "$(wc -l <"$REPORT.after") hypertables" \
  cmp -s <(cut -d'|' -f1,2 "$REPORT.before") <(cut -d'|' -f1,2 "$REPORT.after")

comp_job="$(q "$NS" "$P" -c "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' ORDER BY job_id LIMIT 1")"
ret_job="$(q "$NS" "$P" -c "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name LIKE '%retention%' ORDER BY job_id LIMIT 1")"
res="$(run_job "$P" "$comp_job")" && ok=1 || ok=""
check "a compression job runs" "$res" test -n "$ok"
res="$(run_job "$P" "$ret_job")" && ok=1 || ok=""
check "a retention job runs" "$res" test -n "$ok"
q "$NS" "$P" -c "SELECT format('%I.%I', view_schema, view_name) FROM timescaledb_information.continuous_aggregates ORDER BY 1" >"$REPORT.caggs"
n_caggs="$(live "SELECT count(*) FROM timescaledb_information.continuous_aggregates")"
check "the copy has live's continuous aggregates" "$(wc -l <"$REPORT.caggs" | tr -d ' ') on the copy, $n_caggs live" eq "$(wc -l <"$REPORT.caggs" | tr -d ' ')" "$n_caggs"
while IFS= read -r v; do
  s=$(now)
  if out="$(q "$NS" "$P" -c "CALL refresh_continuous_aggregate('$v', now() - INTERVAL '3 days', now())" 2>&1)"; then
    check "refresh $v (3 days)" "$(($(now) - s)) s" true
  else
    check "refresh $v (3 days)" "$(tail -n 1 <<<"$out")" false
  fi
done <"$REPORT.caggs"
job_errors="$(q "$NS" "$P" -c "SELECT count(*) FROM timescaledb_information.job_errors WHERE start_time >= '$restart_at'")"
check "no job errors since the restart" "$job_errors" eq "$job_errors" 0

mig_after="n/a"
if [[ -n "$MIGRATION" ]]; then
  migration "$P" >"$REPORT.mig-after"
  out="$(cat "$REPORT.mig-after")"
  if ((mig_rc == 0)); then ok=1; else ok=""; fi
  mig_after="$([[ -n "$ok" ]] && echo "applies (rolled back)" || echo "refused: $(grep -m1 -E 'ERROR' <<<"$out" || tail -n 1 <<<"$out")")"
  check "migration $(basename "$MIGRATION") applies at $TARGET (rolled back)" "$mig_after" test -n "$ok"
fi

# The second image change: once the copy is at the target, onto the image for
# the next Debian release (whose packages do not reach back to the old version).
if [[ -n "${TRIXIE_IMAGE:-}" ]]; then
  was="$(started)"
  start=$(now)
  kubectl -n "$NS" patch cluster "$C" --type merge -p "{\"spec\":{\"imageName\":\"$TRIXIE_IMAGE\"}}" >/dev/null
  until
    s="$(started)"
    [[ -n "$s" && "$s" != "$was" ]]
  do
    (($(now) - start < 900)) || die "$P did not restart onto $TRIXIE_IMAGE within 900 s"
    sleep 1
  done
  t_switch=$(($(now) - start))
  wait_healthy "$C" >/dev/null
  step "image change to the next release (patch to postgres up; healthy)" "$t_switch; $(($(now) - start))"
  check "copy runs a trixie image" "$(codename "$P")" eq "$(codename "$P")" trixie
  check "copy runs the next release's digest" "$(image_digest "$P")" eq "$(image_digest "$P")" "${TRIXIE_IMAGE##*@}"
  check "extension still at $TARGET on the next release" "$(ext "$P")" eq "$(ext "$P")" "$TARGET"
  counts "$P" "$REPORT.trixie"
  check "row count per hypertable unchanged by the image change" "$(wc -l <"$REPORT.trixie") hypertables" \
    cmp -s <(cut -d'|' -f1,2 "$REPORT.after") <(cut -d'|' -f1,2 "$REPORT.trixie")
  res="$(run_job "$P" "$comp_job")" && ok=1 || ok=""
  check "a compression job runs on the next release" "$res" test -n "$ok"
  catalog_checks "copy on the next release" "$P"
fi

# Newest time per hypertable, the copy against live. The copy is a restore of
# the archive, so up to one WAL segment (archive_timeout 5 min) behind; it is
# never newer, and never more than a day behind on a table live wrote today.
lag_rows=""
while IFS='|' read -r t n newest; do
  c="$(awk -F'|' -v t="$t" '$1 == t { print $2; exit }' "$REPORT.live-ht")"
  lnew="$(live "SELECT coalesce(max($c)::text, '') FROM $t")"
  lag_rows+="| \`$t\` | $n | $newest | $lnew |"$'\n'
  if [[ -z "$lnew" && -n "$newest" ]]; then
    check "$t: the copy's newest is live's or a little older" "copy's newest $newest, live has no rows" false
  elif [[ -z "$lnew" ]]; then
    check "$t: the copy's newest is live's or a little older" "no rows on either" true
  elif [[ -z "$newest" ]]; then
    check "$t: the copy's newest is live's or a little older" "copy has no rows, live's newest $lnew" false
  elif [[ ! "$newest" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}([ T][0-9:.]+([+-][0-9:]+)?)?$ ]]; then
    check "$t: the copy's newest is live's or a little older" "the copy's newest '$newest' is not a time or date" false
  else
    # The literal takes the column's type (timestamptz, or date for price_daily).
    behind="$(live "SELECT CASE WHEN max($c) < '$newest' THEN 'newer than live'
                                WHEN max($c) > now() - INTERVAL '1 day' AND '$newest' < now() - INTERVAL '1 day' THEN 'a day behind'
                                ELSE 'ok' END FROM $t")"
    check "$t: the copy's newest is live's or a little older" "copy $newest, live $lnew: $behind" eq "$behind" ok
  fi
done <"$REPORT.after"

# ---------------------------------------------------------------------------
db_res="not tried (DATABASE_RESOURCE unset)"
if [[ -n "${DATABASE_RESOURCE:-}" ]]; then
  C2=rehearsal-db
  P2="$C2-1"
  creds_in
  restore "$C2"
  creds_out
  [[ "$(ext "$P2")" == "$installed" ]] || die "$C2 is not at $installed"
  fix_record "$P2"
  start=$(now)
  kubectl apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata: {name: $C2-market, namespace: $NS}
spec:
  cluster: {name: $C2}
  name: $DB
  owner: $OWNER
  ensure: present
  databaseReclaimPolicy: retain
  extensions:
    - name: timescaledb
      ensure: present
      version: '$TARGET'
EOF
  # Until the operator reports it applied, or reports an error: a Database
  # that fails shows applied=false with a message.
  applied=""
  msg=""
  for _ in $(seq 100); do
    applied="$(kubectl -n "$NS" get database "$C2-market" -o jsonpath='{.status.applied}' 2>/dev/null || true)"
    msg="$(kubectl -n "$NS" get database "$C2-market" -o jsonpath='{.status.message}' 2>/dev/null || true)"
    [[ "$applied" == true || -n "$msg" ]] && break
    sleep 3
  done
  t_db=$(($(now) - start))
  v2="$(ext "$P2")"
  # Works or not is the measurement; no answer at all is a failure.
  check "the Database resource gave an answer (applied, or an error)" "applied=${applied:-unset} ${msg:+message: $msg}" test -n "$applied$msg"
  step "Database resource: apply to applied=${applied:-unset}" "$t_db"
  ext_status="$(kubectl -n "$NS" get database "$C2-market" -o jsonpath='{.status.extensions}' 2>/dev/null || true)"
  if [[ "$applied" == true && "$v2" == "$TARGET" ]]; then
    db_res="works: extension at $v2 after ${t_db} s"
  else db_res="does not work as is: applied=${applied:-unset}, extension at $v2 after ${t_db} s; message: ${msg:-none}; extensions: ${ext_status:-none}"; fi
fi

# ---------------------------------------------------------------------------
rep "| **Total** | **$(($(now) - T0)) s** |"
rep ""
if ((${#failed[@]})); then verdict="**FAIL**: ${failed[*]}"; else verdict="**PASS**"; fi
rep "## Verdict: $verdict"
rep ""
rep "| Check | | Result |"
rep "|---|---|---|"
rep "$rows"
rep "## Measurements"
rep ""
rep "| What | Result |"
rep "|---|---|"
rep "| Versions | copy at $installed; the image's default $target |"
rep "| Shape | $shape |"
rep "| Migration $(basename "${MIGRATION:-none}") at $installed | $mig_before |"
rep "| Version record | $record_fix_main |"
rep "| Update | $upd, ${t_update} s |"
rep "| Jobs failed with 'cannot drop portal' on the old library (job_errors, restore to update) | $portal_before |"
rep "| ERROR/FATAL lines in the instance log, update to restart | $pre_restart_errors ${rep_pre_errors:-} |"
rep "| Database resource \`extensions:\` (second copy) | $db_res |"
rep ""
rep "## Per hypertable: rows on the copy, newest on the copy, newest on live"
rep ""
rep "| Hypertable | Rows | Newest (copy) | Newest (live) |"
rep "|---|---|---|---|"
rep "$lag_rows"

if [[ -z "${KEEP:-}" ]] && ((${#failed[@]} == 0)); then
  log "deleting the scratch clusters"
  kubectl -n "$NS" delete databases.postgresql.cnpg.io --all --wait=true >/dev/null
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io --all --wait=true >/dev/null
  rep "## Left for the operator"
  rep ""
  rep "The copies are deleted; their volumes are Retain."
else
  rep "The copies are still running in \`$NS\` (KEEP set, or a check failed); the backup credentials are removed."
fi
log "report: $REPORT"
log "verdict: $verdict"
((${#failed[@]} == 0))
