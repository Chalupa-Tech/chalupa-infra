#!/usr/bin/env bash
# scripts/sharadar/move-files.sh and delete.sh against a fake cluster: what they
# refuse, what they change, and that nothing outside their scope is deleted.
# `sudo` is replaced on PATH, so no real kubectl is ever called.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/shtest.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/bin/sudo" <<'PY'
#!/usr/bin/env python3
"""Enough of `sudo -u k8sadmin kubectl --kubeconfig=...` for the two scripts; state is a JSON file."""
import json, os, re, sys
path = os.environ["FAKE"]
S = json.load(open(path))
a = sys.argv[1:]
assert a[:3] == ["-u", "k8sadmin", "kubectl"] and a[3].startswith("--kubeconfig="), a
a = a[4:]
ns, out, sel, words, flags = "", "", "", [], []
it = iter(a)
for x in it:
    if x == "-n": ns = next(it)
    elif x == "-o": out = next(it)
    elif x == "-l": sel = next(it)
    elif x in ("-p", "--type", "-f"): flags.append((x, next(it)))
    elif x.startswith("-"): flags.append((x, ""))
    else: words.append(x)
verb, *rest = words
short = lambda k: k.split(".")[0].rstrip("s") if k != "pvc" else "pvc"
def key(kind, name): return f"{'' if kind == 'pv' else ns}/{kind}/{name}"
def save(): json.dump(S, open(path, "w"))
names = {f for f, _ in flags}
if verb == "get":
    kind = short(rest[0])
    hits = {k: v for k, v in S.items() if k.startswith(key(kind, "")) and (len(rest) < 2 or k == key(kind, rest[1]))}
    if len(rest) > 1 and not hits:
        if "--ignore-not-found" in names: sys.exit(0)
        sys.exit("NotFound " + rest[1])
    if out == "name": print("\n".join(f"{kind}/{k.split('/')[2]}" for k in hits))
    elif out == "json": print(json.dumps({"items": list(hits.values())}))
    else:
        def look(m):
            v = next(iter(hits.values()))
            for p in m[1].strip(".").split("."): v = (v or {}).get(p) if isinstance(v, dict) else None
            return "" if v is None else str(v)
        print(re.sub(r"\{([^}]*)\}", look, out.removeprefix("jsonpath=")), end="")
elif verb == "delete":
    if rest[0].startswith(tuple("abcdefghijklmnopqrstuvwxyz")) and "/" in rest[0]: rest = rest[0].split("/")
    for kind in map(short, rest[0].split(",")):
        want = rest[1:]
        if not want and not sel and "--all" not in names: sys.exit("delete with no name: " + " ".join(a))
        for k in [k for k in S if k.startswith(key(kind, "")) and (k.split("/")[2] in want or not want and (
                not sel or S[k].get("labels") == sel))]:
            del S[k]; print("DELETED", k, file=sys.stderr)
            for pv in S.values():       # Retain: the volume is released, not deleted
                if kind == "pvc" and (pv.get("spec") or {}).get("claimRef", {}) == {"namespace": ns, "name": k.split("/")[2]}:
                    pv["status"] = {"phase": "Released"}
    save()
elif verb == "patch":
    S[key("pv", rest[1])]["spec"]["claimRef"] = r = json.loads(dict(flags)["-p"])[0]["value"]
    claim = S[f"{r['namespace']}/pvc/{r['name']}"]
    if claim["spec"]["volumeName"] == rest[1]: claim["status"] = {"phase": "Bound"}
    save()
elif verb == "apply":
    assert "kind: Snapshot" in sys.stdin.read()
    S["longhorn-system/snapshot/before-sharadar-move"] = {"status": {"readyToUse": "true"}}; save()
else: sys.exit("unexpected: " + " ".join(a))
PY
chmod +x "$tmp/bin/sudo"
export PATH="$tmp/bin:$PATH" FAKE="$tmp/state.json"
PV=pvc-a375ebd7-b9b2-4885-9584-4194ff17ed91

state() { PV=$PV python3 - "$1" <<'PY'
import json, os, sys
pv = os.environ["PV"]
def vol(name, ns, claim, **spec):
    return {"metadata": {"name": name}, "status": {"phase": "Bound"}, "spec": {
        "persistentVolumeReclaimPolicy": "Retain", "capacity": {"storage": "50Gi"},
        "claimRef": {"namespace": ns, "name": claim}, "csi": {"driver": "driver.longhorn.io", "volumeHandle": name}, **spec}}
lh = {"status": {"actualSize": 1000, "state": "detached"}}
S = {f"/pv/{pv}": vol(pv, "schwab-ddowell", "sharadar-data"), f"longhorn-system/volume/{pv}": lh,
     "/pv/other": vol("other", "schwab-ddowell", "keep"), "longhorn-system/volume/other": lh,
     "schwab-ddowell/pvc/sharadar-data": {}, "schwab-ddowell/pvc/keep": {}, "schwab-ddowell/secret/schwab-app": {},
     "schwab-ddowell/secret/sharadar-api": {}, "schwab-ddowell/cronjob/sharadar-day4": {},
     "sharadar/pvc/sharadar-data": {"spec": {"volumeName": pv}, "status": {"phase": "Pending"}}}
if sys.argv[1] == "two":
    S[f"/pv/{pv}"]["spec"]["claimRef"]["namespace"] = "sharadar"
    del S["schwab-ddowell/pvc/sharadar-data"]
    for n, c in (("db", "sharadar-db"), ("sc", "sharadar-scratch")):
        S |= {f"/pv/{n}": vol(n, "sharadar", c + "-1"), f"longhorn-system/volume/{n}": lh, f"sharadar/cluster/{c}": {},
              f"sharadar/pvc/{c}-1": {"labels": "cnpg.io/cluster=" + c}, f"sharadar/secret/{c}-loader": {},
              f"sharadar/externalsecret/{c}-loader": {}, f"sharadar/configmap/{c}-migrations": {}}
    S |= {"sharadar/job/sharadar-scratch-migrate": {}, "sharadar/cronjob/day4": {}}
json.dump(S, open(os.environ["FAKE"], "w"))
PY
}
put() { python3 -c 'import json,sys; p,k,v=sys.argv[1:]; s=json.load(open(p)); s[k]=json.loads(v); json.dump(s,open(p,"w"))' "$FAKE" "$1" "$2"; }
edit() { python3 -c 'import json,sys; p,e=sys.argv[1:]; s=json.load(open(p)); exec(e); json.dump(s,open(p,"w"))' "$FAKE" "$1"; }
keys() { python3 -c 'import json,sys; print("\n".join(sorted(json.load(open(sys.argv[1])))))' "$FAKE"; }
has() { keys | grep -qxF "$1" || { echo "FAIL: $1 is gone"; exit 1; }; }
gone() { if keys | grep -qxF "$1"; then echo "FAIL: $1 is still there"; exit 1; fi; }
refuses() { # <message> <command...>: it fails, says why, and the state is as it was
  local want=$1 before; shift; before=$(cat "$FAKE")
  if out=$("$@" 2>&1 < /dev/null); then echo "FAIL: not refused: $want"; exit 1; fi
  grep -qF "$want" <<< "$out" || { echo "FAIL: wanted '$want', got: $out"; exit 1; }
  [ "$(cat "$FAKE")" = "$before" ] || { echo "FAIL: changed something before refusing: $want"; exit 1; }
}
move=$root/scripts/sharadar/move-files.sh del=$root/scripts/sharadar/delete.sh

echo "== the move's refusals"
state one; edit "s['/pv/$PV']['spec']['persistentVolumeReclaimPolicy']='Delete'"; refuses "not Retain" "$move"
state one; edit "s['/pv/$PV']['spec']['capacity']['storage']='20Gi'"; refuses "asks 50Gi" "$move"
state one; put argocd/application/schwab-ddowell-sharadar '{}'; refuses "ArgoCD still has" "$move"
state one; edit "s['sharadar/pvc/sharadar-data']['spec']['volumeName']='x'"; refuses "does not name this volume" "$move"
state one; put schwab-ddowell/pod/p '{"metadata":{"name":"p"},"status":{"phase":"Running"},"spec":{"volumes":[{"persistentVolumeClaim":{"claimName":"sharadar-data"}}]}}'
refuses "pods still use the claim: p" "$move"

echo "== the move"
state one; "$move" > "$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }
grep -q "^moved:" "$tmp/out"
for k in "/pv/$PV" "longhorn-system/volume/$PV" schwab-ddowell/pvc/keep schwab-ddowell/secret/schwab-app sharadar/pvc/sharadar-data; do has "$k"; done
for k in schwab-ddowell/pvc/sharadar-data schwab-ddowell/secret/sharadar-api schwab-ddowell/cronjob/sharadar-day4; do gone "$k"; done
"$move" | grep -qx "already moved"

echo "== the move, stopped after the old claim went, finishes when run again"
state one; edit "del s['schwab-ddowell/pvc/sharadar-data']"; "$move" > /dev/null 2>&1; has "/pv/$PV"; "$move" | grep -qx "already moved"

echo "== delete scratch takes the scratch database only"
state two; keys | grep -v -- "scratch\|/sc$" > "$tmp/want"
"$del" scratch > "$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }
keys > "$tmp/got"; diff "$tmp/want" "$tmp/got"; grep -q "^deleted 1 volumes, 1000 bytes" "$tmp/out"

echo "== delete all: refuses while ArgoCD has it or unconfirmed, then leaves no volume"
state two; put argocd/applicationset/sharadar '{}'; refuses "ArgoCD still has ApplicationSet" "$del" all
state two; put argocd/application/sharadar-db '{}'; refuses "ArgoCD still has a Sharadar Application" "$del" all
state two; before=$(cat "$FAKE"); if "$del" all <<< "yes" > /dev/null 2>&1; then echo "FAIL: not confirmed"; exit 1; fi; [ "$(cat "$FAKE")" = "$before" ]
"$del" all <<< "DELETE SHARADAR" > "$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }
grep -q "^deleted 3 volumes, 3000 bytes" "$tmp/out"
for k in "/pv/$PV" /pv/db /pv/sc "longhorn-system/volume/$PV" longhorn-system/volume/db sharadar/cluster/sharadar-db sharadar/pvc/sharadar-data; do gone "$k"; done
for k in /pv/other longhorn-system/volume/other schwab-ddowell/pvc/keep; do has "$k"; done

echo "== a Longhorn backup left behind is reported, and fails"
state two; put longhorn-system/backupvolume/b "{\"volumeName\":\"$PV\"}"
if "$del" all <<< "DELETE SHARADAR" > "$tmp/out" 2>&1; then echo "FAIL: a backup passed"; exit 1; fi; grep -q "A LONGHORN BACKUP EXISTS of $PV" "$tmp/out"
echo "sharadar scripts: ok"
