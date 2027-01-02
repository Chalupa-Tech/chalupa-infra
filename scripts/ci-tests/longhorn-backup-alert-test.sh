#!/usr/bin/env bash
# Unit tests for LonghornBackupMissing and LonghornBackupUnwatched (platform
# phase-98), and SharadarBackupMissing (phase 98b): renders alert-rules.yaml, takes those rules out, checks they name
# the same claims, and runs it against the simulated
# series in longhorn-backup-alert.test.yaml.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/longhorn-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

WORK="$work" ROOT="$root" python3 -I - <<'PY' || fail "extracting the rules"
import os, subprocess, yaml
work = os.environ["WORK"]
import re
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
names = ("LonghornBackupMissing", "LonghornBackupUnwatched", "SharadarBackupMissing", "ArgoCDAutoSyncPaused", "ArgoCDOutOfSync", "NodeCPUPressure", "PodCrashLooping")
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
assert sorted(r["alert"] for r in rules) == sorted(names), [r["alert"] for r in rules]
for r in rules:
    summary = r.pop("annotations")["summary"]
    assert summary
    if r["alert"] == "ArgoCDOutOfSync":  # two alerts of one app differ only by the phase
        r["annotations"] = {"summary": summary}
by = {r["alert"]: r["expr"] for r in rules}

# The claims LonghornBackupMissing expects: its pvc=~ alternatives per
# namespace, with a [a-b] digit range expanded.
def expand(alt):
    m = re.fullmatch(r"(.*)\[(\d)-(\d)\](.*)", alt)
    if not m:
        assert re.fullmatch(r"[a-z0-9-]+", alt), alt
        return [alt]
    return [m[1] + str(i) + m[4] for i in range(int(m[2]), int(m[3]) + 1)]
missing = set()
for ns, regex in re.findall(r'namespace="([^"]+)", persistentvolumeclaim=~"([^"]+)"', by["LonghornBackupMissing"]):
    for alt in regex.split("|"):
        missing |= {(ns, c) for c in expand(alt)}
unwatched = set(re.findall(r'absent_over_time\(kube_persistentvolumeclaim_info\{namespace="([^"]+)", persistentvolumeclaim="([^"]+)"\}', by["LonghornBackupUnwatched"]))
assert len(missing) == 8, sorted(missing)
# Each volume that had no backup before phase 98b, by the backup it has now.
assert ("ranking-rig", "ranking-rig-data") in missing
assert not {c for c in missing if c[0] == "sharadar"}, "the Longhorn backups are not encrypted: no Sharadar claim may be in one"
def chart(path):
    out = subprocess.run(["helm", "template", "c", os.path.join(os.environ["ROOT"], path)], capture_output=True, text=True, check=True).stdout
    return {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(out) if d}
labels = chart("k8s/apps/ranking-rig")["PersistentVolumeClaim", "ranking-rig-data"]["metadata"]["labels"]
assert labels.get("recurring-job.longhorn.io/source") == labels.get("recurring-job-group.longhorn.io/backup-14d-detached") == "enabled", labels
rig_groups = {k.split("/")[1] for k in labels if k.startswith("recurring-job-group.longhorn.io/")}
jobs = chart("k8s/apps/sharadar/jobs")
assert jobs["CronJob", "backup"]["spec"]["suspend"] is False
for (kind, claim), doc in jobs.items():
    if kind == "PersistentVolumeClaim":
        groups = [k.split("/")[1] for k in doc["metadata"]["labels"] if k.startswith("recurring-job-group.longhorn.io/")]
        assert groups == [], (claim, "in a Longhorn backup group, which is not encrypted", groups)
# The database's volume is trimmed (data-estate phase 3fb): its one group is used by nothing but the trim.
longhorn = yaml.safe_load(open(os.path.join(os.environ["ROOT"], "k8s/platform/longhorn/values.yaml")))
def recurring(node):
    if isinstance(node, dict):
        return node["recurringJobs"] if "recurringJobs" in node else next((found for v in node.values() if (found := recurring(v))), None)
def tasks(group):
    return {j["task"] for j in recurring(longhorn) if group in j["groups"]}
assert tasks("trim-only") == {"filesystem-trim"}, ("what runs on trim-only", tasks("trim-only"))
assert tasks("trim-daily") == {"filesystem-trim"}, ("what runs on trim-daily", tasks("trim-daily"))
daily = {g for j in recurring(longhorn) if j["cron"] == "20 10 * * *" for g in j["groups"]}
assert daily == {"trim-only", "trim-daily"}, ("the daily trim", daily)
# So is the market database's (platform phase 191), which CloudNativePG backs up.
for path in ("k8s/apps/sharadar/db", "k8s/apps/schwab/timescaledb"):
    (cluster,) = [d for (kind, _), d in chart(path).items() if kind == "Cluster"]
    labels = cluster["spec"]["inheritedMetadata"]["labels"]
    assert labels.get("recurring-job.longhorn.io/source") == "enabled", (path, labels)
    assert [k for k in labels if k.startswith("recurring-job-group.longhorn.io/")] == ["recurring-job-group.longhorn.io/trim-only"], (path, labels)
# The rig's volume is detached between Jobs: snapshots and backups, never the trim, which
# Longhorn refuses on a detached volume and which then fails for the whole Job (phase 191).
assert set().union(*map(tasks, rig_groups)) == {"snapshot", "backup"}, (rig_groups, "what runs on the rig's volume")
# The NATS range must cover every replica the chart runs.
nats = yaml.safe_load(open(os.path.join(os.environ["ROOT"], "k8s/platform/nats/values.yaml")))
replicas = nats["nats"]["config"]["cluster"]["replicas"]
want_nats = {("nats", f"nats-js-nats-{i}") for i in range(int(replicas))}
assert {c for c in missing if c[0] == "nats"} == want_nats, ("NATS claims vs replicas", replicas, sorted(missing))
assert missing == unwatched, ("claims differ", sorted(missing ^ unwatched))
yaml.safe_dump({"groups": [{"name": "longhorn-backup", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/longhorn-backup-alert.test.yaml" "$work/test.yaml"
cp "$root/scripts/ci-tests/argocd-pause-alert.test.yaml" "$work/argocd.yaml"
cp "$root/scripts/ci-tests/quiet-alert.test.yaml" "$work/quiet.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml" "$work/argocd.yaml" "$work/quiet.yaml"
echo "PASS: LonghornBackupMissing, LonghornBackupUnwatched (same 8 claims, NATS range = replicas), SharadarBackupMissing, ArgoCDAutoSyncPaused, ArgoCDOutOfSync, NodeCPUPressure"
