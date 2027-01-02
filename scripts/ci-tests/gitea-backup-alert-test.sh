#!/usr/bin/env bash
# The Gitea clauses of BackupsUnhealthy: renders alert-rules.yaml, takes that rule out and runs it
# against gitea-backup-alert.test.yaml, where every other backup is healthy.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path). No cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/gitea-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

WORK="$work" python3 -I - <<'PY' || fail "extracting the rule"
import os, yaml
work = os.environ["WORK"]
doc = yaml.safe_load(open(os.path.join(work, "render.yaml")))
(rule,) = [r for g in doc["spec"]["groups"] for r in g["rules"] if r.get("alert") == "BackupsUnhealthy"]
rule.pop("annotations")
yaml.safe_dump({"groups": [{"name": "backups", "rules": [rule]}]}, open(os.path.join(work, "rules.yaml"), "w"), width=10000)
PY

cp "$root/scripts/ci-tests/gitea-backup-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: BackupsUnhealthy: quiet with the Gitea backup disabled, fires when it stops or never succeeds"
