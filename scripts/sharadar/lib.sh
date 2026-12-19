# shellcheck shell=bash
# Shared by scripts/sharadar/*.sh. These run as the operator, with the admin
# kubeconfig: no session identity can write in namespace sharadar.
NS=sharadar
kc() { sudo -u k8sadmin kubectl --kubeconfig=/Users/k8sadmin/.kube/config "$@"; }
die() { echo "refused: $*" >&2; exit 1; }
# wait_for <seconds> <what> <command...>: until the command succeeds.
wait_for() {
  local left=$1 what=$2; shift 2
  until "$@"; do
    left=$((left - 5)); [ "$left" -gt 0 ] || die "timed out waiting for $what"
    sleep 5
  done
}
