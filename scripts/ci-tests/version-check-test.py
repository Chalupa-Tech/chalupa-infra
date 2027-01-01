#!/usr/bin/env python3
"""The check a new version of a Rollout must pass (platform phase 118).

Renders the charts, fills in the shared AnalysisTemplate the way the Argo
Rollouts controller does, and checks:
  1. every Rollout under k8s/apps/schwab runs it as a step, with its own work,
     and at most 15 minutes for it;
  2. the controller would accept it: in v1.9.0 a step's metric needs a count of
     at least failureLimit + consecutiveSuccessLimit, or the Rollout is
     InvalidSpec and deploys nothing;
  3. each query, run by promtool on made-up series, passes a version that works
     and fails one that is up but does nothing or only other work (a retry, another
     kind of message), one that restarted, one whose predecessor alone did the
     work, and one with no data at all.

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
CHARTS = ROOT / "k8s/apps/schwab"
PROMTOOL = os.environ.get("PROMTOOL", "promtool")
MOST_MINUTES = 15
# The series each Rollout's work is read from: labels as the service sets them.
# Beside it, what the same metric says of a pod that did not do that work.
WORK = {
    "go-schwab-feed": 'schwab_feed_nats_publishes_total{%s,type="quote",registration="r"}',
    "go-schwab-auth": 'schwab_auth_token_expiry_timestamp_seconds{%s,token_type="refresh",registration="r"}',
    "go-notify-subscriber": 'natsconn_messages_settled_total{%s,consumer="go-notify-orders",outcome="written"}',
}

OTHER_WORK = {
    "go-schwab-feed": 'schwab_feed_nats_publishes_total{%s,type="orders",registration="r"}',
    "go-schwab-auth": 'schwab_auth_token_expiry_timestamp_seconds{%s,token_type="access",registration="r"}',
    "go-notify-subscriber": 'natsconn_messages_settled_total{%s,consumer="go-notify-orders",outcome="retry"}',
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


rollouts, templates = {}, {}
for chart in sorted(p.parent for p in CHARTS.glob("*/Chart.yaml")):
    for d in render(chart):
        if d["kind"] == "Rollout":
            rollouts[d["metadata"]["name"]] = d
        if d["kind"] == "AnalysisTemplate":
            templates[d["metadata"]["name"]] = d
assert set(rollouts) == set(WORK), "give each Rollout a working series in WORK: %s" % sorted(set(rollouts) ^ set(WORK))
assert set(templates) == {"work-check"}, sorted(templates)
template = templates["work-check"]["spec"]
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
    assert 1 <= int(given["work-minutes"]) <= MOST_MINUTES, name

    # The controller validates with the template's own values, then runs with the Rollout's.
    for args in (defaults, {**given, "pod-hash": "new"}):
        for raw in template["metrics"]:
            m = fill(raw, args)
            fails, good = int(m["failureLimit"]), int(m["consecutiveSuccessLimit"])
            assert m["interval"] == "60s" and fails >= 0 and good >= 1, m["name"]
            assert int(m["count"]) >= (fails + 1) * good + 1, "%s: count would end it undecided" % m["name"]

    me = 'namespace="schwab-ddowell",pod="%s-%s-abcde"'
    new, old = me % (name, "new"), me % (name, "old")
    other = me % (name + "-else", "new")
    alive = ['up{%s}' % new, 'kube_pod_container_status_restarts_total{%s}' % new]
    # case: the series and their values, and the metrics that must fail.
    cases = {
        "works": ({WORK[name] % new: 5, alive[0]: 1, alive[1]: 0}, set()),
        "is up but does nothing": ({WORK[name] % new: 0, WORK[name] % old: 9, WORK[name] % other: 9, alive[0]: 1, alive[1]: 0}, {"does-its-work"}),
        "does only other work": ({OTHER_WORK[name] % new: 5, alive[0]: 1, alive[1]: 0}, {"does-its-work"}),
        "is up with no work metric": ({alive[0]: 1, alive[1]: 0}, {"does-its-work"}),
        "restarted": ({WORK[name] % new: 5, alive[0]: 1, alive[1]: 1}, {"does-its-work", "does-not-restart"}),
        "is down": ({WORK[name] % new: 5, alive[0]: 0, alive[1]: 0}, {"stays-up"}),
        "has no data": ({}, {"does-its-work", "stays-up", "does-not-restart"}),
    }
    for case, (series, failing) in cases.items():
        for raw in template["metrics"]:
            m = fill(raw, {**given, "pod-hash": "new"})
            must_pass = m["name"] not in failing
            # Each reading is decided: exactly one of the two conditions holds.
            value = {  # what the query must answer, worked out from the case
                "does-its-work": series.get(WORK[name] % new, 0) if series.get(alive[1]) == 0 else 0,
                "stays-up": series.get(alive[0], 0),
                "does-not-restart": series.get(alive[1], -1),
            }[m["name"]]
            assert passes(m["successCondition"], value) is must_pass, (name, case, m["name"])
            assert passes(m["failureCondition"], value) is not must_pass, (name, case, m["name"])
            tests.append({
                "name": "%s %s: %s" % (name, case, m["name"]),
                "interval": "1m",
                "input_series": [{"series": s, "values": "%dx5" % v} for s, v in series.items()],
                "promql_expr_test": [{"expr": m["provider"]["prometheus"]["query"], "eval_time": "3m",
                                      "exp_samples": [{"labels": "{}", "value": value}]}],
            })

with tempfile.TemporaryDirectory() as work:
    path = pathlib.Path(work, "test.yaml")
    path.write_text(yaml.safe_dump({"rule_files": [], "evaluation_interval": "1m", "tests": tests}, width=1000))
    subprocess.run([PROMTOOL, "test", "rules", str(path)], check=True)
print("PASS: %d readings of %d Rollouts" % (len(tests), len(rollouts)))
