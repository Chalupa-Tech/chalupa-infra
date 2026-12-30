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
from collections.abc import Iterator
from datetime import UTC, datetime
from pathlib import Path

NS, OLD, CLAIM = "sharadar", "schwab-ddowell", "sharadar-data"
PV = "pvc-a375ebd7-b9b2-4885-9584-4194ff17ed91"
SIZE = "40Gi"
SCRATCH = "sharadar-scratch"
LH = "longhorn-system"
CNPG, LHV = "clusters.postgresql.cnpg.io", "volumes.longhorn.io"
EXTERNAL = "externalsecrets.external-secrets.io"
LOCAL = "local-path"        # K3s's own storage class: a folder under LOCAL_DIR on the node of the first pod that used the claim
LOCAL_DIR = "/var/lib/rancher/k3s/storage"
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


def delete_seen(path: str, obj: dict, *, unchanged: bool = False) -> None:
    """Delete the very object that was looked at: one made since under its name is refused by the server,
    and with `unchanged` so is one that was edited since."""
    pre = {"uid": obj["metadata"]["uid"], **({"resourceVersion": obj["metadata"]["resourceVersion"]} if unchanged else {})}
    kc("delete", "--raw", path, "-f", "-", stdin=json.dumps({"apiVersion": "v1", "kind": "DeleteOptions", "preconditions": pre}))


def staying(obj: dict) -> bool:
    return "deletionTimestamp" not in obj["metadata"]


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
    need(staying(new), f"{NS}/{CLAIM} is being deleted")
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
    print("Still to do by hand: delete the old copy of the paid key, secret/schwab-ddowell/sharadar in OpenBao, once day4's Secret has synced")


def movable() -> dict:
    pv = get("pv", PV)
    need(pv, f"{PV} does not exist")
    need(staying(pv), f"{PV} is being deleted: releasing it would lose the binding")
    need(pv["spec"]["persistentVolumeReclaimPolicy"] == "Retain", f"{PV} is not Retain: deleting its claim would delete the pulls")
    need(pv["spec"]["capacity"]["storage"] == SIZE, f"{PV} is {pv['spec']['capacity']['storage']}, the new claim asks {SIZE}")
    rivals = [name(p) for p in items("pv") if claim_of(p) == (OLD, CLAIM) and name(p) != PV]
    need(not rivals, f"another volume was {OLD}/{CLAIM} too (a restore?): {', '.join(rivals)}; find out which holds the latest pulls")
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
        need(movable()["metadata"]["resourceVersion"] == pv["metadata"]["resourceVersion"], f"{PV} changed while it was checked; run this again")
        delete_seen(f"/api/v1/namespaces/{OLD}/persistentvolumeclaims/{CLAIM}", old)
        wait_for(f"{OLD}/{CLAIM} to go", lambda: get("pvc", CLAIM, OLD) is None)
        pv = movable()
    if claim_of(pv) != (NS, CLAIM) or pv["spec"]["claimRef"].get("uid"):
        kc("patch", "pv", PV, "--type", "json", "-p", json.dumps([
            {"op": "test", "path": "/metadata/resourceVersion", "value": pv["metadata"]["resourceVersion"]},
            {"op": "replace", "path": "/spec/claimRef", "value": {"namespace": NS, "name": CLAIM}}]))


# ---------------------------------------------------------------- scratch database


def scratch_size() -> str:
    """The volume size the rebuild Job's loader counts on, from its template in the cluster: one number for both."""
    cron = get("cronjobs", "rebuild", NS)
    need(cron, f"{NS} has no CronJob rebuild: sync the app sharadar-jobs first")
    env = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]
    gb = next((e.get("value", "") for e in env if e["name"] == "SHARADAR_DB_VOLUME_GB"), "")
    need(re.fullmatch(r"[1-9]\d*", gb), f"CronJob rebuild does not give its volume's size in whole GB: {gb!r}")
    return f"{gb}Gi"


def scratch_up() -> None:
    import yaml
    size = scratch_size()
    there = get(CNPG, SCRATCH, NS)
    need(not there or there["spec"]["storage"]["size"] == size,
         f"{SCRATCH} exists with another volume size than the rebuild Job counts on ({size}): run `delete scratch` first")
    chart = Path(__file__).resolve().parents[2] / "k8s/apps/sharadar/db"
    text = subprocess.run(["helm", "template", SCRATCH, str(chart), "--namespace", NS, "--set", f"name={SCRATCH},storage.size={size}"],
                          stdout=subprocess.PIPE, text=True, check=True).stdout
    # The service account and the secret store are the real database's.
    docs = [d for d in yaml.safe_load_all(text) if d and d["kind"] not in ("ServiceAccount", "SecretStore")]
    for d in docs:
        need(name(d).startswith(f"{SCRATCH}-") or (d["kind"] == "Cluster" and name(d) == SCRATCH), f"the chart renders {d['kind']} {name(d)}, not the scratch database's")
    need(get("configmaps", ledger("scratch"), NS) is None, "a deletion of the scratch database is not finished: run `delete scratch`")
    job, = (d for d in docs if d["kind"] == "Job")
    kc("apply", "-n", NS, "-f", "-", stdin=yaml.safe_dump_all([d for d in docs if d is not job]))
    print(f"waiting for the database, on a {size} volume (a few minutes)")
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


def find_pvs(mode: str) -> tuple[list[dict], set[str]]:
    """The PVs whose claim is, or was, in scope; and the Longhorn volumes that PVs of anyone else use."""
    ours, others = [], set()
    for pv in items("pv"):
        csi = pv["spec"].get("csi") or {}
        longhorn = csi.get("driver") == "driver.longhorn.io"
        if in_scope(mode, *claim_of(pv)) and pv["spec"].get("storageClassName") != LOCAL:
            need(longhorn, f"{name(pv)} is not a Longhorn volume: delete it by hand first")
            ours.append(pv)
        elif longhorn:
            others.add(csi["volumeHandle"])
    return ours, others


def on_a_nodes_disk(mode: str) -> list[dict]:
    """The PVs in scope that are a folder on one node's own disk (the kept figures, on fw1). Their provisioner empties the
    folder when the claim goes, and takes the PV away only after that: a PV still there is a folder still there."""
    return [pv for pv in items("pv") if in_scope(mode, *claim_of(pv)) and pv["spec"].get("storageClassName") == LOCAL]


def folders_can_go(mode: str) -> dict[str, str]:
    """{folder: its node}. Refuses where the provisioner would take the PV away and leave the folder: told to keep it, or its node
    no longer in the cluster."""
    where = {}
    for pv in on_a_nodes_disk(mode):
        spec = pv["spec"]
        need(spec["persistentVolumeReclaimPolicy"] == "Delete", f"{name(pv)} would leave its folder behind: set its reclaim policy to Delete first")
        path = (spec.get("local") or spec["hostPath"])["path"]
        for term in ((spec.get("nodeAffinity") or {}).get("required") or {}).get("nodeSelectorTerms", []):
            for node in (v for e in term["matchExpressions"] for v in e["values"]):
                need(get("nodes", node), f"{node} has left the cluster, and {name(pv)} would leave its folder behind: delete {path} "
                     "on that machine by hand, then the claim and this PV")
                where[path] = node
    return where


def folders_left(mode: str, where: dict[str, str]) -> Iterator[str]:
    """Those not gone five minutes after all else is: a node that is down holds up nothing but its own folder.
    `where`: folders_can_go's, from before the deletion; a node that has left since had its folder forgotten, not emptied."""
    try:
        wait_for("the folders on a node's own disk to go", lambda: not on_a_nodes_disk(mode))
    except Refused:
        for pv in on_a_nodes_disk(mode):
            yield (f"{name(pv)} IS STILL THERE, and so may be its folder on the node's disk: when that node is up and "
                   "kube-system's local-path-provisioner works, run this again")
    for path, node in where.items():
        if get("nodes", node) is None:
            yield f"{node} HAS LEFT THE CLUSTER since this began: {path} may still be on that machine, delete it by hand"


def remembers(mode: str, status: str | dict | None) -> bool:
    """Longhorn's own note of the claim a volume, or a backup, was last bound to; it outlives the PV."""
    note = json.loads(status) if isinstance(status, str) else status or {}
    return in_scope(mode, note.get("namespace", ""), note.get("pvcName", ""))


def remember(mode: str) -> dict[str, dict]:
    """Every Longhorn volume this deletion is for, {handle: uid, bytes}, kept in a ConfigMap so that a run
    that stops still knows them. Written before anything on the list is deleted."""
    held = get("configmaps", ledger(mode), NS)
    known = json.loads(held["data"]["volumes"]) if held else {}
    ours, others = find_pvs(mode)
    handles = {pv["spec"]["csi"]["volumeHandle"] for pv in ours} | ({PV} if mode == "all" else set())
    replicas = items("replicas.longhorn.io", LH)
    new = {}
    for vol in items(LHV, LH):
        mine = name(vol) in handles or (name(vol) not in others and remembers(mode, vol["status"].get("kubernetesStatus")))
        if mine and name(vol) not in known:
            new[name(vol)] = {"uid": vol["metadata"]["uid"], "bytes": int(vol["status"].get("actualSize") or 0),
                              "nodes": sorted({r["spec"].get("nodeID") or "unknown" for r in replicas if r["spec"]["volumeName"] == name(vol)})}
    for handle in handles - known.keys() - new.keys():      # a PV whose volume is gone: its backup may not be
        new[handle] = {"uid": "", "bytes": 0}
    known |= new
    if new or not held:
        kc("apply", "-f", "-", stdin=json.dumps({"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": ledger(mode), "namespace": NS},
                                                 "data": {"volumes": json.dumps(known)}}))
    return known


def delete_volumes(mode: str, known: dict[str, dict]) -> Iterator[str]:
    """Delete the Longhorn volumes on the list, each only while it is the one that was listed."""
    for handle, seen in known.items():
        vol = get(LHV, handle, LH)
        if vol is None:
            continue
        if vol["metadata"]["uid"] != seen["uid"] or handle in find_pvs(mode)[1]:
            yield f"NOT TOUCHED: {handle} is another volume now, or someone else's; look at it by hand"
            continue
        delete_seen(f"/apis/longhorn.io/v1beta2/namespaces/{LH}/volumes/{handle}", vol)
        wait_for(f"{handle} to go", lambda h=handle: get(LHV, h, LH) is None)


def other_copies(mode: str, known: dict[str, dict]) -> Iterator[str]:
    """Backups and orphaned replicas, after Longhorn has read its backup store again (every 5 minutes):
    its list is a cache, and a copy it has not read yet would pass for none."""
    asked = datetime.now(UTC)
    print("waiting for Longhorn to read its backup store again (up to 10 minutes)")

    def read_again() -> bool:
        targets = [t["status"] for t in items("backuptargets.longhorn.io", LH)]
        return bool(targets) and all(t.get("available") and datetime.fromisoformat(t["lastSyncedAt"]) > asked for t in targets)
    wait_for("Longhorn to read its backup store", read_again, 600)
    for b in items("backupvolumes.longhorn.io", LH):
        if any(f'"{h}"' in json.dumps(b) for h in known) or remembers(mode, (b["status"].get("labels") or {}).get("KubernetesStatus")):
            yield f"A LONGHORN BACKUP EXISTS, BackupVolume {name(b)}: delete it and its copy off site, then run this again"
        elif not (b["status"].get("labels") or {}).get("KubernetesStatus"):
            yield f"BackupVolume {name(b)} does not say whose it is (yet): look at it, or run this again"
    ready = {name(n) for n in items("nodes.longhorn.io", LH) for c in n["status"]["conditions"] if (c["type"], c["status"]) == ("Ready", "True")}
    for node in sorted({n for v in known.values() for n in v.get("nodes", [])} - ready):
        yield f"NODE {node} held a replica and Longhorn cannot read it: run this again when it is back, or wipe its Longhorn disk"
    for o in items("orphans.longhorn.io", LH):
        if any(h in json.dumps(o) for h in known):
            yield f"AN ORPHANED REPLICA EXISTS, Orphan {name(o)}: delete it, then run this again"


def claims(mode: str) -> list[tuple[str, str]]:
    return [(ns, name(c)) for ns in ((NS,) if mode == "scratch" else (NS, OLD)) for c in items("pvc", ns) if in_scope(mode, ns, name(c))]


def stop_writers(mode: str) -> None:
    """What makes or uses a volume goes first, so none appears behind the inventory."""
    if mode == "scratch":
        for job in items("jobs", NS):       # a rebuild still running would start on the next scratch database
            if job["spec"]["template"]["metadata"].get("labels", {}).get("sharadar/template") == "rebuild":
                delete("jobs", name(job), NS)
        delete(CNPG, SCRATCH, NS)
        delete("jobs", f"{SCRATCH}-migrate", NS)
        for login in ("loader", "checks", "derived", "rig"):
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


def said(found: Iterator[str]) -> list[str]:
    """What a check finds, each printed as it is found: what comes next may stop the run."""
    lines = []
    for line in found:
        print(line)
        lines.append(line)
    return lines


def delete_data(mode: str) -> int:
    start = time.monotonic()
    if mode == "all":
        need(get("applicationsets.argoproj.io", "sharadar", "argocd") is None,
             "ArgoCD still has ApplicationSet sharadar: merge a PR removing k8s/bootstrap/sharadar-appset.yaml first")
        for app in ("sharadar", "sharadar-db", "sharadar-jobs", f"{OLD}-sharadar"):
            need(get("applications.argoproj.io", app, "argocd") is None, f"ArgoCD still has Application {app}: take it out of git first")
        print("The rig's counted ledger is on one of these volumes: when no rig Job is left and none will be started, "
              "publish it (rig_job.py publish), commit and push first.")
        need(input("This deletes every Sharadar copy in the cluster. Type DELETE SHARADAR to go on: ") == "DELETE SHARADAR", "not confirmed")
    where = folders_can_go(mode)        # refuses here, before anything is deleted
    remember(mode)
    stop_writers(mode)
    quiet = 0
    while quiet < 2:        # a claim deleted while its volume was being made can still get one, moments later
        remember(mode)
        left = claims(mode)
        for ns, claim in left:
            delete("pvc", claim, ns)
        time.sleep(15)
        known = remember(mode)
        present = find_pvs(mode)[0]
        for pv in present:
            if pv["spec"]["csi"]["volumeHandle"] in known:
                delete_seen(f"/api/v1/persistentvolumes/{name(pv)}", pv, unchanged=True)
                wait_for(f"{name(pv)} to go", lambda n=name(pv): get("pv", n) is None)
        quiet = 0 if left or present else quiet + 1
    known = remember(mode)
    bad = said(delete_volumes(mode, known))
    print(f"deleted {len(known)} volumes, {sum(v['bytes'] for v in known.values())} bytes, in {time.monotonic() - start:.0f} seconds")
    bad += said(folders_left(mode, where))         # before the backup store, which is on fw1 too: with fw1 down that check only times out
    bad += said(other_copies(mode, known))
    if bad:
        return 1
    need(not find_pvs(mode)[0] and not on_a_nodes_disk(mode) and not claims(mode) and remember(mode) == known,
         "a volume or claim came back; run this again")
    delete("configmaps", ledger(mode), NS)
    for handle, vol in known.items():
        print(f"Look on {', '.join(vol.get('nodes', [])) or 'each node'}: sudo ls /var/lib/longhorn/replicas | grep {handle}   (nothing is right)")
    if mode == "all":
        print(f"Look on fw1: sudo ls {LOCAL_DIR} | grep _{NS}_   (nothing is right: the kept figures were there)")
        print("Still to do by hand: the encrypted backup on fw1, `sudo mc -C /etc/minio/mc rb --force local/sharadar-backup`;\n"
              "~/sharadar-data on the operator's laptop; secret/sharadar and secret/schwab-ddowell/sharadar\n"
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
