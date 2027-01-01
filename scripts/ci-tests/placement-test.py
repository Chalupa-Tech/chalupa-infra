#!/usr/bin/env python3
"""Placement test for the observability stores (platform phase-98).

Reads the preferred pod anti-affinity of vmsingle, VictoriaLogs and Grafana
from their values files and plays the kube-scheduler's InterPodAffinity
scoring over three site-dpi nodes with timescaledb's primary on one of them
and its replica on another (platform phase 144).

Scoring, as the scheduler does it for preferred terms: a node loses (anti-
affinity) or gains (affinity) a term's weight for every pod on it that the
incoming pod's term selects, and also for every pod on it whose own term
selects the incoming pod (symmetry). A store that names Grafana therefore
pushes Grafana away too, and the weights add.

What this checks is the InterPodAffinity ranking alone, every other pod
placed fresh: the scheduler adds other plugins (resource fit and balance)
after normalising, and a rollout can start from old pods, so a real placement
can still differ. The rules are preferences; after a rollout, check the
spread (docs/runbooks/longhorn-backups.md, "Check").

Every placement order and every tie-break is tried. Each must end with:
  - vmsingle and VictoriaLogs on different nodes;
  - Grafana not on the database primary's node. It may share one with a store:
    vmsingle may sit beside either instance, and then no node is left over.
Needs python3 with PyYAML. No cluster, no network.
"""

import itertools
import os
import sys

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


def load(path):
    with open(os.path.join(ROOT, path)) as f:
        return yaml.safe_load(f)


obs = load("k8s/platform/observability/values.yaml")["victoria-metrics-k8s-stack"]
vl = load("k8s/platform/victoria-logs/values.yaml")["victoria-logs-single"]


def terms(affinity):
    """Preferred terms as (sign, term): anti-affinity -1, affinity +1."""
    out = []
    for kind, sign in (("podAntiAffinity", -1), ("podAffinity", 1)):
        block = (affinity or {}).get(kind, {})
        assert not block.get("requiredDuringSchedulingIgnoredDuringExecution"), (
            f"{kind}: a required term would leave a pod Pending when a node is down"
        )
        out += [(sign, t) for t in block.get("preferredDuringSchedulingIgnoredDuringExecution", [])]
    return out


PODS = {
    "vmsingle": {
        "ns": "observability",
        "labels": {"app.kubernetes.io/name": "vmsingle"},
        "terms": terms(obs["vmsingle"]["spec"]["affinity"]),
    },
    "victoria-logs": {
        "ns": "observability",
        "labels": {"app.kubernetes.io/name": "victoria-logs-single"},
        "terms": terms(vl["server"]["affinity"]),
    },
    "grafana": {
        "ns": "observability",
        "labels": {"app.kubernetes.io/name": "grafana"},
        "terms": terms(obs["grafana"]["affinity"]),
    },
    "timescaledb": {
        "ns": "schwab-ddowell",
        "labels": {"cnpg.io/cluster": "timescaledb", "cnpg.io/instanceRole": "primary"},
        "terms": [],
    },
    "replica": {
        "ns": "schwab-ddowell",
        "labels": {"cnpg.io/cluster": "timescaledb", "cnpg.io/instanceRole": "replica"},
        "terms": [],
    },
}
STORES = ["vmsingle", "victoria-logs", "grafana"]
NODES = ["dpi1", "dpi2", "dpi3"]


def selects(term, owner, pod):
    """Does `owner`'s term select `pod`? (namespaces default to the owner's.)"""
    t = term["podAffinityTerm"]
    assert t["topologyKey"] == "kubernetes.io/hostname", t
    # Not modelled: refuse rather than score it wrong.
    assert t.get("namespaceSelector") is None, "namespaceSelector is not modelled by this test"
    # Kubernetes: an absent or empty list means the owner's namespace.
    if pod["ns"] not in (t.get("namespaces") or [owner["ns"]]):
        return False
    sel = t["labelSelector"]
    for k, v in sel.get("matchLabels", {}).items():
        if pod["labels"].get(k) != v:
            return False
    for e in sel.get("matchExpressions", []):
        assert e["operator"] == "In", e
        if pod["labels"].get(e["key"]) not in e["values"]:
            return False
    return True


def score(incoming, node, placed):
    p = PODS[incoming]
    s = 0
    for name, n in placed.items():
        if n != node:
            continue
        q = PODS[name]
        s += sum(sign * t["weight"] for sign, t in p["terms"] if selects(t, p, q))
        s += sum(sign * t["weight"] for sign, t in q["terms"] if selects(t, q, p))
    return s


def outcomes(order, placed):
    if not order:
        yield dict(placed)
        return
    pod, rest = order[0], order[1:]
    scores = {n: score(pod, n, placed) for n in NODES}
    best = max(scores.values())
    for n in NODES:
        if scores[n] == best:
            placed[pod] = n
            yield from outcomes(rest, placed)
            del placed[pod]


failures = []
checked = 0
for db_node, replica_node in itertools.permutations(NODES, 2):
    for order in itertools.permutations(STORES):
        for final in outcomes(list(order), {"timescaledb": db_node, "replica": replica_node}):
            checked += 1
            if final["vmsingle"] == final["victoria-logs"]:
                failures.append(f"order {order}, db on {db_node}: two stores share a node {final}")
            if final["grafana"] == db_node:
                failures.append(f"order {order}, db on {db_node}: Grafana on the database node {final}")

# The case the review named: stores on two nodes, database on the third.
case = {"timescaledb": "dpi3", "replica": "dpi2", "vmsingle": "dpi1", "victoria-logs": "dpi2"}
g = {n: score("grafana", n, case) for n in NODES}
if max(g, key=g.get) == "dpi3" or g["dpi3"] >= max(g["dpi1"], g["dpi2"]):
    failures.append(f"stores on dpi1/dpi2, database on dpi3: Grafana scores {g}, prefers the database node")

if failures:
    print("\n".join("FAIL: " + f for f in failures))
    sys.exit(1)
print(
    f"PASS: {checked} placements; the two stores on separate nodes, Grafana never on the primary's; Grafana scores with stores on dpi1/dpi2 and db on dpi3: {g}"
)
