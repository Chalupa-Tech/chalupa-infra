#!/usr/bin/env bash
# Unit tests for SharadarUpdateMissing (data-estate phase 3fb) and SharadarWeeklyCheckNotPassed (phase
# 3zt) and SharadarDatabaseBackupMissing (phase 15) and SharadarUpdateMissing30Days (phase 3zk): renders alert-rules.yaml, takes the rules out and runs them against the series in
# sharadar-update-alert.test.yaml. Also: the update must be over before the check for a held weekly pull
# and before the backup of the same files starts, and that check runs the
# update's release; the database's dump starts after the update and is over before `recurring`.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path). No cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/sharadar-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"
helm template jobs "$root/k8s/apps/sharadar/jobs" >"$work/jobs.yaml"

WORK="$work" python3 -I - <<'PY' || fail "extracting the rule"
import os, yaml
work = os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
names = ["SharadarUpdateMissing", "SharadarUpdateMissing30Days", "SharadarWeeklyCheckNotPassed", "SharadarDatabaseBackupMissing"]
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
told = {r["alert"]: r["annotations"]["description"] for r in rules}
assert [r["alert"] for r in rules] == names and all(r.pop("annotations")["summary"] for r in rules)
assert all(w in told["SharadarUpdateMissing30Days"] for w in ("more than 30 days ago", "by hand does not count", "phase 7 ", "phase 39 ", "jobs/README.md")), "what the 30-day alert tells"
yaml.safe_dump({"groups": [{"name": "sharadar-update", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
cron = {d["metadata"]["name"]: d["spec"] for d in yaml.safe_load_all(open(os.path.join(work, "jobs.yaml"))) if d and d["kind"] == "CronJob"}
def minutes(name):
    m, h, *rest = cron[name]["schedule"].split()
    assert rest == ["*", "*", "*"], (name, "every night")
    return int(h) * 60 + int(m)
late = cron["update"]["startingDeadlineSeconds"]
end = minutes("update") + (late + cron["update"]["jobTemplate"]["spec"]["activeDeadlineSeconds"]) // 60
assert end < minutes("backup"), ("the update can still be running when the backup starts", end, minutes("backup"))
held = cron["weekly-held"]
assert end < minutes("weekly-held"), ("a pull can be mid-load when weekly-held looks", end)
over = minutes("weekly-held") + (held["startingDeadlineSeconds"] + held["jobTemplate"]["spec"]["activeDeadlineSeconds"]) // 60
assert over < minutes("backup"), ("weekly-held can hold the volume when the backup starts", over, minutes("backup"))
dump = cron["db-backup"]
assert end < minutes("db-backup"), ("the update can still be loading when the dump starts", end)
over = minutes("db-backup") + (dump["startingDeadlineSeconds"] + dump["jobTemplate"]["spec"]["activeDeadlineSeconds"]) // 60
assert over < minutes("recurring"), ("the dump can still run when the checks start", over, minutes("recurring"))
def container(name):
    return cron[name]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
assert container("weekly-held")["command"] == [*container("update")["command"], "--held"]
assert container("weekly-held")["image"] == container("update")["image"], "move the two tags together"
PY

cp "$root/scripts/ci-tests/sharadar-update-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: SharadarUpdateMissing, SharadarUpdateMissing30Days, SharadarWeeklyCheckNotPassed and SharadarDatabaseBackupMissing, and the jobs' order"
