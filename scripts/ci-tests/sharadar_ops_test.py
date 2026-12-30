#!/usr/bin/env python3
"""scripts/sharadar/ops.py against a fake cluster: what it refuses, what it
changes, that nothing else is deleted, and that a run stopped at any call is
finished by running it again. kubectl is never called."""
import contextlib
import copy
import importlib.util
import io
import json
import subprocess
import unittest
from pathlib import Path
from unittest import mock

import yaml

spec = importlib.util.spec_from_file_location("ops", Path(__file__).resolve().parents[1] / "sharadar/ops.py")
ops = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ops)
NS, OLD, LH, PV = ops.NS, ops.OLD, ops.LH, ops.PV
SHORT = {"configmap": "configmaps", "job": "jobs", "cluster": ops.CNPG, "externalsecret": ops.EXTERNAL}


class Cluster:
    def __init__(self):
        self.s: dict = {}
        self.add("backuptargets.longhorn.io", "default", LH, status={"available": True, "lastSyncedAt": "2999-01-01T00:00:00Z"})
        self.add("nodes.longhorn.io", "n1", LH, status={"conditions": [{"type": "Ready", "status": "True"}]})
        self.calls, self.fail_at, self.after, self.late, self.node_down = 0, None, False, [], False

    def add(self, kind, name, ns="", **body):
        self.s[kind, ns, name] = {"metadata": {"name": name, "uid": f"{ns}/{name}", "resourceVersion": "1", **body.pop("meta", {})},
                                  "spec": {"template": {"metadata": {}}} if kind == "jobs" else {}, "status": {}, **body}

    def volume(self, name, ns, claim, **pv):
        self.add("pvc", claim, ns, spec={"volumeName": name}, status={"phase": "Bound"})
        self.add("pv", name, spec={"persistentVolumeReclaimPolicy": "Retain", "capacity": {"storage": "40Gi"}, "csi": {
            "driver": "driver.longhorn.io", "volumeHandle": name}, "claimRef": {"namespace": ns, "name": claim, "uid": f"{ns}/{claim}"}, **pv})
        self.add("replicas.longhorn.io", name + "-r", LH, spec={"volumeName": name, "nodeID": "n1"})
        self.add(ops.LHV, name, LH, status={"actualSize": 1000, "kubernetesStatus": {"namespace": ns, "pvcName": claim}})

    def folder(self, name, ns, claim, **pv):
        self.add("nodes", "fw1")
        self.add("pvc", claim, ns, spec={"volumeName": name}, status={"phase": "Bound"})
        self.add("pv", name, spec={"persistentVolumeReclaimPolicy": "Delete", "storageClassName": "local-path", "local": {"path": "/x/" + name},
                                   "nodeAffinity": {"required": {"nodeSelectorTerms": [{"matchExpressions": [
                                       {"key": "kubernetes.io/hostname", "operator": "In", "values": ["fw1"]}]}]}},
                                   "claimRef": {"namespace": ns, "name": claim, "uid": f"{ns}/{claim}"}, **pv})

    def kc(self, *args, stdin=None):
        self.calls += 1
        dies = self.calls == self.fail_at
        if dies and not self.after:
            raise subprocess.CalledProcessError(1, "kubectl")
        out = self.run(list(args), stdin)
        if dies:
            raise subprocess.CalledProcessError(1, "kubectl")       # done, but the answer was lost
        return out

    def run(self, a, stdin):
        ns = a[a.index("-n") + 1] if "-n" in a else ""
        if "-n" in a:
            i = a.index("-n")
            del a[i:i + 2]
        verb = a[0]
        if verb == "get":
            named = len(a) > 2 and not a[2].startswith("-")
            if named:
                hit = self.s.get((a[1], ns, a[2]))
                return json.dumps(hit) if hit else ""
            return json.dumps({"items": [v for k, v in self.s.items() if k[0] == a[1] and (not ns or k[1] == ns)]})
        if a[:2] == ["delete", "--raw"]:
            *_, where, kind, name = a[2].split("/")
            key = {"persistentvolumeclaims": ("pvc", where, name), "volumes": (ops.LHV, where, name), "persistentvolumes": ("pv", "", name)}[kind]
            for k, v in json.loads(stdin)["preconditions"].items():
                assert v == self.s[key]["metadata"][k]
            return self.drop(key)
        if verb == "delete":
            return self.drop((a[1], ns, a[2]))
        if verb == "patch":
            pv, ops_ = self.s["pv", "", a[2]], json.loads(a[a.index("-p") + 1])
            assert ops_[0] == {"op": "test", "path": "/metadata/resourceVersion", "value": pv["metadata"]["resourceVersion"]}
            ref = pv["spec"]["claimRef"] = ops_[1]["value"]
            claim = self.s["pvc", ref["namespace"], ref["name"]]
            if claim["spec"]["volumeName"] == a[2]:
                claim["status"] = {"phase": "Bound"}
            return ""
        if verb in ("apply", "create"):
            import yaml
            for d in yaml.safe_load_all(stdin):
                kind = d["kind"].lower()
                kind = SHORT.get(kind, kind)
                key = kind, d["metadata"].get("namespace", ns), d["metadata"]["name"]
                assert verb == "apply" or key not in self.s, "create of one that exists"
                self.s[key] = {"status": {}, **d}
            return ""
        assert verb == "wait", a
        kind, name = a[-2].split("/")
        assert (SHORT.get(kind, kind), ns, name) in self.s
        return ""

    def drop(self, key):
        gone = self.s.pop(key, None)
        if gone and key[0] == "pvc" and not self.node_down:
            pv = self.s.get(("pv", "", gone["spec"].get("volumeName")))
            if pv and pv["spec"].get("storageClassName") == "local-path":
                self.s.pop(("pv", "", gone["spec"]["volumeName"]))
        if gone and key[0] == "pvc" and self.late:
            late = self.late.pop()
            self.volume(*late)                      # provisioned just as its claim went: the volume stays
            self.s.pop(("pvc", late[1], late[2]))
        return ""

    def names(self, *kinds):
        return sorted(k for k in self.s if not kinds or k[0] in kinds)


def before_the_move():
    c = Cluster()
    c.volume(PV, OLD, "sharadar-data")
    c.volume("other", OLD, "keep")
    c.add("secrets", "schwab-app", OLD)
    for kind, name in (("secrets", "sharadar-api"), ("cronjobs", "sharadar-day4"), (ops.EXTERNAL, "sharadar-api"), ("serviceaccounts", "sharadar")):
        c.add(kind, name, OLD)
    c.add("pvc", "sharadar-data", NS, spec={"volumeName": PV}, status={"phase": "Pending"})
    return c


def after_the_move():
    c = Cluster()
    c.volume(PV, NS, "sharadar-data")
    c.volume("other", OLD, "keep")
    for cluster in ("sharadar-db", "sharadar-scratch", "sharadar-scratch-copy"):
        c.volume("v-" + cluster, NS, cluster + "-1")
        c.add(ops.CNPG, cluster, NS)
        for kind, name in (("secrets", "loader"), (ops.EXTERNAL, "loader"), ("secrets", "rig"), (ops.EXTERNAL, "rig"), ("configmaps", "migrations"), ("jobs", "migrate")):
            c.add(kind, f"{cluster}-{name}", NS)
    c.add("cronjobs", "day4", NS)
    return c


class Ops(unittest.TestCase):
    def go(self, c, *argv, answer="DELETE SHARADAR"):
        self.out = io.StringIO()
        with mock.patch.object(ops, "kc", c.kc), mock.patch.object(ops.time, "sleep"), mock.patch("builtins.input", lambda _: answer), \
                contextlib.redirect_stdout(self.out), contextlib.redirect_stderr(self.out):
            return ops.main(list(argv))

    def refuses(self, why, c, *argv, **kw):
        before = copy.deepcopy(c.s)
        self.assertEqual(self.go(c, *argv, **kw), 1)
        self.assertIn(why, self.out.getvalue())
        self.assertEqual(c.s, before, "changed something before refusing")

    def every_interruption(self, make, *argv):
        """Stopped at each call in turn, before or after it took effect; the second run ends where one whole run does."""
        whole = make()
        self.assertEqual(self.go(whole, *argv), 0, self.out.getvalue())
        self.assertGreater(whole.calls, 5)
        for after in (False, True):
            for n in range(1, whole.calls + 1):
                c = make()
                c.fail_at, c.after = n, after
                self.assertEqual(self.go(c, *argv), 1, f"call {n} failed and the run passed")
                self.assertEqual(self.go(c, *argv), 0, f"after a stop at call {n}: {self.out.getvalue()}")
                self.assertEqual(c.s, whole.s, f"after a stop at call {n}")
        return whole

    def test_move(self):
        c = self.every_interruption(before_the_move, "move")
        self.assertEqual(c.names("pv", ops.LHV, "pvc", "secrets", "cronjobs", ops.EXTERNAL, "serviceaccounts"), sorted([
            ("pv", "", PV), ("pv", "", "other"), (ops.LHV, LH, PV), (ops.LHV, LH, "other"), ("pvc", NS, "sharadar-data"),
            ("pvc", OLD, "keep"), ("secrets", OLD, "schwab-app")]))
        self.assertEqual(c.s["pvc", NS, "sharadar-data"]["status"]["phase"], "Bound")

    def test_move_refusals(self):
        def broken(change):
            c = before_the_move()
            change(c)
            return c
        pv = lambda c: c.s["pv", "", PV]["spec"]
        for why, change in (
                ("not Retain", lambda c: pv(c).update(persistentVolumeReclaimPolicy="Delete")),
                ("asks 40Gi", lambda c: pv(c).update(capacity={"storage": "20Gi"})),
                ("ArgoCD still has", lambda c: c.add("applications.argoproj.io", OLD + "-sharadar", "argocd")),
                ("does not name", lambda c: c.s["pvc", NS, "sharadar-data"]["spec"].update(volumeName="x")),
                ("on another volume", lambda c: c.s["pvc", OLD, "sharadar-data"]["spec"].update(volumeName="restored")),
                ("on another volume", lambda c: c.s["pvc", OLD, "sharadar-data"]["metadata"].update(uid="new")),
                ("is being deleted", lambda c: c.s["pv", "", PV]["metadata"].update(deletionTimestamp="now")),
                ("is being deleted", lambda c: c.s["pvc", NS, "sharadar-data"]["metadata"].update(deletionTimestamp="now")),
                ("another volume was", lambda c: c.add("pv", "restored", spec={"claimRef": {"namespace": OLD, "name": "sharadar-data"}})),
                ("belongs to", lambda c: pv(c).update(claimRef={"namespace": "x", "name": "y"})),
                ("pods still use the claim: p", lambda c: c.add("pods", "p", OLD, status={"phase": "Running"}, spec={
                    "volumes": [{"persistentVolumeClaim": {"claimName": "sharadar-data"}}]}))):
            with self.subTest(why):
                self.refuses(why, broken(change), "move")

    def test_delete_scratch(self):
        c = self.every_interruption(after_the_move, "delete", "scratch")
        want = {k for k in after_the_move().s if not (k[2] == "v-sharadar-scratch" or k[2] == "sharadar-scratch" or (
            k[2].startswith("sharadar-scratch-") and not k[2].startswith("sharadar-scratch-copy")))}
        self.assertEqual(set(c.s), want)

    def test_delete_all(self):
        for make in (after_the_move, before_the_move):
            c = self.every_interruption(make, "delete", "all")
            self.assertEqual(c.names("pv", ops.LHV), [("pv", "", "other"), (ops.LHV, LH, "other")])
            self.assertEqual(c.names("pvc"), [("pvc", OLD, "keep")])

    def test_a_folder_on_a_nodes_disk(self):
        """The kept figures: no Longhorn volume. The claim's deletion empties the folder, then the PV goes."""
        c = after_the_move()
        c.folder("kept", NS, "sharadar-rig-figures")
        c.folder("someone", "openbao", "data-openbao-0")
        self.assertEqual(self.go(c, "delete", "scratch"), 0, self.out.getvalue())
        self.assertIn(("pv", "", "kept"), c.names("pv"))
        self.assertEqual(self.go(c, "delete", "all"), 0, self.out.getvalue())
        self.assertEqual([k for k in c.names("pv", "pvc") if k[2] in ("kept", "sharadar-rig-figures")], [])
        self.assertIn(("pv", "", "someone"), c.names("pv"))
        self.assertIn("Look on fw1", self.out.getvalue())

    def test_a_folder_after_every_interruption(self):
        def make():
            c = after_the_move()
            c.folder("kept", NS, "sharadar-rig-figures")
            return c
        self.assertNotIn(("pv", "", "kept"), self.every_interruption(make, "delete", "all").s)

    def test_a_folder_whose_node_is_down_is_not_called_gone(self):
        c = after_the_move()
        c.folder("kept", NS, "sharadar-rig-figures")
        c.node_down = True
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("kept IS STILL THERE", self.out.getvalue())
        self.assertEqual([k for k in c.names("pv", "pvc", ops.LHV) if k[1] == NS or k[2] == PV], [])     # nothing else waited for it
        self.assertIn(("pv", "", "kept"), c.names("pv"))
        c.node_down = False
        c.s.pop(("pv", "", "kept"))         # the node is back, and its provisioner did what it owed
        self.assertEqual(self.go(c, "delete", "all"), 0, self.out.getvalue())

    def test_a_folder_left_is_said_where_the_backup_store_is_down_too(self):
        """Both are on fw1: the store's check then stops the run."""
        c = after_the_move()
        c.folder("kept", NS, "sharadar-rig-figures")
        c.node_down = True
        c.s["backuptargets.longhorn.io", LH, "default"]["status"]["available"] = False
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("timed out waiting for Longhorn to read its backup store", self.out.getvalue())
        self.assertIn("kept IS STILL THERE", self.out.getvalue())

    def test_a_folder_whose_node_has_left_the_cluster_is_refused(self):
        """The provisioner would take the PV away and never look at the folder."""
        c = after_the_move()
        c.folder("kept", NS, "sharadar-rig-figures")
        del c.s["nodes", "", "fw1"]
        self.refuses("delete /x/kept on that machine by hand", c, "delete", "all")

    def when(self, c, seen, happens):
        """`happens` once, just before the call that starts with `seen` is answered."""
        answer, todo = c.run, [happens]

        def run(a, stdin):
            if a[:len(seen)] == seen and todo:
                todo.pop()()
            return answer(a, stdin)
        c.run = run

    def test_a_folder_whose_node_leaves_meanwhile_is_not_called_gone(self):
        c = after_the_move()
        c.folder("kept", NS, "sharadar-rig-figures")
        self.when(c, ["delete", "pvc"], lambda: c.s.pop(("nodes", "", "fw1")))
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("/x/kept may still be on that machine", self.out.getvalue())

    def test_a_folder_made_while_its_claim_went_is_not_called_gone(self):
        def late():
            c.folder("late", NS, "sharadar-rig-figures")
            del c.s["pvc", NS, "sharadar-rig-figures"]
        c = after_the_move()
        self.when(c, ["get", "backupvolumes.longhorn.io"], late)
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("came back", self.out.getvalue())
        self.assertIn(("configmaps", NS, "sharadar-deletion-all"), c.s)

    def test_a_folder_the_provisioner_calls_a_host_path(self):
        c = after_the_move()
        c.folder("kept", NS, "sharadar-rig-figures", local=None, hostPath={"path": "/x/kept"})
        self.assertEqual(self.go(c, "delete", "all"), 0, self.out.getvalue())

    def test_a_folder_that_would_be_left_behind_is_refused(self):
        c = after_the_move()
        c.folder("kept", NS, "sharadar-rig-figures", persistentVolumeReclaimPolicy="Retain")
        self.refuses("leave its folder", c, "delete", "all")

    def test_delete_all_refusals(self):
        for kind, app in (("applicationsets", "sharadar"), ("applications", "sharadar-db"), ("applications", OLD + "-sharadar")):
            c = after_the_move()
            c.add(kind + ".argoproj.io", app, "argocd")
            self.refuses("ArgoCD still has", c, "delete", "all")
        self.refuses("not confirmed", after_the_move(), "delete", "all", answer="yes")

    def test_a_volume_made_while_its_claim_went_is_deleted(self):
        c = after_the_move()
        c.late = [("late", NS, "sharadar-scratch-2")]
        c.add("pvc", "sharadar-scratch-2", NS)
        self.assertEqual(self.go(c, "delete", "scratch"), 0, self.out.getvalue())
        self.assertNotIn(("pv", "", "late"), c.s)
        self.assertNotIn((ops.LHV, LH, "late"), c.s)

    def test_a_volume_whose_pv_is_gone_is_deleted(self):
        c = after_the_move()
        del c.s["pv", "", PV], c.s["pvc", NS, "sharadar-data"]
        self.assertEqual(self.go(c, "delete", "all"), 0)
        self.assertEqual(c.names(ops.LHV), [(ops.LHV, LH, "other")])

    def test_a_volume_that_is_someone_elses_now_is_not_touched(self):
        c = after_the_move()                                        # once ours, and bound to another claim since
        c.s[ops.LHV, LH, "other"]["status"]["kubernetesStatus"] = {"namespace": NS, "pvcName": "x"}
        self.assertEqual(self.go(c, "delete", "all"), 0)
        self.assertIn((ops.LHV, LH, "other"), c.s)
        c = after_the_move()                                        # made again under the old name between two runs
        c.add("orphans.longhorn.io", "o", LH, spec={"parameters": {"DataName": PV + "-ab12"}})
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("AN ORPHANED REPLICA EXISTS", self.out.getvalue())
        c.add(ops.LHV, PV, LH, meta={"uid": "new"}, status={"kubernetesStatus": {"namespace": OLD, "pvcName": "keep"}})
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("NOT TOUCHED", self.out.getvalue())
        self.assertIn((ops.LHV, LH, PV), c.s)

    def test_an_unread_backup_store_is_not_an_empty_one(self):
        for status in ({"available": False, "lastSyncedAt": "2999-01-01T00:00:00Z"}, {"available": True, "lastSyncedAt": "2026-01-01T00:00:00Z"}):
            c = after_the_move()
            c.s["backuptargets.longhorn.io", LH, "default"]["status"] = status
            self.assertEqual(self.go(c, "delete", "scratch"), 1)
            self.assertIn("timed out waiting for Longhorn to read its backup store", self.out.getvalue())
            self.assertIn(("configmaps", NS, "sharadar-deletion-scratch"), c.s)

    def test_a_backup_only_longhorn_remembers(self):
        c = after_the_move()
        c.add("backupvolumes.longhorn.io", "b", LH, status={"labels": {"KubernetesStatus": json.dumps({"namespace": OLD, "pvcName": "sharadar-data"})}})
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("A LONGHORN BACKUP EXISTS", self.out.getvalue())

    def test_what_cannot_be_checked_is_not_clear(self):
        c = after_the_move()
        c.s["nodes.longhorn.io", LH, "n1"]["status"]["conditions"][0]["status"] = "False"
        self.assertEqual(self.go(c, "delete", "scratch"), 1)
        self.assertIn("NODE n1 held a replica", self.out.getvalue())
        c = after_the_move()
        c.add("backupvolumes.longhorn.io", "b", LH)
        self.assertEqual(self.go(c, "delete", "scratch"), 1)
        self.assertIn("does not say whose it is", self.out.getvalue())

    def test_an_orphan_of_pulls_already_gone(self):
        c = after_the_move()
        del c.s["pv", "", PV], c.s["pvc", NS, "sharadar-data"], c.s[ops.LHV, LH, PV]
        c.add("orphans.longhorn.io", "o", LH, spec={"parameters": {"DataName": PV + "-ab12"}})
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("AN ORPHANED REPLICA EXISTS", self.out.getvalue())

    def test_what_was_found_is_said_though_the_next_read_fails(self):
        c = after_the_move()
        c.add("backupvolumes.longhorn.io", "b", LH, spec={"volumeName": PV})
        answer = c.run

        def run(a, stdin):
            if a[:2] == ["get", "orphans.longhorn.io"]:
                raise subprocess.CalledProcessError(1, "kubectl")
            return answer(a, stdin)
        c.run = run
        self.assertEqual(self.go(c, "delete", "all"), 1)
        self.assertIn("A LONGHORN BACKUP EXISTS, BackupVolume b", self.out.getvalue())

    def test_a_backup_is_reported_until_it_is_gone(self):
        c = after_the_move()
        c.add("backupvolumes.longhorn.io", "b", LH, spec={"volumeName": PV})
        for _ in range(2):
            self.assertEqual(self.go(c, "delete", "all"), 1)
            self.assertIn("A LONGHORN BACKUP EXISTS, BackupVolume b", self.out.getvalue())
        c.drop(("backupvolumes.longhorn.io", LH, "b"))
        self.assertEqual(self.go(c, "delete", "all"), 0)

    def test_scratch_up(self):
        chart = Path(__file__).resolve().parents[2] / "k8s/apps/sharadar/jobs"
        text = subprocess.run(["helm", "template", "j", str(chart), "--set", "database.scratchVolumeGb=23"], stdout=subprocess.PIPE, text=True, check=True).stdout
        crons = {d["metadata"]["name"]: d for d in yaml.safe_load_all(text) if d and d["kind"] == "CronJob"}

        def empty(cron=crons["rebuild"]):
            c = Cluster()
            c.add(ops.CNPG, "sharadar-db", NS)
            if cron:
                c.add("cronjobs", "rebuild", NS, spec=cron["spec"])
            return c
        # The real database's loads keep its own size.
        for cron, gb in (("rebuild", "23"), ("load-first", "40"), ("load-p2", "40")):
            env = {e["name"]: e.get("value") for e in crons[cron]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
            self.assertEqual(env["SHARADAR_DB_VOLUME_GB"], gb, cron)
        unsized = copy.deepcopy(crons["rebuild"])
        unsized["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"] = []
        for cron in (None, unsized):
            c = empty(cron)
            self.assertEqual(self.go(c, "scratch-up"), 1)
            self.assertNotIn((ops.CNPG, NS, "sharadar-scratch"), c.s)
        c = self.every_interruption(empty, "scratch-up")
        self.assertEqual(c.s[ops.CNPG, NS, "sharadar-scratch"]["spec"]["storage"]["size"], "23Gi")
        self.assertTrue(all(k[2].startswith("sharadar-scratch") or k[2] in ("sharadar-db", "default", "n1", "rebuild") for k in c.s), c.names())
        # Another size than the rebuild's loader counts on is refused, and changes nothing.
        c.s[ops.CNPG, NS, "sharadar-scratch"]["spec"]["storage"]["size"] = "40Gi"
        before = copy.deepcopy(c.s)
        self.assertEqual(self.go(c, "scratch-up"), 1)
        self.assertEqual(c.s, before)
        # Everything it made is what `delete scratch` names, with the rebuild's Jobs and no other template's.
        for job, cron in (("r-1", "rebuild"), ("load-first-1", "load-first")):
            c.add("jobs", job, NS, spec=crons[cron]["spec"]["jobTemplate"]["spec"])
        self.assertEqual(self.go(c, "delete", "scratch"), 0)
        self.assertEqual(c.names(), [("backuptargets.longhorn.io", LH, "default"), (ops.CNPG, NS, "sharadar-db"),
                                     ("cronjobs", NS, "rebuild"), ("jobs", NS, "load-first-1"), ("nodes.longhorn.io", LH, "n1")])


if __name__ == "__main__":
    unittest.main()
