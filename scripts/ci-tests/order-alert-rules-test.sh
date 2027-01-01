#!/usr/bin/env bash
# Unit tests for the live-orders alert group (notifications phase 5): renders
# alert-rules.yaml, takes that group out and runs it against the simulated
# series in order-alert-rules.test.yaml; then checks what the rule takes
# from the rest of the repo.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/order-rules.XXXXXX")"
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

ROOT="$root" WORK="$work" python3 -I - <<'PY' || fail "the rendered rules"
import os, re, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
groups = [g for g in rule["spec"]["groups"] if g["name"] == "live-orders"]
assert len(groups) == 1, "live-orders group missing"
names = [r["alert"] for r in groups[0]["rules"]]
assert names == ["OrdersNotPolled", "OrdersNotTold", "OrderMessageUnsent"], names
for r in groups[0]["rules"]:
    assert r.pop("annotations")["summary"], r["alert"]
yaml.safe_dump({"groups": groups}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)

# An older go-notify exports neither gauge, so OrdersNotTold would fire for good.
values = yaml.safe_load(open(os.path.join(root, "k8s/apps/schwab/go-notify/values.yaml")))
tag = values["image"]["tag"]
assert tuple(int(n) for n in tag.lstrip("v").split(".")) >= (0, 17, 0), "go-notify " + tag + " is older than v0.17.0"

# Two of them fire on absent series, so a stale metrics pipeline must mute them.
am = yaml.safe_load(open(os.path.join(root, "k8s/platform/observability/templates/alertmanager-config.yaml")))
cfg = yaml.safe_load(am["stringData"]["alertmanager.yaml"])
muted = [m for i in cfg["inhibit_rules"] if "alertname = MetricsPipelineStale" in i["source_matchers"]
         for m in i["target_matchers"] if m.startswith("alertname =~ ")]
for name in names[:2]:
    assert any(re.search(r"\b" + name + r"\b", m) for m in muted), name + " is not muted by MetricsPipelineStale"
PY

cp "$root/scripts/ci-tests/order-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: live-orders alert rules"
