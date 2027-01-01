#!/usr/bin/env bash
# Runs openbao_secret_test.py's cases against a real OpenBao dev server at the
# version the cluster runs, so the stand-in those cases use elsewhere cannot
# drift from what OpenBao does. Every value is made up.
#
# Usage: scripts/ci-tests/openbao-secret-server-test.sh
# Needs: docker, curl, python3.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
NAME="openbao-secret-test-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

tag=$(sed -n 's/^ *tag: "\(2[^"]*\)".*/\1/p' "$ROOT/k8s/platform/openbao/values.yaml" | head -n 1)
[[ -n "$tag" ]] || fail "no OpenBao tag in k8s/platform/openbao/values.yaml"
token=$(sed -n 's/^ROOT, MINE = "\([^"]*\)".*/\1/p' "$ROOT/scripts/ci-tests/openbao_secret_test.py")
[[ -n "$token" ]] || fail "no made-up root token in openbao_secret_test.py"
docker run -d --name "$NAME" --cap-add IPC_LOCK -p 127.0.0.1::8200 \
  "quay.io/openbao/openbao:$tag" server -dev "-dev-root-token-id=$token" -dev-listen-address=0.0.0.0:8200 >/dev/null
port=$(docker port "$NAME" 8200/tcp | sed 's/.*://' | head -n 1)
export OPENBAO_DEV="http://127.0.0.1:$port"
for _ in $(seq 60); do
  curl -fs "$OPENBAO_DEV/v1/sys/health" >/dev/null && break
  sleep 0.5
done
python3 "$ROOT/scripts/ci-tests/openbao_secret_test.py" -v
