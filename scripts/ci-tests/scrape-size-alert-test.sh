#!/usr/bin/env bash
# Unit tests for ScrapePageNearLimit and ScrapePageDropped (alert-triage
# phase-31): the first's threshold is three quarters of the limit vmagent is given, the rule fires and stays quiet
# where it should, and at the old 16 MiB limit it would have fired on dpi2's
# pages of December 2026.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/scrape-size-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

WORK="$work" ROOT="$root" python3 -I - <<'PY' || fail "extracting the rule"
import copy, os, yaml
work, root = os.environ["WORK"], os.environ["ROOT"]
values = yaml.safe_load(open(os.path.join(root, "k8s/platform/observability/values.yaml")))
spec = values["victoria-metrics-k8s-stack"]["vmagent"]["spec"]
limit = int(spec["extraArgs"]["promscrape.maxScrapeSize"])
# Room for the current and previous copy of four pages at the limit on each of
# three K3s servers, beside vmagent's usual 160 MiB.
memory = spec["resources"]["limits"]["memory"]
assert memory.endswith("Gi"), memory
need = 3 * 4 * 2 * limit + 160 * 2**20
assert int(memory[:-2]) * 2**30 >= need, ("vmagent's memory limit", memory, "is under what pages at the size limit can take", need)
doc = yaml.safe_load(open(os.path.join(work, "render.yaml")))
names = ["ScrapePageNearLimit", "ScrapePageDropped"]
found = [r for g in doc["spec"]["groups"] for r in g["rules"] if r.get("alert") in names]
assert [r["alert"] for r in found] == names, found
# With their messages, for promtool to check the templates.
yaml.safe_dump({"groups": [{"name": "messages", "rules": copy.deepcopy(found)}]}, open(os.path.join(work, "messages.yaml"), "w"), width=1000)
for r in found:
    assert r.pop("annotations")["summary"]
rule, dropped = found
head, threshold = rule["expr"].rsplit(" > ", 1)
assert int(threshold) * 4 == limit * 3, ("the threshold", threshold, "is not three quarters of vmagent's limit", limit)
old = copy.deepcopy(rule)
old["alert"] = "AtTheOldLimit"
old["expr"] = "%s > %d" % (head, 16777216 * 3 // 4)
yaml.safe_dump({"groups": [{"name": "scrape-size", "rules": [rule, dropped, old]}]}, open(os.path.join(work, "rules.yaml"), "w"), width=1000)
PY

cp "$root/scripts/ci-tests/scrape-size-alert.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml" "$work/messages.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: ScrapePageNearLimit, ScrapePageDropped"
