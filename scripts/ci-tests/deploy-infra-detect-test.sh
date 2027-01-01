#!/usr/bin/env bash
# Tests for deploy-infra.yml's "Detect which playbooks need to run" step and
# .github/scripts/playbook-roles.py, which feeds its docker trigger:
# - the reader resolves every role a playbook applies (role:, name:,
#   shorthand, meta dependencies, include_role/import_role, recursively) and
#   fails on anything it cannot resolve;
# - the step, run from the workflow text with a fake git, diffs the whole
#   pushed range, runs every playbook when the range cannot be resolved, sets
#   docker=true for a change to any role docker-node.yml applies, and fails
#   rather than skipping docker1 when the playbook cannot be read;
# - a scheduled run selects wireguard.yml alone, on the Dustin-site clients.
# Needs python3 with PyYAML. No network, no cluster.
# `NAME= command` runs it with NAME empty, which is what many cases are about.
# shellcheck disable=SC1007
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO"
export TMPDIR="${TMPDIR:-/tmp}"
fail=0
D=$(mktemp -d "$TMPDIR/detect-test.XXXXXX")
trap 'rm -rf "$D"' EXIT
# 2b. The role reader behind the docker trigger. Fixtures: a playbook in
# $P/playbooks and roles in $P/roles, built fresh for each case.
PR="$REPO/.github/scripts/playbook-roles.py"
mkrole() {
  mkdir -p "$P/roles/$1/tasks"
  body='- debug: {msg: x}'
  [ $# -ge 2 ] && body=$2
  printf '%s\n' "$body" >"$P/roles/$1/tasks/main.yml"
}
pr() {
  P=$(mktemp -d "$D/pbt.XXXX")
  mkdir -p "$P/playbooks"
  for r in a b c; do mkrole $r; done
  eval "${4:-:}"
  printf '%s\n' "$1" >"$P/playbooks/pb.yml"
  got=$(python3 "$PR" "$P/playbooks/pb.yml" 2>/dev/null) && rc=0 || rc=$?
  if [ "$2" = FAIL ]; then
    [ $rc -ne 0 ] && echo "ok   $3" || {
      echo "FAIL $3: read '$got'"
      fail=1
    }
  else [ $rc -eq 0 ] && [ "$got" = "$2" ] && echo "ok   $3" || {
    echo "FAIL $3: got '$got' rc=$rc want '$2'"
    fail=1
  }; fi
}
pr $'- hosts: x\n  roles:\n    - role: a\n    - b\n    - {name: c, tags: [t]}\n    - role: a' 'a|b|c' 'role:, shorthand and name: forms, duplicates once'
pr $'- hosts: x\n  roles: [a]\n  tasks:\n    - debug: {msg: hi}' FAIL 'tasks: refused'
pr $'- hosts: x\n  roles:\n    - role: "{{ r }}"' FAIL 'templated role name refused'
pr $'- hosts: x\n  roles:\n    - role: ../a' FAIL 'path role refused'
pr $'- hosts: x\n  roles: []' FAIL 'empty roles refused'
pr $'- hosts: x\n  roles:\n   - a\n  - b' FAIL 'malformed YAML refused'
pr $'- import_playbook: y.yml' FAIL 'import_playbook refused'
pr $'- hosts: x\n  roles: [missing]' FAIL 'role with no directory refused'
pr $'- hosts: x\n  roles: [a]' 'a|d|e' 'meta dependency followed, recursively' 'mkrole d; mkrole e; mkdir -p "$P/roles/a/meta" "$P/roles/d/meta"; printf "%s\n" "dependencies: [{role: d}]" > "$P/roles/a/meta/main.yml"; printf "%s\n" "dependencies: [e]" > "$P/roles/d/meta/main.yml"'
pr $'- hosts: x\n  roles: [a]' 'a|d' 'include_role inside a block in another task file followed' 'mkrole d; printf "%s\n" "- block:" "    - ansible.builtin.include_role: {name: d}" > "$P/roles/a/tasks/more.yml"'
pr $'- hosts: x\n  roles: [a]' 'a|d' 'import_role followed' 'mkrole d "- import_role: {name: d}"; mkrole a "- import_role: {name: d}"'
pr $'- hosts: x\n  roles: [a]' FAIL 'templated include_role refused' 'mkrole a "- include_role: {name: \"{{ r }}\"}"'
pr $'- hosts: x\n  roles: [a]' FAIL 'unparsable role task file refused' 'printf "%s\n" "- a" " - b" > "$P/roles/a/tasks/bad.yml"'
got=$(python3 "$PR" "$REPO/ansible/playbooks/docker-node.yml")
[ "$got" = 'preflight|user_setup|tailscale_install|docker_install|gitea_setup' ] && echo "ok   docker-node.yml reads all five roles" || {
  echo "FAIL docker-node.yml: $got"
  fail=1
}
# 3. The deploy trigger, run from the workflow text itself with a fake git:
# `fetch` exits $FAKE_FETCH_RC, `diff` prints $TEST_CHANGED.
mkdir -p "$D/gitbin"
cat >"$D/gitbin/git" <<'SH'
#!/bin/sh
# Skip `-c key=value` options; diff must be asked for --no-renames.
while [ "$1" = "-c" ]; do shift 2; done
case "$1" in
  fetch) exit "${FAKE_FETCH_RC:-0}" ;;
  diff) case " $* " in *" --no-renames "*) printf '%s\n' "$TEST_CHANGED" ;; *) echo "diff without --no-renames" >&2; exit 98 ;; esac ;;
  *) exit 99 ;;
esac
SH
chmod +x "$D/gitbin/git"
python3 - .github/workflows/deploy-infra.yml "$D/detect.sh" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
step = [s for s in wf["jobs"]["detect-changes"]["steps"] if s.get("id") == "filter"][0]
assert step["env"]["PUSH_BEFORE"] == "${{ github.event.before }}"
body = step["run"]
assert body.count('if [ "${{ github.event_name }}" = "workflow_dispatch" ]') == 1
body = body.replace('"${{ github.event_name }}"', '"push"').replace('"${{ github.event.inputs.playbook }}"', '"unused"')
assert "${{" not in body, "unexpected expression left in the step"
open(sys.argv[2], "w").write('GITHUB_OUTPUT=$(mktemp "$TMPDIR/out.XXXX")\nGITHUB_SHA=after\n' + body + '\ncat "$GITHUB_OUTPUT"\n')
PY
det() { PATH="$D/gitbin:$PATH" PUSH_BEFORE="${PB-before}" FAKE_FETCH_RC="${FR:-0}" TEST_CHANGED="$1" bash "$D/detect.sh" 2>&1; }
trig() {
  got=$(det "$1" | grep -E '^docker=')
  if [ "$got" = "docker=$2" ]; then echo "ok   $1 -> docker=$2"; else
    echo "FAIL $1: $got want docker=$2"
    fail=1
  fi
}
trig ansible/roles/tailscale_install/tasks/main.yml true
trig ansible/roles/docker_install/tasks/main.yml true
trig ansible/roles/preflight/tasks/main.yml true
trig ansible/roles/user_setup/tasks/main.yml true
trig ansible/roles/gitea_setup/tasks/main.yml true
trig ansible/playbooks/docker-node.yml true
trig ansible/roles/k3s_install/tasks/main.yml false
trig k8s/platform/longhorn/values.yaml false
trig $'k8s/platform/longhorn/values.yaml\nansible/roles/tailscale_install/tasks/main.yml' true
# A changed public key reaches every host: bootstrap.yml and docker-node.yml.
out=$(det ansible/ssh_keys/ci.pub)
if [ "$(echo "$out" | grep -cE '^(site|docker)=true$')" = 2 ] && echo "$out" | grep '^minio=false$' >/dev/null && echo "$out" | grep '^wireguard=false$' >/dev/null; then echo "ok   ssh_keys -> site and docker"; else
  echo "FAIL ssh_keys: $out"
  fail=1
fi
all4() {
  out=$(det "$1")
  n=$(echo "$out" | grep -cE '^(site|minio|docker|wireguard)=true$' || true)
  [ "$n" = 4 ] && echo "ok   $2" || {
    echo "FAIL $2: $out"
    fail=1
  }
}
PB=0000000000000000000000000000000000000000 all4 k8s/x 'new-branch push (zero before) runs every playbook'
PB= all4 k8s/x 'no before commit runs every playbook'
FR=1 all4 k8s/x 'before commit that cannot be fetched runs every playbook'
# 3a. A scheduled run has no pushed range: it must select wireguard.yml alone,
# not fall through to the diff and run every playbook.
python3 - .github/workflows/deploy-infra.yml "$D" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
d = sys.argv[2]
# YAML 1.1 reads the key `on` as true.
assert wf.get("on", wf.get(True))["schedule"], "no schedule trigger"
step = [s for s in wf["jobs"]["detect-changes"]["steps"] if s.get("id") == "filter"][0]
body = step["run"].replace('"${{ github.event_name }}"', '"schedule"').replace('"${{ github.event.inputs.playbook }}"', '""')
assert "${{" not in body, "unexpected expression left in the detect step"
open(d + "/scheduled.sh", "w").write('GITHUB_OUTPUT=$(mktemp "$TMPDIR/out.XXXX")\nGITHUB_SHA=after\n(\n' + body + '\n)\ncat "$GITHUB_OUTPUT"\n')
run = [s for s in wf["jobs"]["deploy-wireguard"]["steps"] if s.get("name") == "Run wireguard.yml"][0]
assert run["env"]["SCHEDULED"] == "${{ github.event_name == 'schedule' && '1' || '' }}"
# Both are empty or false on a schedule: no gateway write, no operator limit.
assert run["env"]["GATEWAYS"] == "${{ github.event_name == 'workflow_dispatch' && inputs.gateways && 'true' || 'false' }}"
assert run["env"]["LIMIT"] == "${{ github.event.inputs.limit }}"
assert wf["concurrency"] == {"group": "deploy-infra", "cancel-in-progress": False, "queue": "max"}
assert "${{" not in run["run"], "unexpected expression in the wireguard step"
open(d + "/wireguard.sh", "w").write("set -eo pipefail\n" + run["run"])
open(d + "/ci_limit", "w").write(wf["env"]["CI_LIMIT"])
# The job wiring: the detect output reaches the job, and a skipped
# deploy-cluster (every scheduled run) does not skip it.
assert wf["jobs"]["detect-changes"]["outputs"]["run_wireguard"] == "${{ steps.filter.outputs.wireguard }}"
job = wf["jobs"]["deploy-wireguard"]
assert job["needs"] == ["detect-changes", "deploy-cluster"], job["needs"]
assert job["if"].split() == ("!cancelled() && needs.detect-changes.result == 'success' && "
                             "needs.detect-changes.outputs.run_wireguard == 'true'").split(), job["if"]
PY
got=$(PATH="$D/gitbin:$PATH" PUSH_BEFORE= TEST_CHANGED= bash "$D/scheduled.sh" 2>&1 | tr '\n' ' ')
[ "$got" = 'site=false minio=false backups=false docker=false wireguard=true ' ] && echo "ok   schedule selects wireguard alone" || {
  echo "FAIL schedule: $got"
  fail=1
}
mkdir -p "$D/ansiblebin"
printf '%s\n' '#!/bin/sh' 'echo INVOKED' 'printf "%s\n" "$@"' >"$D/ansiblebin/ansible-playbook"
chmod +x "$D/ansiblebin/ansible-playbook"
CI_LIMIT=$(cat "$D/ci_limit")
lim() {
  got=$(PATH="$D/ansiblebin:$PATH" CI_LIMIT="$CI_LIMIT" SCHEDULED="$1" LIMIT= CHECK= GATEWAYS=false bash "$D/wireguard.sh" | grep -A1 '^--limit$' | tail -n 1)
  [ "$got" = "$2" ] && echo "ok   $3" || {
    echo "FAIL $3: --limit '$got' want '$2'"
    fail=1
  }
}
lim 1 "$CI_LIMIT:&site_dustin:!dpi2" 'scheduled run is limited to the Dustin-site clients'
got=$(PATH="$D/ansiblebin:$PATH" CI_LIMIT="$CI_LIMIT" SCHEDULED=1 LIMIT= CHECK= GATEWAYS=false bash "$D/wireguard.sh" | tr '\n' ' ')
case "$got" in *'-e wg_routes_only=true -e wg_serial=100% -e wg_gateway_apply=false playbooks/wireguard.yml ') echo "ok   scheduled run is wireguard.yml routes only, without gateway writes" ;; *)
  echo "FAIL scheduled command: $got"
  fail=1
  ;;
esac
[ "$(printf '%s\n' $got | grep -c '^INVOKED$')" = 1 ] && echo "ok   scheduled run calls ansible-playbook once" || {
  echo "FAIL scheduled run: $got"
  fail=1
}
lim '' "$CI_LIMIT" 'a push keeps CI_LIMIT'
got=$(PATH="$D/ansiblebin:$PATH" CI_LIMIT="$CI_LIMIT" SCHEDULED= LIMIT= CHECK= GATEWAYS=false bash "$D/wireguard.sh" | tr '\n' ' ')
case "$got" in *wg_routes_only* | *wg_serial*)
  echo "FAIL a push run is routes only: $got"
  fail=1
  ;;
*) echo "ok   a push runs the whole role, one host at a time" ;; esac
# 3b. A playbook the reader cannot resolve fails detection, never skips docker1.
B=$(mktemp -d "$D/broken.XXXX")
mkdir -p "$B/.github/scripts" "$B/ansible/playbooks"
cp "$REPO/.github/scripts/playbook-roles.py" "$B/.github/scripts/"
printf '%s\n' '- hosts: docker_nodes' '  tasks:' '    - include_role: {name: gitea_setup}' >"$B/ansible/playbooks/docker-node.yml"
if (cd "$B" && det ansible/roles/gitea_setup/x >/dev/null); then
  echo "FAIL unreadable playbook passed detection"
  fail=1
else echo "ok   unreadable playbook fails detection"; fi
if [ $fail -ne 0 ]; then
  echo "FAIL: deploy-infra detect"; exit 1
fi
echo "PASS: deploy-infra detect"
