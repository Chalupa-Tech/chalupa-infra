#!/usr/bin/env python3
"""Exactly one of the two rig charts has the ledger that counts (data-estate phase 3zf).

py-ranking-rig runs in two namespaces, `ranking-rig` (free data) and `sharadar`
(licensed rows), and `CHALUPA_RIG_LEDGER` names the role of the ledger each one
writes. With two that count, each would miss the other's looks at the holdout;
with none, no counted trial can run.

This renders both charts and reads the role from every container that runs the
rig on a ledger. It reads what the charts say, not what the cluster runs.
Needs helm and python3 with PyYAML. No cluster, no network.
"""
import os
import subprocess
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CHARTS = {"ranking-rig": "k8s/apps/ranking-rig", "sharadar": "k8s/apps/sharadar/jobs"}
VARIABLE = "CHALUPA_RIG_LEDGER"


def render(chart, *settings):
    args = [a for s in settings for a in ("--set", s)]
    return subprocess.run(["helm", "template", "r", os.path.join(ROOT, CHARTS[chart]), *args],
                          capture_output=True, text=True)


def containers(node):
    """Every container in a manifest, whatever kind holds it."""
    if isinstance(node, dict):
        for key, value in node.items():
            if key in ("containers", "initContainers"):
                yield from value or []
            else:
                yield from containers(value)
    elif isinstance(node, list):
        for value in node:
            yield from containers(value)


def roles(chart, *settings):
    """{workload: its ledger's role}; a role from anywhere but a plain value is an error."""
    out = render(chart, *settings)
    if out.returncode:
        raise RuntimeError(out.stderr)
    found = {}
    for doc in yaml.safe_load_all(out.stdout):
        for container in containers(doc or {}):
            for env in container.get("env") or []:
                if env["name"] == VARIABLE:
                    found[doc["metadata"]["name"]] = env["value"]
    return found


def counting(by_chart):
    """The charts with a workload whose ledger counts."""
    return sorted(chart for chart, found in by_chart.items() if "counted" in found.values())


class RigLedger(unittest.TestCase):
    def test_exactly_one_chart_counts(self):
        by_chart = {chart: roles(chart) for chart in CHARTS}
        for chart, found in by_chart.items():
            # rig_job.py copies every Job from this one.
            self.assertIn("rig-task", found, chart)
            self.assertEqual(len(set(found.values())), 1, f"{chart}: its workloads name different roles: {found}")
            self.assertLessEqual(set(found.values()), {"counted", "uncounted"}, chart)
        self.assertEqual(len(counting(by_chart)), 1, by_chart)

    def test_the_rule_sees_two_and_none(self):
        here = roles("ranking-rig", "ledger=counted")
        there = roles("sharadar", "rig.ledger=uncounted")
        self.assertEqual(counting({"ranking-rig": here, "sharadar": roles("sharadar", "rig.ledger=counted")}), ["ranking-rig", "sharadar"])
        self.assertEqual(counting({"ranking-rig": roles("ranking-rig", "ledger=uncounted"), "sharadar": there}), [])

    def test_ranking_rig_refuses_another_word(self):
        for word in ("Counted", "development", ""):
            out = render("ranking-rig", f"ledger={word}")
            self.assertNotEqual(out.returncode, 0, word)
            self.assertIn("ledger is counted or uncounted", out.stderr)


if __name__ == "__main__":
    unittest.main()
