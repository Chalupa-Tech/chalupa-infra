#!/usr/bin/env python3
"""The operator's steps for the licensed Sharadar data (data-estate phase 3f).

    ops.py move             point the pull files' volume at namespace sharadar
    ops.py scratch-up       an empty second database, for the rebuild proof and the drill
    ops.py delete scratch   remove that second database
    ops.py delete all       remove every copy in the cluster (a breach: 30 days; cannot be undone)

Run as the operator: each call is `sudo -u k8sadmin kubectl`, since no session
can write in the namespace. Any step can stop: run the same command again and it
goes on. A read that fails stops the script; only a confirmed "not found" counts
as absent. Design: chalupa-brain 2026-12-sharadar-storage-design.md, section 11.
"""
import json
import re
import subprocess
import sys
import time
from pathlib import Path

NS, OLD, CLAIM = "sharadar", "schwab-ddowell", "sharadar-data"
PV = "pvc-a375ebd7-b9b2-4885-9584-4194ff17ed91"
SIZE = "50Gi"
SCRATCH = "sharadar-scratch"
LH = "longhorn-system"
CNPG, LHV = "clusters.postgresql.cnpg.io", "volumes.longhorn.io"
EXTERNAL = "externalsecrets.external-secrets.io"
KUBECTL = ("sudo", "-u", "k8sadmin", "kubectl", "--kubeconfig=/Users/k8sadmin/.kube/config")
# CloudNativePG's claims: <cluster>-<n>, with -wal for a separate WAL volume.
SCRATCH_CLAIM = re.compile(rf"{SCRATCH}-\d+(-wal)?")


class Refused(Exception):
    pass


def kc(*args: str, stdin: str | None = None) -> str:
    return subprocess.run([*KUBECTL, *args], input=stdin, stdout=subprocess.PIPE, text=True, check=True).stdout


def need(ok, why: str) -> None:
    if not ok:
        raise Refused(why)


def get(kind: str, name: str, ns: str | None = None) -> dict | None:
    """The object, or None when the server says there is none; any other failure raises."""
    out = kc("get", kind, name, *(("-n", ns) if ns else ()), "--ignore-not-found", "-o", "json")
    return json.loads(out) if out.strip() else None


def items(kind: str, ns: str | None = None) -> list[dict]:
    return json.loads(kc("get", kind, *(("-n", ns) if ns else ()), "-o", "json"))["items"]


def delete(kind: str, name: str, ns: str | None = None) -> None:
    kc("delete", kind, name, *(("-n", ns) if ns else ()), "--ignore-not-found", "--wait", "--cascade=foreground", "--timeout=300s")


def wait_for(what: str, ready, seconds: int = 300) -> None:
    for _ in range(0, seconds, 5):
        if ready():
            return
        time.sleep(5)
    raise Refused(f"timed out waiting for {what}; run this again")


def name(obj: dict) -> str:
    return obj["metadata"]["name"]


def claim_of(pv: dict) -> tuple[str, str]:
    ref = pv["spec"].get("claimRef") or {}
    return ref.get("namespace", ""), ref.get("name", "")


def pods_using(ns: str, claim: str) -> list[str]:
    return [name(p) for p in items("pods", ns) if p["status"].get("phase") not in ("Succeeded", "Failed")
            and any((v.get("persistentVolumeClaim") or {}).get("claimName") == claim for v in p["spec"].get("volumes", []))]


# ---------------------------------------------------------------- move


def move() -> None:
    """No byte is copied and no volume is deleted: the claim in OLD goes, and its volume is bound to
    the claim in NS. Needs the old claim grown to SIZE, and the PR merged that takes the old chart
    out and adds the new claim, which is then Pending on this volume."""
    need(get("applications.argoproj.io", f"{OLD}-sharadar", "argocd") is None, f"ArgoCD still has {OLD}-sharadar: it would make the old claim again")
    new = get("pvc", CLAIM, NS)
    need(new and new["spec"].get("volumeName") == PV, f"{NS}/{CLAIM} does not name {PV}")
    if new["status"].get("phase") != "Bound":
        rebind()
        wait_for(f"{NS}/{CLAIM} to bind", lambda: ((get("pvc", CLAIM, NS) or {}).get("status") or {}).get("phase") == "Bound")
    need(claim_of(get("pv", PV) or {"spec": {}}) == (NS, CLAIM), f"{PV} is not bound to {NS}/{CLAIM}")
    for cron in ("sharadar-receive", "sharadar-digest-baselines", "sharadar-day4"):
        delete("cronjobs", cron, OLD)
    delete(EXTERNAL, "sharadar-api", OLD)
    delete("secrets", "sharadar-api", OLD)
    delete("serviceaccounts", "sharadar", OLD)
    print(f"moved: {NS}/{CLAIM} holds the pulls, and nothing is left in {OLD}")


def movable() -> dict:
    pv = get("pv", PV)
    need(pv, f"{PV} does not exist")
    need(pv["spec"]["persistentVolumeReclaimPolicy"] == "Retain", f"{PV} is not Retain: deleting its claim would delete the pulls")
    need(pv["spec"]["capacity"]["storage"] == SIZE, f"{PV} is {pv['spec']['capacity']['storage']}, the new claim asks {SIZE}")
    need(claim_of(pv) in ((OLD, CLAIM), (NS, CLAIM)), f"{PV} belongs to {'/'.join(claim_of(pv))}")
    return pv


def rebind() -> None:
    pv, old = movable(), get("pvc", CLAIM, OLD)
    if old:
        # The claim that goes is this volume's, both ways: after a restore it may be bound to another.
        need(old["spec"].get("volumeName") == PV and pv["spec"]["claimRef"].get("uid") == old["metadata"]["uid"],
             f"{OLD}/{CLAIM} is not bound to {PV}: the live pulls are on another volume")
        users = pods_using(OLD, CLAIM)
        need(not users, f"pods still use the claim: {', '.join(users)}")
        kc("delete", "--raw", f"/api/v1/namespaces/{OLD}/persistentvolumeclaims/{CLAIM}", "-f", "-", stdin=json.dumps({
            "apiVersion": "v1", "kind": "DeleteOptions", "preconditions": {"uid": old["metadata"]["uid"]}}))
        wait_for(f"{OLD}/{CLAIM} to go", lambda: get("pvc", CLAIM, OLD) is None)
        pv = movable()
    if claim_of(pv) != (NS, CLAIM) or pv["spec"]["claimRef"].get("uid"):
        kc("patch", "pv", PV, "--type", "json", "-p", json.dumps([
            {"op": "test", "path": "/metadata/resourceVersion", "value": pv["metadata"]["resourceVersion"]},
            {"op": "replace", "path": "/spec/claimRef", "value": {"namespace": NS, "name": CLAIM}}]))


# ---------------------------------------------------------------- scratch database


def scratch_up() -> None:
    import yaml
    chart = Path(__file__).resolve().parents[2] / "k8s/apps/sharadar/db"
    text = subprocess.run(["helm", "template", SCRATCH, str(chart), "--namespace", NS, "--set", f"name={SCRATCH}"],
                          stdout=subprocess.PIPE, text=True, check=True).stdout
    # The service account and the secret store are the real database's.
    docs = [d for d in yaml.safe_load_all(text) if d and d["kind"] not in ("ServiceAccount", "SecretStore")]
    for d in docs:
        need(name(d).startswith(f"{SCRATCH}-") or (d["kind"] == "Cluster" and name(d) == SCRATCH), f"the chart renders {d['kind']} {name(d)}, not the scratch database's")
    need(get("configmaps", ledger("scratch"), NS) is None, "a deletion of the scratch database is not finished: run `delete scratch`")
    job, = (d for d in docs if d["kind"] == "Job")
    kc("apply", "-n", NS, "-f", "-", stdin=yaml.safe_dump_all([d for d in docs if d is not job]))
    print("waiting for the database (a few minutes)")
    kc("wait", "-n", NS, "--for=condition=Ready", f"{CNPG}/{SCRATCH}", "--timeout=900s")
    made = get("jobs", name(job), NS)
    if made and any(c["type"] == "Failed" and c["status"] == "True" for c in made.get("status", {}).get("conditions", [])):
        delete("jobs", name(job), NS)
        made = None
    if not made:
        kc("create", "-n", NS, "-f", "-", stdin=yaml.safe_dump(job))
    kc("wait", "-n", NS, "--for=condition=Complete", f"job/{name(job)}", "--timeout=900s")
    print(f"{SCRATCH} is ready")


# ---------------------------------------------------------------- delete


def ledger(mode: str) -> str:
    return f"sharadar-deletion-{mode}"


def in_scope(mode: str, ns: str, claim: str) -> bool:
    if mode == "scratch":
        return ns == NS and bool(SCRATCH_CLAIM.fullmatch(claim))
    return ns == NS or (ns, claim) == (OLD, CLAIM)


def find_volumes(mode: str) -> dict[str, str]:
    """{volume: Longhorn handle} of every PV whose claim is, or was, in scope."""
    found = {}
    for pv in items("pv"):
        if in_scope(mode, *claim_of(pv)):
            csi = pv["spec"].get("csi") or {}
            need(csi.get("driver") == "driver.longhorn.io", f"{name(pv)} is not a Longhorn volume: delete it by hand first")
            found[name(pv)] = csi["volumeHandle"]
    return found


def remember(mode: str) -> dict[str, dict]:
    """Every volume seen by this deletion, in a ConfigMap, so a run that stops after a PV is gone still
    knows its Longhorn volume. Written before anything on the list is deleted."""
    held = get("configmaps", ledger(mode), NS)
    known = json.loads(held["data"]["volumes"]) if held else {}
    new = {pv: h for pv, h in find_volumes(mode).items() if pv not in known}
    for pv, handle in new.items():
        vol = get(LHV, handle, LH) or {}
        known[pv] = {"handle": handle, "bytes": int((vol.get("status") or {}).get("actualSize") or 0)}
    if new or not held:
        kc("apply", "-f", "-", stdin=json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": ledger(mode), "namespace": NS},
                                                 "data": {"volumes": json.dumps(known)}}))
    return known


def claims(mode: str) -> list[tuple[str, str]]:
    return [(ns, name(c)) for ns in ((NS,) if mode == "scratch" else (NS, OLD)) for c in items("pvc", ns) if in_scope(mode, ns, name(c))]


def stop_writers(mode: str) -> None:
    """What makes or uses a volume goes first, so none appears behind the inventory."""
    if mode == "scratch":
        delete(CNPG, SCRATCH, NS)
        delete("jobs", f"{SCRATCH}-migrate", NS)
        for login in ("loader", "checks", "derived"):
            delete(EXTERNAL, f"{SCRATCH}-{login}", NS)
            delete("secrets", f"{SCRATCH}-{login}", NS)
        for cm in ("migrations", "migrate-script"):
            delete("configmaps", f"{SCRATCH}-{cm}", NS)
        return
    for kind in ("cronjobs", "jobs", CNPG, EXTERNAL):
        for obj in items(kind, NS):
            delete(kind, name(obj), NS)
    for pod in pods_using(OLD, CLAIM):
        raise Refused(f"{OLD}/{pod} still uses the pull files: stop it first")


def delete_data(mode: str) -> int:
    start = time.monotonic()
    if mode == "all":
        need(get("applicationsets.argoproj.io", "sharadar", "argocd") is None,
             "ArgoCD still has ApplicationSet sharadar: merge a PR removing k8s/bootstrap/sharadar-appset.yaml first")
        for app in ("sharadar", "sharadar-db", "sharadar-jobs", f"{OLD}-sharadar"):
            need(get("applications.argoproj.io", app, "argocd") is None, f"ArgoCD still has Application {app}: take it out of git first")
        need(input("This deletes every Sharadar copy in the cluster. Type DELETE SHARADAR to go on: ") == "DELETE SHARADAR", "not confirmed")
    remember(mode)
    stop_writers(mode)
    quiet = 0
    while quiet < 2:        # a claim deleted while its volume was being made can still get one, moments later
        known = remember(mode)
        left = claims(mode)
        for ns, claim in left:
            delete("pvc", claim, ns)
        present = find_volumes(mode)
        for pv in present:
            if pv in known:
                delete("pv", pv)
        quiet = 0 if left or present else quiet + 1
        time.sleep(15)
    known = remember(mode)
    for vol in known.values():
        delete(LHV, vol["handle"], LH)
    bad = [f"STILL THERE: {v['handle']}" for v in known.values() if get(LHV, v["handle"], LH)]
    backups = json.dumps(items("backupvolumes.longhorn.io", LH))
    bad += [f"A LONGHORN BACKUP EXISTS of {v['handle']}: delete its BackupVolume and its copy off site, then run this again"
            for v in known.values() if f'"{v["handle"]}"' in backups]
    need(not find_volumes(mode) and not claims(mode), "a volume or claim came back; run this again")
    print(f"deleted {len(known)} volumes, {sum(v['bytes'] for v in known.values())} bytes, in {time.monotonic() - start:.0f} seconds")
    if bad:
        print("\n".join(bad))
        return 1
    delete("configmaps", ledger(mode), NS)
    if mode == "all":
        print("Still to do by hand: ~/sharadar-data on the operator's laptop; secret/sharadar and secret/schwab-ddowell/sharadar\n"
              "in OpenBao; derived data, with py-ranking-rig's `rig delete-subscription sharadar <id>`.")
    return 0


COMMANDS = {("move",): move, ("scratch-up",): scratch_up,
            ("delete", "scratch"): lambda: delete_data("scratch"), ("delete", "all"): lambda: delete_data("all")}


def main(argv: list[str]) -> int:
    command = COMMANDS.get(tuple(argv))
    if not command:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        return command() or 0
    except Refused as e:
        print(f"refused: {e}", file=sys.stderr)
    except subprocess.CalledProcessError as e:
        print(f"stopped: kubectl or helm failed ({e.returncode}); run the same command again", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
