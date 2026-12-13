#!/usr/bin/env bash
# Tests the "Add Gitea to /etc/hosts" block of release-reusable.yml and
# build-push-reusable.yml (the same text in both, checked here): an address
# found is written; a lookup that finds none (jq prints null) fails the step
# and writes nothing (review class E1).
#
# tailscale, jq and sudo are stubs; sudo's tee writes to a file of the test's.
#
# Usage: scripts/ci-tests/gitea-hosts-test.sh
# Needs: bash, python3 with PyYAML. Set TMPDIR to a writable dir.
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

for WF in release-reusable build-push-reusable; do
  python3 - "$ROOT/.github/workflows/$WF.yml" > "$WORK/$WF.sh" <<'PY'
import sys
text = open(sys.argv[1]).read()
start = text.index("          # gitea-hosts: begin")
end = text.index("# gitea-hosts: end", start)
print("\n".join(line[10:] for line in text[start:end].splitlines()))
PY
done
CASE=same
diff "$WORK/release-reusable.sh" "$WORK/build-push-reusable.sh" > "$WORK/$CASE.log" 2>&1 && RC=0 || RC=$?
check "both workflows add the hosts line with the same block" test "$RC" = 0

mkdir -p "$WORK/bin"
# TS_IP: what `tailscale ip` prints (empty: it fails); JQ_OUT: what jq prints.
cat > "$WORK/bin/tailscale" <<'SH'
#!/bin/bash
if [ "$1" = ip ]; then [ -n "${TS_IP:-}" ] && { echo "$TS_IP"; exit 0; }; exit 1; fi
echo '{}'
SH
printf '#!/bin/bash\ncat >/dev/null\necho "$JQ_OUT"\n' > "$WORK/bin/jq"
printf '#!/bin/bash\n[ "$1" = tee ] && shift 2 && exec tee -a "$HOSTS_FILE"\nexit 1\n' > "$WORK/bin/sudo"
chmod +x "$WORK/bin"/*

run() { # run <case> <TS_IP> <JQ_OUT>
  CASE=$1
  : > "$WORK/$CASE.hosts"
  set +e
  TS_IP=$2 JQ_OUT=$3 HOSTS_FILE="$WORK/$CASE.hosts" PATH="$WORK/bin:$PATH" \
    bash -e "$WORK/release-reusable.sh" > "$WORK/$CASE.log" 2>&1
  RC=$?
  set -e
}

run found 100.64.0.9 ""
check "exit 0" test "$RC" = 0
check "the line is written" grep -qx '100.64.0.9 gitea.tailbecff0.ts.net' "$WORK/found.hosts"
run from-status "" 100.64.0.10
check "the status lookup is used when ip fails" grep -qx '100.64.0.10 gitea.tailbecff0.ts.net' "$WORK/from-status.hosts"
run not-found "" null
check "no address fails the step" test "$RC" = 1
check "says why" grep -q "Could not find Gitea's tailnet address (the lookup gave 'null')" "$WORK/not-found.log"
check "writes nothing" test ! -s "$WORK/not-found.hosts"

echo "gitea-hosts: $PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
