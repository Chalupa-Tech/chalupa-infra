#!/usr/bin/env bash
# Unit tests for LonghornRoomLow and LonghornDiskFilling (platform phase-155):
# renders alert-rules.yaml, takes the two rules out, checks that every
# longhorn_cr_* series they read is one the kube-state-metrics config makes and
# may read, and runs them against longhorn-space-alert.test.yaml.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/longhorn-space.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

WORK="$work" ROOT="$root" python3 -I - <<'PY' || fail "extracting the rules"
import os, re, yaml
work, root = os.environ["WORK"], os.environ["ROOT"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
names = ["LonghornDiskFilling", "LonghornRoomLow"]
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
assert sorted(r["alert"] for r in rules) == names, [r["alert"] for r in rules]
for r in rules:
    assert r.pop("annotations")["summary"]
read = {m for r in rules for m in re.findall(r"longhorn_cr_\w+", r["expr"])}

values = yaml.safe_load(open(os.path.join(root, "k8s/platform/observability/values.yaml")))
ksm = values["victoria-metrics-k8s-stack"]["kube-state-metrics"]
crs = ksm["customResourceState"]
assert crs["enabled"] is True
(res,) = crs["config"]["spec"]["resources"]
assert res["groupVersionKind"] == {"group": "longhorn.io", "version": "v1beta2", "kind": "Node"}
assert res["labelsFromPath"] == {"node": ["metadata", "name"]}
made = {}
for m in res["metrics"]:
    g = m["each"]["gauge"]
    made[f'{res["metricNamePrefix"]}_{m["name"]}'] = (g["path"], g.get("labelFromKey"), g.get("valueFrom"))
# Where each number is in a Longhorn v1beta2 Node, read off the live objects.
want = {
    "longhorn_cr_node_allow_scheduling": (["spec", "allowScheduling"], None, None),
    "longhorn_cr_disk_allow_scheduling": (["spec", "disks"], "disk", ["allowScheduling"]),
    "longhorn_cr_disk_reserved_bytes": (["spec", "disks"], "disk", ["storageReserved"]),
    "longhorn_cr_disk_maximum_bytes": (["status", "diskStatus"], "disk", ["storageMaximum"]),
    "longhorn_cr_disk_scheduled_bytes": (["status", "diskStatus"], "disk", ["storageScheduled"]),
}
assert made == want, made
assert read == set(want), ("series read vs made", sorted(read ^ set(want)))
assert {"apiGroups": ["longhorn.io"], "resources": ["nodes"], "verbs": ["list", "watch"]} in ksm["rbac"]["extraRules"]
yaml.safe_dump({"groups": [{"name": "longhorn-space", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/longhorn-space-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: LonghornRoomLow, LonghornDiskFilling, and the kube-state-metrics series they read"
