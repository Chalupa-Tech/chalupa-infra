#!/usr/bin/env python3
"""Exactly one of the two rig charts has the ledger that counts (data-estate phase 3zf).

py-ranking-rig runs in two namespaces, `ranking-rig` (free data) and `sharadar`
(licensed rows), and `CHALUPA_RIG_LEDGER` names the role of the ledger each one
writes. With two that count, each would miss the other's looks at the holdout;
with none, no counted trial can run.

This renders both charts. A container named `rig` runs the rig on a ledger (the
name rig_job.py requires); the charts' other containers of the same image load
or check data and have no ledger. So every `rig` container must name one role in
plain text, rig-task's must have its roots on a claim it mounts, no other container may name one, and no container takes settings whole
(`envFrom`), where a role would go unseen.
It reads what the charts say, not what the cluster runs.
Needs helm and python3 with PyYAML. No cluster, no network.
"""
import copy
import os
import subprocess
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CHARTS = {"ranking-rig": "k8s/apps/ranking-rig", "sharadar": "k8s/apps/sharadar/jobs"}
ROLE = "CHALUPA_RIG_LEDGER"
ROOTS = ("CHALUPA_RIG_EVAL_DIR", "CHALUPA_RIG_CACHE", "CHALUPA_RIG_STATE", "CHALUPA_RIG_FILES")


def render(chart, *settings):
    args = [a for s in settings for a in ("--set", s)]
    return subprocess.run(["helm", "template", "r", os.path.join(ROOT, CHARTS[chart]), *args],
                          capture_output=True, text=True)


def manifests(chart, *settings):
    out = render(chart, *settings)
    if out.returncode:
        raise RuntimeError(out.stderr)
    return [d for d in yaml.safe_load_all(out.stdout) if d]


def pods(node):
    """Every pod in a manifest, whatever kind holds it."""
    if isinstance(node, dict):
        if isinstance(node.get("containers"), list):
            yield node
        for value in node.values():
            yield from pods(value)
    elif isinstance(node, list):
        for value in node:
            yield from pods(value)


def containers(doc):
    """[(pod, list it is in, container)] of a manifest."""
    return [(pod, key, c) for pod in pods(doc) for key in ("containers", "initContainers", "ephemeralContainers") for c in pod.get(key) or []]


def on_a_volume(pod, container, values):
    """Whether the four roots are in directories of one claim that the container mounts."""
    claims = {v["name"] for v in pod.get("volumes") or [] if "persistentVolumeClaim" in v}
    mounted = [m["mountPath"] for m in container.get("volumeMounts") or [] if m["name"] in claims]
    return {os.path.dirname(values[root] or "") for root in ROOTS} == set(mounted)


def ledgers(docs):
    """[(kind, workload, {setting: value})], one entry for each `rig` container."""
    found = []
    for doc in docs:
        where = (doc["kind"], doc["metadata"]["name"])
        for pod, key, container in containers(doc):
            if container.get("envFrom"):   # its names are not in the chart, so a role in it would go unseen
                raise ValueError(f"{where}: the container {container['name']} takes settings by envFrom")
            env = container.get("env") or []
            names = [e["name"] for e in env if e["name"].startswith("CHALUPA_RIG_")]
            if key != "containers" or container["name"] != "rig":   # rig_job.py looks for `rig` there only
                if names or container["name"] == "rig":
                    raise ValueError(f"{where}: {container['name']} in {key} has {names}, and only a pod's main container `rig` runs on a ledger")
                continue
            if sorted(names) != sorted((ROLE, *ROOTS)):
                raise ValueError(f"{where}: `rig` needs its role and four roots, once each, not {names}")
            values = {e["name"]: e.get("value") for e in env if e["name"] in names}
            if values[ROLE] not in ("counted", "uncounted"):
                raise ValueError(f"{where}: the ledger's role is {values[ROLE]!r}")
            # The daily and weekly checks read the database only and mount no volume.
            if where == ("CronJob", "rig-task") and not on_a_volume(pod, container, values):
                raise ValueError(f"{where}: its four roots are not on a claim it mounts")
            found.append((*where, values))
    return found


def counting(by_chart):
    """The charts whose ledger counts. Each has the template every Job is copied from, and one role."""
    out = []
    for chart, docs in by_chart.items():
        found = ledgers(docs)
        if [f[:2] for f in found].count(("CronJob", "rig-task")) != 1:
            raise ValueError(f"{chart}: no one CronJob rig-task with a ledger")
        roles = {values[ROLE] for _, _, values in found}
        if len(roles) != 1:
            raise ValueError(f"{chart}: its workloads name different roles")
        out += [chart] if roles == {"counted"} else []
    return out


def rig_task(docs):
    """The pod of the CronJob rig-task, to change in place."""
    return next(d for d in docs if (d["kind"], d["metadata"]["name"]) == ("CronJob", "rig-task"))["spec"]["jobTemplate"]["spec"]["template"]["spec"]


class RigLedger(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.charts = {chart: manifests(chart) for chart in CHARTS}

    def changed(self, chart, change):
        """What the rule says of both charts after `change` to one of them."""
        docs = copy.deepcopy(self.charts)
        change(docs[chart])
        return counting(docs)

    def test_exactly_one_chart_counts(self):
        self.assertEqual(len(counting(self.charts)), 1)

    def test_the_rule_sees_two_and_none(self):
        ours, theirs = (lambda r: manifests("ranking-rig", f"ledger={r}")), (lambda r: manifests("sharadar", f"rig.ledger={r}"))
        self.assertEqual(counting({"ranking-rig": ours("counted"), "sharadar": theirs("counted")}), ["ranking-rig", "sharadar"])
        self.assertEqual(counting({"ranking-rig": ours("uncounted"), "sharadar": theirs("uncounted")}), [])

    def test_a_workload_of_the_same_name_does_not_hide_another(self):
        def add(docs):
            template = copy.deepcopy(rig_task(docs))
            role = next(e for e in template["containers"][0]["env"] if e["name"] == ROLE)
            role["value"] = "counted" if role["value"] == "uncounted" else "uncounted"
            docs.insert(0, {"kind": "Job", "metadata": {"name": "rig-task"}, "spec": {"template": {"spec": template}}})
        for chart in CHARTS:
            with self.assertRaisesRegex(ValueError, "different roles", msg=chart):
                self.changed(chart, add)

    def test_the_role_is_on_the_container_that_runs_the_rig(self):
        def missing(docs):
            rig = rig_task(docs)["containers"][0]
            rig["env"] = [e for e in rig["env"] if e["name"] != ROLE]

        def on_a_sidecar(docs):
            missing(docs)
            rig_task(docs)["containers"].append({"name": "sidecar", "env": [{"name": ROLE, "value": "counted"}]})

        def twice(docs):
            rig_task(docs)["containers"][0]["env"].append({"name": ROLE, "value": "uncounted"})

        def from_elsewhere(docs):
            role = next(e for e in rig_task(docs)["containers"][0]["env"] if e["name"] == ROLE)
            del role["value"]
            role["valueFrom"] = {"configMapKeyRef": {"name": "x", "key": "y"}}

        def beside(docs):
            rig_task(docs)["initContainers"] = [{"name": "first", "env": [{"name": ROLE, "value": "counted"}]}]

        def renamed(docs):
            rig_task(docs)["containers"][0].update(name="main", env=[])

        def first_only(docs):
            pod = rig_task(docs)
            pod["initContainers"], pod["containers"] = pod["containers"], [{"name": "other"}]

        def no_volume(docs):
            rig = rig_task(docs)["containers"][0]
            rig["volumeMounts"] = [m for m in rig["volumeMounts"] if m["mountPath"] != "/rig"]

        def empty_volume(docs):
            for volume in rig_task(docs)["volumes"]:
                if volume.pop("persistentVolumeClaim", None):
                    volume["emptyDir"] = {}

        def whole_config_map(docs):
            renamed(docs)
            rig_task(docs)["containers"][0]["envFrom"] = [{"configMapRef": {"name": "x"}}]

        def whole_config_map_beside(docs):
            rig_task(docs)["containers"].append({"name": "sidecar", "envFrom": [{"configMapRef": {"name": "x"}}]})
        for chart in CHARTS:
            for change in (missing, on_a_sidecar, twice, from_elsewhere, beside, renamed, first_only, no_volume, empty_volume,
                           whole_config_map, whole_config_map_beside):
                with self.subTest(chart=chart, change=change.__name__), self.assertRaises(ValueError):
                    self.changed(chart, change)

    def test_ranking_rig_uses_one_chain_that_is_not_closed(self):
        for kind, name, values in ledgers(self.charts["ranking-rig"]):
            suffixes = {values[root].rpartition("/")[2].partition("-")[2] for root in ROOTS}
            self.assertEqual(len(suffixes), 1, (kind, name, values))
            self.assertGreaterEqual(int(suffixes.pop()), 3, (kind, name, values))
        for suffix in ("", "-1", "-2", "3"):
            out = render("ranking-rig", f"storage.chainSuffix={suffix}")
            self.assertNotEqual(out.returncode, 0, suffix)
            self.assertIn("storage.chainSuffix is -3, -4", out.stderr)
        self.assertEqual(render("ranking-rig", "storage.chainSuffix=-10").returncode, 0)

    def test_ranking_rig_refuses_another_word(self):
        for word in ("Counted", "development", ""):
            out = render("ranking-rig", f"ledger={word}")
            self.assertNotEqual(out.returncode, 0, word)
            self.assertIn("ledger is counted or uncounted", out.stderr)


if __name__ == "__main__":
    unittest.main()
