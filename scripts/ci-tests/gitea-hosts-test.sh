#!/usr/bin/env bash
# Tests the "Add Gitea to /etc/hosts" block of release-reusable.yml,
# build-push-reusable.yml and image-tag-existence-gate.yml (the same text in
# all three, checked here): an address
# found is written; a lookup that finds none (jq prints null) fails the step
# and writes nothing (review class E1).
#
# tailscale and sudo are stubs (sudo's tee writes to a file of the test's);
# jq is the real one, run over fixture status JSON.
#
# Usage: scripts/ci-tests/gitea-hosts-test.sh
# Needs: bash, jq, python3 with PyYAML. Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/gitea-hosts-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAIL=0
check() {
  local desc="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); else
    FAIL=$((FAIL + 1)); echo "FAIL [$CASE] $desc"; sed 's/^/    /' "$WORK/$CASE.log" 2>/dev/null || true
  fi
}

for WF in release-reusable build-push-reusable image-tag-existence-gate; do
  python3 - "$ROOT/.github/workflows/$WF.yml" > "$WORK/$WF.sh" <<'PY'
import sys
text = open(sys.argv[1]).read()
start = text.index("          # gitea-hosts: begin")
end = text.index("# gitea-hosts: end", start)
print("\n".join(line[10:] for line in text[start:end].splitlines()))
PY
done
CASE=same
{ diff "$WORK/release-reusable.sh" "$WORK/build-push-reusable.sh" &&
  diff "$WORK/release-reusable.sh" "$WORK/image-tag-existence-gate.sh"; } > "$WORK/$CASE.log" 2>&1 && RC=0 || RC=$?
check "the three workflows add the hosts line with the same block" test "$RC" = 0

mkdir -p "$WORK/bin"
# TS_IP: what `tailscale ip` prints (empty: it fails); TS_JSON: the file
# `tailscale status --json` prints. jq is the real one, so the peer
# selection is what is tested.
cat > "$WORK/bin/tailscale" <<'SH'
#!/bin/bash
if [ "$1" = ip ]; then [ -n "${TS_IP:-}" ] && { echo "$TS_IP"; exit 0; }; exit 1; fi
cat "$TS_JSON"
SH
printf '#!/bin/bash\n[ "$1" = tee ] && shift 2 && exec tee -a "$HOSTS_FILE"\nexit 1\n' > "$WORK/bin/sudo"
chmod +x "$WORK/bin"/*

# A peer whose OS hostname is gitea but whose MagicDNS name is not, and the
# registry host under its MagicDNS name.
DECOY='"d": {"HostName": "gitea", "DNSName": "gitea-1.tailbecff0.ts.net.", "TailscaleIPs": ["100.64.0.11"]}'
REAL='"r": {"HostName": "docker1", "DNSName": "gitea.tailbecff0.ts.net.", "TailscaleIPs": ["100.64.0.10", "fd7a::1"]}'
NOIP='"r": {"HostName": "docker1", "DNSName": "gitea.tailbecff0.ts.net.", "TailscaleIPs": null}'
printf '{"Peer": {%s, %s}}\n' "$DECOY" "$REAL" > "$WORK/both.json"
printf '{"Peer": {%s}}\n' "$DECOY" > "$WORK/decoy.json"
printf '{"Peer": {%s, %s}}\n' "$DECOY" "$NOIP" > "$WORK/noip.json"

run() { # run <case> <TS_IP> <status json>
  CASE=$1
  : > "$WORK/$CASE.hosts"
  set +e
  TS_IP=$2 TS_JSON="$WORK/$3" HOSTS_FILE="$WORK/$CASE.hosts" PATH="$WORK/bin:$PATH" \
    bash -e "$WORK/release-reusable.sh" > "$WORK/$CASE.log" 2>&1
  RC=$?
  set -e
}

run found 100.64.0.9 both.json
check "exit 0" test "$RC" = 0
check "the line is written" grep -qx '100.64.0.9 gitea.tailbecff0.ts.net' "$WORK/found.hosts"
run from-status "" both.json
check "the status lookup takes the peer named gitea.tailbecff0.ts.net, not the one whose OS hostname is gitea" \
  grep -qx '100.64.0.10 gitea.tailbecff0.ts.net' "$WORK/from-status.hosts"
run decoy-only "" decoy.json
check "a peer only hostnamed gitea fails the step" test "$RC" = 1
check "says why" grep -q "Could not find Gitea's tailnet address (the lookup gave '')" "$WORK/decoy-only.log"
check "writes nothing" test ! -s "$WORK/decoy-only.hosts"
run no-ip "" noip.json
check "a peer with no address fails the step" test "$RC" = 1
check "says it got null" grep -q "(the lookup gave 'null')" "$WORK/no-ip.log"

echo "gitea-hosts: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
