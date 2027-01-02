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
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

# Only this template: the whole chart needs its subcharts downloaded.
mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"
helm template rig "$root/k8s/apps/ranking-rig" >"$work/rig.yaml"
# suspended FILE CRONJOB: prints the named CronJob's spec.suspend, or "absent".
suspended() {
  python3 -I -c 'import sys, yaml
d = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d["kind"] == "CronJob" and d["metadata"]["name"] == sys.argv[2]]
print(d[0]["spec"].get("suspend") if d else "absent")' "$1" "$2"
}
helm template feed "$root/k8s/apps/schwab/go-schwab-feed" >"$work/feed.yaml"
# The long-dated option run, on by default, is refused on a feed before v0.33.0,
# a prerelease of it included, so the older feeds below are rendered with it off.
for tag in v0.32.0 v0.33.0-rc.1; do
  if helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag="$tag" >/dev/null 2>"$work/refused.txt"; then
    fail "the long option run renders on feed $tag, which may not know OPTIONS_LONG_TIME"
  fi
  grep -q "feed.optionsLongTime needs go-schwab-feed v0.33.0" "$work/refused.txt" || fail "feed $tag refused for another reason: $(cat "$work/refused.txt")"
done
long_off=(--set feed.optionsLongTime=)
for env in OPTIONS_LONG_TIME OPTIONS_LONG_WATCHLIST; do
  grep -q "name: $env\$" "$work/feed.yaml" || fail "the feed's pod does not get $env"
done
helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag=v0.25.0 --set prices.monthEnd.suspend=true "${long_off[@]}" >"$work/feed-old.yaml"
if grep -q OPTIONS_LONG_ "$work/feed-old.yaml"; then fail "OPTIONS_LONG_* rendered with the long run off"; fi
# The month-end load, on by default, is refused on a feed before v0.26.0, and
# a suspended one is not rendered beside it.
for tag in v0.25.0 v0.25.1; do
  if helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag="$tag" "${long_off[@]}" >/dev/null 2>"$work/refused.txt"; then
    fail "the month-end load renders on feed $tag, which does not know PRICES_MONTH_END"
  fi
  grep -q "image.tag $tag does not know PRICES_MONTH_END" "$work/refused.txt" || fail "feed $tag refused for another reason: $(cat "$work/refused.txt")"
  helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag="$tag" --set prices.monthEnd.suspend=true "${long_off[@]}" >"$work/feed-off.yaml"
  [ "$(suspended "$work/feed-off.yaml" go-schwab-feed-prices-month-end)" = absent ] || fail "a suspended month-end CronJob beside feed $tag"
done
# From v0.26.0 the switch is obeyed both ways.
for tag in v0.26.0 v0.29.0; do
  for want in True False; do
    flag=$([ "$want" = True ] && echo true || echo false)
    helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag="$tag" --set prices.monthEnd.suspend="$flag" "${long_off[@]}" >"$work/feed-switch.yaml"
    [ "$(suspended "$work/feed-switch.yaml" go-schwab-feed-prices-month-end)" = "$want" ] || fail "feed $tag: month-end suspend is not $want"
  done
done
helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag=v0.26.0 "${long_off[@]}" >"$work/feed-new.yaml"
helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag=v0.29.0 "${long_off[@]}" >"$work/feed-29.yaml"
helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set image.tag=v0.30.0 "${long_off[@]}" >"$work/feed-30.yaml"
# A switch that is no boolean is refused: the string "false" would render the CronJob.
for switch in enabled suspend; do
  if helm template feed "$root/k8s/apps/schwab/go-schwab-feed" --set-string instruments."$switch"=false >/dev/null 2>"$work/refused.txt"; then
    fail "instruments.$switch as a string renders"
  fi
  grep -q "instruments.$switch must be true or false" "$work/refused.txt" || fail "instruments.$switch refused for another reason: $(cat "$work/refused.txt")"
done
helm template db "$root/k8s/apps/schwab/timescaledb" >"$work/db.yaml"
# Reads go to the replica only from v0.27.0, which waits for it and writes to the primary. An earlier rig writes
# where PGHOST says, so it renders with both names on the primary and not otherwise.
primary=timescaledb.schwab-ddowell.svc.cluster.local
if helm template rig "$root/k8s/apps/ranking-rig" --set image.tag=v0.26.0 >/dev/null 2>"$work/refused.txt"; then
  fail "rig v0.26.0 renders with its reads on the replica"
fi
grep -q "rig v0.26.0 writes where PGHOST says and waits for no replica" "$work/refused.txt" || fail "rig v0.26.0 refused for another reason: $(cat "$work/refused.txt")"
helm template rig "$root/k8s/apps/ranking-rig" --set image.tag=v0.26.0 --set database.host="$primary" >/dev/null || fail "rig v0.26.0 refused with its reads on the primary"
for wrong in "" timescaledb-ro.schwab-ddowell.svc.cluster.local timescaledb-r.schwab-ddowell.svc.cluster.local; do
  if helm template rig "$root/k8s/apps/ranking-rig" --set database.writeHost="$wrong" >/dev/null 2>"$work/refused.txt"; then
    fail "the rig renders with database.writeHost '$wrong'"
  fi
  grep -q "database.writeHost is the primary's service" "$work/refused.txt" || fail "writeHost '$wrong' refused for another reason: $(cat "$work/refused.txt")"
done
helm template rig "$root/k8s/apps/ranking-rig" --set database.writeHost=timescaledb-rw.schwab-ddowell.svc.cluster.local >/dev/null || fail "the -rw service refused as writeHost"
# rig-monthly keeps both names on the primary, so its own version is asked nothing about the replica.
# The same holds for the rehearsal of its plan, which is there only with a plan: both charts are read, whatever values.yaml has, and the one without on the version a revert of the first plan brings back.
helm template rig "$root/k8s/apps/ranking-rig" --set image.tag=v0.27.0 --set monthly.version=v0.26.0 --set monthly.plan= --set monthly.digest= >"$work/rig-replica.yaml"
helm template rig "$root/k8s/apps/ranking-rig" --set image.tag=v0.27.0 --set monthly.version=v0.29.0 --set monthly.plan="$(printf 'cd%.0s' {1..32})" --set monthly.digest="sha256:$(printf 'ab%.0s' {1..32})" >"$work/rig-replica-plan.yaml"
for case in "rig-replica.yaml rig-monthly" "rig-replica-plan.yaml rig-monthly rig-rehearse-cdcdcdcdcdcd"; do
  read -r file onprimary <<<"$case"
  ONPRIMARY="$onprimary" python3 -I - "$work/$file" <<'PY' || fail "which server each rig job names, $file"
import os, sys, yaml
primary = "timescaledb.schwab-ddowell.svc.cluster.local"
replica = "timescaledb-ro.schwab-ddowell.svc.cluster.local"
seen = {}
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and doc["kind"] == "CronJob":
        for c in doc["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"]:
            env = {e["name"]: e.get("value") for e in c.get("env", [])}
            if "PGHOST" in env:
                seen[doc["metadata"]["name"]] = (env["PGHOST"], env["RIG_WRITE_PGHOST"])
for name in os.environ["ONPRIMARY"].split():
    assert seen.pop(name) == (primary, primary), name
assert seen and set(seen.values()) == {(replica, primary)}, seen
PY
done
# The weekly price check is left out beside a rig that does not know the command.
helm template rig "$root/k8s/apps/ranking-rig" --set image.tag=v0.19.1 --set database.host="$primary" >"$work/rig-19.yaml"
[ "$(suspended "$work/rig-19.yaml" rig-verify-prices)" = absent ] || fail "rig v0.19.1 does not know verify-prices and has its CronJob"
helm template rig "$root/k8s/apps/ranking-rig" --set image.tag=v0.20.0 --set database.host="$primary" >"$work/rig-20.yaml"
# The monthly ranking is refused before v0.26.0, which has February 2027's models, suspended or not: on its own version, not image.tag.
for tag in v0.25.9 v0.9.1; do
  if helm template rig "$root/k8s/apps/ranking-rig" --set monthly.version="$tag" >/dev/null 2>"$work/refused.txt"; then
    fail "rig-monthly renders on rig $tag"
  fi
  grep -q "monthly.version $tag has no list of models for February 2027" "$work/refused.txt" || fail "rig $tag refused for another reason: $(cat "$work/refused.txt")"
done
# A month is recorded by itself only by an approved plan, on the image that plan names (data-estate phase 30).
plan="$(printf 'cd%.0s' {1..32})"
digest="sha256:$(printf 'ab%.0s' {1..32})"
none=(--set monthly.plan= --set monthly.digest=)
planned=(--set monthly.plan="$plan" --set monthly.digest="$digest")
for tag in v0.26.0 v0.26.1 v1.0.0; do
  helm template rig "$root/k8s/apps/ranking-rig" "${none[@]}" --set monthly.enabled=false --set monthly.version="$tag" >"$work/rig-off.yaml" || fail "rig $tag refused without a plan"
  [ "$(suspended "$work/rig-off.yaml" rig-monthly)" = True ] || fail "rig-monthly runs on rig $tag with monthly.enabled=false"
  [ "$(suspended "$work/rig-off.yaml" "rig-rehearse-${plan:0:12}")" = absent ] || fail "a rehearsal of no plan on rig $tag"
done
# refuse TEXT SETTING...: the chart does not render with these, for this reason.
refuse() {
  local text="$1"
  shift
  if helm template rig "$root/k8s/apps/ranking-rig" "$@" >/dev/null 2>"$work/refused.txt"; then fail "rendered with $*"; fi
  grep -qF "$text" "$work/refused.txt" || fail "$* refused for another reason: $(cat "$work/refused.txt")"
}
refuse "monthly.enabled needs monthly.plan" "${none[@]}" --set monthly.enabled=true --set monthly.version=v1.0.0
refuse "are set together" --set monthly.version=v1.0.0 --set monthly.plan="$plan" --set monthly.digest=
refuse "are set together" --set monthly.version=v1.0.0 --set monthly.plan= --set monthly.digest="$digest"
refuse "are set together" --set monthly.version=v1.0.0 --set monthly.plan="${plan:1}" --set monthly.digest="$digest"
refuse "are set together" --set monthly.version=v1.0.0 --set monthly.plan="$plan" --set monthly.digest="${digest#sha256:}"
refuse "needs rig v0.29.0 or later" --set monthly.version=v0.28.9 "${planned[@]}"
for tag in v0.29.0 v1.0.0; do
  for on in true false; do
    helm template rig "$root/k8s/apps/ranking-rig" "${planned[@]}" --set monthly.enabled=$on --set monthly.version="$tag" >"$work/rig-plan-$on.yaml" || fail "a plan refused on rig $tag"
    [ "$(suspended "$work/rig-plan-$on.yaml" "rig-rehearse-${plan:0:12}")" = None ] || fail "the rehearsal is suspended on rig $tag"
  done
  [ "$(suspended "$work/rig-plan-true.yaml" rig-monthly)" = False ] || fail "rig-monthly suspended on rig $tag"
  [ "$(suspended "$work/rig-plan-false.yaml" rig-monthly)" = True ] || fail "rig-monthly runs on rig $tag with monthly.enabled=false"
done
[ "$(suspended "$work/rig.yaml" rig-monthly)" = True ] || fail "rig-monthly is not suspended by default"

ROOT="$root" WORK="$work" PLAN="$plan" DIGEST="$digest" python3 -I - <<'PY' || fail "the rendered charts"
import os, re, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
groups = [g for g in rule["spec"]["groups"] if g["name"] == "model-tables"]
assert len(groups) == 1, "model-tables group missing"
rules = groups[0]["rules"]
names = [r["alert"] for r in rules]
assert names == ["ListingRunFailed", "ListingRowsSkipped", "ListingDayMissing", "AssetTypesStale", "PriceFetchFailed", "PriceRowsSkipped",
                 "PriceGapsOpened", "PriceGapsStillOpen",
                 "PriceLoadFailed", "PriceLoadMissed", "RawDailyPricesMissed", "InstrumentSnapshotMissed",
                 "FinraDateIncomplete", "FinraRowsSkipped",
                 "ForwardLogCheckFailed", "ForwardLogCheckMissed",
                 "PriceFingerprintCheckFailed", "PriceFingerprintCheckMissed",
                 "MonthlyRankingNotRecorded", "MonthlyRankingCheckMissing",
                 "MonthlyPlanNotRehearsed", "MonthlyPlanNotReady", "MonthlyPlanInUse",
                 "PicksNotChecked", "PicksDifferFromSecondSource", "SecurityIdsNotRead",
                 "EarningsForecastsStopped"], names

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
assert "go-schwab-feed-instruments" in cronjobs("feed-29.yaml"), "a feed rolled back below v0.30.0 loses the CronJob, and InstrumentSnapshotMissed with it"
inst = cronjobs("feed-30.yaml")["go-schwab-feed-instruments"]
assert (inst["schedule"], inst["timeZone"]) == ("45 18,20 * * 1-5", "America/New_York"), "InstrumentSnapshotMissed rests on these slots"
assert inst["suspend"] is False, "go-schwab-feed-instruments is suspended"
assert inst["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["command"] == ["./main", "instruments"]
env = {e["name"]: e.get("value") for e in inst["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
watchlist = yaml.safe_load(open(os.path.join(root, "k8s/apps/schwab/go-schwab-feed/values.yaml")))["feed"]["watchlist"]
assert "SPY" in watchlist and env["WATCHLIST"] == watchlist, "the watchlist's funds are not in the universe: without it they are never recorded"
# The second run, as late as it may start, is over before the alert's 02:45 UTC.
assert inst["startingDeadlineSeconds"] + inst["jobTemplate"]["spec"]["activeDeadlineSeconds"] <= 55 * 60
check = rig["rig-verify-log"]
assert not check.get("suspend"), "rig-verify-log is suspended"
pod = check["jobTemplate"]["spec"]["template"]["spec"]
assert pod["containers"][0]["args"] == ["verify-log"], pod["containers"][0].get("args")
assert not [v for v in pod["volumes"] if "persistentVolumeClaim" in v], "the check must not wait for the rig's volume"
assert "PGPASSWORD" not in {e["name"] for e in pod["containers"][0]["env"]}, "the check needs one login, not the reader's too"
assert {m["name"] for m in pod["containers"][0]["volumeMounts"]} == {v["name"] for v in pod["volumes"]}
check = cronjobs("rig-20.yaml")["rig-verify-prices"]
assert not check.get("suspend"), "rig-verify-prices is suspended"
assert (check["schedule"], check["timeZone"]) == ("0 14 * * 0", "America/New_York"), "PriceFingerprintCheckMissed allows for a weekly run"
pod = check["jobTemplate"]["spec"]["template"]["spec"]
assert pod["containers"][0]["args"] == ["verify-prices"], pod["containers"][0].get("args")
assert not [v for v in pod["volumes"] if "persistentVolumeClaim" in v], "the check must not wait for the rig's volume"
env = {e["name"] for e in pod["containers"][0]["env"]}
assert "PGPASSWORD" in env and not [n for n in env if n.startswith("RIG_LOG_")], "the check needs the reader's login only"
assert {m["name"] for m in pod["containers"][0]["volumeMounts"]} == {v["name"] for v in pod["volumes"]}

# MonthlyRankingNotRecorded allows for these runs, and reads metrics the database's chart defines.
monthly = rig["rig-monthly"]
assert (monthly["schedule"], monthly["timeZone"]) == ("30 1,6,8 1-3 * *", "America/New_York"), monthly["schedule"]
assert "go-schwab-feed-prices-month-end" not in cronjobs("feed-old.yaml"), "a feed that does not know PRICES_MONTH_END has the month-end CronJob"
assert "go-schwab-feed-asset-types" not in cronjobs("feed-new.yaml"), "a feed that does not know asset-types has its CronJob"
types = feed["go-schwab-feed-asset-types"]
assert not types.get("suspend"), "go-schwab-feed-asset-types is suspended"
assert (types["schedule"], types["timeZone"]) == ("15 20 * * *", "America/New_York"), "AssetTypesStale allows for a nightly run"
load = cronjobs("feed-new.yaml")["go-schwab-feed-prices-month-end"]
assert feed["go-schwab-feed-prices-month-end"]["suspend"] is False, "the month-end load is suspended"
# A run that starts as late as it may and then hangs must be gone, with its
# pod, before the next slot: a blocked one is the last before the first open.
def longest(job):
    return job["startingDeadlineSeconds"] + job["jobTemplate"]["spec"]["activeDeadlineSeconds"] + 120
assert longest(load) < 4 * 3600, "a hung 00:15 load blocks the 04:15 one, and that one outlasts the 08:30 ranking's start"
assert longest(monthly) < 2 * 3600, "a hung 06:30 ranking blocks the 08:30 one"
env = {e["name"]: e.get("value") for e in load["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
assert env["PRICES_MONTH_END"] == "true" and env["PRICES_IN_FLIGHT_FOR"] == "15m", "the 04:15 load leaves a dead run's symbols alone"
assert (load["schedule"], load["timeZone"]) == ("15 0,4 1-3,25-31 * *", "America/New_York"), load["schedule"]
# The rehearsal is the recording but for its command and its login: what passes at night is what will run.
by_plan = cronjobs("rig-plan-true.yaml")
rehearse, record = by_plan["rig-rehearse-" + os.environ["PLAN"][:12]], by_plan["rig-monthly"]
assert (rehearse["schedule"], rehearse["timeZone"]) == ("0 5,13 * * *", "America/New_York"), "MonthlyPlanNotRehearsed allows for these runs"
assert rehearse["concurrencyPolicy"] == "Forbid"
# Gone before the 06:30 recording, and before the rig takes a run with no result for a killed one (2 hours).
assert longest(rehearse) <= 90 * 60, longest(rehearse)
def taken_apart(job):
    spec = yaml.safe_load(yaml.safe_dump(job["jobTemplate"]["spec"]))
    spec.pop("activeDeadlineSeconds")
    (box,) = spec["template"]["spec"]["containers"]
    return spec, box.pop("args"), {e["name"]: e for e in box.pop("env")}
(pod_r, args_r, env_r), (pod_m, args_m, env_m) = taken_apart(rehearse), taken_apart(record)
assert pod_r == pod_m, "the rehearsal's pod is not the recording's"
assert (args_r, args_m) == (["rehearse", "--live"], ["record"]), (args_r, args_m)
log, own_login = {"RIG_LOG_PGUSER", "RIG_LOG_PGPASSWORD"}, {"RIG_REHEARSAL_PGUSER", "RIG_REHEARSAL_PGPASSWORD"}
assert set(env_m) - set(env_r) == log and set(env_r) - set(env_m) == own_login, sorted(set(env_m) ^ set(env_r))
assert all(env_r[n] == env_m[n] for n in set(env_r) & set(env_m))
secrets = lambda env: {e["valueFrom"]["secretKeyRef"]["name"] for e in env.values() if "valueFrom" in e}
assert secrets(env_r) == {"rig-reader-db", "monthly-rehearsal-writer-db"}, secrets(env_r)
own_key = env_r["RIG_REHEARSAL_PGPASSWORD"]["valueFrom"]["secretKeyRef"]
assert env_r["RIG_REHEARSAL_PGUSER"]["value"] == "monthly_rehearsal_writer", env_r["RIG_REHEARSAL_PGUSER"]
assert (own_key["name"], own_key["key"]) == ("monthly-rehearsal-writer-db", "password"), own_key
(box,) = pod_r["template"]["spec"]["containers"]
assert box["image"].endswith(":v1.0.0@" + os.environ["DIGEST"]), box["image"]
assert env_r["RIG_IMAGE"]["value"] == box["image"] and env_r["RIG_PLAN"]["value"] == os.environ["PLAN"]
assert env_r["PGHOST"]["value"] == env_r["RIG_WRITE_PGHOST"]["value"], "both read the primary"
assert not [v for v in pod_r["template"]["spec"]["volumes"] if "persistentVolumeClaim" in v], "neither may wait for the rig's volume"
assert not {"RIG_PLAN", "RIG_IMAGE"} & {e["name"] for e in cronjobs("rig-off.yaml")["rig-monthly"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}, "an empty RIG_PLAN is refused by the rig"
metrics = [d for d in yaml.safe_load_all(open(os.path.join(work, "db.yaml"))) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
month = yaml.safe_load(metrics["data"]["queries"])["forward_log_month"]
own = {"cnpg_forward_log_month_" + k for m in month["metrics"] for k, v in m.items() if v["usage"] == "GAUGE"}
read = {m for r in rules for m in re.findall(r"cnpg_forward_log_month_\w+", r["expr"])}
cluster = [d for d in yaml.safe_load_all(open(os.path.join(work, "db.yaml"))) if d and d["kind"] == "Cluster"][0]
assert month["target_databases"] == [cluster["spec"]["bootstrap"]["initdb"]["database"]], "the log is in the application database"
assert month["primary"] is True and read == own, (read, own)
plans = yaml.safe_load(metrics["data"]["queries"])["monthly_plan"]
own = {"cnpg_monthly_plan_" + k for m in plans["metrics"] for k, v in m.items() if v["usage"] == "GAUGE"}
read = {m for r in rules for m in re.findall(r"cnpg_monthly_plan_\w+", r["expr"])}
assert read == own and plans["primary"] is True and plans["target_databases"] == month["target_databases"], (read, own)
coming = yaml.safe_load(metrics["data"]["queries"])["monthly_open"]
assert coming["primary"] is True and coming["target_databases"] == month["target_databases"], coming
usage = lambda query: [(k, v["usage"]) for m in query["metrics"] for k, v in m.items()]
assert usage(coming) == [("period", "LABEL"), ("first_open", "GAUGE")], usage(coming)
assert [k for k, u in usage(plans) if u == "LABEL"] == ["plan", "from_period", "coming_period"], usage(plans)
forecast = yaml.safe_load(metrics["data"]["queries"])["earnings_forecast"]
assert forecast["target_databases"] == month["target_databases"] and forecast["primary"] is True, forecast
assert [(k, v["usage"]) for m in forecast["metrics"] for k, v in m.items()] == [("age_seconds", "GAUGE")], forecast["metrics"]
age = 'cnpg_earnings_forecast_age_seconds{namespace="schwab-ddowell"}'
assert " ".join([r["expr"] for r in rules if r["alert"] == "EarningsForecastsStopped"][0].split()) == \
    f"( max by (namespace) ({age}) or max by (namespace) (last_over_time({age}[4d])) ) > 7 * 86400"

gaps = yaml.safe_load(metrics["data"]["queries"])["price_gaps"]
assert gaps["target_databases"] == month["target_databases"] and gaps["primary"] is True, gaps
assert [(k, v["usage"]) for m in gaps["metrics"] for k, v in m.items()] == [("stage", "LABEL"), ("symbols", "LABEL"), ("gaps", "GAUGE")], gaps["metrics"]

# ListingDayMissing rests on the poll's hour.
values = yaml.safe_load(open(os.path.join(root, "k8s/apps/schwab/go-event-feed/values.yaml")))
assert values["listings"]["at"] == "21:00", "ListingDayMissing asks at 10 PM for a 9 PM poll"

am = yaml.safe_load(open(os.path.join(root, "k8s/platform/observability/templates/alertmanager-config.yaml")))
cfg = yaml.safe_load(am["stringData"]["alertmanager.yaml"])
muted = [m for i in cfg["inhibit_rules"] if {"alertname = MetricsPipelineStale", "cause = no-current-samples"} <= set(i["source_matchers"]) for m in i["target_matchers"]]
for r in rules:
    if re.search(r"\babsent(_over_time)?\(", r["expr"]) or "vector(0)" in r["expr"]:
        # As Alertmanager matches: the whole name, and only by =~.
        names = [m.group(1) for m in (re.fullmatch(r'alertname =~ "(.*)"', t) for t in muted) if m]
        assert any(re.fullmatch(n, r["alert"]) for n in names), r["alert"] + " is not muted by MetricsPipelineStale"
yaml.safe_dump({"groups": groups}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/model-table-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: model-tables alert rules"
