#!/usr/bin/env bash
# Unit tests for MarketDatabaseNoReplica and MarketDatabaseReplicaLagging
# (platform phase 144): renders alert-rules.yaml, takes the two rules out and
# runs them against the simulated series in market-database-alert.test.yaml.
# Also: the lag alert must sit above the replay delay the database allows.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/market-db-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"
helm template timescaledb "$root/k8s/apps/schwab/timescaledb" >"$work/db.yaml"

WORK="$work" python3 -I - <<'PY' || fail "extracting the rules"
import os, re, yaml
work = os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
names = ("MarketDatabaseNoReplica", "MarketDatabaseReplicaLagging")
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
assert sorted(r["alert"] for r in rules) == sorted(names), [r["alert"] for r in rules]
for r in rules:
    assert r.pop("annotations")["summary"]
lag = [r["expr"] for r in rules if r["alert"] == "MarketDatabaseReplicaLagging"][0]
threshold = int(re.search(r"> (\d+)$", lag.strip())[1])
cl = [d for d in yaml.safe_load_all(open(os.path.join(work, "db.yaml"))) if d and d["kind"] == "Cluster"][0]
params = cl["spec"]["postgresql"]["parameters"]
for p in ("max_standby_streaming_delay", "max_standby_archive_delay"):
    delay = int(re.fullmatch(r"(\d+)s", params[p])[1])
    assert threshold > delay, (p, delay, "is not under the lag alert's threshold", threshold)
assert cl["spec"]["instances"] >= 2, "the alert expects a replica and the chart runs none"
yaml.safe_dump({"groups": [{"name": "market-database", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/market-database-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: MarketDatabaseNoReplica, MarketDatabaseReplicaLagging"
