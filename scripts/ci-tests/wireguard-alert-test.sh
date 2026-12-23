#!/usr/bin/env bash
# Unit tests for the WireGuard tunnel alerts (fw-infra phase-19): renders
# alert-rules.yaml, takes the rules out, runs them against
# wireguard-alert.test.yaml, and checks that they read the metrics
# wg-tunnel-check writes and that the alert path stays at one site.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/wireguard-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

WORK="$work" ROOT="$root" python3 -I - <<'PY' || fail "the rules, their metrics or the alert path"
import os, re, yaml
work, root = os.environ["WORK"], os.environ["ROOT"]
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert", "").startswith("WireGuard")]
assert len(rules) == 4, len(rules)
for r in rules:
    assert "$labels.gateway" in r.pop("annotations")["summary"]
yaml.safe_dump({"groups": [{"name": "wireguard", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)

read = set(re.findall(r"wireguard_\w+", " ".join(r["expr"] for r in rules)))
script = open(f"{root}/ansible/roles/wireguard_tunnel/files/wg-tunnel-check").read()
written = set(re.findall(r"gauge (wireguard_\w+)", script))
assert read == written, f"rules read {read}, the check writes {written}"

obs = f"{root}/k8s/platform/observability"
stack = yaml.safe_load(open(f"{obs}/values.yaml"))["victoria-metrics-k8s-stack"]
relay = next(d for d in yaml.safe_load_all(open(f"{obs}/templates/alertmanager-discord.yaml")) if d["kind"] == "Deployment")
path = {n: stack[n]["spec"] for n in ("vmagent", "vmsingle", "vmalert")}
path["alertmanager"] = stack["alertmanager"]["spec"]
path["alertmanager-discord"] = relay["spec"]["template"]["spec"]
for name, spec in path.items():
    terms = spec["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"]
    assert all({"key": "topology.kubernetes.io/zone", "operator": "In", "values": ["site-dpi"]} in t["matchExpressions"]
               for t in terms), f"{name} is not kept at site-dpi"
folder = next(a.split("=", 1)[1] for a in stack["prometheus-node-exporter"]["extraArgs"] if "textfile.directory" in a)
assert folder.removeprefix("/host/root") in script, f"node-exporter reads {folder}, the check writes elsewhere"
PY

cp "$root/scripts/ci-tests/wireguard-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: the WireGuard alerts"
