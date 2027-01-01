#!/usr/bin/env python3
"""The check a new version of a Rollout must pass (platform phase 118).

Renders the charts, fills in the shared AnalysisTemplate the way the Argo
Rollouts controller does, and checks:
  1. every Rollout under k8s/apps runs it as a step, with its own work,
     and holds a release for at most 15 minutes when every query is
     answered;
  2. it always ends in a pass or a failure. In v1.9.0 a step's metric with no
     count is refused, and one that reaches its count undecided is inconclusive,
     which pauses the Rollout, unless failureLimit is -1;
  3. the query, run by promtool on made-up series, passes a version that works
     and fails one that is up but does nothing or only other work (a retry, another
     kind of message), one that restarted or is down after its work, one whose
     predecessor alone did the work, and one with a metric missing;
  4. a workload whose annotation names the alert VersionDoesNoWork is one whose
     pods that alert reads, and the other way round. That each workload has the
     annotation is lint/kyverno/policies/require-version-check.yaml's to check.

Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
No cluster, no network, no listening port.
"""

import json
import os
import pathlib
import re
import subprocess
import tempfile

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
PROMTOOL = os.environ.get("PROMTOOL", "promtool")
MOST_MINUTES = 15
# The series each Rollout's work is read from: labels as the service sets them.
# Beside it, what the same metric says of a pod that did not do that work.
WORK = {
    "go-schwab-feed": 'schwab_feed_nats_publishes_total{%s,type="quote",registration="r"}',
    "go-schwab-auth": 'schwab_auth_token_expiry_timestamp_seconds{%s,token_type="refresh",registration="r"}',
    "go-notify-subscriber": 'natsconn_messages_settled_total{%s,consumer="go-notify-orders",outcome="written"}',
    "go-market-store": 'marketstore_records_written_total{%s,type="quote"}',
}

OTHER_WORK = {
    "go-schwab-feed": 'schwab_feed_nats_publishes_total{%s,type="orders",registration="r"}',
    "go-schwab-auth": 'schwab_auth_token_expiry_timestamp_seconds{%s,token_type="access",registration="r"}',
    "go-notify-subscriber": 'natsconn_messages_settled_total{%s,consumer="go-notify",outcome="written"}',
    "go-market-store": 'marketstore_records_written_total{%s,type="orders"}',
}


def render(chart):
    out = subprocess.run(["helm", "template", "t", str(chart)], check=True, capture_output=True, text=True).stdout
    return [d for d in yaml.safe_load_all(out) if d]


def fill(metric, args):
    """ResolveMetricArgs: the args are put into the metric's JSON."""
    text = re.sub(r"\{\{\s*args\.([a-z-]+)\s*\}\}", lambda m: json.dumps(args[m.group(1)])[1:-1], json.dumps(metric))
    assert "{{" not in text, text
    return json.loads(text)


def passes(condition, value):
    """The conditions in use are a comparison of result[0] with a number."""
    op, number = re.fullmatch(r"result\[0\] (>|>=|<|<=|==|!=) (\d+)", condition).groups()
    n = float(number)
    return {">": value > n, ">=": value >= n, "<": value < n, "<=": value <= n, "==": value == n, "!=": value != n}[op]


rollouts, templates, told, others = {}, {}, set(), set()
for chart in sorted(p.parent for p in (ROOT / "k8s/apps").rglob("Chart.yaml")):
    for d in render(chart):
        if d["kind"] in ("Deployment", "DaemonSet", "StatefulSet"):
            pod = (
                d["metadata"]["name"]
                + {"Deployment": "-7b4dfbb8bc-x2x4z", "DaemonSet": "-x2x4z", "StatefulSet": "-0"}[d["kind"]]
            )
            declared = (d["metadata"].get("annotations") or {}).get("chalupatech.com/version-check")
            (told if declared == "alert VersionDoesNoWork" else others).add(pod)
        if d["kind"] == "Rollout":
            rollouts[d["metadata"]["name"]] = d
        if d["kind"] == "AnalysisTemplate":
            templates[d["metadata"]["name"]] = d
assert set(rollouts) == set(WORK), "give each Rollout a working series in WORK: %s" % sorted(set(rollouts) ^ set(WORK))
assert set(templates) == {"work-check"}, sorted(templates)
template = templates["work-check"]["spec"]
assert "dryRun" not in template, "a dry run keeps every version"
defaults = {a["name"]: a["value"] for a in template["args"]}

tests, wanted = [], {}
for name, rollout in rollouts.items():
    spec = rollout["spec"]
    assert spec["progressDeadlineAbort"] is True, name
    steps = spec["strategy"]["canary"]["steps"]
    assert steps[0] == {"setWeight": 100} and len(steps) == 2, "%s: %s" % (name, steps)
    step = steps[1]["analysis"]
    assert step["templates"] == [{"templateName": "work-check"}], name
    given = {a["name"]: a.get("value") for a in step["args"]}
    assert set(given) == set(defaults), "%s gives %s, the check takes %s" % (name, sorted(given), sorted(defaults))
    assert given["app"] == name, "%s checks the pods of %s" % (name, given["app"])
    assert int(given["readings"]) - 1 <= MOST_MINUTES, name

    # The controller validates with the template's own values, then runs with the Rollout's.
    [raw] = template["metrics"]
    for args in (defaults, {**given, "pod-hash": "new"}):
        m = fill(raw, args)
        assert m["interval"] == "60s" and m["failureLimit"] == -1, m
        # Asked again every 10 s: a restart of the metrics store is not a failure.
        assert m["consecutiveErrorLimit"] * 10 >= 180, m
        assert int(m["count"]) > int(m["consecutiveSuccessLimit"]) == 3, m

    me = 'namespace="schwab-ddowell",pod="%s-%s-abcde"'
    new, old = me % (name, "new"), me % (name, "old")
    other = me % (name + "-else", "new")
    did, up, restarts = WORK[name] % new, "up{%s}" % new, "kube_pod_container_status_restarts_total{%s}" % new
    # case: the series and their values, and whether the reading is good.
    cases = {
        "works": ({did: 5, up: 1, restarts: 0}, True),
        "is up but does nothing": ({did: 0, WORK[name] % old: 9, WORK[name] % other: 9, up: 1, restarts: 0}, False),
        "does only other work": ({OTHER_WORK[name] % new: 5, up: 1, restarts: 0}, False),
        "is up with no work metric": ({up: 1, restarts: 0}, False),
        "restarted": ({did: 5, up: 1, restarts: 1}, False),
        "is down": ({did: 5, up: 0, restarts: 0}, False),
        "has no up metric": ({did: 5, restarts: 0}, False),
        "has no restart count": ({did: 5, up: 1}, False),
        "was seen once": ({did: 5, up: 1, restarts: 0}, False),
        "has no data": ({}, False),
    }
    m = fill(raw, {**given, "pod-hash": "new"})
    for case, (series, good) in cases.items():
        value = series[did] if good else 0  # what the query must answer
        # Each reading is decided: exactly one of the two conditions holds.
        assert passes(m["successCondition"], value) is good, (name, case)
        assert passes(m["failureCondition"], value) is not good, (name, case)
        tests.append(
            {
                "name": "%s %s" % (name, case),
                "interval": "1m",
                # A scrape a minute, or only one at the start of the three readings.
                "input_series": [
                    {"series": s, "values": ("%d" if case == "was seen once" else "%dx5") % v}
                    for s, v in series.items()
                ],
                "promql_expr_test": [
                    {
                        "expr": m["provider"]["prometheus"]["query"],
                        "eval_time": "3m",
                        "exp_samples": [{"labels": "{}", "value": value}],
                    }
                ],
            }
        )

rules = (ROOT / "k8s/platform/observability/templates/alert-rules.yaml").read_text()
[reads] = re.findall(r'alert: VersionDoesNoWork\n.*?kube_pod_created\{pod=~"([^"]+)"', rules, re.S)
assert told, "no workload names the alert"
assert all(re.fullmatch(reads, pod) for pod in told), ("the alert does not read", told, reads)
assert not [pod for pod in others if re.fullmatch(reads, pod)], ("the alert reads one that does not name it", others)

with tempfile.TemporaryDirectory() as work:
    path = pathlib.Path(work, "test.yaml")
    path.write_text(yaml.safe_dump({"rule_files": [], "evaluation_interval": "1m", "tests": tests}, width=1000))
    subprocess.run([PROMTOOL, "test", "rules", str(path)], check=True)
print("PASS: %d readings of %d Rollouts, %d workloads on the alert" % (len(tests), len(rollouts), len(told)))
