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
fail() {
  echo "FAIL: $*" >&2; exit 1
}

command -v "$amtool" >/dev/null || fail "amtool not found; set AMTOOL"
command -v "$promtool" >/dev/null || fail "promtool not found; set PROMTOOL"

# Only these templates: the whole chart needs its subcharts downloaded.
mkdir -p "$work/chart/templates"
printf 'apiVersion: v2\nname: rules\nversion: 0.0.0\n' >"$work/chart/Chart.yaml"
cp "$obs/templates/alertmanager-config.yaml" "$obs/templates/alert-rules.yaml" \
  "$obs/templates/alertmanager-discord-config.yaml" "$work/chart/templates/"
helm template rules "$work/chart" >"$work/render.yaml"

OBS="$obs" WORK="$work" python3 -I - <<'PY' || fail "the rendered config"
import json, os, subprocess, yaml
obs, work = os.environ["OBS"], os.environ["WORK"]
docs = [d for d in yaml.safe_load_all(open(f"{work}/render.yaml")) if d]
config = next(d for d in docs if d["kind"] == "Secret")["stringData"]["alertmanager.yaml"]
config = yaml.safe_load(config)
external = next(d for d in docs if d["kind"] == "ExternalSecret")
stack = yaml.safe_load(open(f"{obs}/values.yaml"))["victoria-metrics-k8s-stack"]

secret = external["spec"]["target"]["name"]
assert secret in stack["alertmanager"]["spec"]["secrets"], "Alertmanager does not mount the webhooks"
# Each file the receivers read holds the vault's webhook of its channel.
properties = {d["secretKey"]: d["remoteRef"]["property"] for d in external["spec"]["data"]}
templated = external["spec"]["target"]["template"]["data"]
for channel in ("warning", "error", "critical"):
    # What External Secrets makes of a stored URL: wait=true added to it.
    for stored, sent in (("https://h.invalid/a\n", "https://h.invalid/a?wait=true"),
                         ("https://h.invalid/a?thread_id=1", "https://h.invalid/a?thread_id=1&wait=true")):
        chart = f"{work}/url"
        os.makedirs(f"{chart}/templates", exist_ok=True)
        open(f"{chart}/Chart.yaml", "w").write("apiVersion: v2\nname: url\nversion: 0.0.0\n")
        json.dump({f"webhook_{channel}": stored}, open(f"{chart}/values.yaml", "w"))
        open(f"{chart}/templates/url.yaml", "w").write(
            "{{- with .Values }}\nurl: |-\n  " + templated[channel] + "\n{{- end }}\n")
        out = subprocess.check_output(["helm", "template", "u", chart], text=True)
        assert [d["url"] for d in yaml.safe_load_all(out) if d] == [sent], (channel, out)
    assert properties[f"webhook_{channel}"] == f"webhook_{channel}", channel
# Each receiver's channel, and whether it says that an alert has ended.
want = {
    "discord-warning": ("warning", False),
    "discord-warning-repeated": ("warning", True),
    "discord-morning-list": ("warning", False),
    "discord-job-error": ("error", False),
    "discord-error": ("error", True),
    "discord-critical": ("critical", True),
}
got, texts, morning = {}, [], None
for receiver in config["receivers"]:
    if receiver == {"name": "null"}:
        continue
    assert set(receiver) == {"name", "discord_configs"}, receiver
    (c,) = receiver["discord_configs"]
    assert "webhook_url" not in c, "a webhook URL is written in the config"
    folder, key = c["webhook_url_file"].rsplit("/", 1)
    assert folder == f"/etc/vm/secrets/{secret}", c["webhook_url_file"]
    got[receiver["name"]] = (key, c["send_resolved"])
    text = {f: c[f] for f in ("content", "title", "message")}
    if receiver["name"] == "discord-morning-list":
        morning = text
    else:
        texts.append(text)
assert got == want, got
# The mounted Secret holds what the receivers read and nothing more.
assert set(templated) == {key for key, _ in got.values()} == {p.removeprefix("webhook_") for p in properties}, sorted(templated)
assert "discord.com/api" not in open(f"{work}/render.yaml").read(), "a webhook URL is written in a template"
# The text rendered below is what every receiver is configured with, but that
# the critical one pings the channel while something fires.
critical = texts.pop([n for n in got if n != "discord-morning-list"].index("discord-critical"))
assert all(t == texts[0] for t in texts), texts
ping = "{{ if .Alerts.Firing }}@here {{ end }}"
assert critical == {**texts[0], "content": ping + texts[0]["content"]}, critical
for field, text in [*texts[0].items(), ("critical", critical["content"]), *((f"morning-{f}", t) for f, t in morning.items())]:
    open(f"{work}/{field}.text", "w").write(text)

for name in ("AlertmanagerFailedToSendAlerts", "AlertmanagerClusterFailedToSendAlerts"):
    assert stack["defaultRules"]["rules"][name] == {"create": False}, name
# A target that comes and goes is one alert (alert-triage phase-32).
assert stack["defaultRules"]["rules"]["TargetDown"] == {"spec": {"keep_firing_for": "15m"}}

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
route null alertname=Watchdog severity=none
route null alertname=CPUThrottlingHigh severity=info
route null alertname=CronJobFailed severity=info
route null alertname=PaperTraderReconcileStale severity=info
# A warning goes out at once, and into the morning list while it stands.
# How often each is sent: alertmanager-sends-test.py.
route discord-morning-list,discord-warning alertname=KubePodCrashLooping severity=warning
route discord-morning-list,discord-warning alertname=NoSeverityAtAll
route discord-morning-list,discord-warning alertname=LonghornBackupMissing severity=warning
route discord-morning-list,discord-warning-repeated alertname=SchwabRefreshTokenExpiringSoon severity=warning
route null alertname=NodeSystemSaturation severity=warning
route null alertname=NodeDiskIOSaturation severity=warning
route null alertname=WireGuardTunnelRepaired severity=warning
route discord-error alertname=Something severity=error
route discord-critical alertname=NodeDown severity=critical
route discord-warning-repeated,discord-critical alertname=DiscordNotificationsFailing severity=critical
route discord-morning-list,discord-warning alertname=PaperTraderFillsHeld severity=warning
route discord-critical alertname=PaperTraderFillsHeld severity=critical
route discord-warning alertname=CronJobFailed severity=warning
route discord-morning-list,discord-warning alertname=CronJobNotStarted severity=warning
route discord-morning-list,discord-warning alertname=VersionRolledBack severity=warning
route discord-morning-list,discord-warning alertname=AlertRuleHasNoSeries severity=warning
route discord-job-error alertname=PriceLoadFailed severity=error

# render <data file> <field>: the receivers' own string for that field.
render() {
  "$amtool" template render --template.glob="$work/discord.tmpl" --template.data="$1" \
    --template.text="$(cat "$work/$2.text")"
}

WORK="$work" python3 -I - <<'PY'
import json, os
link = ('https://grafana.chalupatech.com/explore?left={"datasource":"VictoriaMetrics",'
        '"queries":[{"expr":"up+%3D%3D+0","refId":"A"}],"range":{"from":"1","to":"now"}}')
def alert(status, severity, text, summary="A node is down"):
    return {"status": status, "startsAt": "2026-12-30T18:31:00Z", "labels": {"alertname": "NodeDown", "severity": severity},
            "annotations": {"summary": summary, **({"description": text} if text else {})},
            "generatorURL": link}
def named(summary, **labels):
    a = alert("firing", "warning", "x", summary)
    a["labels"].update(labels)
    return a
for name, alerts in {
    "mixed": [alert("firing", "critical", "not ready", "dpi1 is down"),
              alert("resolved", "critical", "not ready", "dpi2 is down")],
    "resolved": [alert("resolved", "warning", "")],
    "one": [alert("firing", "warning", "x", "Disk on dpi3 is 70% used")],
    "two": [alert("firing", "warning", "x", "Disk on dpi3 is 70% used"), alert("firing", "warning", "x", "")],
    "named": [named("One or more targets are unreachable.", namespace="schwab-ddowell", service="go-event-feed", job="go-event-feed"), named("PDB does not have enough healthy pods.", namespace="nats", poddisruptionbudget="nats", service="kube-state-metrics"), named("ArgoCD app web is Degraded", namespace="argocd", name="web", pod="argocd-application-controller-0"), named("Node dpi1:9100 disk > 85%", job="node-exporter", instance="dpi1:9100", pod="node-exporter-x", mountpoint="/var"), named("Clock is off", job="node-exporter", instance="[fe80::1%b-a]:9100"), named("Disk on dpi3 is 70% used", node="dpi3")],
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
expect mixed critical '@here Firing: 1  |  Resolved: 1'
expect mixed title ':fire: dpi1 is down'
expect mixed message "[Query in Grafana]($link)
**dpi1 is down**
\`\`\`not ready\`\`\`
:white_check_mark: Resolved
**dpi2 is down**
\`\`\`not ready\`\`\`"
expect resolved content 'Firing: 0  |  Resolved: 1'
expect resolved critical 'Firing: 0  |  Resolved: 1'
expect resolved title ':white_check_mark: A node is down'
expect resolved message "[Query in Grafana]($link)
\`\`\`No description provided\`\`\`"

expect one morning-title ':sunrise: 1 warning this morning'
expect two morning-title ':sunrise: 2 warnings this morning'
expect two morning-message '- **Disk on dpi3 is 70% used**, since Dec 30, 11:31 AM
- **NodeDown**, since Dec 30, 11:31 AM'
# A stock summary ("One or more targets are unreachable.") names nothing.
expect named morning-message '- **One or more targets are unreachable.** (schwab-ddowell/go-event-feed), since Dec 30, 11:31 AM
- **PDB does not have enough healthy pods.** (nats/nats), since Dec 30, 11:31 AM
- **ArgoCD app web is Degraded**, since Dec 30, 11:31 AM
- **Node dpi1:9100 disk > 85%** /var, since Dec 30, 11:31 AM
- **Clock is off** ([fe80::1%b-a]:9100), since Dec 30, 11:31 AM
- **Disk on dpi3 is 70% used**, since Dec 30, 11:31 AM'

# A sample a minute, as Alertmanager is scraped.
cat >"$work/test.yaml" <<'YAML'
rule_files: [rules.yaml]
evaluation_interval: 1m
tests:
  # One burst, repaired by the next send.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0x14 30x120'
    alert_rule_test:
      - {eval_time: 30m, alertname: DiscordNotificationsFailing, exp_alerts: []}
      - {eval_time: 70m, alertname: DiscordNotificationsFailing, exp_alerts: []}
  # Two bursts in an hour.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0x14 3x29 6x60'
    alert_rule_test:
      - {eval_time: 60m, alertname: DiscordNotificationsFailing, exp_alerts: []}
  # The morning list refused at all six looks.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="clientError"}'
        values: '0x3 1x4 2x4 3x4 4x4 5x4 6x60'
    alert_rule_test:
      - {eval_time: 31m, alertname: DiscordNotificationsFailing, exp_alerts: [{exp_labels: {severity: critical, integration: discord}}]}
  # Refused at every send, 5 minutes apart.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0x4 1x4 2x4 3x4 4x4 5x4 6x4 7x4 8x4 9x4 10x4 11x4 12x4 13x4 14x4 15x4 16x4 17x4 18x4 19x4 20x4 21x4 22x4 23x4 24x10'
    alert_rule_test:
      - {eval_time: 15m, alertname: DiscordNotificationsFailing, exp_alerts: []}
      - {eval_time: 40m, alertname: DiscordNotificationsFailing, exp_alerts: [{exp_labels: {severity: critical, integration: discord}}]}
      - {eval_time: 100m, alertname: DiscordNotificationsFailing, exp_alerts: [{exp_labels: {severity: critical, integration: discord}}]}
  # Short alerts, one refusal each, 12 minutes apart.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0x11 1x11 2x11 3x11 4x11 5x11 6x11 7x11 8x10'
    alert_rule_test:
      - {eval_time: 65m, alertname: DiscordNotificationsFailing, exp_alerts: [{exp_labels: {severity: critical, integration: discord}}]}
  # It ends once the refusals do.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0x4 1x4 2x4 3x4 4x4 5x4 6x4 7x4 8x100'
    alert_rule_test:
      - {eval_time: 40m, alertname: DiscordNotificationsFailing, exp_alerts: [{exp_labels: {severity: critical, integration: discord}}]}
      - {eval_time: 120m, alertname: DiscordNotificationsFailing, exp_alerts: []}
  # Three within an hour, at minutes 6, 26 and 64: across the clock's tens.
  - interval: 1m
    input_series:
      - series: 'alertmanager_notifications_failed_total{integration="discord",reason="other"}'
        values: '0x5 1x19 2x37 3x60'
    alert_rule_test:
      - {eval_time: 71m, alertname: DiscordNotificationsFailing, exp_alerts: [{exp_labels: {severity: critical, integration: discord}}]}
YAML
"$promtool" check rules "$work/rules.yaml" >/dev/null
"$promtool" test rules "$work/test.yaml"
echo "PASS: Alertmanager's Discord receivers"
