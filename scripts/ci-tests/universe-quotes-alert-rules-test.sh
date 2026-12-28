#!/usr/bin/env bash
# Unit tests for the universe-quotes alert group (market-data phase 60): renders
# alert-rules.yaml, takes that group out and runs it against the simulated
# series in universe-quotes-alert-rules.test.yaml; then checks what the rule
# takes from the rest of the repo.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/universe-quotes-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

# Only this template: the whole chart needs its subcharts downloaded.
mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

ROOT="$root" WORK="$work" python3 -I - <<'PY' || fail "the rendered rules"
import os, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
groups = [g for g in rule["spec"]["groups"] if g["name"] == "universe-quotes"]
assert len(groups) == 1, "universe-quotes group missing"
assert [r["alert"] for r in groups[0]["rules"]] == ["UniverseQuotesStopped", "UniverseQuotePassMissed"]
for r in groups[0]["rules"]:
    assert r.pop("annotations")["summary"], r["alert"]
yaml.safe_dump({"groups": groups}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)

# Passes further apart would be "two lost in a row" after one.
values = yaml.safe_load(open(os.path.join(root, "k8s/apps/schwab/go-schwab-feed/values.yaml")))
interval = values["feed"]["universeQuotesInterval"]
assert interval in ("", "1m", "2m", "3m", "4m", "5m"), "UniverseQuotesStopped does not allow for passes %s apart" % interval
PY

cp "$root/scripts/ci-tests/universe-quotes-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: universe-quotes alert rules"
