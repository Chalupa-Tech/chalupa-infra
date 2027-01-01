#!/usr/bin/env bash
# Unit tests for DeploymentReplicasUnavailable and RolloutReplicasUnavailable
# (alert-triage phase-26) and VersionRolledBack and VersionDoesNoWork (platform phase 118): renders
# alert-rules.yaml, takes the four rules out
# and runs them against deployment-replicas-alert.test.yaml.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/replicas-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

WORK="$work" python3 -I - <<'PY' || fail "extracting the rules"
import os, yaml
work = os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
want = ["DeploymentReplicasUnavailable", "RolloutReplicasUnavailable", "VersionRolledBack", "VersionDoesNoWork"]
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in want]
assert sorted(r["alert"] for r in rules) == sorted(want), [r.get("alert") for r in rules]
for r in rules:
    assert r["annotations"]["summary"], r["alert"]  # kept: the tests assert the rendered text
yaml.safe_dump({"groups": [{"name": "replicas", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/deployment-replicas-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: DeploymentReplicasUnavailable, RolloutReplicasUnavailable, VersionRolledBack, VersionDoesNoWork"
