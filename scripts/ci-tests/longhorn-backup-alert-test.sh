#!/usr/bin/env bash
# Unit tests for LonghornBackupMissing and LonghornBackupUnwatched (platform
# phase-98): renders alert-rules.yaml, takes those rules out, checks they name
# the same claims, and runs it against the simulated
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

WORK="$work" ROOT="$root" python3 -I - <<'PY' || fail "extracting the rules"
import os, yaml
work = os.environ["WORK"]
import re
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
names = ("LonghornBackupMissing", "LonghornBackupUnwatched", "ArgoCDAutoSyncPaused")
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
assert sorted(r["alert"] for r in rules) == sorted(names), [r["alert"] for r in rules]
for r in rules:
    assert r.pop("annotations")["summary"]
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
assert len(missing) == 7, sorted(missing)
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
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml" "$work/argocd.yaml"
echo "PASS: LonghornBackupMissing, LonghornBackupUnwatched (same 7 claims, NATS range = replicas), ArgoCDAutoSyncPaused"
