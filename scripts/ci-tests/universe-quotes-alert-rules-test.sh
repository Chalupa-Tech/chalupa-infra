#!/usr/bin/env bash
# Unit tests for the universe-quotes alert group (market-data phase 60): renders
# alert-rules.yaml, takes that group out and runs it against the simulated
# series in universe-quotes-alert-rules.test.yaml; then checks that the feed's
# chart allows only what the rule can watch.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/universe-quotes-rules.XXXXXX")"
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
import os, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
groups = [g for g in rule["spec"]["groups"] if g["name"] == "universe-quotes"]
assert len(groups) == 1, "universe-quotes group missing"
assert [r["alert"] for r in groups[0]["rules"]] == ["UniverseQuotesStopped", "UniverseQuotePassMissed"]
for r in groups[0]["rules"]:
    assert r.pop("annotations")["summary"], r["alert"]
yaml.safe_dump({"groups": groups}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

# Passes further apart than the rule allows for do not render, nor any without
# the login the feed reads its list of stocks with.
feed="$root/k8s/apps/schwab/go-schwab-feed"
helm template feed "$feed" --set feed.universeQuotesInterval=5m >"$work/feed.yaml"
grep -A1 'name: UNIVERSE_QUOTES_INTERVAL' "$work/feed.yaml" | grep '"5m"' >/dev/null || fail "the interval is not set"
for bad in feed.universeQuotesInterval=30m feed.universeQuotesInterval=5m,prices.enabled=false; do
  if out="$(helm template feed "$feed" --set "$bad" 2>&1)"; then fail "rendered with $bad"; fi
  grep -q 'feed.universeQuotesInterval' <<<"$out" || fail "$bad refused for another reason: $out"
done

cp "$root/scripts/ci-tests/universe-quotes-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: universe-quotes alert rules"
