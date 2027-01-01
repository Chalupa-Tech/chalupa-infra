#!/usr/bin/env bash
# Unit tests for the paper-trader-reconcile alert group:
# renders alert-rules.yaml, takes that group out and runs it against the
# simulated series in paper-reconcile-alert-rules.test.yaml.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/paper-reconcile-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

# Only this template: the whole chart needs its subcharts downloaded.
mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

# Annotations are dropped so that the tests state labels only; the render
# above already proves the annotation templating survives Helm.
WORK="$work" python3 -I - <<'PY' || fail "extracting the rule group"
import os, re, yaml
work = os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
groups = [g for g in rule["spec"]["groups"] if g["name"] == "paper-trader-reconcile"]
assert len(groups) == 1, "paper-trader-reconcile group missing"
names = [r["alert"] for r in groups[0]["rules"]]
assert names == ["PaperTraderReconcileDivergence", "PaperTraderReconcileStale", "PaperTraderFillsHeld"], names
for r in groups[0]["rules"]:
    assert r.pop("annotations")["summary"], r["alert"]
yaml.safe_dump({"groups": groups}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

# The Alertmanager route for these alerts: its own group per book and
# kind, a short wait, and critical to discord-critical ahead of the
# generic severity routes. CI has no amtool, so the routing tree is
# walked here with Alertmanager's first-match rule. A route that sends a copy
# and goes on (`continue`: the morning list) is passed over.
ROOT="$root" python3 -I - <<'PY' || fail "alertmanager route for the paper-trader alerts"
import os, re, yaml
doc = yaml.safe_load(open(os.path.join(os.environ["ROOT"], "k8s/platform/observability/templates/alertmanager-config.yaml")))
cfg = yaml.safe_load(doc["stringData"]["alertmanager.yaml"])

def matches(route, labels):
    for m in route.get("matchers", []):
        name, op, value = re.match(r'\s*(\w+)\s*(=~|!~|!=|=)\s*"?(.*?)"?\s*$', m).groups()
        got = labels.get(name, "")
        if op == "=" and got != value: return False
        if op == "!=" and got == value: return False
        if op == "=~" and not re.fullmatch(value, got): return False
        if op == "!~" and re.fullmatch(value, got): return False
    return True

def route(node, labels, inherited):
    settings = {**inherited, **{k: node[k] for k in ("receiver", "group_by", "group_wait", "group_interval") if k in node}}
    for child in node.get("routes", []):
        if matches(child, labels) and not child.get("continue"):
            return route(child, labels, settings)
    return settings

for alert, severity, receiver in [
    ("PaperTraderReconcileDivergence", "critical", "discord-critical"),
    ("PaperTraderReconcileStale", "critical", "discord-critical"),
    ("PaperTraderFillsHeld", "warning", "discord-warning"),
]:
    got = route(cfg["route"], {"alertname": alert, "severity": severity}, {})
    assert got["receiver"] == receiver, (alert, got)
    assert {"book_id", "kind"} <= set(got["group_by"]), (alert, got)
    assert got["group_wait"] == "30s" and got["group_interval"] == "1m", (alert, got)
PY

cp "$root/scripts/ci-tests/paper-reconcile-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: paper-trader-reconcile alert rules"
