#!/usr/bin/env python3
"""A rule that reads a metric with no series cannot fire (alert-triage phase-30).

CI cannot reach the cluster, so the cluster looks: AlertRuleHasNoSeries fires
for a metric on its list that has had no series for 3 days. This checks that
the list is every metric our rules read, but those excused below, each with its
reason. It also tests that rule, the certificate and ExternalSecret alerts, and
that their scrapes keep what they read.

What it does not see: a rule whose label matchers select nothing from a metric
that has other series.

Needs helm, python3 with PyYAML and promtool (on PATH, or PROMTOOL=/path).
No cluster, no network, no listening port.
"""

import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
TEMPLATES = ROOT / "k8s/platform/observability/templates"
GUARD = "AlertRuleHasNoSeries"
TESTED = ["CertificateExpiringSoon", "CertificateExpiring30d", "ExternalSecretSyncFailure", GUARD]

# Metrics a rule reads that AlertRuleHasNoSeries does not watch, and why each
# may have no series while nothing is wrong.
EXCUSED = {
    # Appear only after an event, so a pod restart removes them until the next one.
    "eventfeed_finra_dates_incomplete_total": "a counter that appears with its first bad row",
    "eventfeed_finra_rows_skipped_total": "a counter that appears with its first bad row",
    "eventfeed_listing_rows_skipped_total": "a counter that appears with its first bad row",
    "marketstore_finra_messages_skipped_total": "a counter that appears with its first bad row",
    "marketstore_listing_messages_skipped_total": "a counter that appears with its first bad row",
    "marketstore_price_messages_skipped_total": "a counter that appears with its first bad row",
    "marketstore_price_fetches_total": "appears with the first price load applied, which a holiday weekend can put over 3 days away",
    "paper_adapter_events_dropped_total": "a counter that appears with its first dropped event",
    "paper_fills_total": "appears with a book's first fill",
    "paper_market_closed_rejects_total": "appears with the first order refused because the market is closed",
    "schwab_feed_option_fixed_run_published_chains": "appears with the process's first fixed-time option run; OptionRunMissingOrShort fires when that is missing",
    "schwab_feed_option_fixed_run_slot_timestamp_seconds": "appears with the process's first fixed-time option run; OptionRunMissingOrShort fires when that is missing",
    "schwab_feed_option_slot_not_due_timestamp_seconds": "set only on a day with no option run (weekend, holiday, early close)",
    "schwab_feed_universe_quote_passes_total": "only while the feed keeps the quotes of every listed stock (feed.universeQuotesInterval)",
    "schwab_feed_universe_quote_pass_due_timestamp_seconds": "appears with the process's first pass, which a holiday weekend can put over 3 days away",
    "schwab_feed_universe_quote_pass_whole_timestamp_seconds": "appears with the process's first whole pass; UniverseQuotesStopped fires when that is missing",
    "vector_longhorn_csi_format_failures_total": "appears with the first log line it counts",
    "vector_nats_refusals_total": "appears with the first log line it counts",
    "cnpg_monthly_plan_holds": "no row before a plan's first live rehearsal; MonthlyPlanNotRehearsed fires when a deployed plan has none",
    "cnpg_monthly_plan_passed_at": "as cnpg_monthly_plan_holds",
    "cnpg_monthly_plan_stopped": "as cnpg_monthly_plan_holds",
    # kube-state-metrics exports these only while the state holds.
    "kube_job_failed": "only while a failed Job exists",
    "kube_pod_container_status_waiting_reason": "only while a container waits",
    "kube_pod_container_status_last_terminated_reason": "only for a container that has been restarted",
    "kube_pod_container_status_last_terminated_timestamp": "only for a container that has been restarted",
    # Known to have no series: their rules cannot fire.
    "schwab_auth_refresh_total": "the refresh runs in a CronJob nobody scrapes; alert-triage phase-25 owns both rules",
    "schwab_auth_last_successful_refresh_timestamp_seconds": "the refresh runs in a CronJob nobody scrapes; alert-triage phase-25 owns both rules",
}

KEYWORDS = {
    "and",
    "or",
    "unless",
    "on",
    "ignoring",
    "group_left",
    "group_right",
    "by",
    "without",
    "offset",
    "bool",
    "atan2",
    "inf",
    "nan",
}


def fail(message):
    print("FAIL: " + message, file=sys.stderr)
    sys.exit(1)


def metrics(expr):
    """The metric names a PromQL expression selects."""
    assert "__name__" not in expr, "a selector by __name__ cannot be read here: %s" % expr
    e = re.sub(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'', '""', expr)
    e = re.sub(r"#.*", "", e)
    for brace in re.finditer(r"\{", e):
        word = re.search(r"[a-zA-Z0-9_:]*$", e[: brace.start()].rstrip()).group()
        assert word and word.lower() not in KEYWORDS, (
            "a selector with no metric name before it cannot be read here: %s" % expr
        )
    e = re.sub(r"\{[^{}]*\}", "", e)
    e = re.sub(r"\[[^\]]*\]", "", e)
    e = re.sub(r"\b(by|without|on|ignoring|group_left|group_right)\s*\([^()]*\)", " ", e)
    e = re.sub(r"\boffset\s+-?([0-9]+[smhdwy])+", " ", e)
    found = set()
    # A name followed by "(" is a function, and one starting with a digit a number.
    for name, call in re.findall(r"(?<![0-9a-zA-Z_:.$])([a-zA-Z_:][a-zA-Z0-9_:]*)(\s*\()?", e):
        if not call and name.lower() not in KEYWORDS:
            found.add(name)
    return found


assert metrics(
    'sum by (a, b) (rate(x_total{job="y(z)"}[5m] offset 1h)) > 0.5 and on (a) label_replace(up, "c", "$1", "d", "(.+)") == bool 1e3'
) == {"x_total", "up"}
for unreadable in ('{"quoted_metric"} > 0', 'up and {job="x"}', 'sum({job="x"})'):
    try:
        metrics(unreadable)
    except AssertionError:
        continue
    raise AssertionError("read a selector with no metric name: " + unreadable)


def main():
    promtool = os.environ.get("PROMTOOL", "promtool")
    if not shutil.which(promtool):
        fail("promtool not found; set PROMTOOL")
    with tempfile.TemporaryDirectory(prefix="alert-series.") as tmp:
        work = pathlib.Path(tmp)
        (work / "chart/templates").mkdir(parents=True)
        (work / "chart/Chart.yaml").write_text("apiVersion: v2\nname: rules\nversion: 0.0.0\n")
        for name in ["alert-rules.yaml", "alertmanager-config.yaml", "controller-scrapes.yaml"]:
            shutil.copy(TEMPLATES / name, work / "chart/templates" / name)
        # stderr is left alone, so that a template error is shown.
        render = subprocess.run(
            ["helm", "template", "rules", str(work / "chart")], stdout=subprocess.PIPE, text=True, check=True
        ).stdout
        docs = [d for d in yaml.safe_load_all(render) if d]
        rules = {
            r.get("alert") or r.get("record"): r
            for d in docs
            if d["kind"] == "VMRule"
            for g in d["spec"]["groups"]
            for r in g["rules"]
        }

        read = {}
        for name, rule in rules.items():
            if name != GUARD:
                for metric in metrics(rule["expr"]):
                    read.setdefault(metric, set()).add(name)
        watched = re.findall(r"absent\(([a-zA-Z_:][a-zA-Z0-9_:]*)\)", rules[GUARD]["expr"])
        stale = sorted(set(EXCUSED) - set(read))
        if stale:
            fail("excused, but no rule reads them: %s" % stale)
        both = sorted(set(EXCUSED) & set(watched))
        if both:
            fail("excused and watched: %s" % both)
        if sorted(watched) != sorted(set(watched)):
            fail("a metric is listed twice in %s" % GUARD)
        unwatched = {m: sorted(read[m]) for m in set(read) - set(watched) - set(EXCUSED)}
        if unwatched:
            fail(
                "a rule reads a metric nothing watches: %s. Add each to the list in %s (alert-rules.yaml), or to "
                "EXCUSED here with why it may have no series." % (unwatched, GUARD)
            )
        unread = sorted(set(watched) - set(read))
        if unread:
            fail("%s watches metrics no rule reads: %s" % (GUARD, unread))
        print(
            "%d metrics read by %d rules: %d watched, %d excused"
            % (len(read), len(rules) - 1, len(watched), len(EXCUSED))
        )

        # Each controller's scrape keeps what its alerts read, under the object's own namespace.
        kept = {}
        for d in docs:
            if d["kind"] == "VMPodScrape":
                for endpoint in d["spec"]["podMetricsEndpoints"]:
                    assert endpoint["honorLabels"] is True, (
                        "%s: namespace would be the controller's" % d["metadata"]["name"]
                    )
                    (keep,) = [c for c in endpoint["metricRelabelConfigs"] if c["action"] == "keep"]
                    kept[d["metadata"]["name"]] = keep["regex"]
        for alert, scrape in [
            ("CertificateExpiringSoon", "cert-manager"),
            ("CertificateExpiring30d", "cert-manager"),
            ("ExternalSecretSyncFailure", "external-secrets"),
        ]:
            for metric in metrics(rules[alert]["expr"]):
                assert re.fullmatch(kept[scrape], metric), "%s drops %s, which %s reads" % (scrape, metric, alert)

        # With no current samples every metric looks absent.
        config = yaml.safe_load(next(d for d in docs if d["kind"] == "Secret")["stringData"]["alertmanager.yaml"])
        muted = [
            m
            for i in config["inhibit_rules"]
            if "alertname = MetricsPipelineStale" in i["source_matchers"]
            for m in i["target_matchers"]
        ]
        assert any(re.search(r"\b%s\b" % GUARD, m) for m in muted), "%s is not muted by MetricsPipelineStale" % GUARD

        # kube-state-metrics away is told by TargetDown, not by each rule that fires when one of its series is gone.
        gate = r"\s*and on \(\)\s*count\(kube_cronjob_created\)"
        inner = r"(?:[\w\s,)]*\()*\s*kube_"  # also inside other functions and brackets
        # These two come after an hour or more: a second word about a loss that lasts.
        told_apart = {GUARD, "BackupsUnhealthy", "LonghornBackupUnwatched"}
        for name in sorted(set(rules) - told_apart):
            expr = rules[name]["expr"]
            if len(re.findall(r"\babsent\w*\(" + inner, expr)) != len(re.findall(r"absent\(kube_[^)]*\)" + gate, expr)):
                fail(
                    "%s fires when kube-state-metrics is down: write `absent(...) and on () count(kube_cronjob_created)`"
                    % name
                )
            # VictoriaMetrics counts a new series from 0: a new kube-state-metrics pod would be a change in every one.
            if re.search(r"\b(increase|changes|deriv|i?delta|i?rate|resets|rollup)\w*\(" + inner, expr):
                fail(
                    "%s counts changes in a kube-state-metrics series; compare with min_over_time() as PodCrashLooping does"
                    % name
                )

        # One message per metric, or Discord cuts an exporter-wide loss short.
        (route,) = [r for r in config["route"]["routes"] if "alertname = %s" % GUARD in r.get("matchers", [])]
        assert "metric" in route["group_by"], "%s is not grouped by metric" % GUARD

        picked = []
        for name in TESTED:
            rule = dict(rules[name])
            assert rule.pop("annotations")["summary"]
            picked.append(rule)
        (work / "rules.yaml").write_text(
            yaml.safe_dump({"groups": [{"name": "series", "rules": picked}]}, width=100000)
        )
        shutil.copy(ROOT / "scripts/ci-tests/alert-series.test.yaml", work / "test.yaml")

        # AlertRuleHasNoSeries: two metrics that have no series are told after 3 days, the rest are not.
        gone = sorted(watched)[:2]
        samples = 4 * 24 * 12
        guard_test = {
            "rule_files": ["rules.yaml"],
            "evaluation_interval": "1h",
            "tests": [
                {
                    "name": "a metric with no series for 3 days",
                    "interval": "5m",
                    "input_series": [
                        {"series": m + '{job="x"}', "values": "1x%d" % samples} for m in watched if m not in gone
                    ],
                    "alert_rule_test": [
                        {"eval_time": "70h", "alertname": GUARD, "exp_alerts": []},
                        {
                            "eval_time": "74h",
                            "alertname": GUARD,
                            "exp_alerts": [{"exp_labels": {"severity": "warning", "metric": m}} for m in gone],
                        },
                    ],
                }
            ],
        }
        (work / "guard.yaml").write_text(yaml.safe_dump(guard_test))

        for args in (["check", "rules", "rules.yaml"], ["test", "rules", "test.yaml", "guard.yaml"]):
            subprocess.run([promtool, *args], cwd=work, check=True)
    print("PASS: every metric read is watched or excused; certificate, ExternalSecret and no-series alerts")


if __name__ == "__main__":
    main()
