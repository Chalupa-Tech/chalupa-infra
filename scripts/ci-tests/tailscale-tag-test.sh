#!/usr/bin/env bash
# Tests for the Tailscale tasks of ansible/roles/tailscale_install:
# - no `tailscale set` call passes --advertise-tags (`set` has no such flag;
#   passing it failed every docker1 deploy from 2026-03-29 to 2026-12-11);
# - the tag read and assert, taken from the role and run against a fake
#   `tailscale`, pass a tagged Running node, fail an untagged one as missing,
#   fail a node that is not Running or whose status errors as unverifiable,
#   and skip hosts without tailscale_tags.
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
if [ $fail -ne 0 ]; then
  echo "FAIL: tailscale tags"; exit 1
fi
echo "PASS: tailscale tags"
