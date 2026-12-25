#!/usr/bin/env bash
# Alertmanager's Discord receivers (alert-triage phase-28): renders
# alertmanager-config.yaml and takes discord.tmpl from values.yaml, then checks
# the config, where alerts are routed, the text of a message, and the rule for
# messages that are not delivered.
# Needs helm, python3 with PyYAML, amtool and promtool (on PATH, or
# AMTOOL=/path, PROMTOOL=/path). No cluster, no network, no listening port.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
obs="$root/k8s/platform/observability"
amtool="${AMTOOL:-amtool}"
promtool="${PROMTOOL:-promtool}"
work="$(mktemp -d "${TMPDIR:-/tmp}/discord.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

command -v "$amtool" >/dev/null || fail "amtool not found; set AMTOOL"
command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

# Only these templates: the whole chart needs its subcharts downloaded.
mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$obs/templates/alertmanager-config.yaml" "$obs/templates/alert-rules.yaml" \
  "$obs/templates/alertmanager-discord-webhooks.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

OBS="$obs" WORK="$work" python3 -I - <<'PY' || fail "the rendered config"
import os, yaml
obs, work = os.environ["OBS"], os.environ["WORK"]
docs = [d for d in yaml.safe_load_all(open(f"{work}/render.yaml")) if d]
config = next(d for d in docs if d["kind"] == "Secret")["stringData"]["alertmanager.yaml"]
config = yaml.safe_load(config)
external = next(d for d in docs if d["kind"] == "ExternalSecret")
stack = yaml.safe_load(open(f"{obs}/values.yaml"))["victoria-metrics-k8s-stack"]

secret = external["spec"]["target"]["name"]
assert secret in stack["alertmanager"]["spec"]["secrets"], "Alertmanager does not mount the webhooks"
keys = {d["secretKey"]: d["remoteRef"]["property"] for d in external["spec"]["data"]}
assert keys == {k: f"webhook_{k}" for k in ("warning", "error", "critical")}, keys
# Each receiver's channel, and whether it says that an alert has ended.
want = {
    "discord-warning": ("warning", True),
    "discord-job-warning": ("warning", False),
    "discord-job-error": ("error", False),
    "discord-error": ("error", True),
    "discord-critical": ("critical", True),
}
got, texts = {}, []
for receiver in config["receivers"]:
    if receiver == {"name": "null"}:
        continue
    assert set(receiver) == {"name", "discord_configs"}, receiver
    (c,) = receiver["discord_configs"]
    assert "webhook_url" not in c, "a webhook URL is written in the config"
    folder, key = c["webhook_url_file"].rsplit("/", 1)
    assert folder == f"/etc/vm/secrets/{secret}", c["webhook_url_file"]
    got[receiver["name"]] = (key, c["send_resolved"])
    texts.append({f: c[f] for f in ("content", "title", "message")})
assert got == want, got
# The text rendered below is what every receiver is configured with.
assert all(t == texts[0] for t in texts), texts
for field, text in texts[0].items():
    open(f"{work}/{field}.text", "w").write(text)

for name in ("AlertmanagerFailedToSendAlerts", "AlertmanagerClusterFailedToSendAlerts"):
    assert stack["defaultRules"]["rules"][name] == {"create": False}, name

open(f"{work}/discord.tmpl", "w").write(stack["alertmanager"]["templateFiles"]["discord.tmpl"])
# The operator adds the mounted templates to the config in this way.
config["templates"] = [f"{work}/discord.tmpl"]
yaml.safe_dump(config, open(f"{work}/alertmanager.yaml", "w"), width=1000, sort_keys=False)

rule = next(d for d in docs if d["kind"] != "Secret" and d["kind"] != "ExternalSecret")
groups = [g for g in rule["spec"]["groups"] if g["name"] == "alert-delivery"]
assert len(groups) == 1, "alert-delivery group missing"
for r in groups[0]["rules"]:
    assert r.pop("annotations")["summary"], r["alert"]
yaml.safe_dump({"groups": groups}, open(f"{work}/rules.yaml", "w"), width=1000)
PY

"$amtool" check-config "$work/alertmanager.yaml" >/dev/null || fail "amtool refuses the config"

# route <receiver> <label>...
route() {
  local want="$1" got
  shift
  got="$("$amtool" config routes test --config.file="$work/alertmanager.yaml" "$@")"
  [ "$got" = "$want" ] || fail "$* goes to $got, not $want"
}
route null            alertname=Watchdog severity=none
route null            alertname=CPUThrottlingHigh severity=info
route null            alertname=CronJobFailed severity=info
route null            alertname=PaperTraderReconcileStale severity=info
route discord-warning alertname=KubePodCrashLooping severity=warning
route discord-warning alertname=NoSeverityAtAll
route discord-error   alertname=Something severity=error
route discord-critical alertname=NodeDown severity=critical
route discord-critical alertname=DiscordNotificationsFailing severity=critical
route discord-warning alertname=PaperTraderFillsHeld severity=warning
route discord-critical alertname=PaperTraderFillsHeld severity=critical
route discord-job-warning alertname=CronJobFailed severity=warning
route discord-job-error   alertname=PriceLoadFailed severity=error

# render <data file> <field>: the receivers' own string for that field.
render() {
  "$amtool" template render --template.glob="$work/discord.tmpl" --template.data="$1" \
    --template.text="$(cat "$work/$2.text")"
}

WORK="$work" python3 -I - <<'PY'
import json, os
link = ('https://grafana.chalupatech.com/explore?left={"datasource":"VictoriaMetrics",'
        '"queries":[{"expr":"up+%3D%3D+0","refId":"A"}],"range":{"from":"1","to":"now"}}')
def alert(status, severity, text):
    return {"status": status, "labels": {"alertname": "NodeDown", "severity": severity},
            "annotations": {"summary": "A node is down", **({"description": text} if text else {})},
            "generatorURL": link}
for name, alerts in {
    "mixed": [alert("firing", "critical", "dpi1 is down"), alert("resolved", "critical", "dpi2 is down")],
    "resolved": [alert("resolved", "warning", "")],
}.items():
    json.dump({"status": alerts[0]["status"], "alerts": alerts},
              open(f"{os.environ['WORK']}/{name}.json", "w"))
PY

# expect <data file> <field> <the whole text>
expect() {
  local got
  got="$(render "$work/$1.json" "$2")"
  [ "$got" = "$3" ] || fail "$1 $2 is:
$got
--- not:
$3"
}
link='https://grafana.chalupatech.com/explore?left=%7B%22datasource%22:%22VictoriaMetrics%22,%22queries%22:[%7B%22expr%22:%22up+%3D%3D+0%22,%22refId%22:%22A%22%7D],%22range%22:%7B%22from%22:%221%22,%22to%22:%22now%22%7D%7D'
expect mixed content 'Firing: 1  |  Resolved: 1'
expect mixed title ':fire: A node is down'
expect mixed message "[Query in Grafana]($link)
\`\`\`dpi1 is down\`\`\`
:white_check_mark: Resolved
\`\`\`dpi2 is down\`\`\`"
expect resolved content 'Firing: 0  |  Resolved: 1'
expect resolved title ':white_check_mark: A node is down'
expect resolved message "[Query in Grafana]($link)
\`\`\`No description provided\`\`\`"

cat >"$work/test.yaml" <<'YAML'
rule_files: [rules.yaml]
evaluation_interval: 1m
tests:
  # One burst, repaired by the next send.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0x10 3x50'
    alert_rule_test:
      - {eval_time: 20m, alertname: DiscordNotificationsFailing, exp_alerts: []}
      - {eval_time: 40m, alertname: DiscordNotificationsFailing, exp_alerts: []}
  # Refused at every send, 5 minutes apart.
  - interval: 5m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0+1x12'
    alert_rule_test:
      - {eval_time: 15m, alertname: DiscordNotificationsFailing, exp_alerts: []}
      - eval_time: 30m
        alertname: DiscordNotificationsFailing
        exp_alerts:
          - exp_labels: {severity: critical, integration: discord}
YAML
"$promtool" check rules "$work/rules.yaml" >/dev/null
"$promtool" test rules "$work/test.yaml"
echo "PASS: Alertmanager's Discord receivers"
