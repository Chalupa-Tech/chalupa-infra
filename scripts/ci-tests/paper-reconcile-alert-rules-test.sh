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
fail() { echo "FAIL: $*" >&2; exit 1; }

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

cp "$root/scripts/ci-tests/paper-reconcile-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: paper-trader-reconcile alert rules"
