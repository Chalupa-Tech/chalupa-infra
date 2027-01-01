#!/usr/bin/env bash
# Takes the market database's replica away so that CloudNativePG brings it back
# (platform phase 144; used by docs/runbooks/cluster-cold-recovery.md section 8
# in chalupa-brain, and by rehearse-replicas.sh).
#
#   restart   deletes the replica's pod; it returns on its own volume. Ends a
#             stall in which commits wait for a replica that does not answer.
#   rebuild   deletes its volume too, and the replica is cloned again. For a
#             replica whose replication slot is lost (the alert
#             MarketDatabaseReplicaSlotLost): a restart does not bring it back,
#             because CloudNativePG 1.30 keeps the lost slot. The old volume is
#             really deleted, though its class is Retain: the new one has to go
#             on the same node, and the disk has no room for both.
#
# A rebuild is refused while the operator may promote the replica (its
# FailoverQuorum lists it): then a primary that dies during the rebuild cannot
# be followed by the instance whose volume is going. A restart in that moment
# costs a second restart and no data.
#
# Never touches the primary: the instance to delete is the one the operator does
# not name as primary, and nothing is deleted while a failover is under way or
# when the primary does not itself say that it takes writes.
#
# Usage: [KUBECTL="sudo -u <admin> kubectl --kubeconfig=<file>"] \
#          [NS=schwab-ddowell] [CLUSTER=timescaledb] \
#          scripts/timescaledb/replace-replica.sh restart|rebuild
set -euo pipefail

read -ra KUBECTL_CMD <<<"${KUBECTL:-kubectl}"
NS="${NS:-schwab-ddowell}"
CLUSTER="${CLUSTER:-timescaledb}"
TICK="${TICK:-2}"
mode="${1:-}"
[[ "$mode" == restart || "$mode" == rebuild ]] || {
  echo "usage: $0 restart|rebuild" >&2; exit 2
}
k() { "${KUBECTL_CMD[@]}" -n "$NS" "$@"; }
refuse() {
  echo "REFUSED, nothing deleted: $*" >&2; exit 1
}
sql() { k exec "$primary" -c postgres -- psql -X -At -U postgres -d postgres -v ON_ERROR_STOP=1 -c "$1"; }

read_state() { k get cluster "$CLUSTER" -o jsonpath='{.status.currentPrimary} {.status.targetPrimary} {.status.instanceNames[*]}'; }
state="$(read_state)" || refuse "cannot read the cluster"
read -r primary target names <<<"$state"
[[ -n "${primary:-}" && "$primary" == "${target:-}" ]] ||
  refuse "a failover or switchover is under way (primary ${primary:-none}, target ${target:-none}); look again in a minute"
read -ra all <<<"${names:-}"
replicas=() seen=""
for i in "${all[@]}"; do if [[ "$i" == "$primary" ]]; then seen=1; else replicas+=("$i"); fi; done
[[ -n "$seen" && ${#replicas[@]} -eq 1 ]] || refuse "expected the primary and one replica, found: ${names:-none}"
replica="${replicas[0]}"
[[ "$(sql 'SELECT pg_is_in_recovery()')" == f ]] || refuse "$primary does not say that it takes writes"
slot="_cnpg_${replica//-/_}"
lost="$(sql "SELECT count(*) FROM pg_replication_slots WHERE slot_name = '$slot' AND wal_status = 'lost'")" ||
  refuse "cannot read the replica's slot on $primary"
[[ "$lost" == 0 || "$mode" == rebuild ]] ||
  refuse "the slot of $replica is lost, so a restart would not bring it back: use rebuild"

pv=""
if [[ "$mode" == rebuild ]]; then
  quorum="$(k get failoverquorum "$CLUSTER" --ignore-not-found -o jsonpath='{.status.primary} {.status.standbyNames[*]} ')" || refuse "cannot read which replica may be promoted"
  [[ "$lost" != 0 || "$quorum" != "$primary "*" $replica "* && "$quorum" != "$primary $replica "* ]] ||
    refuse "$replica is whole and may be promoted at any moment: it needs no rebuild"
  # Empty when the volume went in an earlier, unfinished run.
  pv="$(k get pvc "$replica" --ignore-not-found -o jsonpath='{.spec.volumeName}')" || refuse "cannot read the volume of $replica"
fi
# Again, now that the rest is known: a failover may have begun meanwhile.
[[ "$(read_state)" == "$state" ]] || refuse "the cluster changed while this looked at it; run it again"

echo "primary $primary stays; $mode of the replica $replica"
# The volume first, as `kubectl cnpg destroy` does: the operator must not find
# it unused and start a pod on it again. It goes once its pod is gone.
if [[ "$mode" == rebuild ]]; then
  [[ -z "$pv" ]] || k patch pv "$pv" --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}' ||
    refuse "cannot mark the volume $pv to go with its claim"
  k delete pvc "$replica" --wait=false --ignore-not-found
fi
k delete pod "$replica" --grace-period=0 --force --ignore-not-found 2>/dev/null
# The new replica may take the old one's name, and with it the lost slot.
if [[ "$lost" != 0 ]]; then
  for _ in $(seq 30); do
    if sql "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = '$slot' AND wal_status = 'lost'" >/dev/null 2>&1; then
      lost=0; break
    fi
    sleep "$TICK"
  done
  [[ "$lost" == 0 ]] || {
    echo "the lost slot $slot is still there; drop it on $primary: SELECT pg_drop_replication_slot('$slot')" >&2; exit 1
  }
fi
echo "done; watch: kubectl -n $NS get cluster $CLUSTER"
