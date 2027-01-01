#!/usr/bin/env bash
# Unit tests for the MarketDatabase* alerts (platform phase 144): renders
# alert-rules.yaml, takes the rules out and runs them against the simulated series in market-database-alert.test.yaml.
# Also: the lag alert must sit above the replay delay the database allows and
# below the WAL it keeps for an absent replica.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/market-db-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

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
names = ("MarketDatabaseNoReplica", "MarketDatabaseReplicaLagging", "MarketDatabaseWritesStalled", "MarketDatabaseReplicaSlotLost", "MarketDatabaseNoPrimary")
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
assert sorted(r["alert"] for r in rules) == sorted(names), [r["alert"] for r in rules]
for r in rules:
    assert r.pop("annotations")["summary"]
lag = [r["expr"] for r in rules if r["alert"] == "MarketDatabaseReplicaLagging"][0]
threshold = int(re.search(r"> (\d+)$", lag, re.M)[1])
behind = float(re.search(r"> (\d+e\d+)$", lag, re.M)[1])
cl = [d for d in yaml.safe_load_all(open(os.path.join(work, "db.yaml"))) if d and d["kind"] == "Cluster"][0]
params = cl["spec"]["postgresql"]["parameters"]
for p in ("max_standby_streaming_delay", "max_standby_archive_delay"):
    delay = int(re.fullmatch(r"(\d+)s", params[p])[1])
    assert threshold > delay, (p, delay, "is not under the lag alert's threshold", threshold)
kept = int(re.fullmatch(r"(\d+)GB", params["max_slot_wal_keep_size"])[1]) * 2**30
assert behind < kept, ("the byte threshold", behind, "is not under the WAL kept for a replica", kept)
# The chart's own metrics that the alerts read exist, and only the primary
# exports them: the replica's 0 would hide that the primary's are gone.
docs = [d for d in yaml.safe_load_all(open(os.path.join(work, "db.yaml"))) if d]
refs = cl["spec"]["monitoring"]["customQueriesConfigMap"]
assert refs[0] == {"name": "cnpg-default-monitoring", "key": "queries"}, ("the operator puts its default queries first when the chart does not name them, and Argo CD then never shows the Cluster as synced", refs)
ref = [r for r in refs if r["name"] == "timescaledb-metrics"][0]
cm = [d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == ref["name"]][0]
queries = yaml.safe_load(cm["data"][ref["key"]])
own = {"cnpg_%s_%s" % (q, k) for q, v in queries.items() for m in v["metrics"] for k in m}
for metric, alert in (("cnpg_sync_commit_wait_oldest_seconds", "MarketDatabaseWritesStalled"),
                      ("cnpg_replica_slot_lost", "MarketDatabaseReplicaSlotLost")):
    assert metric in own and metric + "{" in [r["expr"] for r in rules if r["alert"] == alert][0], (metric, own)
for name, query in queries.items():
    assert query.get("primary") is True, (name, "must run on the primary only")
assert cl["spec"]["instances"] >= 2, "the alert expects a replica and the chart runs none"
yaml.safe_dump({"groups": [{"name": "market-database", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/market-database-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: MarketDatabaseNoReplica, MarketDatabaseWritesStalled, MarketDatabaseReplicaLagging, MarketDatabaseReplicaSlotLost, MarketDatabaseNoPrimary"
