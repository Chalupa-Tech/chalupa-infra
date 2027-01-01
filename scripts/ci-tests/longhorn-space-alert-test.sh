#!/usr/bin/env bash
# Unit tests for LonghornRoomLow and LonghornDiskFilling (platform phase-155),
# LonghornVolumeHoldsDeletedData and NodeSpaceOutsideVolumes (phase 199):
# renders alert-rules.yaml, takes the rules out, checks that every
# longhorn_cr_* series they read is one the rendered longhorn-state-metrics
# makes, may read and is scraped for, and runs the rules against
# longhorn-space-alert.test.yaml.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/longhorn-space.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

# The exporter: our own template and file, without the upstream Longhorn chart.
mkdir -p "$work/exporter/templates" "$work/exporter/files"
printf 'apiVersion: v2\nname: exporter\nversion: 0.0.0\n' >"$work/exporter/Chart.yaml"
cp "$root/k8s/platform/longhorn/templates/state-metrics.yaml" "$work/exporter/templates/"
cp "$root/k8s/platform/longhorn/files/state-metrics.yaml" "$work/exporter/files/"
helm template longhorn "$work/exporter" >"$work/exporter.yaml"

WORK="$work" python3 -I - <<'PY' || fail "extracting the rules"
import os, re, yaml
work = os.environ["WORK"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
names = ["LonghornDiskFilling", "LonghornRoomLow", "LonghornVolumeHoldsDeletedData", "NodeSpaceOutsideVolumes"]
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
assert sorted(r["alert"] for r in rules) == names, [r["alert"] for r in rules]
# The rules as deployed, for `check rules`, which parses the annotations'
# templates; the unit tests compare labels only, so theirs have none.
yaml.safe_dump({"groups": [{"name": "longhorn-space", "rules": rules}]}, open(os.path.join(work, "deployed.yaml"), "w"), width=1000, sort_keys=False)
rules = [dict(r) for r in rules]
for r in rules:
    assert r.pop("annotations")["summary"]
read = {m for r in rules for m in re.findall(r"longhorn_cr_\w+", r["expr"])}

docs = [d for d in yaml.safe_load_all(open(os.path.join(work, "exporter.yaml"))) if d]
kinds = {d["kind"]: d for d in docs}
assert len(kinds) == len(docs), [d["kind"] for d in docs]
name = "longhorn-state-metrics"
for kind in ("Role", "ClusterRole"):
    b = kinds[kind + "Binding"]
    assert b["roleRef"]["kind"] == kind and b["roleRef"]["name"] == kinds[kind]["metadata"]["name"] == name
    assert b["subjects"] == [{"kind": "ServiceAccount", "name": kinds["ServiceAccount"]["metadata"]["name"], "namespace": "longhorn-system"}]
assert kinds["Role"]["metadata"]["namespace"] == "longhorn-system"
assert kinds["Role"]["rules"] == [{"apiGroups": ["longhorn.io"], "resources": ["nodes", "replicas"], "verbs": ["list", "watch"]}]
assert kinds["ClusterRole"]["rules"] == [{"apiGroups": ["apiextensions.k8s.io"], "resources": ["customresourcedefinitions"], "verbs": ["list", "watch"]}]
assert kinds["Deployment"]["spec"]["strategy"] == {"type": "Recreate"} and kinds["Deployment"]["spec"]["replicas"] == 1
pod = kinds["Deployment"]["spec"]["template"]
(box,) = pod["spec"]["containers"]
assert pod["spec"]["serviceAccountName"] == name
assert {"--custom-resource-state-only=true", "--namespaces=longhorn-system",
        "--custom-resource-state-config-file=/etc/customresourcestate/config.yaml"} <= set(box["args"])
assert box["volumeMounts"][0]["mountPath"] == "/etc/customresourcestate"
assert pod["spec"]["volumes"][0]["configMap"]["name"] == kinds["ConfigMap"]["metadata"]["name"]
# Scrape -> Service -> pod, with the series' own node label kept.
(end,) = kinds["VMServiceScrape"]["spec"]["endpoints"]
(port,) = kinds["Service"]["spec"]["ports"]
assert end["honorLabels"] is True and end["port"] == port["name"]
assert port["targetPort"] in [p["name"] for p in box["ports"]]
assert kinds["VMServiceScrape"]["spec"]["selector"]["matchLabels"].items() <= kinds["Service"]["metadata"]["labels"].items()
assert kinds["Service"]["spec"]["selector"].items() <= pod["metadata"]["labels"].items()

crs = yaml.safe_load(kinds["ConfigMap"]["data"]["config.yaml"])
res, rep = crs["spec"]["resources"]
assert res["groupVersionKind"] == {"group": "longhorn.io", "version": "v1beta2", "kind": "Node"}
assert res["labelsFromPath"] == {"node": ["metadata", "name"]}
made = {}
for m in res["metrics"]:
    g = m["each"]["gauge"]
    made[f'{res["metricNamePrefix"]}_{m["name"]}'] = (g["path"], g.get("labelFromKey"), g.get("valueFrom"))
assert rep == {
    "groupVersionKind": {"group": "longhorn.io", "version": "v1beta2", "kind": "Replica"},
    "metricNamePrefix": "longhorn_cr",
    "labelsFromPath": {"replica": ["metadata", "name"], "node": ["spec", "nodeID"]},
    "metrics": [{"name": "replica_info", "help": rep["metrics"][0]["help"], "each": {"type": "Info", "info": {"labelsFromPath": {"volume": ["spec", "volumeName"]}}}}],
}, rep  # kube-state-metrics makes no series for an info with no label of its own
# Where each number is in a Longhorn v1beta2 Node, read off the live objects.
want = {
    "longhorn_cr_node_allow_scheduling": (["spec", "allowScheduling"], None, None),
    "longhorn_cr_disk_allow_scheduling": (["spec", "disks"], "disk", ["allowScheduling"]),
    "longhorn_cr_disk_reserved_bytes": (["spec", "disks"], "disk", ["storageReserved"]),
    "longhorn_cr_disk_maximum_bytes": (["status", "diskStatus"], "disk", ["storageMaximum"]),
    "longhorn_cr_disk_available_bytes": (["status", "diskStatus"], "disk", ["storageAvailable"]),
    "longhorn_cr_disk_scheduled_bytes": (["status", "diskStatus"], "disk", ["storageScheduled"]),
}
assert made == want, made
read_want = set(want) | {"longhorn_cr_replica_info"}
assert read == read_want, ("series read vs made", sorted(read ^ read_want))
yaml.safe_dump({"groups": [{"name": "longhorn-space", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/longhorn-space-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/deployed.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: LonghornRoomLow, LonghornDiskFilling, LonghornVolumeHoldsDeletedData, NodeSpaceOutsideVolumes, and the exporter behind them"
