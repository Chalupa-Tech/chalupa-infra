#!/usr/bin/env bash
# An empty second Sharadar database, `sharadar-scratch`, for the rebuild proof
# and the deletion drill (data-estate phase 3f). Not in git as a deployment:
# ArgoCD does not know it, and delete.sh scratch removes it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/sharadar/lib.sh
. "$here/lib.sh"
chart=$here/../../k8s/apps/sharadar/db

[ -z "$(kc -n "$NS" get clusters.postgresql.cnpg.io sharadar-scratch --ignore-not-found -o name)" ] || die "sharadar-scratch exists already"
render() {
  helm template sharadar-scratch "$chart" --namespace "$NS" --set name=sharadar-scratch
}
# The service account and the secret store are the real database's: left to it.
keep() { python3 -c '
import sys, yaml
want = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d and d["kind"] not in ("ServiceAccount", "SecretStore")]
print(yaml.safe_dump_all([d for d in docs if (d["kind"] == "Job") == (want == "job")]))' "$1"; }

render | keep rest | kc -n "$NS" apply -f -
echo "waiting for the cluster (a few minutes)"
kc -n "$NS" wait --for=condition=Ready cluster.postgresql.cnpg.io/sharadar-scratch --timeout=900s
render | keep job | kc -n "$NS" create -f -
kc -n "$NS" wait --for=condition=Complete job/sharadar-scratch-migrate --timeout=900s
echo "sharadar-scratch is ready"
