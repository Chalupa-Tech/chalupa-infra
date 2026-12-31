#!/usr/bin/env bash
# Unit tests for the option run alert groups: option-runs (market-data phase
# 46) and option-long-runs (phase 59). Renders alert-rules.yaml, takes those
# groups out and runs them against the simulated series in
# option-run-alert-rules.test.yaml and option-run-alert-rules-long.test.yaml;
# then checks what the rules take from the rest of the repo.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/option-run-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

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
want = {"option-runs": ["OptionRunMissingOrShort"],
        "option-long-runs": ["OptionLongRunMissingOrShort", "OptionLongRunLostChains"]}
groups = [g for g in rule["spec"]["groups"] if g["name"] in want]
assert {g["name"]: [r["alert"] for r in g["rules"]] for g in groups} == want
for g in groups:
    for r in g["rules"]:
        assert r.pop("annotations")["summary"], r["alert"]
yaml.safe_dump({"groups": groups}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)

# The rule is for the run that takes the wide set, and 480 is short of it.
values = yaml.safe_load(open(os.path.join(root, "k8s/apps/schwab/go-schwab-feed/values.yaml")))
assert values["feed"]["optionsWideSnapshot"] == "15:45", "the alert watches trigger 1545"
# An older feed exports none of the gauges, so the rule would fire every weekday.
tag = values["image"]["tag"]
assert tuple(int(n) for n in tag.lstrip("v").split(".")) >= (0, 27, 0), "go-schwab-feed " + tag + " is older than v0.27.0"

# It fires on absent series, so a stale metrics pipeline must mute it.
am = yaml.safe_load(open(os.path.join(root, "k8s/platform/observability/templates/alertmanager-config.yaml")))
cfg = yaml.safe_load(am["stringData"]["alertmanager.yaml"])
stale = [i for i in cfg["inhibit_rules"] if "alertname = MetricsPipelineStale" in i["source_matchers"]]
assert [i["source_matchers"][1:] for i in stale] == [["cause = no-current-samples"]], "only that cause may mute"
muted = [m for i in stale for m in i["target_matchers"] if m.startswith("alertname =~ ")]
for name in ("OptionRunMissingOrShort", "OptionLongRunMissingOrShort"):
    assert any(re.search(r"\b%s\b" % name, m) for m in muted), name + " not muted by MetricsPipelineStale"

# The long rules read trigger long, which the chart turns on with its time, and
# the due gauge is v0.33.0's.
assert values["feed"]["optionsLongTime"] == "11:00", "the long rules expect the 11:00 New York run; turning it off also takes its due gauge off the AlertRuleHasNoSeries list"
assert tuple(int(n) for n in tag.lstrip("v").split(".")) >= (0, 33, 0), "go-schwab-feed " + tag + " is older than v0.33.0"
PY

cp "$root/scripts/ci-tests/option-run-alert-rules.test.yaml" "$work/test.yaml"
cp "$root/scripts/ci-tests/option-run-alert-rules-long.test.yaml" "$work/long.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
"$promtool" test rules "$work/long.yaml"
echo "PASS: option run alert rules"
