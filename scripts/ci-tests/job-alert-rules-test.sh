#!/usr/bin/env bash
# Which failed Jobs alert, and how often (alert-triage phase-27):
#   1. renders alert-rules.yaml and runs the Job and held-rollout rules
#      against job-alert-rules.test.yaml;
#   2. checks that every Job manifest ArgoCD applies was decided on, that the
#      failed-Job route sends once, and that the stock rules these replace
#      are off.
# Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
# No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/job-rules.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

# Only these two templates: the whole chart needs its subcharts downloaded.
mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" \
  "$root/k8s/platform/observability/templates/alertmanager-config.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

ROOT="$root" WORK="$work" python3 -I - <<'PY' || fail "static checks"
import os, pathlib, re, yaml
root = pathlib.Path(os.environ["ROOT"])
work = pathlib.Path(os.environ["WORK"])
docs = [d for d in yaml.safe_load_all((work / "render.yaml").read_text()) if d]
vmrule = next(d for d in docs if d["kind"] == "VMRule")
am = yaml.safe_load(next(d for d in docs if d["kind"] == "Secret")["stringData"]["alertmanager.yaml"])

rules = {r["alert"]: r for g in vmrule["spec"]["groups"] for r in g["rules"] if "alert" in r}
job_alerts = ["CronJobFailed", "PriceLoadFailed", "ForwardLogCheckFailed"]
tested = job_alerts + ["KubeJobNotCompleted", "KubeStatefulSetUpdateNotRolledOut"]
# Every rule that reads a Job's failure must be one that is sent once.
reads = sorted(n for n, r in rules.items() if re.search(r"kube_job_(status_)?failed", r["expr"]))
assert reads == sorted(job_alerts), "a rule about failed Jobs is new or gone: %s" % reads

picked = []
for name in tested:
    r = dict(rules[name])
    r.pop("annotations")
    picked.append(r)
(work / "rules.yaml").write_text(yaml.safe_dump({"groups": [{"name": "jobs", "rules": picked}]}, width=1000))

# A Job ArgoCD applies has no owner, so CronJobFailed finds it by name.
# Every Job document is listed here: its file, its metadata.name as written,
# and the names that can become. Templates are not YAML, so this reads lines.
decided = {
    ("apps/schwab/timescaledb/templates/migrate-job.yaml", "timescaledb-migrate"): ["timescaledb-migrate"],
    ("apps/schwab/go-market-store/templates/wait-for-migrations.yaml", "go-market-store-wait-for-migrations"): ["go-market-store-wait-for-migrations"],
    ("apps/schwab/go-event-feed/templates/earnings-history.yaml", "go-event-feed-earnings-history-{{ .Values.earningsHistory.run }}"): ["go-event-feed-earnings-history-1"],
    ("apps/sharadar/db/templates/migrate.yaml", "{{ .Values.name }}-migrate"): ["sharadar-db-migrate"],  # sharadar-scratch-migrate is made by hand (scripts/sharadar/ops.py)
    ("apps/sharadar/canary.yaml", "canary-seed"): ["canary-seed"],
    ("platform/observability/templates/grafana-private-org.yaml", "grafana-private-org-schwab-ddowell"): ["grafana-private-org-schwab-ddowell"],
    ("platform/observability/templates/grafana-sa-mint-claude-desktop-job.yaml", "grafana-sa-mint-claude-desktop"): ["grafana-sa-mint-claude-desktop"],
    ("platform/observability/templates/gh-actions-telemetry-mint-job.yaml", "gh-actions-telemetry-mint"): ["gh-actions-telemetry-mint"],
    # Applied by hand: whoever applies it reads the result.
    ("apps/schwab/go-event-feed/jobs/filings-history.yaml", "go-event-feed-filings-history"): [],
}
found = set()
for p in (root / "k8s").rglob("*"):
    if p.suffix not in (".yaml", ".yml", ".tpl") or "charts" in p.parts:
        continue
    for doc in re.split(r"(?m)^---.*$", p.read_text()):
        if not re.search(r"""(?m)^kind:[ \t]*["']?Job["']?[ \t]*(#.*)?$""", doc):
            continue
        name = re.search(r"(?m)^metadata:.*\n(?:[ \t]*#.*\n)*?  (?:generate)?[nN]ame:[ \t]*(.+?)[ \t]*$", doc)
        found.add((str(p.relative_to(root / "k8s")), name.group(1).strip("\"'") if name else "?"))
assert found == set(decided), "Job manifests not decided (add them here, and to CronJobFailed unless applied by hand): new %s, gone %s" % (
    sorted(found - set(decided)), sorted(set(decided) - found))
ownerless = re.findall(r'owner_kind="",namespace(=~?)"([^"]+)",job_name(=~?)"([^"]+)"', rules["CronJobFailed"]["expr"])
assert ownerless and len(ownerless) == rules["CronJobFailed"]["expr"].count('owner_kind=""'), "an ownerless selector without a namespace"
def is_match(op, pattern, value):
    return bool(re.fullmatch(pattern, value)) if op == "=~" else pattern == value
# The namespace each app's Jobs are made in (k8s/bootstrap).
namespaces = {"apps/schwab/": "schwab-ddowell", "apps/sharadar/": "sharadar", "platform/observability/": "observability"}
for (path, written), names in decided.items():
    shape = ".+".join(re.escape(part) for part in re.split(r"\{\{.*?\}\}", written))
    for n in names:
        assert re.fullmatch(shape, n), "%s: %s is not a name of %s" % (path, n, written)
        ns = next(v for k, v in namespaces.items() if path.startswith(k))
        assert any(is_match(o1, p1, ns) and is_match(o2, p2, n) for o1, p1, o2, p2 in ownerless), "%s: %s/%s is not in CronJobFailed's list" % (path, ns, n)

def seconds(d):
    return int(d[:-1]) * {"s": 1, "m": 60, "h": 3600, "d": 86400}[d[-1]]

routes = am["route"]["routes"]
route = next(r for r in routes if r["receiver"] == "discord-job-warning")
matcher = re.fullmatch(r'alertname =~ "([^"]+)"', route["matchers"][0]).group(1)
assert sorted(matcher.split("|")) == sorted(job_alerts), matcher
assert {"namespace", "job_name", "created_day"} <= set(route["group_by"]), "one group per failure, or an old one is repeated beside a new one"
# The first route that matches wins: none above may take these alerts.
for earlier in routes[:routes.index(route)]:
    assert not any(m.startswith("severity") for m in earlier["matchers"]), "a severity route precedes the Job route"
repeat = seconds(route["repeat_interval"])
ttls = [int(x) for p in (root / "k8s").rglob("*.yaml") if "charts" not in p.parts
        for x in re.findall(r"ttlSecondsAfterFinished: (\d+)", p.read_text())]
assert ttls and repeat > max(ttls), "a failed Job would be sent again before its TTL removes it"
values = yaml.safe_load((root / "k8s/platform/observability/values.yaml").read_text())["victoria-metrics-k8s-stack"]
retention = values["alertmanager"]["spec"]["retention"]
assert seconds(retention) > repeat, "Alertmanager forgets the sent message after %s and sends it again" % retention
receivers = {r["name"]: r for r in am["receivers"]}
for name in [route["receiver"]] + [r["receiver"] for r in route["routes"]]:
    assert receivers[name]["webhook_configs"][0]["send_resolved"] is False, name
# Warnings sent once a day. They are warnings only, or this route would take a louder one too.
daily = ["LonghornRoomLow", "SharadarUpdateMissing"]
def first_route(labels):
    for r in routes:
        parts = [re.match(r'\s*(\w+)\s*(=~|!=|=)\s*"?(.*?)"?\s*$', m).groups() for m in r["matchers"]]
        if all(bool(re.fullmatch(v, labels.get(k, ""))) if o == "=~" else (labels.get(k, "") == v) == (o == "=") for k, o, v in parts):
            return r
for name in daily:
    got = first_route({"alertname": name, "severity": "warning"})
    assert got and got["receiver"] == "discord-warning" and seconds(got.get("repeat_interval", "0s")) == 86400, (name, got)
    assert seconds(retention) > 86400, retention
    declared = re.findall(r"(?m)^( +)- alert: %s\n((?:\1 .*\n|\s*\n)+)" % name, (root / "k8s/platform/observability/templates/alert-rules.yaml").read_text())
    assert declared and all(re.findall(r"severity: (\w+)", body) == ["warning"] for _, body in declared), (name, "not a warning only")
for stock in ["KubeJobFailed", "KubeJobNotCompleted", "KubeStatefulSetUpdateNotRolledOut"]:
    assert values["defaultRules"]["rules"][stock]["create"] is False, stock + " is on: it would alert twice"
PY

python3 -I - "$root/scripts/ci-tests/job-alert-rules.test.yaml" <<'PY' || fail "a test case cannot fail"
import re, sys, yaml
for case in yaml.safe_load(open(sys.argv[1]))["tests"]:
    series = [s["series"] for s in case["input_series"]]
    labels = lambda metric: {tuple(re.findall(r'(?:namespace|job_name)="[^"]+"', s)) for s in series if s.startswith(metric + "{")}
    missing = labels("kube_job_failed") - labels("kube_job_created")
    assert not missing, "%s: no kube_job_created for %s" % (case["name"], missing)
PY
cp "$root/scripts/ci-tests/job-alert-rules.test.yaml" "$work/test.yaml"
"$promtool" check rules "$work/rules.yaml"
"$promtool" test rules "$work/test.yaml"
echo "PASS: failed-Job and held-rollout alert rules"
