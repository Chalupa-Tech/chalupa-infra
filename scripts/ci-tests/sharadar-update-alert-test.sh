#!/usr/bin/env bash
# Unit tests for SharadarUpdateMissing (data-estate phase 3fb): renders alert-rules.yaml, takes the rule
# out and runs it against the series in sharadar-update-alert.test.yaml. Also: the update must be over
# before the backup of the same files starts.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path). No cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/sharadar-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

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
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") == "SharadarUpdateMissing"]
assert len(rules) == 1 and rules[0].pop("annotations")["summary"]
yaml.safe_dump({"groups": [{"name": "sharadar-update", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
cron = {d["metadata"]["name"]: d["spec"] for d in yaml.safe_load_all(open(os.path.join(work, "jobs.yaml"))) if d and d["kind"] == "CronJob"}
def minutes(name):
    m, h, *rest = cron[name]["schedule"].split()
    assert rest == ["*", "*", "*"], (name, "every night")
    return int(h) * 60 + int(m)
late = cron["update"]["startingDeadlineSeconds"]
end = minutes("update") + (late + cron["update"]["jobTemplate"]["spec"]["activeDeadlineSeconds"]) // 60
assert end < minutes("backup"), ("the update can still be running when the backup starts", end, minutes("backup"))
PY

cp "$root/scripts/ci-tests/sharadar-update-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: SharadarUpdateMissing, and the update ends before the backup"
