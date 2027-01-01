#!/usr/bin/env bash
# Unit tests for CrossSiteRouteMissing (fw-infra phase-17): renders
# alert-rules.yaml, takes its rules out, checks that they match the inventory
# (every node behind a site gateway is covered, with that site's gateway and
# subnets) and runs them against cross-site-route-alert.test.yaml.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/route-rules.XXXXXX")"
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

WORK="$work" ROOT="$root" python3 -I - <<'PY' || fail "the rules do not match the inventory"
import os, pathlib, re, yaml
work, inv = os.environ["WORK"], pathlib.Path(os.environ["ROOT"]) / "ansible/inventory"
rule = yaml.safe_load(open(os.path.join(work, "render.yaml")))
rules = [r for g in rule["spec"]["groups"] for r in g["rules"] if r.get("alert") == "CrossSiteRouteMissing"]
for r in rules:
    assert "$labels.node" in r.pop("annotations")["summary"]
yaml.safe_dump({"groups": [{"name": "routes", "rules": rules}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)

found = {}
for r in rules:
    nodes = re.search(r'internal_ip=~"([^"]+)"', r["expr"])[1].replace("\\\\", "\\")
    gateway = re.search(r'internal_ip!="([^"]+)"', r["expr"])[1]
    assert re.search(r'gw="([^"]+)"', r["expr"])[1] == gateway
    subnets = re.search(r'dest=~"([^"]+)"', r["expr"])[1].replace("\\\\", "").split("|")
    assert r["expr"].rstrip().endswith(f"== {len(subnets)}\n)"), r["expr"]
    found[gateway] = (nodes, set(subnets))


class Loader(yaml.SafeLoader):
    """Inline !vault values are opaque here."""


Loader.add_constructor("!vault", lambda loader, node: None)
load = lambda p: yaml.load(p.read_text(), Loader) if p.exists() else {}
groups = load(inv / "hosts.yml")["all"]["children"]
# tpi3 is in the inventory but not in the cluster (CLAUDE.md).
away = {"tpi2", "tpi3"}
covered = set()
for site in (g for g in groups if g.startswith("site_")):
    facts = load(inv / f"group_vars/{site}.yml")
    for host in set(groups[site]["hosts"]) - away:
        ip = load(inv / f"host_vars/{host}/k3s.yml")["k3s_node_ip"]
        tunnel = load(inv / f"host_vars/{host}/wireguard.yml").get("wg_tunnel_ip", "").split("/")[0]
        if ip in (facts["wg_local_gateway"], tunnel):  # the site's gateway itself
            assert not [g for g, (n, _) in found.items() if g != ip and re.fullmatch(n, ip)], f"{host} is selected"
            continue
        assert facts["wg_local_gateway"] in found, f"{host}: no rule for its gateway {facts['wg_local_gateway']}"
        nodes, subnets = found[facts["wg_local_gateway"]]
        assert re.fullmatch(nodes, ip), f"{host}: {ip} is not selected by {nodes}"
        assert subnets == set(facts["wg_remote_subnets"]), f"{site}: {subnets} != {facts['wg_remote_subnets']}"
        covered.add(host)
assert {"dpi1", "dpi3", "fw1", "oracle2"} <= covered, covered
print("covered:", ", ".join(sorted(covered)))
PY

cp "$root/scripts/ci-tests/cross-site-route-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: CrossSiteRouteMissing"
