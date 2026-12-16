#!/usr/bin/env bash
# Tests scripts/openbao-rehearsal/rehearse.sh with a fake kubectl that records
# its calls and the manifests applied, and the real helm (it renders the
# upstream chart, so it needs openbao.github.io); and checks that the unseal
# playbook's defaults still name production.
#
# Usage: scripts/ci-tests/openbao-rehearsal-test.sh
# Needs: bash, helm, python3 with PyYAML and Jinja2. Set TMPDIR to a writable dir.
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
# Fake kubectl: answers from $FAKE/state, appends created manifests to
# $FAKE/applied.yaml and every call to $FAKE/calls.
echo "$*" >> "$FAKE/calls"
args=" $* "
S="$FAKE/state"
pod_after() { # the word after "$WANT" in the arguments
  local prev="" a
  for a in "$@"; do [[ "$prev" == "$WANT" ]] && { echo "$a"; return; }; prev="$a"; done
}
# A get that cannot read: state/forbidden-<kind> fails every get of that kind.
if [[ "$args" == *" get "* ]]; then
  for f in "$S"/forbidden-*; do
    [[ -e "$f" && "$args" == *" get ${f##*/forbidden-}"* ]] && { echo "Error from server (Forbidden)" >&2; exit 1; }
  done
fi
# Absent objects: empty and 0 with --ignore-not-found, NotFound otherwise.
absent() { [[ "$args" == *" --ignore-not-found "* ]] && exit 0; echo "Error from server (NotFound)" >&2; exit 1; }
# The running digest of pod $1: after a delete, the last image set (or
# state/imageid-after); before, state/<pod>.digest, else the digest in
# its image, else an old one.
digest_of() {
  if [[ -f "$S/deleted-$1" ]]; then
    [[ -f "$S/imageid-after" ]] && { cat "$S/imageid-after"; return; }
    sed -n 's/^.*set image .*@\(sha256:[0-9a-f]*\)$/\1/p' "$FAKE/calls" | tail -n 1; return
  fi
  [[ -f "$S/$1.digest" ]] && { cat "$S/$1.digest"; return; }
  local img; img=$(cat "$S/$1.image" 2>/dev/null || true)
  [[ "$img" == *@sha256:* ]] && { echo "${img##*@}"; return; }
  printf 'sha256:%064d\n' 0
}
case "$args" in
  *" create namespace "*) : ;;
  *" create "*)
    if [[ "$args" == *" -f - "* ]]; then { echo "---"; cat; } >> "$FAKE/applied.yaml"
    else f=$(WANT=-f pod_after "$@"); { echo "---"; cat "$f"; } >> "$FAKE/applied.yaml"; fi ;;
  *" get "*" -l app.kubernetes.io/part-of=openbao-rehearsal "*)
    # Labelled objects by namespace: state/labelled-<namespace>, one per line.
    ns=$(WANT=-n pod_after "$@"); cat "$S/labelled-$ns" 2>/dev/null || true ;;
  *" get statefulset/"*) cat "$S/sts-image" 2>/dev/null || echo quay.io/openbao/openbao:2.3.1 ;;
  *" delete pod "*)
    p=$(WANT=pod pod_after "$@")
    [[ -f "$S/fail-delete" ]] && exit 1
    touch "$S/deleted-$p"
    [[ -f "$S/delete-ambiguous" ]] && exit 1
    exit 0 ;;
  *" get namespace "*)
    [[ -f "$S/ns-exists" ]] || absent
    if [[ "$args" == *"part-of"* ]]; then cat "$S/ns-label" 2>/dev/null || true; else echo "namespace/openbao-rehearsal"; fi ;;
  *" exec "*" bao status "*)
    p=$(WANT=exec pod_after "$@"); cat "$S/$p.json" 2>/dev/null || exit 1 ;;
  *" get pod "*"imageID"*)
    p=$(WANT=pod pod_after "$@"); echo "quay.io/openbao/openbao@$(digest_of "$p")" ;;
  *" get pod "*".image}"*)
    p=$(WANT=pod pod_after "$@"); cat "$S/$p.image" 2>/dev/null || exit 1 ;;
  *" get pod "*"openbao-active"*)
    p=$(WANT=pod pod_after "$@"); cat "$S/$p.active" 2>/dev/null || true ;;
  *" get pod "*"metadata.uid"*)
    p=$(WANT=pod pod_after "$@")
    u=uid-1; [[ -f "$S/deleted-$p" ]] && u=uid-2
    if [[ "$args" == *"phase"* ]]; then echo "$u/$(cat "$S/phase" 2>/dev/null || echo Running)"
    elif [[ "$args" == *"deletionTimestamp"* ]]; then echo "$u/"
    else echo "$u"; fi ;;
  *" get pods "*) head -n "$(cat "$S/running" 2>/dev/null || echo 3)" <<<$'pod/a\npod/b\npod/c' ;;
  *" get clusterrolebinding "*)
    [[ -f "$S/crb-subjects" ]] || absent
    if [[ "$args" == *"subjects"* ]]; then cat "$S/crb-subjects"; else echo "clusterrolebinding/openbao-rh-server-binding"; fi ;;
  *" wait "*"job/"*)
    for j in $(cat "$S/fail-jobs" 2>/dev/null); do [[ "$args" == *"job/$j"* ]] && exit 1; done
    exit 0 ;;
  *" get secret openbao-rh-check-"*)
    [[ -f "$S/eso-bad" ]] && { printf 'stale' | base64; exit 0; }
    sed -n 's/^    openbao-rehearsal\/marker: //p' "$FAKE/applied.yaml" | tail -n 1 | tr -d '\n' | base64 ;;
  *) : ;;
esac
FAKE
chmod +x "$WORK/bin/kubectl"
# The script's polls wait in sleep; the test does not.
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/sleep"
export PATH="$WORK/bin:$PATH" FAKE="$WORK"

reset() {
  rm -rf "$WORK/state" "$WORK/applied.yaml" "$WORK/calls"
  mkdir -p "$WORK/state"
  : > "$WORK/calls"
}
# The rehearsal namespace as up leaves it.
own_ns() {
  touch "$WORK/state/ns-exists"
  echo openbao-rehearsal > "$WORK/state/ns-label"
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
reset
echo 2 > "$WORK/state/running"
run 1 "up fails when three members are not Running in time" "$SCRIPT" up
touch "$WORK/state/ns-exists"
run 2 "up refuses an existing namespace" "$SCRIPT" up
reset
run 2 "up refuses a malformed FROM_TAG" env FROM_TAG=latest "$SCRIPT" up
run 2 "status refuses a malformed CLIENT_TAG" env CLIENT_TAG='2.3.1"; x: "' "$SCRIPT" status
if [[ -s "$WORK/calls" ]]; then bad "a malformed input reached kubectl"; else ok "a malformed input stops before any kubectl call"; fi
echo "ServiceAccount/default/someone;" > "$WORK/state/crb-subjects"
run 2 "up refuses an existing ClusterRoleBinding of its name" "$SCRIPT" up
if called " create "; then bad "up created over an existing binding"; else ok "up created nothing over an existing binding"; fi
reset
touch "$WORK/state/forbidden-clusterrolebinding"
run 2 "up stops when it cannot read whether the binding exists" "$SCRIPT" up
if called " create "; then bad "up created after a failed read"; else ok "up created nothing after a failed read"; fi
reset
run 2 "status refuses a namespace it did not make" "$SCRIPT" status
reset
run 0 "up creates, never applies" "$SCRIPT" up
if called " apply "; then bad "up applied"; else ok "up used create only"; fi

# --- restore
reset
own_ns
member openbao-rh-0 2.3.1 false true false
run 0 "restore applies its Job" "$SCRIPT" restore
if python3 - "$WORK/applied.yaml" <<'PY'
import sys, yaml
errors = []
job = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d][0]
spec = job["spec"]["template"]["spec"]
if job["metadata"]["namespace"] != "openbao": errors.append("namespace")
# The default source reads MinIO with the off-site copy's read-only key; the
# snapshot CronJob's key can only upload.
if spec["serviceAccountName"] != "offsite-copy": errors.append("service account")
login = spec["initContainers"][0]["args"][0]
if "role=offsite-copy-role" not in login or "platform/offsite-copy" not in login: errors.append("minio login")
restore = spec["containers"][0]
script = restore["args"][0]
if "token lookup" not in script or '*"Code: 403"*|*"Code: 503"*' not in script: errors.append("restore not verified by the server's answer")
# The account's token reaches the login container only.
if spec.get("automountServiceAccountToken") is not False: errors.append("token automounted")
holders = [c["name"] for c in spec["initContainers"] + spec["containers"]
           if any(m["name"] == "sa-token" for m in c.get("volumeMounts", []))]
if holders != ["login"]: errors.append("token mounted in %s" % holders)
if "jwt=@/var/run/secrets/openbao-login/token" not in login: errors.append("login token path")
fetch = spec["initContainers"][1]["args"][0]
if "IsTruncated>false" not in fetch or "> /work/listing.xml" not in fetch: errors.append("listing not whole")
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
then ok "restore: namespace, account, token in login only, whole listing, target, image, verified, no key printed, limits"; else bad "restore: Job"; fi
: > "$WORK/applied.yaml"
run 0 "restore from the live cluster applies its Job" env SOURCE=live "$SCRIPT" restore
if python3 - "$WORK/applied.yaml" <<'PY'
import sys, yaml
spec = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d][0]["spec"]["template"]["spec"]
sys.exit(0 if spec["serviceAccountName"] == "openbao-snapshot" else 1)
PY
then ok "restore SOURCE=live runs as the snapshot account"; else bad "restore SOURCE=live: account"; fi
echo openbao-rh-restore- > "$WORK/state/fail-jobs"
run 1 "restore fails when its Job fails" env SOURCE=live "$SCRIPT" restore
rm -f "$WORK/state/fail-jobs" "$WORK/state/ns-label"
run 2 "restore refuses a namespace it did not make" "$SCRIPT" restore
own_ns
member openbao-rh-0 2.3.1 true true false
run 2 "restore refuses an initialized member" "$SCRIPT" restore
member openbao-rh-0 2.3.1 false true false
run 2 "restore refuses a malformed SNAPSHOT" env SNAPSHOT='x; rm -rf /' "$SCRIPT" restore
run 2 "restore refuses an unknown SOURCE" env SOURCE=elsewhere "$SCRIPT" restore

# --- checks
reset
own_ns
for m in 0 1 2; do member "openbao-rh-$m" 2.3.1 true false "$([[ $m == 0 ]] && echo true || echo false)"; done
run 0 "checks against a member passes when the Secret holds the marker" "$SCRIPT" checks openbao-rh-1
if python3 - "$WORK/applied.yaml" <<'PY'
import sys, yaml
errors = []
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
addr = "http://openbao-rh-1.openbao-rh-internal.openbao-rehearsal.svc.cluster.local:8200"
by = {(d["kind"], d["metadata"]["name"].rsplit("-", 1)[0]): d for d in docs}
store = by[("SecretStore", "openbao-rh-check")]
if store["spec"]["provider"]["vault"]["server"] != addr: errors.append("store server")
write = by[("Job", "openbao-rh-write")]["spec"]["template"]["spec"]
if write["serviceAccountName"] != "go-schwab-auth": errors.append("write account")
if "role=schwab-ddowell-auth-role" not in write["containers"][0]["args"][0]: errors.append("write role")
read = by[("Job", "openbao-rh-read")]["spec"]["template"]["spec"]
if read["serviceAccountName"] != "default": errors.append("read account")
es = by[("ExternalSecret", "openbao-rh-check")]
marker = es["metadata"]["annotations"]["openbao-rehearsal/marker"]
# This run's ExternalSecret reads through this run's SecretStore only.
run = es["metadata"]["name"].rsplit("-", 1)[1]
if not (store["metadata"]["name"].endswith("-" + run) and es["spec"]["secretStoreRef"]["name"] == store["metadata"]["name"]
        and es["spec"]["target"]["name"] == es["metadata"]["name"]):
    errors.append("check objects not this run's own")
oidc = by[("Job", "openbao-rh-oidc")]["spec"]["template"]["spec"]
if "jwks_uri" not in oidc["containers"][0]["args"][0]: errors.append("oidc discovery not checked whole")
if oidc.get("automountServiceAccountToken") is not False: errors.append("oidc probe holds a token")
# The synced Secret carries the label, so the next run and down know it.
if es["spec"]["target"]["template"]["metadata"]["labels"].get("app.kubernetes.io/part-of") != "openbao-rehearsal":
    errors.append("synced Secret unlabelled")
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
if called " apply "; then bad "checks applied"; else ok "checks used create only"; fi
touch "$WORK/state/forbidden-namespace"
run 2 "checks stops when it cannot read the namespace" "$SCRIPT" checks service

# --- roll
healthy() { # three unsealed members on 2.3.1, openbao-rh-0 active
  reset; own_ns
  for m in 0 1 2; do member "openbao-rh-$m" 2.3.1 true false "$([[ $m == 0 ]] && echo true || echo false)"; done
}
refused() { # <name> <args...>: exit 2 and no pod deleted, no image set
  local name="$1"; shift
  run 2 "$name" "$SCRIPT" roll "$@"
  if called "delete pod" || called "set image"; then bad "$name: changed something"; fi
}
healthy
refused "roll refuses the active member first" openbao-rh-0 "$DIGEST"
refused "roll refuses a malformed tag" openbao-rh-1 2.7
refused "roll refuses a tag not pinned by digest" openbao-rh-1 2.7.3
refused "roll refuses an unknown member" openbao-1 "$DIGEST"
run 0 "roll takes a standby" "$SCRIPT" roll openbao-rh-1 "$DIGEST"
if called "set image statefulset/openbao-rh openbao=quay.io/openbao/openbao:$DIGEST" && called "delete pod openbao-rh-1"; then
  ok "roll set the image and deleted that member"; else bad "roll: calls"; fi
healthy
touch "$WORK/state/fail-delete"
run 1 "roll fails when the member cannot be deleted" "$SCRIPT" roll openbao-rh-1 "$DIGEST"
if [[ $(grep -c "set image" "$WORK/calls") -eq 2 ]] && tail -n 1 "$WORK/calls" | grep -q -x -F -- "-n openbao-rehearsal set image statefulset/openbao-rh openbao=quay.io/openbao/openbao:2.3.1"; then
  ok "roll put the old image back when the delete failed"; else bad "roll: no revert"; sed 's/^/     /' "$WORK/calls"; fi
healthy
touch "$WORK/state/delete-ambiguous"
run 1 "roll fails when the delete may have been accepted" "$SCRIPT" roll openbao-rh-1 "$DIGEST"
if [[ $(grep -c "set image" "$WORK/calls") -eq 1 ]]; then ok "roll left the new image when the pod was going"; else bad "roll reverted under a replaced pod"; fi
healthy
echo Pending > "$WORK/state/phase"
run 1 "roll fails when the new member never runs" "$SCRIPT" roll openbao-rh-1 "$DIGEST"
healthy
rm "$WORK/state/openbao-rh-2.image"
refused "roll refuses a member whose image cannot be read" openbao-rh-1 "$DIGEST"
healthy
member openbao-rh-1 "$DIGEST" true false false
member openbao-rh-2 "$DIGEST" true false false
echo '{"initialized": true, "sealed": false, "version": "2.7.3 (dev)"}' > "$WORK/state/openbao-rh-2.json"
refused "roll does not read a version with spaces as the wanted one" openbao-rh-0 "$DIGEST"
healthy
printf 'sha256:%064d\n' 1 > "$WORK/state/imageid-after"
run 1 "roll fails when the new pod runs another digest" "$SCRIPT" roll openbao-rh-1 "$DIGEST"
healthy
member openbao-rh-1 "$DIGEST" true true false
refused "roll refuses while a member is sealed" openbao-rh-2 "$DIGEST"
healthy
: > "$WORK/state/openbao-rh-1.active"
refused "roll refuses when a standby's active label cannot be read" openbao-rh-2 "$DIGEST"
healthy
echo '{"initialized": true, "version": "2.3.1"}' > "$WORK/state/openbao-rh-2.json"
refused "roll refuses a status with no sealed field" openbao-rh-1 "$DIGEST"
healthy
rm "$WORK/state/openbao-rh-2.json"
refused "roll refuses when a member is unreachable" openbao-rh-1 "$DIGEST"
healthy
echo true > "$WORK/state/openbao-rh-1.active"
refused "roll refuses two active members" openbao-rh-2 "$DIGEST"
healthy
rm "$WORK/state/ns-label"
refused "roll refuses a namespace it did not make" openbao-rh-1 "$DIGEST"
healthy
member openbao-rh-1 "$DIGEST" true false false
echo '{"initialized": true, "sealed": false, "version": "2.3.1"}' > "$WORK/state/openbao-rh-2.json"
echo "quay.io/openbao/openbao:$DIGEST" > "$WORK/state/openbao-rh-2.image"
refused "roll refuses the active member while a standby reports the old version" openbao-rh-0 "$DIGEST"
healthy
member openbao-rh-1 "$DIGEST" true false false
member openbao-rh-2 "$DIGEST" true false false
printf 'sha256:%064d\n' 0 > "$WORK/state/openbao-rh-2.digest"
refused "roll refuses the active member while a standby still runs the old digest" openbao-rh-0 "$DIGEST"
healthy
member openbao-rh-1 "$DIGEST" true false false
member openbao-rh-2 "$DIGEST" true false false
run 0 "roll takes the active member once both standbys report the tag" "$SCRIPT" roll openbao-rh-0 "$DIGEST"

# --- down
reset
touch "$WORK/state/ns-exists"
echo someone-else > "$WORK/state/ns-label"
run 2 "down refuses a namespace it did not make" "$SCRIPT" down
if called "delete"; then bad "down deleted something before refusing"; else ok "down deleted nothing when it refused"; fi
reset
own_ns
echo "ServiceAccount/openbao-rehearsal/openbao-rh;" > "$WORK/state/crb-subjects"
printf '%s\n' externalsecret.external-secrets.io/openbao-rh-check-1216073000 job.batch/openbao-rh-write-1216073000 \
  secretstore.external-secrets.io/someone-elses > "$WORK/state/labelled-schwab-ddowell"
echo job.batch/openbao-rh-restore-20261216073000 > "$WORK/state/labelled-openbao"
run 0 "down deletes its own namespace" "$SCRIPT" down
for want in "-n schwab-ddowell delete externalsecret.external-secrets.io/openbao-rh-check-1216073000" \
            "-n schwab-ddowell delete job.batch/openbao-rh-write-1216073000" \
            "-n openbao delete job.batch/openbao-rh-restore-20261216073000" \
            "delete clusterrolebinding openbao-rh-server-binding" \
            "delete namespace openbao-rehearsal"; do
  if grep -q -x -F -e "$want --ignore-not-found" -e "$want" -e "$want --wait=true" "$WORK/calls"; then ok "down: $want"; else bad "down: missing $want"; fi
done
if [[ $(grep -c -E "(^| )delete " "$WORK/calls") -eq 5 ]]; then ok "down: those five deletions and no other"; else bad "down: deletions"; grep delete "$WORK/calls" | sed 's/^/     /'; fi
if grep -q "left schwab-ddowell/secretstore.external-secrets.io/someone-elses alone" "$WORK/out"; then ok "down named the labelled object it left"; else bad "down: no word on the foreign object"; fi
reset
own_ns
echo "ServiceAccount/kube-system/someone;" > "$WORK/state/crb-subjects"
run 0 "down with a binding that is not the rehearsal's" "$SCRIPT" down
if called "delete clusterrolebinding"; then bad "down deleted a binding for another subject"; else ok "down left a binding for another subject alone"; fi
reset
echo "ServiceAccount/openbao-rehearsal/openbao-rh;ServiceAccount/kube-system/someone;" > "$WORK/state/crb-subjects"
run 0 "down with a binding that has an extra subject" "$SCRIPT" down
if called "delete clusterrolebinding"; then bad "down deleted a binding with another subject too"; else ok "down left a binding with another subject too alone"; fi
for kind in namespace clusterrolebinding; do
  reset
  own_ns
  echo "ServiceAccount/openbao-rehearsal/openbao-rh;" > "$WORK/state/crb-subjects"
  touch "$WORK/state/forbidden-$kind"
  run 2 "down stops when it cannot read the $kind" "$SCRIPT" down
  if called "delete"; then bad "down deleted after a failed $kind read"; else ok "down deleted nothing after a failed $kind read"; fi
done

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
tasks = play["tasks"]
first = tasks[0].get("ansible.builtin.assert", {})
# Evaluate the assertion as Ansible would: a bare Jinja expression.
import jinja2
that = jinja2.Environment().compile_expression(str(first.get("that", "False")))
for ns, rel, want in [("openbao", "openbao", True), ("openbao-rehearsal", "openbao-rh", True),
                      ("openbao", "openbao-rh", False), ("openbao-rehearsal", "openbao", False)]:
    if bool(that(openbao_namespace=ns, openbao_release=rel)) != want:
        errors.append("the first task's assertion gives %s for %s/%s" % (not want, ns, rel))
pods = [t for t in tasks if t.get("register") == "openbao_pods_raw"][0]["ansible.builtin.command"]
if "app.kubernetes.io/instance={{ openbao_release }}" not in pods:
    errors.append("the pod selector does not name the release")
print("\n".join(errors)); sys.exit(1 if errors else 0)
PY
then ok "unseal playbook: defaults name production, nothing literal"; else bad "unseal playbook"; fi

echo "passed $PASS, failed $FAIL"
[[ $FAIL -eq 0 ]]
