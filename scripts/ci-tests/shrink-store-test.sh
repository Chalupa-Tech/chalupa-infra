#!/usr/bin/env bash
# shrink-store.sh against a stand-in kubectl that keeps state: what it changes
# and in which order, what it refuses, and where it leaves things when a step
# fails; and the copy, on local files (platform phase 191). It does not test
# Longhorn or ArgoCD.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/shrink-store.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# A checkout whose HEAD has them, for the script's `git show`.
mkdir -p "$work/repo/scripts/longhorn"
cp "$root/scripts/longhorn/shrink-store.sh" "$work/repo/scripts/longhorn/"
for app in victoria-logs victoria-traces observability; do
  mkdir -p "$work/repo/k8s/platform/$app"
  cp "$root/k8s/platform/$app/values.yaml" "$work/repo/k8s/platform/$app/"
done
g() { git -C "$work/repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
g init -q
for f in "$work"/repo/k8s/platform/*/values.yaml; do
  sed -E -i.new 's/^( +size: )[23]Gi$/\110Gi/' "$f"
  printf 'unrelated:\n  size: 3Gi\n  other:\n    size: 2Gi\n' >>"$f"
done
g add '*values.yaml'
g commit -q -m before
before="$(g rev-parse HEAD)"
for f in "$work"/repo/k8s/platform/*/values.yaml; do mv "$f.new" "$f"; done
g add '*values.yaml'
g commit -q -m sizes
after="$(g rev-parse HEAD)"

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
        elif "requests" in line:
            s["looks"] = s.get("looks", 0) + 1
            if s["looks"] == 2 and os.environ.get("SWAPPED"): pv = "pv-another"
            out(f"{pv} {size} Bound " + os.environ.get("GOING", ""))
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
        elif "lastPVCRefAt" in line: out("" if name not in pvs else name + ("" if os.environ.get("HELD") else "2026-12-24T14:00:00Z"))
        elif "lastBackupAt" in line: out(s["backup"])
        elif "labels" in line:
            c = [c for c in claims.values() if c["pv"] == name][0]["labels"]
            out("enabled" if c.get("recurring-job.longhorn.io/source") and any(k.replace(".", "\\.") in line for k in c) else "")
        else: out("attached healthy")
    elif kind == "application":
        if "phase=" in line: out(f"{s['rev']} operation= phase={os.environ.get('PHASE', 'Succeeded')} enabled={s['auto']}")
        elif "refresh" in line:
            if os.environ.get("RESUMED") and "copy" in s["log"]: s["auto"] = "true"
            out(f"||Succeeded|{s['auto']}")
        else: out(os.environ.get("MOVED") or s["rev"])
    elif kind == "pods": out("pod/p" if s["running"] else "")
    elif kind == "job":
        if "succeeded" in line: out("" if s["copyfails"] or s.get("polls", 0) < 2 else "1")
        elif "conditions" in line:
            # The interim condition first, with no count yet, as Kubernetes does.
            s["polls"] = s.get("polls", 0) + 1
            out(("FailureTarget" if s["copyfails"] else "SuccessCriteriaMet") + ("" if s["polls"] == 1 else " Failed" if s["copyfails"] else " Complete"))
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
            claims[s["claim"]] = {"pv": "pv-empty", "size": "3Gi", "class": "longhorn", "labels": {"recurring-job.longhorn.io/source": "enabled", "recurring-job-group.longhorn.io/backup-7d": "enabled"}}
elif verb == "patch" and rest[0] == "pv":
    if "Retain" in line: pvs[rest[1]]["policy"] = "Retain"; log("keep " + rest[1])
    elif '"Delete"' in line:
        pvs[rest[1]]["policy"] = "Delete"; log("release " + rest[1])
        if pvs[rest[1]]["ref"] == "released": del pvs[rest[1]]
    else:
        assert '"name":"%s"' % s["claim"] in line and '"uid":null' in line, line
        pvs[rest[1]]["ref"] = "reserved"; log("reserve " + rest[1])
elif verb == "scale": s["running"] = "--replicas=1" in rest; log("scale " + rest[-1][-1])
elif verb == "delete":
    if rest[0].startswith("statefulset/"): s["running"] = False; log("delete statefulset")
    elif rest[0] == "pvc":
        if rest[1] not in claims: done(0 if "--ignore-not-found" in rest else 1)
        assert not s["running"], "a claim deleted under a running store"
        drop(rest[1]); log("delete claim " + ("old" if rest[1] == s["claim"] else rest[1]))
        if fail == "the answer to delete " + rest[1]: done(1)
    elif rest[0] == "job": pass
    else: done(9)
elif verb == "create" and rest[1] == "-" and s["store"] + "-shrink" not in claims and not s["log"][-1].startswith("reserve"):
    text = sys.stdin.read(); assert "readOnly: true" in text and "sha256sum" in text
    assert not s["running"], "copied under a running store"
    old = claims[s["claim"]]; assert f"storageClassName: {old['class']}" in text
    pvs["pv-new"] = {"policy": pvs[old["pv"]]["policy"], "ref": "tmp"}
    claims[s["store"] + "-shrink"] = {"pv": "pv-new", "size": "?", "class": old["class"], "labels": {}}; log("copy")
elif verb == "label": log("ungroup " + rest[1])
elif verb == "create":
    # Never a file: under sudo, kubectl cannot read the caller's.
    assert rest[1] == "-", rest
    if fail == "the new claim": done(1)
    m = json.load(sys.stdin); pv = m["spec"]["volumeName"]
    assert pvs[pv]["ref"] == "reserved" and list(m["metadata"]["annotations"]) == ["argocd.argoproj.io/tracking-id"], (pvs, m)
    pvs[pv]["ref"] = m["metadata"]["name"]
    if fail == "the answer to create": claims[s["claim"]] = {"pv": pv, "size": "3Gi", "class": "", "labels": {}}; log("create claim"); done(1)
    claims[m["metadata"]["name"]] = {"pv": pv, "size": m["spec"]["resources"]["requests"]["storage"], "class": m["spec"]["storageClassName"], "labels": m["metadata"]["labels"]}; log("create claim")
elif verb in ("annotate", "rollout", "logs"): pass
else: print("unexpected:", line, file=sys.stderr); done(9)
done()
K
chmod +x "$work/kubectl"

# t <name> <store> <exit> <steps> <store running> <auto-sync> <volume the claim has> <volumes there are>
t() {
  local rc=0 got
  rm -f "$work"/*-claim.* # a file an earlier case left proves nothing
  STORE="$2" REV="${REV-$after}" BACKUP="${BACKUP:-$(python3 -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)-d.timedelta(hours=6)).strftime("%Y-%m-%dT%H:%M:%SZ"))')}" python3 - "$work/state" <<'P'
import json, os, sys
store = os.environ["STORE"]
claim, cls, policy, size, group = {
  "logs": ("server-volume-victoria-logs-victoria-logs-single-server-0", "longhorn", "Delete", "10Gi", "backup-7d"),
  "traces": ("server-volume-victoria-traces-vt-single-server-0", "longhorn", "Delete", "8Gi", "backup-7d"),
  "grafana": ("observability-grafana", "longhorn-single", "Retain", "10Gi", "backup-14d")}[store]
policy = os.environ.get("POLICY", policy)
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
  [[ "$got" == "$3|$4|$5|$6|$7|$8" ]] || {
    printf 'FAIL: %s\n got  %s\n want %s\n' "$1" "$got" "$3|$4|$5|$6|$7|$8" >&2
    cat "$work/out" >&2; exit 1
  }
  echo "ok: $1"
}
swap="keep pv-old,keep pv-new"
t "logs: copied, both volumes kept, the claim on the new one" logs 0 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,delete claim old,reserve pv-new,create claim,ungroup pv-old,resume" up true pv-new pv-new+pv-old
# As a shell reads it, the printed patch is JSON that deletes the old volume.
python3 - "$work/out" <<'P' || {
import json, shlex, sys
words = shlex.split([l for l in open(sys.argv[1]) if "patch pv pv-old" in l and "Delete" in l][-1])
assert json.loads(words[words.index("-p") + 1]) == {"spec": {"persistentVolumeReclaimPolicy": "Delete"}}, words
P
  echo "FAIL: the command that deletes the old volume" >&2
  exit 1
}
t "grafana: the same, by scaling" grafana 0 \
  "pause,scale 0,copy,$swap,delete claim grafana-shrink,delete claim old,reserve pv-new,create claim,ungroup pv-old,scale 1,resume" up true pv-new pv-new+pv-old
t "traces: starts empty, the old volume goes" traces 0 \
  "pause,delete statefulset,delete claim old,resume" up true pv-empty pv-empty
COPYFAILS=1 t "logs: a failed copy goes back to the old volume" logs 1 "pause,delete statefulset,copy,release pv-new,delete claim logs-shrink,resume" up true pv-old pv-old
COPYFAILS=1 t "grafana: a failed copy goes back to the old volume" grafana 1 "pause,scale 0,copy,release pv-new,delete claim grafana-shrink,scale 1,resume" up true pv-old pv-old
FAIL="the new claim" t "logs: a stop between the claims stays paused, both volumes there" logs 1 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,delete claim old,reserve pv-new" down false none pv-new+pv-old
grep -q "Finish with these" "$work"/logs-claim.*.finish || {
  echo "FAIL: the commands that finish are not printed" >&2; exit 1
}
! grep -q "delete pvc" "$work/out" || {
  echo "FAIL: told to delete a claim that may be the new one" >&2; exit 1
}
FAIL="the answer to create" t "logs: the same when the claim was made and the answer lost" logs 1 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,delete claim old,reserve pv-new,create claim" down false pv-new pv-new+pv-old
! grep -q "delete pvc" "$work/out" || {
  echo "FAIL: told to delete the new claim" >&2; exit 1
}
COPYFAILS=1 FAIL='"enabled":true' t "logs: a resume that fails is said" logs 1 \
  "pause,delete statefulset,copy,release pv-new,delete claim logs-shrink" down false pv-old pv-old
grep -q "resume FAILED" "$work/out" || {
  echo "FAIL: the failed resume is not said" >&2; exit 1
}
FAIL="patch pv pv-old" t "logs: the old claim stays when its volume cannot be kept" logs 1 "pause,delete statefulset,copy,release pv-new,delete claim logs-shrink,resume" up true pv-old pv-old
FAIL="get pv pv-old --ignore" t "traces: a stop after the claim went comes back empty, and says so" traces 1 "pause,delete statefulset,delete claim old,resume" up true pv-empty pv-empty
grep -q "comes back EMPTY" "$work/out" || {
  echo "FAIL: it does not say that the store is empty" >&2; exit 1
}
FAIL="the answer to delete server-volume-victoria-traces-vt-single-server-0" t "traces: so does a delete that was done and reported an error" traces 1 "pause,delete statefulset,delete claim old,resume" up true pv-empty pv-empty
grep -q "comes back EMPTY" "$work/out" || {
  echo "FAIL: it does not say that the store is empty" >&2; exit 1
}
FAIL="the answer to delete logs-shrink" t "logs: a copy whose claim went first leaves no volume behind" logs 1 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,release pv-new,release pv-old,resume" up true pv-old pv-old
RESUMED=1 t "logs: no swap when somebody resumed the app during the copy" logs 1 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,release pv-new,release pv-old,resume" up true pv-old pv-old
! ls "$work"/*.finish >/dev/null 2>&1 || {
  echo "FAIL: the commands of a swap that was given up are left" >&2; exit 1
}
FAIL='"enabled":true' t "logs: a resume that fails after the swap leaves both volumes" logs 1 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,delete claim old,reserve pv-new,create claim,ungroup pv-old" down false pv-new pv-new+pv-old
grep -q "resume FAILED" "$work/out" || {
  echo "FAIL: the failed resume is not said" >&2; exit 1
}
HELD=1 t "logs: no new claim while Longhorn holds the old one" logs 1 \
  "pause,delete statefulset,copy,$swap,delete claim logs-shrink,delete claim old" down false none pv-new+pv-old
PHASE=Failed t "refuses after a failed sync, which ArgoCD does not retry" traces 1 "" up "" pv-old pv-old
MOVED=x t "stops when the refresh moved ArgoCD to another commit" traces 1 "pause,resume" up true pv-old pv-old
GOING=2026-12-24T00:00:00Z t "refuses a claim that is being deleted" logs 1 "" up "" pv-old pv-old
SWAPPED=1 t "refuses a claim that changed while it asked" traces 1 "" up "" pv-old pv-old
FAIL="delete pvc" t "traces: a claim that will not go comes back as it was" traces 1 "pause,delete statefulset,resume" up true pv-old pv-old
for store in logs traces grafana; do
  ANSWER=yes t "$store: refuses without its name typed" "$store" 1 "" up "" pv-old pv-old
  ANSWER="" t "$store: refuses with no answer" "$store" 1 "" up "" pv-old pv-old
  REV="$before" t "$store: refuses before ArgoCD has the new size" "$store" 1 "" up "" pv-old pv-old
  grep -q "persiste.*size is 10Gi, not" "$work/out" || {
    echo "FAIL: refused for another reason" >&2
    cat "$work/out" >&2; exit 1
  }
done
REV=0000000000000000000000000000000000000000 t "refuses a commit this checkout lacks" logs 1 "" up "" pv-old pv-old
REV="" t "refuses when ArgoCD names no commit" traces 1 "" up "" pv-old pv-old
POLICY=Retain t "traces: refuses a volume that would not go" traces 1 "" up "" pv-old pv-old
BACKUP=2026-01-01T00:00:00Z t "refuses an old backup" traces 1 "" up "" pv-old pv-old
VOLUMES=$'attached degraded v1\n' t "refuses while a volume is degraded" traces 1 "" up "" pv-old pv-old
AUTO=false t "refuses an app somebody paused" logs 1 "" up false pv-old pv-old
SIZE=3Gi t "refuses a claim that is small already" logs 1 "" up "" pv-old pv-old

# The copy itself, as the Job runs it, on real files: once whole, once with a
# file that cannot be read (its hash fails, so the Job must).
python3 - "$root/scripts/longhorn/shrink-store.sh" "$work" >"$work/copy.sh" <<'P'
import re, sys
body = open(sys.argv[1]).read().split("            - |\n")[1].split("          resources:")[0]
body = "\n".join(l[14:] for l in body.splitlines()).replace("\\$", "$").replace("\\\\", "\\").replace("$probe", "test -d partitions")
print(re.sub(r"(?<![\w.$/])/(old|new|tmp)\b", lambda m: sys.argv[2] + "/c/" + m[1], body))
P
copy() {
  rm -rf "$work/c"
  mkdir -p "$work"/c/{old/partitions/day,old/empty,old/lost+found,new,tmp}
  echo a >"$work/c/old/partitions/day/a b"
  echo b >"$work/c/old/..odd"
  : >"$work/c/old/.lock"
}
copy
sh -ec "$(cat "$work/copy.sh")" >"$work/out" || {
  cat "$work/out" >&2
  echo "FAIL: the copy" >&2; exit 1
}
grep -q "copied and compared: *3 files" "$work/out" && [[ -d "$work/c/new/empty" && ! -e "$work/c/new/lost+found" ]] || {
  echo "FAIL: what was copied" >&2; exit 1
}
echo "ok: the copy takes every file, and not lost+found"
mkdir "$work/bin"
printf '#!/bin/sh\nexit 1\n' >"$work/bin/sha256sum"
chmod +x "$work/bin/sha256sum"
copy
if PATH="$work/bin:$PATH" sh -ec "$(cat "$work/copy.sh")" >"$work/out" 2>&1; then
  echo "FAIL: a copy with no hashes passes" >&2; exit 1
fi
echo "ok: a copy that cannot be hashed fails"
echo "PASS: shrink-store.sh"
