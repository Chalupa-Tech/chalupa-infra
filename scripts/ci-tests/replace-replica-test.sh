#!/usr/bin/env bash
# replace-replica.sh against a stand-in kubectl: what it deletes, and that it
# deletes nothing when the replica is not certain (platform phase 144).
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/replace-replica.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cat >"$work/kubectl" <<'K'
#!/usr/bin/env bash
case "$*" in
  *"get cluster"*) if [[ -e "$LOG.read" && -n "${LATER:-}" ]]; then echo "$LATER"; else echo "$STATE"; fi; : >"$LOG.read" ;;
  *"get failoverquorum"*) echo "${QUORUM:- }" ;;
  *"get pvc"*) echo pv-of-it ;;
  *"patch pv pv-of-it "*'"persistentVolumeReclaimPolicy":"Delete"'*) [[ -z "${NOPATCH:-}" ]] || exit 1; echo "release pv" >>"$LOG" ;;
  *pg_is_in_recovery*) [[ "$RECOVERY" != down ]] || exit 1; echo "$RECOVERY" ;;
  *pg_drop_replication_slot*) echo "drop slot" >>"$LOG" ;;
  *wal_status*) [[ "$*" == *"'_cnpg_db_2'"* || "$*" == *"'_cnpg_db_1'"* ]] || exit 1; echo "$LOST" ;;
  *" delete "*) echo "${*:3:3}" >>"$LOG" ;;
  *) echo "unexpected: $*" >&2; exit 9 ;;
esac
K
chmod +x "$work/kubectl"
# t <name> <exit> <what was done> <mode> <state> <in recovery> <lost slots>
t() {
  : >"$work/log"
  rm -f "$work/log.read"
  local rc=0 did
  LOG="$work/log" STATE="$5" RECOVERY="$6" LOST="$7" KUBECTL="$work/kubectl" NS=ns CLUSTER=db TICK=0 \
    bash "$root/scripts/timescaledb/replace-replica.sh" "$4" >"$work/out" 2>&1 || rc=$?
  did="$(paste -sd, - <"$work/log")"
  [[ "$rc/$did" == "$2/$3" ]] || {
    echo "FAIL: $1: exit $rc, did '$did'; want $2, '$3'" >&2
    cat "$work/out" >&2; exit 1
  }
  echo "ok: $1"
}
t "restart deletes the replica's pod only" 0 "delete pod db-2" restart "db-1 db-1 db-1 db-2" f 0
t "after a failover it is the other instance" 0 "delete pod db-1" restart "db-2 db-2 db-1 db-2" f 0
t "rebuild deletes the volume, then the pod" 0 "release pv,delete pvc db-2,delete pod db-2" rebuild "db-1 db-1 db-1 db-2" f 0
t "rebuild drops a lost slot" 0 "release pv,delete pvc db-2,delete pod db-2,drop slot" rebuild "db-1 db-1 db-1 db-2" f 1
t "restart refuses a lost slot" 1 "" restart "db-1 db-1 db-1 db-2" f 1
t "refuses during a failover" 1 "" restart "db-1 db-2 db-1 db-2" f 0
t "refuses while the primary is pending" 1 "" rebuild "db-1 pending db-1 db-2" f 0
t "refuses a primary that is in recovery" 1 "" rebuild "db-1 db-1 db-1 db-2" t 0
t "refuses a primary that does not answer" 1 "" rebuild "db-1 db-1 db-1 db-2" down 0
t "refuses when there is no replica" 1 "" rebuild "db-1 db-1 db-1" f 0
t "refuses a status it cannot read" 1 "" rebuild "" f 0
LATER="db-1 db-2 db-1 db-2" t "refuses when a failover begins while it looks" 1 "" restart "db-1 db-1 db-1 db-2" f 0
QUORUM="db-1 db-2 " t "refuses to rebuild a replica that may be promoted" 1 "" rebuild "db-1 db-1 db-1 db-2" f 0
QUORUM="db-2 db-1 " t "a former primary's quorum does not count" 0 "release pv,delete pvc db-2,delete pod db-2" rebuild "db-1 db-1 db-1 db-2" f 0
QUORUM="db-1 db-2 " t "a lost slot is rebuilt whatever the quorum says" 0 "release pv,delete pvc db-2,delete pod db-2,drop slot" rebuild "db-1 db-1 db-1 db-2" f 1
NOPATCH=1 t "deletes nothing when the volume cannot be released" 1 "" rebuild "db-1 db-1 db-1 db-2" f 0
t "refuses an unknown mode" 2 "" destroy "db-1 db-1 db-1 db-2" f 0
echo "PASS: replace-replica.sh"
