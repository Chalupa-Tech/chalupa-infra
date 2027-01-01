#!/usr/bin/env python3
"""The lockout probe's RBAC check, run against the session-access manifests:
it passes on them as written, and fails on a ConfigMap write anywhere but the
one rule of rig-trial.yaml. Its log check, against made-up answers: it fails
when the store holds a line of a namespace kept out of it, and the probe and
Vector name the same namespaces. No cluster is called."""

import copy
import os
import unittest
import urllib.error
import urllib.parse
from pathlib import Path
from unittest import mock

import yaml

ACCESS = Path(__file__).resolve().parents[2] / "k8s/platform/session-access"
DOCS = [d for f in sorted(ACCESS.glob("*.yaml")) for d in yaml.safe_load_all(f.read_text()) if d]
SESSION = {"kind": "User", "name": "claude-session"}
RULE = {"apiGroups": [""], "resources": ["configmaps"], "verbs": ["create"]}
TRIAL = "claude-session-rig-trial"


def load_probe():
    """The probe's definitions, without the run at its end."""
    cm = next(d for d in DOCS if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "lockout-probe")
    cron = next(d for d in DOCS if d["kind"] == "CronJob")
    env = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]
    source, marker, _ = cm["data"]["probe.py"].partition("\n# This run's own marker")
    assert marker, "the probe's run section was not found"
    probe = {"__name__": "probe"}
    with mock.patch.dict(os.environ, {e["name"]: e["value"] for e in env}), mock.patch("ssl.create_default_context"):
        exec(compile(source, "probe.py", "exec"), probe)
    return probe


def role(kind, name, rules, ns=None):
    meta = {"name": name, **({"namespace": ns} if ns else {})}
    return {"kind": kind, "metadata": meta, "rules": rules}


def binding(kind, ref_kind, ref_name, ns=None, subject=SESSION):
    meta = {"name": "added", **({"namespace": ns} if ns else {})}
    return {"kind": kind, "metadata": meta, "roleRef": {"kind": ref_kind, "name": ref_name}, "subjects": [subject]}


class Rbac(unittest.TestCase):
    def run_check(self, docs):
        probe = load_probe()

        def call(url, body=None, api=True):
            # As the API server reads it: a '#' or '?' ends the path.
            path = urllib.parse.urlsplit(url).path.split("/rbac.authorization.k8s.io/v1/")[1].split("/")
            path[-1] = urllib.parse.unquote(path[-1])
            if path in (["rolebindings"], ["clusterrolebindings"]):
                kind = {"rolebindings": "RoleBinding", "clusterrolebindings": "ClusterRoleBinding"}[path[0]]
                return {"metadata": {}, "items": [d for d in docs if d["kind"] == kind]}
            if path[-1] == "rolebindings":
                return {
                    "metadata": {},
                    "items": [d for d in docs if d["kind"] == "RoleBinding" and d["metadata"]["namespace"] == path[1]],
                }
            kind, ns = ("ClusterRole", None) if path[0] == "clusterroles" else ("Role", path[1])
            for d in docs:
                if (d["kind"], d["metadata"]["name"], d["metadata"].get("namespace")) == (kind, path[-1], ns):
                    return d
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)

        probe["call"] = call
        probe["rbac"]()
        self.errors = probe["errors"]
        return probe["bad"]

    def with_rules(self, name, rules):
        docs = copy.deepcopy(DOCS)
        next(d for d in docs if d["kind"].endswith("Role") and d["metadata"]["name"] == name)["rules"] = rules
        return docs

    def test_the_manifests_pass(self):
        self.assertEqual(self.run_check(DOCS), [])

    def test_the_session_is_given_the_one_rule(self):
        trial = [d for d in DOCS if d["metadata"]["name"] == TRIAL]
        self.assertEqual(
            [(d["kind"], d["metadata"]["namespace"]) for d in trial],
            [("Role", "ranking-rig"), ("RoleBinding", "ranking-rig")],
        )
        self.assertEqual(trial[0]["rules"], [RULE])
        self.assertEqual(trial[1]["subjects"], [{"apiGroup": "rbac.authorization.k8s.io", **SESSION}])

    def test_another_verb_or_more_resources_fail(self):
        for change in (
            {"verbs": ["create", "delete"]},
            {"verbs": ["update"]},
            {"verbs": ["patch"]},
            {"verbs": ["*"]},
            {"resources": ["configmaps", "secrets"]},
            {"resources": ["*"]},
            {"apiGroups": ["*"]},
        ):
            with self.subTest(change=change):
                self.assertTrue(self.run_check(self.with_rules(TRIAL, [{**RULE, **change}])))

    def test_a_second_write_rule_in_the_trial_role_fails(self):
        extra = {**RULE, "verbs": ["delete"]}
        self.assertTrue(self.run_check(self.with_rules(TRIAL, [RULE, extra])))

    def test_the_same_rule_in_another_namespace_fails(self):
        for ns in ("nats", "tbigelow", "kube-system", "lockout-probe"):
            with self.subTest(ns=ns):
                added = [role("Role", TRIAL, [RULE], ns), binding("RoleBinding", "Role", TRIAL, ns)]
                self.assertIn(f"a rolebinding in {ns} lets the session write configmaps", self.run_check(DOCS + added))

    def test_a_second_binding_of_the_trial_role_fails(self):
        added = [binding("RoleBinding", "Role", TRIAL, "ranking-rig")]
        self.assertIn("a rolebinding in ranking-rig lets the session write configmaps", self.run_check(DOCS + added))

    def test_a_role_name_is_not_read_as_part_of_the_url(self):
        name = "claude-session-read-configmaps#x"
        added = [role("ClusterRole", name, [RULE]), binding("RoleBinding", "ClusterRole", name, "nats")]
        self.assertIn("a rolebinding in nats lets the session write configmaps", self.run_check(DOCS + added))

    def test_a_role_with_no_rules_grants_nothing(self):
        added = [role("Role", "empty", None, "nats"), binding("RoleBinding", "Role", "empty", "nats")]
        self.assertEqual(self.run_check(DOCS + added), [])

    def test_a_role_borrowing_an_expected_name_is_still_checked(self):
        rules = [{"apiGroups": [""], "resources": ["pods/portforward"], "verbs": ["create"]}]
        added = [
            role("Role", "claude-session-read", rules, "openbao"),
            binding("RoleBinding", "Role", "claude-session-read", "openbao"),
        ]
        self.assertIn(
            "a rolebinding gives the session a risky rule in a protected namespace", self.run_check(DOCS + added)
        )

    def test_a_missing_role_fails_the_run_and_the_scan_goes_on(self):
        added = [
            binding("RoleBinding", "ClusterRole", "claude-session-gone", "nats"),
            role("ClusterRole", "added", [RULE]),
            binding("RoleBinding", "ClusterRole", "added", "ci"),
        ]
        self.assertIn("a rolebinding in ci lets the session write configmaps", self.run_check(DOCS + added))
        self.assertEqual(self.errors, ["rbac: a binding names the missing role claude-session-gone"])

    def test_an_expected_role_may_not_write_configmaps(self):
        for name in ("claude-session-write", "claude-session-read-configmaps", "claude-session-read"):
            with self.subTest(role=name):
                rules = next(d for d in DOCS if d["kind"] == "ClusterRole" and d["metadata"]["name"] == name)["rules"]
                self.assertTrue(self.run_check(self.with_rules(name, rules + [RULE])))

    def test_other_ways_to_the_same_write_fail(self):
        cluster = role("ClusterRole", "added", [RULE])
        everyone = {"kind": "Group", "name": "system:authenticated"}
        for case, added, found in (
            (
                "cluster-wide",
                [cluster, binding("ClusterRoleBinding", "ClusterRole", "added")],
                "a clusterrolebinding lets the session write configmaps",
            ),
            (
                "by group",
                [cluster, binding("RoleBinding", "ClusterRole", "added", "nats", everyone)],
                "a rolebinding in nats lets the session write configmaps",
            ),
            (
                "the trial role given to everyone",
                [binding("RoleBinding", "Role", TRIAL, "ranking-rig", everyone)],
                "a rolebinding in ranking-rig lets the session write configmaps",
            ),
            (
                "a ClusterRole of the trial role's name",
                [role("ClusterRole", TRIAL, [RULE]), binding("RoleBinding", "ClusterRole", TRIAL, "ranking-rig")],
                "a rolebinding in ranking-rig lets the session write configmaps",
            ),
        ):
            with self.subTest(case=case):
                self.assertIn(found, self.run_check(DOCS + added))


VECTOR = ACCESS.parent / "vector/values.yaml"


class KeptBackLogs(unittest.TestCase):
    def run_check(self, shipped, unlabelled=()):
        """The log check over a store holding lines of these namespaces, and
        lines with no namespace from the log files of the unlabelled ones."""
        probe = load_probe()
        probe["MARKER"] = "marker"

        def call(url, body=None, api=True):
            parts = urllib.parse.urlsplit(url)
            if parts.path.endswith("/field_names"):
                return {"values": [{"value": "_msg", "hits": 1}]}
            q = urllib.parse.parse_qs(parts.query)["query"][0]
            self.queries.append(q)
            if "CANARY" in q:
                n = 0
            elif 'namespace:="' in q:
                n = int(q.split('namespace:="')[1].split('"')[0] in shipped)
                if 'file:~"^/var/log/pods/' in q:
                    n += q.split('file:~"^/var/log/pods/')[1].split('_"')[0] in unlabelled
            else:
                n = 1
            return {"hits": [{"timestamps": ["t"], "values": [n], "total": n}] if n else []}

        self.queries = []
        probe["call"] = call
        probe["logs"]()
        return probe["bad"]

    def test_a_store_without_them_passes(self):
        self.assertEqual(self.run_check({"lockout-probe", "schwab-ddowell"}), [])

    def test_a_line_of_a_kept_back_namespace_fails(self):
        for ns in ("sharadar", "openbao"):
            with self.subTest(ns=ns):
                self.assertEqual(
                    self.run_check({"lockout-probe", ns}), [f"lines from namespace {ns} were shipped to VictoriaLogs"]
                )

    def test_a_line_with_no_namespace_is_known_by_its_file(self):
        for ns in ("sharadar", "openbao"):
            with self.subTest(ns=ns):
                self.assertEqual(
                    self.run_check({"lockout-probe"}, {ns}), [f"lines from namespace {ns} were shipped to VictoriaLogs"]
                )

    def test_what_is_asked_of_the_store(self):
        """openbao is judged from when it was left out, sharadar always."""
        self.run_check({"lockout-probe"})
        self.assertEqual(
            self.queries[-2:],
            [
                '_time:>=2016-01-01T00:00:00Z (namespace:="sharadar" or file:~"^/var/log/pods/sharadar_")',
                '_time:>=2026-12-29T00:00:00Z (namespace:="openbao" or file:~"^/var/log/pods/openbao_")',
            ],
        )

    def test_the_weekly_run_makes_the_log_check(self):
        cm = next(d for d in DOCS if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "lockout-probe")
        self.assertIn('("logs", logs)', cm["data"]["probe.py"].partition("\n# This run's own marker")[2])

    def test_vector_ships_the_path_the_probe_asks_for(self):
        transforms = yaml.safe_load(VECTOR.read_text())["vector"]["customConfig"]["transforms"]
        for name in ("drop_self", "remap_logs"):
            self.assertNotIn("del(.file", transforms[name]["source"])

    def test_vector_leaves_out_the_same_namespaces(self):
        sources = yaml.safe_load(VECTOR.read_text())["vector"]["customConfig"]["sources"]
        globs = sources["kubernetes_logs"]["exclude_paths_glob_patterns"]
        # The whole list: another pattern could silence the pods it should not.
        self.assertEqual(
            sorted(globs), ["**/*.gz", "**/*.tmp", "/var/log/pods/openbao_*/**", "/var/log/pods/sharadar_*/**"]
        )
        self.assertEqual(sorted(load_probe()["KEPT_BACK"]), ["openbao", "sharadar"])


if __name__ == "__main__":
    unittest.main()
