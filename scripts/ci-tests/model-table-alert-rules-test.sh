#!/usr/bin/env bash
# Unit tests for the model-tables alert group (data-estate phase 3n): renders
# alert-rules.yaml, takes that group out and runs it against the simulated
# series in model-table-alert-rules.test.yaml; then checks that the CronJobs
# the rules name are the ones the charts render, and that the rules built on
# absent series are muted when the metrics pipeline is down.
#
# What promtool cannot show: the cluster evaluates these rules on
# VictoriaMetrics, whose increase() counts a new series' first sample when it
# is small and ignores it when it is large (61,009 price rows on 2026-12-17),
# where Prometheus always ignores it. The rules do not rest on either: a first
# appearance has its own clause, which the tests below cover. Each rule was
# also run on the cluster's VictoriaMetrics over nine days when it was written.
#
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/model-table-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

# Only this template: the whole chart needs its subcharts downloaded.
mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"
helm template rig "$root/k8s/apps/ranking-rig" >"$work/rig.yaml"
helm template feed "$root/k8s/apps/schwab/go-schwab-feed" >"$work/feed.yaml"

ROOT="$root" WORK="$work" python3 -I - <<'PY' || fail "the rendered charts"
import os, re, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
groups = [g for g in rule["spec"]["groups"] if g["name"] == "model-tables"]
assert len(groups) == 1, "model-tables group missing"
rules = groups[0]["rules"]
names = [r["alert"] for r in rules]
assert names == ["ListingRunFailed", "ListingRowsSkipped", "ListingDayMissing", "PriceFetchFailed", "PriceRowsSkipped",
                 "PriceLoadFailed", "PriceLoadMissed", "RawDailyPricesMissed", "FinraDateIncomplete", "FinraRowsSkipped",
                 "ForwardLogCheckFailed", "ForwardLogCheckMissed"], names

# A fixture must exist for every rule, firing and quiet.
tests = yaml.safe_load(open(os.path.join(root, "scripts/ci-tests/model-table-alert-rules.test.yaml")))["tests"]
for n in names:
    cases = [c for t in tests for c in t["alert_rule_test"] if c["alertname"] == n]
    assert any(c["exp_alerts"] for c in cases), n + ": no test where it fires"
    assert any(not c["exp_alerts"] for c in cases), n + ": no test where it is quiet"

for r in rules:
    assert r.pop("annotations")["summary"], r["alert"]
    # A bare increase() misses a counter's first appearance: every counter is
    # read through modelTables.counted, which has all three clauses.
    for s in re.findall(r"increase\((.+?)\[30m\]\)", r["expr"]):
        assert s + "[10m] offset 30m" in r["expr"] and "process_start_time_seconds" in r["expr"], r["alert"]
    assert len(re.findall(r"_total\b", r["expr"])) == 4 * len(re.findall(r"increase\(", r["expr"])), r["alert"] + ": a counter read outside modelTables.counted"

# The CronJobs the rules name are the ones the charts render.
def cronjobs(f):
    return {d["metadata"]["name"]: d["spec"] for d in yaml.safe_load_all(open(os.path.join(work, f))) if d and d["kind"] == "CronJob"}
feed, rig = cronjobs("feed.yaml"), cronjobs("rig.yaml")
assert "go-schwab-feed-prices" in feed, sorted(feed)
assert feed["go-schwab-feed-prices"]["schedule"] == "0 6 * * 6", "PriceLoadMissed allows for a weekly run"
raw = feed["go-schwab-feed-raw-daily"]
assert (raw["schedule"], raw["timeZone"]) == ("5 0,6 * * 2-6", "America/New_York"), "RawDailyPricesMissed rests on these slots"
assert not raw.get("suspend"), "go-schwab-feed-raw-daily is suspended"
check = rig["rig-verify-log"]
assert not check.get("suspend"), "rig-verify-log is suspended"
pod = check["jobTemplate"]["spec"]["template"]["spec"]
assert pod["containers"][0]["args"] == ["verify-log"], pod["containers"][0].get("args")
assert not [v for v in pod["volumes"] if "persistentVolumeClaim" in v], "the check must not wait for the rig's volume"
assert "PGPASSWORD" not in {e["name"] for e in pod["containers"][0]["env"]}, "the check needs one login, not the reader's too"
assert {m["name"] for m in pod["containers"][0]["volumeMounts"]} == {v["name"] for v in pod["volumes"]}

# ListingDayMissing rests on the poll's hour.
values = yaml.safe_load(open(os.path.join(root, "k8s/apps/schwab/go-event-feed/values.yaml")))
assert values["listings"]["at"] == "21:00", "ListingDayMissing asks at 10 PM for a 9 PM poll"

am = yaml.safe_load(open(os.path.join(root, "k8s/platform/observability/templates/alertmanager-config.yaml")))
cfg = yaml.safe_load(am["stringData"]["alertmanager.yaml"])
muted = [m for i in cfg["inhibit_rules"] if "alertname = MetricsPipelineStale" in i["source_matchers"] for m in i["target_matchers"]]
for r in rules:
    if "absent(" in r["expr"] or "vector(0)" in r["expr"]:
        assert any(re.search(r"\b" + r["alert"] + r"\b", m) for m in muted), r["alert"] + " is not muted by MetricsPipelineStale"
yaml.safe_dump({"groups": groups}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/model-table-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: model-tables alert rules"
