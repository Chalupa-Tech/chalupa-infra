#!/usr/bin/env bash
# Tests scripts/openbao-rehearsal/rehearse.sh with a fake kubectl that records
# its calls and the manifests applied, and the real helm (it renders the
# upstream chart, so it needs openbao.github.io); and checks that the unseal
# playbook's defaults still name production.
#
# Usage: scripts/ci-tests/openbao-rehearsal-test.sh
# Needs: bash, helm, python3 with PyYAML. Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT="$ROOT/scripts/openbao-rehearsal/rehearse.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/openbao-rehearsal-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
export HELM_CACHE_HOME="$WORK/helm/cache" HELM_CONFIG_HOME="$WORK/helm/config" HELM_DATA_HOME="$WORK/helm/data"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }

mkdir -p "$WORK/bin" "$WORK/state"
cat > "$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
# Fake kubectl: answers from $FAKE/state, appends applied manifests to
# $FAKE/applied.yaml and every call to $FAKE/calls.
echo "$*" >> "$FAKE/calls"
args=" $* "
pod_after() { # the word after "$1" in the arguments
  local prev="" a
  for a in "$@"; do [[ "$prev" == "$WANT" ]] && { echo "$a"; return; }; prev="$a"; done
}
case "$args" in
  *" apply "*)
    if [[ "$args" == *" -f - "* ]]; then { echo "---"; cat; } >> "$FAKE/applied.yaml"
    else f=$(WANT=-f pod_after "$@"); { echo "---"; cat "$f"; } >> "$FAKE/applied.yaml"; fi ;;
  *" get namespace "*"part-of"*) cat "$FAKE/state/ns-label" 2>/dev/null ;;
  *" get namespace "*) [[ -f "$FAKE/state/ns-exists" ]] ;;
  *" exec "*" bao status "*)
    p=$(WANT=exec pod_after "$@"); cat "$FAKE/state/$p.json" 2>/dev/null || exit 1 ;;
  *" get pod "*"containers[0].image"*)
    p=$(WANT=pod pod_after "$@"); cat "$FAKE/state/$p.image" 2>/dev/null || exit 1 ;;
  *" get pod "*"openbao-active"*)
    p=$(WANT=pod pod_after "$@"); cat "$FAKE/state/$p.active" 2>/dev/null || true ;;
  *" get pods "*) printf 'pod/a\npod/b\npod/c\n' ;;
  *" get secret openbao-rehearsal-check "*)
    [[ -f "$FAKE/state/eso-bad" ]] && { printf 'stale' | base64; exit 0; }
    sed -n 's/^    openbao-rehearsal\/marker: //p' "$FAKE/applied.yaml" | tail -n 1 | tr -d '\n' | base64 ;;
  *) : ;;
esac
FAKE
chmod +x "$WORK/bin/kubectl"
export PATH="$WORK/bin:$PATH" FAKE="$WORK"

reset() {
  rm -rf "$WORK/state" "$WORK/applied.yaml" "$WORK/calls"
  mkdir -p "$WORK/state"
  : > "$WORK/calls"
}
# member <name> <tag> <initialized> <sealed> <active>
member() {
  echo "quay.io/openbao/openbao:$2" > "$WORK/state/$1.image"
  printf '{"initialized": %s, "sealed": %s, "version": "%s"}\n' "$3" "$4" "${2%%@*}" > "$WORK/state/$1.json"
  echo "$5" > "$WORK/state/$1.active"
}
# run <expected exit> <name> <command...>
run() {
  local want="$1" name="$2" rc=0
  shift 2
  "$@" > "$WORK/out" 2>&1 || rc=$?
  if [[ $rc -eq $want ]]; then ok "$name"; else bad "$name (exit $rc, wanted $want)"; sed 's/^/     /' "$WORK/out"; fi
}
called() { grep -q -e "$1" "$WORK/calls"; }

DIGEST=2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9

# --- up: the rendered objects
reset
run 0 "up renders and applies" "$SCRIPT" up
if python3 - "$WORK/applied.yaml" "$ROOT/k8s/platform/openbao/values.yaml" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
errors = []
cluster = [(d["kind"], d["metadata"]["name"]) for d in docs if "namespace" not in d["metadata"]]
if cluster != [("ClusterRoleBinding", "openbao-rh-server-binding")]:
    errors.append("cluster-scoped objects: %s" % cluster)
for d in docs:
    ns = d["metadata"].get("namespace")
    if ns not in (None, "openbao-rehearsal"):
        errors.append("%s %s in %s" % (d["kind"], d["metadata"]["name"], ns))
    if not d["metadata"]["name"].startswith("openbao-rh"):
        errors.append("%s named %s" % (d["kind"], d["metadata"]["name"]))
    if d["kind"] in ("Ingress", "IngressRoute", "MutatingWebhookConfiguration", "Pod"):
        errors.append("unexpected %s %s" % (d["kind"], d["metadata"]["name"]))
sts = [d for d in docs if d["kind"] == "StatefulSet"][0]
c = sts["spec"]["template"]["spec"]["containers"][0]
if c["image"] != "quay.io/openbao/openbao:2.3.1":
    errors.append("image %s" % c["image"])
if not c.get("resources", {}).get("limits"):
    errors.append("no resource limits")
if sts["spec"]["updateStrategy"]["type"] != "OnDelete":
    errors.append("update strategy %s" % sts["spec"]["updateStrategy"])
# The server config is production's with the addresses renamed.
cm = [d for d in docs if d["kind"] == "ConfigMap"][0]
rendered = list(cm["data"].values())[0]
prod = yaml.safe_load(open(sys.argv[2]))["openbao"]["server"]["ha"]["raft"]["config"]
want = (prod.replace("ui = true", "ui = false")
            .replace("openbao-internal", "openbao-rh-internal")
            .replace("//openbao-", "//openbao-rh-"))
norm = lambda s: [l.strip() for l in s.strip().splitlines() if l.strip()]
# The chart adds this line to the raft config, production's included.
chart_added = ["disable_mlock = true"]
if [l for l in norm(rendered) if l not in chart_added] != norm(want):
    errors.append("server config is not production's, renamed: %s" %
                  sorted(set(norm(rendered)) ^ set(norm(want))))
print("\n".join(errors))
sys.exit(1 if errors else 0)
PY
then ok "up: names, scope, image, limits, OnDelete, config in step with production"; else bad "up: rendered objects"; fi
touch "$WORK/state/ns-exists"
run 2 "up refuses an existing namespace" "$SCRIPT" up
run 2 "up refuses a malformed FROM_TAG" env FROM_TAG=latest "$SCRIPT" up

# --- restore
reset
member openbao-rh-0 2.3.1 false true false
run 0 "restore applies its Job" "$SCRIPT" restore
if python3 - "$WORK/applied.yaml" <<'PY'
import sys, yaml
errors = []
job = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d][0]
spec = job["spec"]["template"]["spec"]
if job["metadata"]["namespace"] != "openbao": errors.append("namespace")
if spec["serviceAccountName"] != "openbao-snapshot": errors.append("service account")
restore = spec["containers"][0]
script = restore["args"][0]
if "openbao-rh-0.openbao-rh-internal.openbao-rehearsal.svc" not in script: errors.append("target")
if restore["image"] != "quay.io/openbao/openbao:2.3.1": errors.append("image")
for line in script.splitlines():
    if ("$key" in line or "$root" in line) and ("echo" in line or "printf" in line) and "could not read" not in line:
        errors.append("prints a key: " + line.strip())
for c in spec["initContainers"] + spec["containers"]:
    if not c.get("resources", {}).get("limits"): errors.append("no limits on " + c["name"])
    if c["securityContext"].get("allowPrivilegeEscalation") is not False: errors.append("escalation on " + c["name"])
print("\n".join(errors)); sys.exit(1 if errors else 0)
PY
then ok "restore: namespace, account, target, image, no key printed, limits"; else bad "restore: Job"; fi
member openbao-rh-0 2.3.1 true true false
run 2 "restore refuses an initialized member" "$SCRIPT" restore
member openbao-rh-0 2.3.1 false true false
run 2 "restore refuses a malformed SNAPSHOT" env SNAPSHOT='x; rm -rf /' "$SCRIPT" restore
run 2 "restore refuses an unknown SOURCE" env SOURCE=elsewhere "$SCRIPT" restore

# --- checks
reset
for m in 0 1 2; do member "openbao-rh-$m" 2.3.1 true false "$([[ $m == 0 ]] && echo true || echo false)"; done
run 0 "checks against a member passes when the Secret holds the marker" "$SCRIPT" checks openbao-rh-1
if python3 - "$WORK/applied.yaml" <<'PY'
import sys, yaml
errors = []
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
addr = "http://openbao-rh-1.openbao-rh-internal.openbao-rehearsal.svc.cluster.local:8200"
by = {(d["kind"], d["metadata"]["name"].rsplit("-", 1)[0] if d["kind"] == "Job" else d["metadata"]["name"]): d for d in docs}
store = by[("SecretStore", "openbao-rehearsal")]
if store["spec"]["provider"]["vault"]["server"] != addr: errors.append("store server")
write = by[("Job", "openbao-rh-write")]["spec"]["template"]["spec"]
if write["serviceAccountName"] != "go-schwab-auth": errors.append("write account")
if "role=schwab-ddowell-auth-role" not in write["containers"][0]["args"][0]: errors.append("write role")
read = by[("Job", "openbao-rh-read")]["spec"]["template"]["spec"]
if read["serviceAccountName"] != "default": errors.append("read account")
marker = by[("ExternalSecret", "openbao-rehearsal-check")]["metadata"]["annotations"]["openbao-rehearsal/marker"]
if "marker=" + marker not in write["containers"][0]["args"][0]: errors.append("marker")
for d in docs:
    if d["kind"] == "Job":
        if d["metadata"]["namespace"] not in ("schwab-ddowell", "openbao-rehearsal"): errors.append("job namespace")
        for c in d["spec"]["template"]["spec"]["containers"]:
            if addr not in c["args"][0]: errors.append("job %s address" % d["metadata"]["name"])
            if not c.get("resources", {}).get("limits"): errors.append("no limits")
print("\n".join(errors)); sys.exit(1 if errors else 0)
PY
then ok "checks: address, accounts, roles, marker, limits"; else bad "checks: manifests"; fi
touch "$WORK/state/eso-bad"
run 1 "checks fails when the synced Secret holds another value" "$SCRIPT" checks service
run 2 "checks refuses an unknown target" "$SCRIPT" checks openbao-0

# --- roll
reset
for m in 0 1 2; do member "openbao-rh-$m" 2.3.1 true false "$([[ $m == 0 ]] && echo true || echo false)"; done
run 2 "roll refuses the active member first" "$SCRIPT" roll openbao-rh-0 "$DIGEST"
if called "delete pod"; then bad "roll deleted a pod it refused"; else ok "roll deleted nothing when it refused"; fi
run 2 "roll refuses a malformed tag" "$SCRIPT" roll openbao-rh-1 2.7
run 2 "roll refuses an unknown member" "$SCRIPT" roll openbao-1 "$DIGEST"
run 0 "roll takes a standby" "$SCRIPT" roll openbao-rh-1 "$DIGEST"
if called "set image statefulset/openbao-rh openbao=quay.io/openbao/openbao:$DIGEST" && called "delete pod openbao-rh-1"; then
  ok "roll set the image and deleted that member"; else bad "roll: calls"; fi
reset
member openbao-rh-0 2.3.1 true false true
member openbao-rh-1 "$DIGEST" true true false
member openbao-rh-2 2.3.1 true false false
run 2 "roll refuses while a member is sealed" "$SCRIPT" roll openbao-rh-2 "$DIGEST"
reset
member openbao-rh-0 2.3.1 true false true
member openbao-rh-1 "$DIGEST" true false false
member openbao-rh-2 "$DIGEST" true false false
run 0 "roll takes the active member once both standbys are on the tag" "$SCRIPT" roll openbao-rh-0 "$DIGEST"

# --- down
reset
touch "$WORK/state/ns-exists"
echo someone-else > "$WORK/state/ns-label"
run 2 "down refuses a namespace it did not make" "$SCRIPT" down
if called "delete namespace"; then bad "down deleted a namespace it refused"; else ok "down left that namespace alone"; fi
echo openbao-rehearsal > "$WORK/state/ns-label"
run 0 "down deletes its own namespace" "$SCRIPT" down
if called "delete namespace openbao-rehearsal"; then ok "down deleted openbao-rehearsal"; else bad "down: namespace"; fi

# --- the unseal playbook still names production by default
if python3 - "$ROOT/ansible/playbooks/openbao-unseal.yml" <<'PY'
import re, sys, yaml
text = open(sys.argv[1]).read()
play = yaml.safe_load(text)[0]
errors = []
if play.get("vars", {}) != {"openbao_namespace": "openbao", "openbao_release": "openbao"}:
    errors.append("defaults %s" % play.get("vars"))
if re.search(r"-n openbao\b", text): errors.append("a namespace still written literally")
if "openbao-internal" in text: errors.append("the internal Service still written literally")
print("\n".join(errors)); sys.exit(1 if errors else 0)
PY
then ok "unseal playbook: defaults name production, nothing literal"; else bad "unseal playbook"; fi

echo "passed $PASS, failed $FAIL"
[[ $FAIL -eq 0 ]]
