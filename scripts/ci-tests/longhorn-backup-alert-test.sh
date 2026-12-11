#!/usr/bin/env bash
# Unit tests for LonghornBackupMissing (platform phase-98): renders
# alert-rules.yaml, takes that one rule out and runs it against the simulated
# series in longhorn-backup-alert.test.yaml.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/longhorn-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

WORK="$work" python3 -I - <<'PY' || fail "extracting the rule"
import os, yaml
work = os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") == "LonghornBackupMissing"]
assert len(rules) == 1, rules
assert rules[0].pop("annotations")["summary"]
yaml.safe_dump({"groups": [{"name": "longhorn-backup", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/longhorn-backup-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: LonghornBackupMissing"
