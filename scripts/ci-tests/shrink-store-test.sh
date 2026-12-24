#!/usr/bin/env bash
# shrink-store.sh against a stand-in kubectl that keeps state: what it changes
# and in which order, what it refuses, and where it leaves things when a step
# fails (platform phase 191). It does not test Longhorn, ArgoCD or the copy.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/shrink-store.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# The sizes it asks for are the ones in the charts.
for pair in victoria-logs:3Gi victoria-traces:3Gi observability:2Gi; do
  grep -qE "^ +size: ${pair##*:}\$" "$root/k8s/platform/${pair%%:*}/values.yaml" || { echo "FAIL: ${pair%%:*} has no size: ${pair##*:}" >&2; exit 1; }
done
# A checkout whose HEAD has them, for the script's `git show`.
mkdir -p "$work/repo/scripts/longhorn"
cp "$root/scripts/longhorn/shrink-store.sh" "$work/repo/scripts/longhorn/"
for app in victoria-logs victoria-traces observability; do
  mkdir -p "$work/repo/k8s/platform/$app"; cp "$root/k8s/platform/$app/values.yaml" "$work/repo/k8s/platform/$app/"
done
g() { git -C "$work/repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
g init -q
g commit -q --allow-empty -m before; before="$(g rev-parse HEAD)"
g add -A; g commit -q -m sizes; after="$(g rev-parse HEAD)"

cat >"$work/kubectl" <<'K'
#!/usr/bin/env python3
import json, os, sys
path, args = os.environ["STATE"], sys.argv[1:]
s = json.load(open(path))
fail = os.environ.get("FAIL", "")
line = " ".join(args)
def out(x): print(x, end="")
def log(x): s["log"].append(x)
def done(code=0):
    json.dump(s, open(path, "w")); sys.exit(code)
if fail and fail in line: print("made to fail:", line, file=sys.stderr); done(1)
ns = None
if args[0] == "-n": ns, args = args[1], args[2:]
verb, rest = args[0], args[1:]
claims, pvs = s["claims"], s["pvs"]
def drop(name):
    pv = claims.pop(name)["pv"]
    if pvs[pv]["policy"] == "Delete": del pvs[pv]
    else: pvs[pv]["ref"] = "released"
if verb == "get":
    kind, name = rest[0], (rest[1] if len(rest) > 1 and rest[1][0] != "-" else "")
    if "/" in kind: kind, name = kind.split("/")
    if kind == "pvc":
        c = claims.get(name)
        if c is None: done(0 if "--ignore-not-found" in rest else 1)
        size, pv = c["size"], c["pv"]
        if "json" in rest: out(json.dumps({"metadata": {"name": name, "namespace": ns, "labels": c["labels"], "annotations": {"argocd.argoproj.io/tracking-id": "t", "pv.kubernetes.io/bind-completed": "yes"}}, "spec": {"storageClassName": c["class"]}}))
        elif "requests" in line: out(f"{pv} {size} Bound")
        elif "capacity" in line: out(f"Bound {size}")
        elif "storageClassName" in line: out(c["class"])
        elif "volumeName" in line: out(pv)
        elif "labels" in line: out("enabled" if any(g in line for g in c["labels"]) or any(k.replace(".", "\\.") in line for k in c["labels"]) else "")
        else: out("persistentvolumeclaim/" + name)
    elif kind == "pv":
        if name not in pvs: done(0 if "--ignore-not-found" in rest else 1)
        out(pvs[name]["policy"] if "Reclaim" in line else "persistentvolume/" + name)
    elif kind == "volumes.longhorn.io":
        if "range" in line: out(os.environ.get("VOLUMES", "attached healthy v1\ndetached unknown v2\n"))
        elif "lastBackupAt" in line: out(s["backup"])
        else: out("attached healthy")
    elif kind == "application":
        if "sync.revision" in line: out(f"{s['rev']} operation= phase=Succeeded enabled={s['auto']}")
        else: out(f"||Succeeded|{s['auto']}")
    elif kind == "pods": out("pod/p" if s["running"] else "")
    elif kind == "job":
        if "succeeded" in line: out("" if s["copyfails"] else "1")
        elif "conditions" in line: out("Failed" if s["copyfails"] else "Complete")
    elif kind == "deployment": out("an-image")
    elif kind == "statefulset": done(0 if s["running"] else 1)
    else: done(9)
elif verb == "patch" and rest[0] == "application":
    s["auto"] = "true" if '"enabled":true' in line else "false"; log("resume" if s["auto"] == "true" else "pause")
    # ArgoCD makes what is missing: the StatefulSet, and its claim when there is none.
    if s["auto"] == "true" and s["store"] != "grafana":
        s["running"] = True
        if s["claim"] not in claims:
            pvs["pv-empty"] = {"policy": "Delete", "ref": s["claim"]}
            claims[s["claim"]] = {"pv": "pv-empty", "size": "3Gi", "class": "longhorn", "labels": {"recurring-job-group.longhorn.io/backup-7d": "enabled"}}
elif verb == "patch" and rest[0] == "pv":
    if "Retain" in line: pvs[rest[1]]["policy"] = "Retain"; log("keep " + rest[1])
    else:
        assert '"name":"%s"' % s["claim"] in line and '"uid":null' in line, line
        pvs[rest[1]]["ref"] = "reserved"; log("reserve " + rest[1])
elif verb == "scale": s["running"] = "--replicas=1" in rest; log("scale " + rest[-1][-1])
elif verb == "delete":
    if rest[0].startswith("statefulset/"): s["running"] = False; log("delete statefulset")
    elif rest[0] == "pvc":
        assert not s["running"], "a claim deleted under a running store"
        drop(rest[1]); log("delete claim " + ("old" if rest[1] == s["claim"] else rest[1]))
    elif rest[0] == "job": pass
    else: done(9)
elif verb == "create" and rest[0] == "job": log("backup " + rest[-1].split("/")[-1])
elif verb == "create" and rest[1] == "-":
    text = sys.stdin.read(); assert "readOnly: true" in text and "sha256sum" in text
    assert not s["running"], "copied under a running store"
    old = claims[s["claim"]]; assert f"storageClassName: {old['class']}" in text
    pvs["pv-new"] = {"policy": pvs[old["pv"]]["policy"], "ref": "tmp"}
    claims[s["store"] + "-shrink"] = {"pv": "pv-new", "size": "?", "class": old["class"], "labels": {}}; log("copy")
elif verb == "create":
    m = json.load(open(rest[1])); pv = m["spec"]["volumeName"]
    assert pvs[pv]["ref"] == "reserved" and list(m["metadata"]["annotations"]) == ["argocd.argoproj.io/tracking-id"], (pvs, m)
    pvs[pv]["ref"] = m["metadata"]["name"]
    claims[m["metadata"]["name"]] = {"pv": pv, "size": m["spec"]["resources"]["requests"]["storage"], "class": m["spec"]["storageClassName"], "labels": m["metadata"]["labels"]}; log("create claim")
elif verb in ("annotate", "rollout", "logs"): pass
else: print("unexpected:", line, file=sys.stderr); done(9)
done()
K
chmod +x "$work/kubectl"

# t <name> <store> <exit> <steps> <store running> <auto-sync> <volume the claim has> <volumes there are>
t() {
  local rc=0 got
  STORE="$2" REV="${REV:-$after}" BACKUP="${BACKUP:-$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(hours=6)).strftime("%Y-%m-%dT%H:%M:%SZ"))')}" python3 - "$work/state" <<'P'
import json, os, sys
store = os.environ["STORE"]
claim, cls, policy, size, group = {
  "logs": ("server-volume-victoria-logs-victoria-logs-single-server-0", "longhorn", "Delete", "10Gi", "backup-7d"),
  "traces": ("server-volume-victoria-traces-vt-single-server-0", "longhorn", "Delete", "8Gi", "backup-7d"),
  "grafana": ("observability-grafana", "longhorn-single", "Retain", "10Gi", "backup-14d")}[store]
json.dump({"store": store, "claim": claim, "rev": os.environ["REV"], "backup": os.environ["BACKUP"], "auto": os.environ.get("AUTO", ""), "running": True,
  "copyfails": bool(os.environ.get("COPYFAILS")), "log": [], "pvs": {"pv-old": {"policy": policy, "ref": claim}},
  "claims": {claim: {"pv": "pv-old", "size": os.environ.get("SIZE", size), "class": cls, "labels": {"recurring-job-group.longhorn.io/" + group: "enabled"}}}}, open(sys.argv[1], "w"))
P
  echo "${ANSWER-$2}" | STATE="$work/state" KUBECTL="$work/kubectl" TICK=0 TRIES=3 TMPDIR="$work" \
    bash "$work/repo/scripts/longhorn/shrink-store.sh" "$2" >"$work/out" 2>&1 || rc=$?
  got="$rc|$(python3 - "$work/state" <<'P'
import json, sys
s = json.load(open(sys.argv[1]))
print(",".join(s["log"]), "up" if s["running"] else "down", s["auto"], s["claims"].get(s["claim"], {}).get("pv", "none"), "+".join(sorted(s["pvs"])), sep="|")
P
)"
  [[ "$got" == "$3|$4|$5|$6|$7|$8" ]] || { printf 'FAIL: %s\n got  %s\n want %s\n' "$1" "$got" "$3|$4|$5|$6|$7|$8" >&2; cat "$work/out" >&2; exit 1; }
  echo "ok: $1"; }
swap="keep pv-old,keep pv-new"
t "logs: copied, both volumes kept, the claim on the new one" logs 0 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,delete claim old,reserve pv-new,create claim,resume,backup backup-daily-7d" up true pv-new pv-new+pv-old
grep -q "patch pv pv-old .*Delete" "$work/out" || { echo "FAIL: the command that deletes the old volume is not printed" >&2; exit 1; }
t "grafana: the same, by scaling" grafana 0 \
  "pause,scale 0,copy,$swap,delete claim grafana-shrink,delete claim old,reserve pv-new,create claim,scale 1,resume,backup backup-daily-14d" up true pv-new pv-new+pv-old
t "traces: starts empty, the old volume goes" traces 0 \
  "pause,delete statefulset,delete claim old,resume,backup backup-daily-7d" up true pv-empty pv-empty
COPYFAILS=1 t "logs: a failed copy goes back to the old volume" logs 1 "pause,delete statefulset,copy,resume" up true pv-old pv-new+pv-old
COPYFAILS=1 t "grafana: a failed copy goes back to the old volume" grafana 1 "pause,scale 0,copy,scale 1,resume" up true pv-old pv-new+pv-old
FAIL="create -f /" t "logs: a stop between the claims stays paused, both volumes there" logs 1 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,delete claim old,reserve pv-new" down false none pv-new+pv-old
grep -q "Finish with these" "$work/out" || { echo "FAIL: the commands that finish are not printed" >&2; exit 1; }
FAIL="patch pv pv-old" t "logs: no claim goes when the old volume cannot be kept" logs 1 "pause,delete statefulset,copy,resume" up true pv-old pv-new+pv-old
FAIL="delete pvc" t "traces: a claim that will not go comes back as it was" traces 1 "pause,delete statefulset,resume" up true pv-old pv-old
for store in logs traces grafana; do
  ANSWER=yes t "$store: refuses without its name typed" "$store" 1 "" up "" pv-old pv-old
  ANSWER="" t "$store: refuses with no answer" "$store" 1 "" up "" pv-old pv-old
  REV="$before" t "$store: refuses before ArgoCD has the new size" "$store" 1 "" up "" pv-old pv-old
done
REV=0000000000000000000000000000000000000000 t "refuses a commit this checkout lacks" logs 1 "" up "" pv-old pv-old
BACKUP=2026-01-01T00:00:00Z t "refuses an old backup" traces 1 "" up "" pv-old pv-old
VOLUMES=$'attached degraded v1\n' t "refuses while a volume is degraded" traces 1 "" up "" pv-old pv-old
AUTO=false t "refuses an app somebody paused" logs 1 "" up false pv-old pv-old
SIZE=3Gi t "refuses a claim that is small already" logs 1 "" up "" pv-old pv-old
echo "PASS: shrink-store.sh"
