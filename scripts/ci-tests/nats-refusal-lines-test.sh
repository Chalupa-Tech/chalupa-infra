#!/usr/bin/env bash
# Feeds Vector's NATS refusal counter the lines nats-server wrote in go-platform's
# natsconn tests, through the rendered Vector config and `vector test`. 2.12.15
# (data-boundaries phase 3a) and 2.14.11 (platform phase 180) word them the same.
# A chart that runs another server version fails here until the lines are taken
# again.
#
# Usage: scripts/ci-tests/nats-refusal-lines-test.sh [<dir with the chart's dependencies>]
# Needs: helm, python3 with PyYAML, and Vector on PATH (or VECTOR=/path), else
# docker, which runs the image the chart names. Without the argument it
# downloads the upstream chart (helm.vector.dev). Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nats-refusals.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
export HELM_CACHE_HOME="$WORK/helm/cache" HELM_CONFIG_HOME="$WORK/helm/config" HELM_DATA_HOME="$WORK/helm/data"

cp -R "$ROOT/k8s/platform/vector" "$WORK/chart"
rm -rf "$WORK/chart/charts" "$WORK/chart/Chart.lock"
if [[ $# -gt 0 ]]; then cp -R "$1" "$WORK/chart/charts"; else helm dependency update "$WORK/chart" >/dev/null; fi
helm template vector "$WORK/chart" -n observability > "$WORK/render.yaml"

WORK="$WORK" ROOT="$ROOT" python3 -I - <<'PY'
import os
import re
import yaml

work = os.environ["WORK"]
docs = [d for d in yaml.safe_load_all(open(f"{work}/render.yaml")) if d]
config = next(yaml.safe_load(d["data"]["vector.yaml"]) for d in docs
              if d["kind"] == "ConfigMap" and "vector.yaml" in d.get("data", {}))
image = next(c["image"] for d in docs if d["kind"] == "DaemonSet"
             for c in d["spec"]["template"]["spec"]["containers"] if c["name"] == "vector")
open(f"{work}/image", "w").write(image)

# A new server may word its refusals differently. Take the lines again from
# go-platform's natsconn tests at that version, then change this.
nats = f'{os.environ["ROOT"]}/k8s/platform/nats'
chart = next(d for d in yaml.safe_load(open(f"{nats}/Chart.yaml"))["dependencies"] if d["name"] == "nats")
# The chart's version is its server's, unless the values name an image.
override = yaml.safe_load(open(f"{nats}/values.yaml"))["nats"]["container"].get("image", {})
if set(override) - {"tag", "pullPolicy"}:
    raise SystemExit(f"FAIL: the values set the server's image by {sorted(override)}: this test reads `tag` alone")
tag = str(override.get("tag", chart["version"]))
if tag.split("-")[0] not in ("2.12.15", "2.14.11"):
    raise SystemExit(f"FAIL: the lines below are from nats-server 2.12.15 and 2.14.11, and the chart runs {tag}")

# What the exporter carries but the scrape drops never reaches an alert.
keep = next(r["regex"] for d in docs if d["kind"] == "VMPodScrape"
            for e in d["spec"]["podMetricsEndpoints"] for r in e["metricRelabelConfigs"] if r["action"] == "keep")
for name in config["sinks"]["prom_exporter"]["inputs"]:
    for m in config["transforms"].get(name, {}).get("metrics", []):
        full = f'{m["namespace"]}_{m["name"]}'
        if not re.fullmatch(keep, full):
            raise SystemExit(f"FAIL: the scrape drops {full}")
if "nats_refusal_counts" not in config["sinks"]["prom_exporter"]["inputs"]:
    raise SystemExit("FAIL: the exporter does not carry the refusal counter")
if not re.fullmatch(keep, "vector_nats_refusals_total"):
    raise SystemExit("FAIL: the scrape drops vector_nats_refusals_total, which NatsRefused reads")

P = '[7] 2026/12/22 14:30:00.000000 [ERR] 10.42.7.96:51826 - '
C = 'cid:6 - "v1.52.0:go:go-notify" - '
counted = {
    # line: (kind, user)
    P + C + '"$G/user:go-notify" - authentication error - User "go-notify"': ("login", "go-notify"),
    P + 'cid:14 - authentication error - User "go-notify"': ("login", "go-notify"),
    P + 'cid:14 - authentication error - User "nobody"': ("login", "other"),
    P + C + "authentication error": ("login", "none"),
    P + 'rid:15 - authentication error - User "cluster-route"': ("login", "cluster-route"),
    P + 'rid:15 - authentication error': ("login", "none"),
    P + C + '"$G/user:go-notify" - Subscription Violation - Subject "_INBOX.>", SID 1': ("subscribe", "go-notify"),
    # a client's name that looks like a reason, or like an account and user
    P + 'cid:6 - "v1.52.0:go:a - authentication error" - "$G/user:go-notify" - Publish Violation - Subject "a"': ("publish", "go-notify"),
    P + 'cid:6 - "v1.52.0:go:$G/user:operator" - authentication error': ("login", "none"),
    P + r'cid:6 - "v1.52.0:go:\" - \"$G/user:operator" - "$G/user:go-notify" - Publish Violation - Subject "a"': ("publish", "go-notify"),
    P + 'cid:6 - "$G/user:go-notify" - Publish Violation - Reply "a"': ("publish", "go-notify"),
    P.split("[ERR]")[0] + '[INF] Removed sub "a.>" (sid "5") for User "go-notify" - not authorized': ("subscribe", "go-notify"),
    P.split("[ERR]")[0] + '[INF] Removed sub "a.>" using queue "q" (sid "5") for User "go-notify" - not authorized': ("subscribe", "go-notify"),
    P + C + '"$G/user:go-notify" - Publish Violation - Subject "$JS.API.STREAM.INFO.S"': ("publish", "go-notify"),
}
ignored = [
    P.replace("[ERR]", "[INF]") + "rid:96 - Router connection closed: Client Closed",
    P + 'cid:6 - "v1.52.0:go:a - authentication error" - Slow Consumer Detected',
    P.replace("[ERR]", "[DBG]") + C + "authentication error",
    '[7] 2026/12/22 14:30:00.000000 [WRN] Healthcheck failed: "failed to be ready for connections after 1ms: "',
]


def event(line, namespace="nats", container="nats"):
    return [{"insert_at": "drop_self", "type": "log", "log_fields": {
        # Vector reads $NAME in its config as an environment variable; $$ is a $.
        "message": line.replace("$", "$$"), "kubernetes.pod_namespace": namespace,
        "kubernetes.pod_name": "nats-0", "kubernetes.container_name": container}}]


tests = []
for i, (line, (kind, user)) in enumerate(counted.items()):
    tests.append({"name": f"counts {i}: {kind} by {user}", "inputs": event(line), "outputs": [{
        "extract_from": "nats_refusal_counts",
        "conditions": [{"type": "vrl", "source":
            f'assert_eq!(.name, "nats_refusals_total")\nassert_eq!(.tags.kind, "{kind}")\nassert_eq!(.tags.user, "{user}")'}]}]})
line = next(iter(counted))
for what, inputs in [(x[32:60], event(x)) for x in ignored] + [
        ("another namespace", event(line, namespace="schwab-ddowell")),
        ("another container", event(line, container="reloader"))]:
    tests.append({"name": f"ignores: {what}", "inputs": inputs, "no_outputs_from": ["nats_refusal_counts"]})
config["tests"] = tests
yaml.safe_dump(config, open(f"{work}/vector.yaml", "w"), width=10000)
PY

if [[ -n "${VECTOR:-}" ]] || command -v vector >/dev/null; then
  "${VECTOR:-vector}" test "$WORK/vector.yaml"
else
  docker run --rm -v "$WORK/vector.yaml:/t/vector.yaml:ro" "$(cat "$WORK/image")" test /t/vector.yaml
fi
echo "PASS: NATS refusal lines"
