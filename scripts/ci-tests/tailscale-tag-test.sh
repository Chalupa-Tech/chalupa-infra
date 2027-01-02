#!/usr/bin/env bash
# Tests for the Tailscale tasks of ansible/roles/tailscale_install:
# - no `tailscale set` call passes --advertise-tags (`set` has no such flag;
#   passing it failed every docker1 deploy from 2026-03-29 to 2026-12-11);
# - the tag read and assert, taken from the role and run against a fake
#   `tailscale`, pass a tagged Running node, fail an untagged one as missing,
#   fail a node that is not Running or whose status errors as unverifiable,
#   and skip hosts without tailscale_tags.
# - the sign-in uses a one-time key unless the host has its own, and a failure
#   shows Tailscale's reason and no key.
# Needs ansible-core and python3 with PyYAML. No network.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO"
export TMPDIR="${TMPDIR:-/tmp}"
fail=0
D=$(mktemp -d "$TMPDIR/tag-test.XXXXXX")
trap 'rm -rf "$D"' EXIT
export ANSIBLE_LOCAL_TEMP="$D/ans-tmp" ANSIBLE_REMOTE_TEMP="$D/ans-rtmp" ANSIBLE_HOME="$D/ans-home" ANSIBLE_LOCALHOST_WARNING=false
T=ansible/roles/tailscale_install/tasks/main.yml
# 1. No tailscale set command passes --advertise-tags.
if python3 - "$T" <<'PY'
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
bad = [t["name"] for t in tasks if "tailscale set" in str(t.get("ansible.builtin.command", "")) and "advertise-tags" in str(t.get("ansible.builtin.command", ""))]
sys.exit(1 if bad else 0)
PY
then echo "ok   set has no --advertise-tags"; else
  echo "FAIL set passes --advertise-tags"
  fail=1
fi
# 2. The tag read and assert, extracted from the role, run against a fake
# `tailscale` that prints $FAKE_TS_JSON and exits $FAKE_TS_RC.
mkdir -p "$D/bin"
cat >"$D/bin/tailscale" <<'SH'
#!/bin/sh
printf '%s' "$FAKE_TS_JSON"; exit "${FAKE_TS_RC:-0}"
SH
chmod +x "$D/bin/tailscale"
python3 - "$REPO/$T" "$D/play.yml" <<'PY'
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
want = ["Read Tailscale tags once the node is connected", "Verify the node carries its Tailscale tags"]
t = [t for t in tasks if t.get("name") in want]
assert [x["name"] for x in t] == want, "tag read/assert tasks missing"
yaml.safe_dump([{"hosts": "localhost", "gather_facts": False, "tasks": t}], open(sys.argv[2], "w"))
PY
case_() {
  out=$(PATH="$D/bin:$PATH" FAKE_TS_JSON="$2" FAKE_TS_RC="$3" ansible-playbook -i localhost, -c local "$D/play.yml" \
    -e tailscale_install_status_retries=2 -e tailscale_install_status_delay=0 $1 2>&1 || true)
  got=$(echo "$out" | grep -oE 'ok=[0-9]+ +changed=[0-9]+ +unreachable=[0-9]+ +failed=[0-9]+ +skipped=[0-9]+' | head -1 | tr -s ' ')
  which=$(echo "$out" | grep -oE 'lacks tags|FAILED! => \{"attempts"' | head -1 || true)
  if [ "$got" = "$4" ] && [ "$which" = "$5" ]; then echo "ok   $6"; else
    echo "FAIL $6: got '$got' '$which' want '$4' '$5'"
    fail=1
  fi
}
TAGS='-e tailscale_tags=tag:docker'
case_ "$TAGS" '{"BackendState":"Running","Self":{"Tags":["tag:docker"]}}' 0 'ok=2 changed=0 unreachable=0 failed=0 skipped=0' '' 'tagged running node passes'
case_ "$TAGS" '{"BackendState":"Running","Self":{"ID":"n"}}' 0 'ok=1 changed=0 unreachable=0 failed=1 skipped=0' 'lacks tags' 'untagged running node fails as missing'
case_ '-e {"tailscale_tags":"tag:docker,tag:x"}' '{"BackendState":"Running","Self":{"Tags":["tag:docker"]}}' 0 'ok=1 changed=0 unreachable=0 failed=1 skipped=0' 'lacks tags' 'one tag missing fails'
case_ "$TAGS" '{"BackendState":"Starting","Self":{"ID":"n"}}' 0 'ok=0 changed=0 unreachable=0 failed=1 skipped=0' 'FAILED! => {"attempts"' 'not yet connected fails as unverifiable, not missing'
case_ "$TAGS" '' 1 'ok=0 changed=0 unreachable=0 failed=1 skipped=0' 'FAILED! => {"attempts"' 'status error fails, never skips'
case_ '' '{}' 1 'ok=0 changed=0 unreachable=0 failed=0 skipped=2' '' 'no tailscale_tags skips both'
# 3. The sign-in: which key it uses, and that a failure gives Tailscale's reason
# and never the key. The API's answer is made up; the fake `up` echoes its
# arguments, as an error that quotes the key would.
cat >"$D/bin/tailscale" <<'SH'
#!/bin/sh
printf '%s' "$*" >"$FAKE_ARGS"
echo "backend error: invalid key $*: $FAKE_WHY" >&2; exit "$FAKE_TS_RC"
SH
python3 - "$REPO/$T" "$D/up.yml" <<'PY'
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
names = [t.get("name") for t in tasks]
make = tasks[names.index("Make a one-time sign-in key")]
assert make["no_log"] is True and make["when"] == ["ts_status.rc != 0", "tailscale_auth_key is not defined"], make
create = make["ansible.builtin.uri"]["body"]["capabilities"]["devices"]["create"]
assert create["reusable"] is False and create["ephemeral"] is False and create["preauthorized"] is True, create
want = ["Stop if Tailscale refused to make the key", "Authenticate Tailscale with Auth Key",
        "Stop if the sign-in failed, with Tailscale's reason and no key"]
t = [t for t in tasks if t.get("name") in want]
assert [x["name"] for x in t] == want, "sign-in tasks missing"
order = ["Get Tailscale operator OAuth token (for the sign-in key and the key expiry)", "Make a one-time sign-in key", *want]
assert [names.index(n) for n in order] == sorted(names.index(n) for n in order), "sign-in tasks out of order"
yaml.safe_dump([{"hosts": "localhost", "gather_facts": False, "tasks": t}], open(sys.argv[2], "w"))
PY
up_() { # name, extra vars, exit code of `up`, text that must be there, key `up` must get
  rm -f "$D/args"
  out=$(PATH="$D/bin:$PATH" FAKE_ARGS="$D/args" FAKE_WHY="API key does not exist" FAKE_TS_RC="$3" ansible-playbook -i localhost, -c local \
    "$D/up.yml" -e '{"ts_status":{"rc":1},"tailscale_tags":"tag:k3-node"}' -e "$2" 2>&1 || true)
  used=$(grep -oE 'authkey=[^ ]+' "$D/args" 2>/dev/null || true)
  flat=$(tr -s ' \n' ' ' <<<"$out")
  if [[ $flat == *"$4"* && $flat != *tskey-* && $flat != *SECRET* && $used == "$5" ]]; then echo "ok   $1"; else
    echo "FAIL $1: up got '$used', wanted '$5'; output: $out"
    fail=1
  fi
}
MADE='{"tailscale_install_new_key":{"status":200,"json":{"key":"tskey-auth-id-SECRET"}}}'
up_ 'the new key signs in' "$MADE" 0 'failed=0' 'authkey=tskey-auth-id-SECRET'
up_ "a refused sign-in says why, without the key" "$MADE" 1 'API key does not exist' 'authkey=tskey-auth-id-SECRET'
up_ 'a refused key stops before the sign-in' '{"tailscale_install_new_key":{"status":400,"json":{"message":"requested tags are invalid"}}}' 0 'for tag:k3-node: 400 requested tags are invalid' ''
up_ "a host with a key of its own uses it" '{"tailscale_install_new_key":{"skipped":true},"tailscale_auth_key":"tskey-auth-own-SECRET"}' 0 'failed=0' 'authkey=tskey-auth-own-SECRET'
if [ $fail -ne 0 ]; then
  echo "FAIL: tailscale tags"; exit 1
fi
echo "PASS: tailscale tags"
