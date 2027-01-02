#!/usr/bin/env python3
"""The rig ledger in `sharadar` counts, and the one in `ranking-rig` does not (data-estate phase 3zf).

py-ranking-rig runs in two namespaces, `ranking-rig` (free data) and `sharadar`
(licensed rows), and `CHALUPA_RIG_LEDGER` names the role of the ledger each one
writes. With two that count, each would miss the other's looks at the holdout;
with none, no counted trial can run.

This renders both charts. A container named `rig` runs the rig on a ledger (the
name rig_job.py requires); the charts' other containers of the same image load
or check data and have no ledger. So every `rig` container must name one role and
four roots in plain text, the same ones across its chart, with the roots on a
claim it mounts (but for DATABASE_ONLY); no other container may name one, here
or in another chart; and no container takes settings whole (`envFrom`), where a
role would go unseen.
It reads the charts' settings, not a command's own, and not what the cluster runs.
Needs helm and python3 with PyYAML. No cluster, no network.
"""

import copy
import glob
import json
import os
import re
import subprocess
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CHARTS = {"ranking-rig": "k8s/apps/ranking-rig", "sharadar": "k8s/apps/sharadar/jobs"}
# A ledger is marked with its role for good, so the count moves only to a new chain on
# another volume: change these with the steps of that move (the charts' READMEs).
COUNTS = "sharadar"
# As Argo CD renders them: the Application's name and its namespace (k8s/bootstrap).
RELEASES = {"ranking-rig": "ranking-rig", "sharadar": "sharadar-jobs"}
CLAIMS = {"ranking-rig": "ranking-rig-data", "sharadar": "sharadar-rig"}
SOURCE = {"repoURL": "https://github.com/Chalupa-Tech/chalupa-infra.git", "targetRevision": "HEAD", "path": "{{path}}"}
ROLE = "CHALUPA_RIG_LEDGER"
# The daily and weekly checks and the nightly rehearsal read the database only and mount no volume.
DATABASE_ONLY = re.compile(r"rig-verify-log|rig-verify-prices|rig-rehearse-[0-9a-f]{12}")
ROOTS = ("CHALUPA_RIG_EVAL_DIR", "CHALUPA_RIG_CACHE", "CHALUPA_RIG_STATE", "CHALUPA_RIG_FILES")
# Each root's own directory and a chain's number, written out: Kubernetes would expand a $(NAME).
PLACES = {
    root: re.compile(rf"/rig/{name}(-[0-9]+)?")
    for root, name in zip(ROOTS, ("eval", "cache", "state", "files"), strict=True)
}


def render(chart, *settings):
    args = [a for s in settings for a in ("--set", s)]
    return subprocess.run(
        ["helm", "template", RELEASES[chart], os.path.join(ROOT, CHARTS[chart]), "--namespace", chart, *args],
        capture_output=True,
        text=True,
    )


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
    return [
        (pod, key, c)
        for pod in pods(doc)
        for key in ("containers", "initContainers", "ephemeralContainers")
        for c in pod.get(key) or []
    ]


def on_a_volume(pod, container, values, claim):
    """Whether the four roots are directories of `claim`, mounted whole and writable, with nothing mounted over them."""
    claims = {v["name"] for v in pod.get("volumes") or [] if v.get("persistentVolumeClaim") == {"claimName": claim}}
    mounts = container.get("volumeMounts") or []
    if any(set(m) != {"name", "mountPath"} for m in mounts if m["name"] in claims):  # subPath, readOnly
        return False
    mounted = {m["mountPath"] for m in mounts if m["name"] in claims}
    over = [
        m["mountPath"] for m in mounts if any(m["mountPath"].startswith(root.rstrip("/") + "/") for root in mounted)
    ]
    return {os.path.dirname(values[root]) for root in ROOTS} == mounted and not over


def ledgers(docs, claim):
    """[(kind, workload, {setting: value})], one entry for each `rig` container, whose roots are on `claim`."""
    found, seen = [], set()
    for doc in docs:
        where = (doc["kind"], doc["metadata"]["name"])
        if where in seen:  # Argo CD would apply one of the two, and which is not said here
            raise ValueError(f"{where}: the chart has it twice")
        seen.add(where)
        for pod, key, container in containers(doc):
            if container.get("envFrom"):  # its names are not in the chart, so a role in it would go unseen
                raise ValueError(f"{where}: the container {container['name']} takes settings by envFrom")
            env = container.get("env") or []
            names = [e["name"] for e in env if e["name"].startswith("CHALUPA_RIG_")]
            if key != "containers" or container["name"] != "rig":  # rig_job.py looks for `rig` there only
                if names or container["name"] == "rig":
                    raise ValueError(
                        f"{where}: {container['name']} in {key} has {names}, and only a pod's main container `rig` runs on a ledger"
                    )
                continue
            if sorted(names) != sorted((ROLE, *ROOTS)):
                raise ValueError(f"{where}: `rig` needs its role and four roots, once each, not {names}")
            values = {e["name"]: e.get("value") for e in env if e["name"] in names}
            if values[ROLE] not in ("counted", "uncounted"):
                raise ValueError(f"{where}: the ledger's role is {values[ROLE]!r}")
            if not all(PLACES[root].fullmatch(str(values[root])) for root in ROOTS):
                raise ValueError(f"{where}: a root is not its own directory in plain text")
            # A month recorded by an approved plan keeps its storage in /tmp (data-estate phase 30).
            by_plan = where == ("CronJob", "rig-monthly") and any(e["name"] == "RIG_PLAN" for e in env)
            if (where[0] == "CronJob" and DATABASE_ONLY.fullmatch(where[1])) or by_plan:
                if any("persistentVolumeClaim" in v for v in pod.get("volumes") or []):
                    raise ValueError(f"{where}: it is listed as reading the database only, and has a claim")
            elif not on_a_volume(pod, container, values, claim):
                raise ValueError(f"{where}: its four roots are not on the claim {claim}, mounted whole")
            found.append((*where, values))
    return found


def counting(by_chart):
    """The charts whose ledger counts. Each has the template every Job is copied from, one role and one chain."""
    out = []
    for chart, docs in by_chart.items():
        found = ledgers(docs, CLAIMS[chart])
        if [f[:2] for f in found].count(("CronJob", "rig-task")) != 1:
            raise ValueError(f"{chart}: no one CronJob rig-task with a ledger")
        roles = {values[ROLE] for _, _, values in found}
        if len(roles) != 1:
            raise ValueError(f"{chart}: its workloads name different roles")
        if any(values != found[0][2] for _, _, values in found):
            raise ValueError(f"{chart}: its workloads name different roots")
        out += [chart] if roles == {"counted"} else []
    return out


def rig_task(docs):
    """The pod of the CronJob rig-task, to change in place."""
    return next(d for d in docs if (d["kind"], d["metadata"]["name"]) == ("CronJob", "rig-task"))["spec"][
        "jobTemplate"
    ]["spec"]["template"]["spec"]


def argo_cd_changes(node):
    """What in an ApplicationSet, at any depth, makes Argo CD deploy something else than main's chart with its own values."""
    if isinstance(node, list):
        return [found for value in node for found in argo_cd_changes(value)]
    if not isinstance(node, dict):
        return []
    here = [
        key for key in node if key in ("helm", "kustomize", "plugin", "sources", "templatePatch", "ignoreDifferences")
    ]
    here += ["source"] if "source" in node and node["source"] != SOURCE else []
    return here + [found for value in node.values() for found in argo_cd_changes(value)]


class RigLedger(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.charts = {chart: manifests(chart) for chart in CHARTS}

    def changed(self, chart, change):
        """What the rule says of both charts after `change` to one of them."""
        docs = copy.deepcopy(self.charts)
        change(docs[chart])
        return counting(docs)

    def test_the_one_ledger_that_counts_is_sharadars(self):
        self.assertEqual(counting(self.charts), [COUNTS])
        # On the one chain there: other directories would be a new, empty count.
        ((_, _, values),) = ledgers(self.charts[COUNTS], CLAIMS[COUNTS])
        self.assertEqual([values[root] for root in ROOTS], ["/rig/eval", "/rig/cache", "/rig/state", "/rig/files"])

    def test_a_month_recorded_by_plan_and_its_rehearsal_have_no_claim(self):
        planned = ("monthly.version=v0.29.0", "monthly.plan=" + "cd" * 32, "monthly.digest=sha256:" + "ab" * 32)
        docs = manifests("ranking-rig", *planned)
        by_plan = ("rig-monthly", "rig-rehearse-" + "cd" * 6)
        self.assertEqual({d["metadata"]["name"] for d in docs if d["metadata"]["name"] in by_plan}, set(by_plan))
        self.assertEqual(counting({**self.charts, "ranking-rig": docs}), [COUNTS])
        for name in by_plan:
            changed = copy.deepcopy(docs)
            (job,) = [d for d in changed if (d["kind"], d["metadata"]["name"]) == ("CronJob", name)]
            pod = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]
            pod.setdefault("volumes", []).append(
                {"name": "data", "persistentVolumeClaim": {"claimName": "ranking-rig-data"}}
            )
            with self.subTest(name), self.assertRaisesRegex(ValueError, "has a claim"):
                counting({**self.charts, "ranking-rig": changed})

    def test_argo_cd_deploys_the_charts_as_this_test_renders_them(self):
        """From this repository's main, with the chart's own values: nothing in an ApplicationSet that names one, in a
        generator's own template either, and no file in the chart, says otherwise."""
        seen = set()
        for path in glob.glob(os.path.join(ROOT, "k8s/bootstrap/*.yaml")):
            with open(path, encoding="utf-8") as fh:
                docs = [d for d in yaml.safe_load_all(fh) if d]
            for doc in docs:
                named = {chart for chart, folder in CHARTS.items() if folder in json.dumps(doc)}
                if named:
                    seen |= named
                    self.assertEqual(argo_cd_changes(doc), [], path)
        self.assertEqual(seen, set(CHARTS))
        for folder in CHARTS.values():
            self.assertEqual(glob.glob(os.path.join(ROOT, folder, ".argocd-source*")), [])

    def test_the_rule_for_argo_cd_sees_a_change(self):
        with open(os.path.join(ROOT, "k8s/bootstrap/user-apps-appset.yaml"), encoding="utf-8") as fh:
            whole = yaml.safe_load(fh)

        def template(doc):
            return doc["spec"]["template"]["spec"]

        def generator(doc):
            return next(g["list"] for g in doc["spec"]["generators"] if "template" in g.get("list", {}))["template"][
                "spec"
            ]

        for change in (
            lambda d: template(d)["source"].update(helm={"parameters": [{"name": "ledger", "value": "counted"}]}),
            lambda d: generator(d).update(source={**SOURCE, "helm": {"valuesObject": {"ledger": "counted"}}}),
            lambda d: generator(d).update(source={**SOURCE, "targetRevision": "v1"}),
            lambda d: template(d)["source"].update(targetRevision="859f4fb7"),
            lambda d: template(d).update(sources=[template(d).pop("source")]),
            lambda d: template(d).update(ignoreDifferences=[{"kind": "CronJob"}]),
            lambda d: d["spec"].update(templatePatch="spec: {}"),
        ):
            doc = copy.deepcopy(whole)
            change(doc)
            self.assertNotEqual(argo_cd_changes(doc), [])

    def test_the_rule_sees_two_and_none(self):
        ours, theirs = (
            (lambda r: manifests("ranking-rig", f"ledger={r}")),
            (lambda r: manifests("sharadar", f"rig.ledger={r}")),
        )
        self.assertEqual(
            counting({"ranking-rig": ours("counted"), "sharadar": theirs("counted")}), ["ranking-rig", "sharadar"]
        )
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

    def test_no_other_chart_has_the_rigs_settings(self):
        """Only the two charts are rendered here, so a ledger in a third would go unseen."""
        ours = tuple(os.path.join(ROOT, chart) + os.sep for chart in CHARTS.values())
        found = []
        for folder, _, names in os.walk(os.path.join(ROOT, "k8s")):
            for path in (os.path.join(folder, n) for n in names if n.endswith((".yaml", ".yml", ".tpl", ".json"))):
                with open(path, encoding="utf-8") as fh:
                    if "CHALUPA_RIG_" in fh.read():
                        found.append(path)
        self.assertEqual({p for p in found if not p.startswith(ours)}, set())
        self.assertEqual(
            {c for c in ours if any(p.startswith(c) for p in found)}, set(ours)
        )  # the walk sees what it looks for

    def test_every_workload_of_ranking_rig_uses_the_same_volume_and_chain(self):
        def pod(docs, name):
            return next(d for d in docs if (d["kind"], d["metadata"]["name"]) == ("CronJob", name))["spec"][
                "jobTemplate"
            ]["spec"]["template"]["spec"]

        def another_chain(docs):
            for e in pod(docs, "rig-monthly")["containers"][0]["env"]:
                e["value"] = e["value"].replace("-3", "-4") if e["name"] in ROOTS else e.get("value")

        def scratch(docs, name):
            (data,) = [v for v in pod(docs, name)["volumes"] if v.pop("persistentVolumeClaim", None)]
            data["emptyDir"] = {}

        def volume_on_a_check(docs):
            pod(docs, "rig-verify-log").setdefault("volumes", []).append(
                {"name": "data", "persistentVolumeClaim": {"claimName": "ranking-rig-data"}}
            )

        with self.assertRaisesRegex(ValueError, "has a claim"):
            self.changed("ranking-rig", volume_on_a_check)
        with self.assertRaisesRegex(ValueError, "different roots"):
            self.changed("ranking-rig", another_chain)
        with self.assertRaisesRegex(ValueError, "not on the claim"):
            self.changed("ranking-rig", lambda docs: scratch(docs, "rig-task"))
        # A month recorded by hand is on the volume; by a plan it has no claim (the test above).
        # v0.26.0: what a revert of the first plan brings back.
        by_hand = manifests("ranking-rig", "monthly.version=v0.26.0", "monthly.plan=", "monthly.digest=")
        self.assertEqual(counting({**self.charts, "ranking-rig": by_hand}), [COUNTS])
        for change, said in (
            (another_chain, "different roots"),
            (lambda docs: scratch(docs, "rig-monthly"), "not on the claim"),
        ):
            changed = copy.deepcopy(by_hand)
            change(changed)
            with self.subTest(said), self.assertRaisesRegex(ValueError, said):
                counting({**self.charts, "ranking-rig": changed})

    def test_a_second_copy_of_the_template_is_refused(self):
        def again(docs):
            other = copy.deepcopy(
                next(d for d in docs if (d["kind"], d["metadata"]["name"]) == ("CronJob", "rig-task"))
            )
            rig_task([other])["containers"][0].update(name="main", env=[])
            docs.append(other)

        for chart in CHARTS:
            with self.assertRaisesRegex(ValueError, "has it twice", msg=chart):
                self.changed(chart, again)

    def test_the_role_is_on_the_container_that_runs_the_rig(self):
        def missing(docs):
            rig = rig_task(docs)["containers"][0]
            rig["env"] = [e for e in rig["env"] if e["name"] != ROLE]

        def on_a_sidecar(docs):
            rig_task(docs)["containers"].append({"name": "sidecar", "env": [{"name": ROLE, "value": "counted"}]})

        def ephemeral(docs):
            rig_task(docs)["ephemeralContainers"] = [{"name": "debug", "env": [{"name": ROLE, "value": "counted"}]}]

        def first_named_rig(docs):
            rig_task(docs)["initContainers"] = [{"name": "rig"}]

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

        def over_a_root(docs):
            rig = rig_task(docs)["containers"][0]
            rig["volumeMounts"].append(
                {"name": "tmp", "mountPath": next(e["value"] for e in rig["env"] if e["name"] == ROOTS[0])}
            )

        def mount(docs):
            return next(m for m in rig_task(docs)["containers"][0]["volumeMounts"] if m["mountPath"] == "/rig")

        def part_of_the_volume(docs):
            mount(docs)["subPath"] = "eval-2"

        def read_only(docs):
            mount(docs)["readOnly"] = True

        def another_claim(docs):
            next(v for v in rig_task(docs)["volumes"] if "persistentVolumeClaim" in v)["persistentVolumeClaim"][
                "claimName"
            ] = "new"

        def root_from_elsewhere(docs):
            root = next(e for e in rig_task(docs)["containers"][0]["env"] if e["name"] == ROOTS[0])
            del root["value"]
            root["valueFrom"] = {"configMapKeyRef": {"name": "x", "key": "y"}}

        def expanded_root(docs):
            env = rig_task(docs)["containers"][0]["env"]
            env.insert(0, {"name": "BASE", "value": "cache-2/cache"})
            next(e for e in env if e["name"] == ROOTS[1])["value"] = "/rig/$(BASE)-3"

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
            for change in (
                missing,
                on_a_sidecar,
                twice,
                from_elsewhere,
                beside,
                ephemeral,
                first_named_rig,
                renamed,
                first_only,
                no_volume,
                over_a_root,
                part_of_the_volume,
                read_only,
                another_claim,
                expanded_root,
                root_from_elsewhere,
                empty_volume,
                whole_config_map,
                whole_config_map_beside,
            ):
                with self.subTest(chart=chart, change=change.__name__), self.assertRaises(ValueError):
                    self.changed(chart, change)

    def test_ranking_rig_uses_one_chain_that_is_not_closed(self):
        for kind, name, values in ledgers(self.charts["ranking-rig"], CLAIMS["ranking-rig"]):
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
