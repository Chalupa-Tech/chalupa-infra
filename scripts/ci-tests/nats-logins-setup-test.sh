#!/usr/bin/env bash
# Runs openbao_setup's nats_logins_setup.yml against a real OpenBao dev server
# at the version the cluster runs: the first run creates every login, the second
# changes none, the policy reads those paths and no other, and a path that holds
# something else fails by name without printing a value.
#
# Usage: scripts/ci-tests/nats-logins-setup-test.sh
# Needs: docker, curl, python3, ansible-playbook. Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nats-logins.XXXXXX")
NAME="nats-logins-test-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

tag=$(sed -n 's/^ *tag: "\(2[^"]*\)".*/\1/p' "$ROOT/k8s/platform/openbao/values.yaml" | head -n 1)
[[ -n "$tag" ]] || fail "no OpenBao tag in k8s/platform/openbao/values.yaml"
docker run -d --name "$NAME" --cap-add IPC_LOCK -p 127.0.0.1::8200 \
  "quay.io/openbao/openbao:$tag" server -dev -dev-root-token-id=root -dev-listen-address=0.0.0.0:8200 >/dev/null
port=$(docker port "$NAME" 8200/tcp | sed 's/.*://' | head -n 1)
export ADDR="http://127.0.0.1:$port"
for _ in $(seq 60); do
  curl -fs "$ADDR/v1/sys/health" >/dev/null && break
  sleep 0.5
done

api() { curl --fail-with-body -sS -H "X-Vault-Token: ${TOKEN:-root}" "$@"; }
api -X POST -d '{"type":"kubernetes"}' "$ADDR/v1/sys/auth/kubernetes"

cat >"$WORK/play.yml" <<YAML
- hosts: localhost
  connection: local
  gather_facts: false
  become: false
  vars:
    openbao_url: "$ADDR"
    openbao_setup_root_token: root
  tasks:
    - ansible.builtin.include_tasks: $ROOT/ansible/roles/openbao_setup/tasks/nats_logins_setup.yml
YAML
play() { (cd "$WORK" && ANSIBLE_LOCALHOST_WARNING=False ansible-playbook -v play.yml) >"$WORK/$1.log" 2>&1; }
paths() { python3 - "$ROOT" <<'PY'
import sys, yaml
for t in yaml.safe_load(open(sys.argv[1] + "/ansible/roles/openbao_setup/tasks/nats_logins_setup.yml")):
    for l in t.get("ansible.builtin.set_fact", {}).get("openbao_setup_nats_logins", []):
        print(l["path"])
PY
}
versions() { while read -r p; do api "$ADDR/v1/secret/data/$p" | python3 -c '
import json, sys
d = json.load(sys.stdin)["data"]
print(sys.argv[1], d["metadata"]["version"], d["data"]["username"], d["data"]["password"])' "$p"; done < <(paths); }

play first || {
  cat "$WORK/first.log"
  fail "the first run"
}
versions >"$WORK/v1"
[[ $(wc -l <"$WORK/v1") -eq 9 ]] || fail "expected 9 logins"
[[ $(awk '{print $4}' "$WORK/v1" | sort -u | wc -l) -eq 9 ]] || fail "two logins share a password"
awk '{ n = split($1, p, "/"); if ($3 != p[n] || length($4) != 64 || $2 != 1) exit 1 }' "$WORK/v1" || fail "a login has the wrong name, length or version"
echo "ok   the first run creates nine logins"

play second || {
  cat "$WORK/second.log"
  fail "the second run"
}
versions >"$WORK/v2"
cmp -s "$WORK/v1" "$WORK/v2" || fail "the second run changed a login"
echo "ok   the second run changes none"

TOKEN=$(api -X POST -d '{"policies":["nats-auth-reader-policy"],"no_default_policy":true}' "$ADDR/v1/auth/token/create" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["auth"]["client_token"])')
export TOKEN
while read -r p; do api "$ADDR/v1/secret/data/$p" >/dev/null || fail "the policy does not read $p"; done < <(paths)
api "$ADDR/v1/auth/token/lookup-self" >/dev/null || fail "the policy cannot look itself up"
unset TOKEN
api -X POST -d '{"data":{"x":"y"}}' "$ADDR/v1/secret/data/schwab-ddowell/nats/other" >/dev/null
api -X POST -d '{"data":{"x":"y"}}' "$ADDR/v1/secret/data/schwab-ddowell/schwab" >/dev/null
reader=$(api -X POST -d '{"policies":["nats-auth-reader-policy"],"no_default_policy":true}' "$ADDR/v1/auth/token/create" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["auth"]["client_token"])')
for p in schwab-ddowell/nats/other schwab-ddowell/schwab; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -H "X-Vault-Token: $reader" "$ADDR/v1/secret/data/$p")
  [[ "$code" == 403 ]] || fail "the policy answers $code for $p, want 403"
done
echo "ok   the policy reads the nine paths and no other"

api -X POST -d '{"data":{"username":"go-notify","password":"short-canary"}}' "$ADDR/v1/secret/data/schwab-ddowell/nats/go-notify" >/dev/null
play bad && fail "a login with a bad password passed"
# The assert's own message, in the JSON of the failed task: the names after it
# are go-notify and nothing else.
named() { grep -q 'hex characters as `password`: go-notify"' "$WORK/$1.log" || {
  cat "$WORK/$1.log"
  fail "the $1 run's failure does not name go-notify alone"
}; }
named bad
good=$(awk '$3 == "go-notify" { print $4 }' "$WORK/v1")
api -X POST -d "{\"data\":{\"username\":\"go-notify\",\"password\":\"$good\\n\"}}" "$ADDR/v1/secret/data/schwab-ddowell/nats/go-notify" >/dev/null
play newline && fail "a password that ends in a line break passed"
named newline
echo "ok   a bad login fails by name"

for f in first second bad newline; do
  while read -r _ _ _ pw; do ! grep -qF -- "$pw" "$WORK/$f.log" || fail "the $f run printed a password"; done <"$WORK/v1"
  ! grep -qF short-canary "$WORK/$f.log" || fail "the $f run printed a password"
done
echo "ok   no run prints a value"
echo "PASS: NATS logins setup"
