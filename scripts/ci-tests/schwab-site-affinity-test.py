#!/usr/bin/env python3
"""Every schwab workload is kept at site-dpi (platform phase 142).

NATS and TimescaleDB are at site-dpi. A pod of schwab-ddowell placed at
another site pays the cross-site round trip on every call and stops when
that link drops, and its tiny requests make any node look free to the
scheduler. So each pod template the charts render must carry a required node
affinity that only site-dpi nodes can satisfy.

This renders each chart and checks every object that places pods: the
workload kinds and the CloudNativePG Cluster. A workload added later without
the affinity fails here, and so does an object of another kind that names
containers, which this test would otherwise pass over.
Needs helm and python3 with PyYAML. No cluster.
"""
import os
import subprocess
import sys

import yaml

ROOT = os.path.abspath(os.environ.get("REPO_ROOT") or os.path.join(os.path.dirname(__file__), "..", ".."))
CHARTS = os.path.join(ROOT, "k8s", "apps", "schwab")
SITE_NODES = {"dpi1", "dpi2", "dpi3"}

# Single workloads not held to the rule, and why. Anything else in their chart is.
EXEMPT = {
    ("timescaledb", "Job", "timescaledb-migrate"): "a short hook Job that waits for the database",
}

# Charts not held to the rule yet.
SKIP = {
    "go-event-feed": "moves in the second pull request of phase 142",
    "go-market-store": "moves in the second pull request of phase 142",
    "go-schwab-feed": "moves in the second pull request of phase 142",
}

def pod_spec(doc):
    """The mapping whose `affinity` places this object's pods, or None."""
    kind = doc.get("kind")
    if kind in ("Deployment", "Rollout", "StatefulSet", "DaemonSet", "ReplicaSet", "Job"):
        return doc["spec"]["template"]["spec"]
    if kind == "CronJob":
        return doc["spec"]["jobTemplate"]["spec"]["template"]["spec"]
    # A bare Pod, and CloudNativePG's Cluster, keep `affinity` in their own spec.
    if kind == "Pod" or (kind == "Cluster" and doc.get("apiVersion", "").startswith("postgresql.cnpg.io/")):
        return doc["spec"]
    return None


def names_containers(node):
    if isinstance(node, dict):
        return "containers" in node or any(names_containers(v) for v in node.values())
    return isinstance(node, list) and any(names_containers(v) for v in node)


def kept_at_site(spec):
    """True when every alternative of the required node affinity is inside site-dpi.

    nodeSelectorTerms are OR'd and the expressions in one term are AND'd, so
    each term needs one expression that allows only site-dpi.
    """
    required = ((spec.get("affinity") or {}).get("nodeAffinity") or {}).get(
        "requiredDuringSchedulingIgnoredDuringExecution") or {}
    terms = required.get("nodeSelectorTerms") or []
    # A pod that names its node is bound to it without the scheduler reading the affinity.
    if spec.get("nodeName") and spec["nodeName"] not in SITE_NODES:
        return False

    def inside(expr):
        values = set(expr.get("values") or [])
        if expr.get("operator") != "In" or not values:
            return False
        if expr.get("key") == "topology.kubernetes.io/zone":
            return values == {"site-dpi"}
        if expr.get("key") == "kubernetes.io/hostname":
            return values <= SITE_NODES
        return False

    return bool(terms) and all(any(inside(e) for e in t.get("matchExpressions") or []) for t in terms)


def main():
    failures, checked = [], 0
    for chart in sorted(os.listdir(CHARTS)):
        path = os.path.join(CHARTS, chart)
        if chart in SKIP or not os.path.exists(os.path.join(path, "Chart.yaml")):
            continue
        rendered = subprocess.run(["helm", "template", chart, path], check=True, capture_output=True, text=True).stdout
        for doc in yaml.safe_load_all(rendered):
            if not doc or (chart, doc["kind"], doc["metadata"]["name"]) in EXEMPT:
                continue
            spec = pod_spec(doc)
            if spec is None:
                if names_containers(doc):
                    failures.append(f"{chart}: {doc['kind']} {doc['metadata']['name']} (a kind this test cannot check)")
                continue
            checked += 1
            if not kept_at_site(spec):
                failures.append(f"{chart}: {doc['kind']} {doc['metadata']['name']}")
    if failures:
        sys.exit("No required affinity to site-dpi (add the chart's `affinity` value to the pod spec):\n  "
                 + "\n  ".join(failures))
    if not checked:
        sys.exit("no workload was rendered: the test checked nothing")
    print(f"ok: {checked} schwab workloads are kept at site-dpi")


if __name__ == "__main__":
    main()
