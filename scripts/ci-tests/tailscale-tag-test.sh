#!/usr/bin/env bash
# Tests for the Tailscale tasks of ansible/roles/tailscale_install:
# - no `tailscale set` call passes --advertise-tags (`set` has no such flag;
#   passing it failed every docker1 deploy from 2026-03-29 to 2026-12-11);
# - the tag read and assert, taken from the role and run against a fake
#   `tailscale`, pass a tagged Running node, fail an untagged one as missing,
#   fail a node that is not Running or whose status errors as unverifiable,
#   and skip hosts without tailscale_tags.
# - the sign-in stops without a key, and a failure shows Tailscale's reason and
#   no key.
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
# 3. The sign-in, with the role's own tasks from the state to the settings. The
# fake `up` takes the key from stdin and quotes it in its error.
cat >"$D/bin/tailscale" <<'SH'
#!/bin/sh
case "$1" in
  status) printf '%s' "$FAKE_TS_JSON"; exit "$FAKE_TS_RC" ;;
  up) [ $# -gt 1 ] || { echo up >>"$FAKE_CALLS"; exit 0; }; key=$(cat); echo "$* key=$key" >>"$FAKE_CALLS"; [ "$FAKE_UP_RC" = 0 ] || echo "backend error: invalid key $key: API key does not exist" >&2; exit "$FAKE_UP_RC" ;;
  *) echo "$*" >>"$FAKE_CALLS" ;;
esac
SH
python3 - "$REPO/$T" "$D/up.yml" <<'PY'
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
names = [t.get("name") for t in tasks]
first, last = names.index("Read whether Tailscale is signed in"), names.index("Enforce Tailscale settings (if already authenticated)")
up = names.index("Authenticate Tailscale with Auth Key")
assert first < up < last, names
assert tasks[up]["no_log"] is True, tasks[up]
tasks = tasks[first:last + 1] + [{"name": "After", "ansible.builtin.debug": {"msg": "REACHED"}}]
yaml.safe_dump([{"hosts": "localhost", "gather_facts": False, "tasks": tasks}], open(sys.argv[2], "w"))
PY
up_() { # name, state, exit code of `status`, key, exit code of `up`, text to find, calls wanted ('' is none); REACHED as text means it must pass
  : >"$D/calls"
  rc=0
  out=$(PATH="$D/bin:$PATH" FAKE_CALLS="$D/calls" FAKE_TS_JSON="$2" FAKE_TS_RC="$3" FAKE_UP_RC="$5" ansible-playbook -i localhost, -c local "$D/up.yml" \
    -e tailscale_install_status_retries=2 -e tailscale_install_status_delay=0 -e "{\"tailscale_tags\":\"tag:k3-node\",\"tailscale_accept_routes\":false,\"tailscale_short_hostname\":\"h1\",\"tailscale_advertise_routes\":\"10.9.0.0/24\",\"tailscale_auth_key\":\"$4\"}" 2>&1) || rc=$?
  flat=$(tr -s ' \n' ' ' <<<"$out")
  calls=$(paste -sd, - <"$D/calls")
  good=1
  [[ $flat == *"$6"* && $flat != *SECRET* && $calls == "$7" ]] || good=0
  if [ "$6" = REACHED ]; then [ $rc -eq 0 ] || good=0; else [[ $rc -ne 0 && $flat != *REACHED* ]] || good=0; fi
  if [ $good = 1 ]; then echo "ok   $1"; else
    echo "FAIL $1: exit $rc, calls '$calls', wanted '$7'; output: $out"
    fail=1
  fi
}
LOGIN='{"BackendState":"NeedsLogin"}'
# Every argument, with settings that are not the role's defaults.
WITH='--accept-dns=true --accept-routes=false --hostname=h1 --advertise-routes=10.9.0.0/24'
UP="up --timeout=90s --auth-key=file:/dev/stdin $WITH --advertise-tags=tag:k3-node key="
up_ 'the key signs in, and is no argument' "$LOGIN" 0 tskey-auth-id-SECRET 0 REACHED "${UP}tskey-auth-id-SECRET"
up_ 'a refused sign-in stops the play and says why, without the key' "$LOGIN" 0 tskey-auth-id-SECRET 1 'API key does not exist' "${UP}tskey-auth-id-SECRET"
up_ 'nor a key of an unknown form' "$LOGIN" 0 other.SECRET/form 1 'API key does not exist' "${UP}other.SECRET/form"
up_ 'an empty key stops before the sign-in' "$LOGIN" 0 '' 0 'tailscale_auth_key is empty' ''
up_ 'a machine that is signed in needs no key' '{"BackendState":"Running"}' 0 '' 0 REACHED "set $WITH"
up_ 'nor does one that is signed in and stopped, which is started' '{"BackendState":"Stopped"}' 0 '' 0 REACHED "up,set $WITH"
up_ 'one that waits for approval says so' '{"BackendState":"NeedsMachineAuth"}' 0 tskey-auth-id-SECRET 0 'state NeedsMachineAuth' ''
up_ 'one that is still starting is not acted on' '{"BackendState":"Starting"}' 0 tskey-auth-id-SECRET 0 'Read whether Tailscale is signed in' ''
up_ 'a silent daemon is not taken for a missing login' '' 1 tskey-auth-id-SECRET 0 'Read whether Tailscale is signed in' ''
if [ $fail -ne 0 ]; then
  echo "FAIL: tailscale tags"; exit 1
fi
echo "PASS: tailscale tags"
