#!/usr/bin/env python3
"""What Alertmanager sends, and how often (alert-triage phase-32).

Runs the real program on the rendered alertmanager-config.yaml with its hours
made seconds, a stand-in for Discord, and alerts that fire, end and fire again.
It runs the image the cluster runs, which also shows that the image has the
time zone of the morning list: without it Alertmanager refuses the whole config.

Needs helm, PyYAML and docker. ALERTMANAGER=/path runs a program instead.
"""

import collections, copy, datetime, http.server, json, os, pathlib, re, subprocess, sys, tempfile, threading, time
import urllib.request

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
OBS = ROOT / "k8s/platform/observability"
IMAGE = "prom/alertmanager:v0.28.1"
PORT, HOOK = 19093, 19094
# Every duration of the config, as the test runs it. One that is not here fails.
SHORT = {"30s": "1s", "1m": "1s", "5m": "1s", "10m": "1s", "4h": "6s", "12h": "1h", "8760h": "1h"}
REMINDED = 9  # seconds: past "4h", so a reminder has come


def render(work, window):
    chart = work / "chart"
    (chart / "templates").mkdir(parents=True, exist_ok=True)
    (chart / "Chart.yaml").write_text("apiVersion: v2\nname: c\nversion: 0.0.0\n")
    (chart / "templates/c.yaml").write_text((OBS / "templates/alertmanager-config.yaml").read_text())
    doc = yaml.safe_load(subprocess.check_output(["helm", "template", "c", str(chart)], text=True))
    config = yaml.safe_load(doc["stringData"]["alertmanager.yaml"])

    written = copy.deepcopy(config)

    def shorten(route):
        for k in ("group_wait", "group_interval", "repeat_interval"):
            if k in route:
                route[k] = SHORT[route[k]]
        for r in route.get("routes", []):
            shorten(r)

    shorten(config["route"])
    for r in config["receivers"]:
        for c in r.get("discord_configs", []):
            (work / r["name"]).write_text(f"http://127.0.0.1:{HOOK}/{r['name']}")
            c["webhook_url_file"] = str(work / r["name"])
    (listed,) = [r for r in written["route"]["routes"] if r["receiver"] == "discord-morning-list"]
    assert listed["group_interval"] == "5m", (
        "six looks in 30 minutes: failures in three 10-minute spans, which DiscordNotificationsFailing needs"
    )
    assert listed["repeat_interval"] == "12h", "a list that has not changed is due again the next morning"
    (times,) = config["time_intervals"][0]["time_intervals"]
    assert times == {"times": [{"start_time": "07:00", "end_time": "07:30"}], "location": "America/Denver"}, times
    times["times"] = [window]
    stack = yaml.safe_load((OBS / "values.yaml").read_text())["victoria-metrics-k8s-stack"]
    (work / "discord.tmpl").write_text(stack["alertmanager"]["templateFiles"]["discord.tmpl"])
    config["templates"] = [str(work / "discord.tmpl")]
    (work / "am.yaml").write_text(yaml.safe_dump(config, width=1000))
    for f in work.rglob("*"):
        f.chmod(0o755 if f.is_dir() else 0o644)
    work.chmod(0o755)


class Run:
    """One Alertmanager, and what reached each receiver. Discord refuses the first message to each of `refuse`."""

    def __init__(self, window, refuse=()):
        self.window, self.got, self.refuse, self.refused = window, collections.defaultdict(list), set(refuse), []

    def __enter__(self):
        got, refuse, refused = self.got, self.refuse, self.refused

        class Hook(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                to = self.path.strip("/")
                if to in refuse:
                    refuse.remove(to)
                    refused.append(to)
                    self.send_response(429)
                else:
                    got[to].append(body)
                    self.send_response(204)
                self.end_headers()

            def log_message(self, *a):
                pass

        self.hook = http.server.ThreadingHTTPServer(("127.0.0.1", HOOK), Hook)
        threading.Thread(target=self.hook.serve_forever, daemon=True).start()
        self.tmp = tempfile.TemporaryDirectory()
        work = pathlib.Path(self.tmp.name).resolve()
        render(work, self.window)
        flags = [f"--config.file={work}/am.yaml", f"--web.listen-address=127.0.0.1:{PORT}", "--cluster.listen-address="]
        if os.environ.get("ALERTMANAGER"):
            cmd = [os.environ["ALERTMANAGER"], *flags, f"--storage.path={work}/data"]
        else:
            subprocess.run(["docker", "rm", "-f", "am-sends-test"], capture_output=True)  # an aborted run's
            cmd = [
                "docker",
                "run",
                "--rm",
                "--name",
                "am-sends-test",
                "--network",
                "host",
                "-v",
                f"{work}:{work}:ro",
                IMAGE,
                *flags,
                "--storage.path=/tmp/am",
            ]
        self.log = (
            open(ROOT / "am-sends-test.log", "w+") if os.environ.get("KEEP_LOG") else tempfile.TemporaryFile("w+")
        )
        self.am = subprocess.Popen(cmd, stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(240):
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{PORT}/-/ready", timeout=1)
                return self
            except OSError:
                if self.am.poll() is not None:
                    break
                time.sleep(0.5)
        self.log.seek(0)
        self.__exit__()
        sys.exit("FAIL: Alertmanager did not start:\n" + self.log.read()[-3000:])

    def __exit__(self, *a):
        self.am.terminate()
        self.am.wait(30)
        self.hook.shutdown()
        self.hook.server_close()
        self.tmp.cleanup()

    def post(self, *alerts, end=False):
        now = datetime.datetime.now(datetime.timezone.utc)
        body = [
            {
                "labels": a,
                "annotations": {"summary": a.get("summary", a["alertname"])},
                # Not earlier: an alert older than group_wait is sent without waiting for the rest of its group.
                "startsAt": now.isoformat(),
                "endsAt": (now if end else now + datetime.timedelta(hours=1)).isoformat(),
            }
            for a in alerts
        ]
        req = urllib.request.Request(
            f"http://127.0.0.1:{PORT}/api/v2/alerts", json.dumps(body).encode(), {"Content-Type": "application/json"}
        )
        urllib.request.urlopen(req, timeout=5).read()

    def sent(self, receiver, name):
        """(firing, ended) messages about one alert."""
        mine = [m["embeds"][0]["title"] for m in self.got[receiver] if name in m["embeds"][0]["title"]]
        ended = sum(":white_check_mark:" in t for t in mine)
        return len(mine) - ended, ended


def check(what, got, want):
    if not (want(got) if callable(want) else got == want):
        sys.exit(f"FAIL: {what}: {got}")
    print(f"ok: {what}: {got}")


W = {"alertname": "AWarning", "namespace": "n", "severity": "warning"}
JOB = {"alertname": "CronJobFailed", "namespace": "n", "severity": "warning", "job_name": "j-1", "created_day": "1"}
BOARD = {"alertname": "NodeSystemSaturation", "namespace": "n", "severity": "warning"}
LOGIN = {"alertname": "SchwabRefreshTokenExpiringSoon", "namespace": "n", "severity": "warning"}
ERROR = {"alertname": "AnError", "namespace": "n", "severity": "error"}
CRITICAL = {"alertname": "ACritical", "namespace": "n", "severity": "critical"}
REFUSED = {"alertname": "DiscordNotificationsFailing", "severity": "critical"}
PAPER = {"alertname": "PaperTraderReconcileStale", "namespace": "n", "severity": "critical", "book_id": "b"}
PAPER_W = {"alertname": "PaperTraderFillsHeld", "namespace": "n", "severity": "warning", "book_id": "b"}
NODE_W = {"alertname": "NodeWarning", "namespace": "n", "severity": "warning", "node": "x"}
NODE_DOWN = {"alertname": "NodeDown", "severity": "critical", "node": "x"}
KSM_DOWN = {"alertname": "TargetDown", "namespace": "o", "severity": "warning", "job": "kube-state-metrics"}
KSM_BLIND = {"alertname": "SharadarUpdateMissing", "namespace": "sharadar", "severity": "warning"}
ALL = (W, JOB, BOARD, LOGIN, ERROR, CRITICAL, REFUSED, PAPER, PAPER_W)
REPEATED = lambda g: g[0] >= 2 and g[1] == 0

hour = datetime.datetime.now(datetime.timezone.utc).hour
far = (hour - 7 + 12) % 24  # about 12 hours from now in Denver, in winter and summer
with Run({"start_time": f"{far:02d}:00", "end_time": f"{far:02d}:10"}) as r:
    r.post(*ALL)
    time.sleep(REMINDED)
    check("a warning is told once", r.sent("discord-warning", "AWarning"), (1, 0))
    check("a failed Job is told once", r.sent("discord-warning", "CronJobFailed"), (1, 0))
    check("a paper book's warning is told once", r.sent("discord-warning", "PaperTraderFillsHeld"), (1, 0))
    check("the login has reminders", r.sent("discord-warning-repeated", "SchwabRefreshTokenExpiringSoon"), REPEATED)
    check("an error has reminders", r.sent("discord-error", "AnError"), REPEATED)
    check("a critical has reminders", r.sent("discord-critical", "ACritical"), REPEATED)
    check("a paper book's critical has reminders", r.sent("discord-critical", "PaperTraderReconcileStale"), REPEATED)
    check(
        "refused messages are told on both channels",
        [r.sent(c, "DiscordNotificationsFailing") for c in ("discord-warning-repeated", "discord-critical")],
        lambda g: all(map(REPEATED, g)),
    )
    check("nobody is told of a busy node", [c for c in r.got if r.sent(c, "NodeSystemSaturation") != (0, 0)], [])
    check("no morning list outside its window", len(r.got["discord-morning-list"]), 0)
    r.post(*ALL, end=True)
    time.sleep(4)
    check("a warning that ends says nothing", r.sent("discord-warning", "AWarning"), (1, 0))
    for c, n in (
        ("discord-warning-repeated", "SchwabRefreshTokenExpiringSoon"),
        ("discord-error", "AnError"),
        ("discord-critical", "ACritical"),
    ):
        check(f"{n} says that it ended", r.sent(c, n)[1], 1)
    r.post(W)
    time.sleep(4)
    check("a warning that comes back is told again", r.sent("discord-warning", "AWarning"), (2, 0))

    # The known gap: ended while inhibited, so its return is for the morning list.
    r.post(NODE_W)
    time.sleep(3)
    r.post(NODE_DOWN)
    time.sleep(3)
    r.post(NODE_W, end=True)
    time.sleep(3)
    r.post(NODE_DOWN, end=True)
    time.sleep(3)
    r.post(NODE_W)
    time.sleep(4)
    check(
        "a warning that ended while its node was down is not told at once",
        r.sent("discord-warning", "NodeWarning"),
        (1, 0),
    )

    # kube-state-metrics down: one message, and what still stands is told once it is back.
    r.post(KSM_DOWN)
    time.sleep(3)
    r.post(KSM_BLIND)
    time.sleep(4)
    check("kube-state-metrics down is told", r.sent("discord-warning", "TargetDown"), (1, 0))
    check("a rule that only misses its series is not", r.sent("discord-warning", "SharadarUpdateMissing"), (0, 0))
    r.post(KSM_DOWN, end=True)
    time.sleep(4)
    check("it is told if it stands after that", r.sent("discord-warning", "SharadarUpdateMissing"), (1, 0))

PDB = {"alertname": "APdb", "namespace": "n", "severity": "warning", "poddisruptionbudget": "b1[z-a", "service": "ksm"}
with Run({"start_time": "00:00", "end_time": "24:00"}, refuse=["discord-morning-list"]) as r:
    r.post(*ALL, PDB)
    time.sleep(REMINDED)
    check("Discord refused the first morning list", r.refused, ["discord-morning-list"])
    check("one morning list all the same", len(r.got["discord-morning-list"]), 1)
    (embed,) = r.got["discord-morning-list"][0]["embeds"]
    check("its title", embed["title"], ":sunrise: 4 warnings this morning")
    check(
        "what it lists",
        sorted(re.sub(r", since \w+ \d+, \d+:\d\d [AP]M$", ", since T", x) for x in embed["description"].splitlines()),
        [
            "- **APdb** (n/b1[z-a), since T",
            "- **AWarning**, since T",
            "- **PaperTraderFillsHeld**, since T",
            "- **SchwabRefreshTokenExpiringSoon**, since T",
        ],
    )
    check("the warning itself is told as well", r.sent("discord-warning", "AWarning"), (1, 0))

with Run({"start_time": "00:00", "end_time": "24:00"}) as r:
    r.post(JOB, BOARD, ERROR, CRITICAL)
    time.sleep(4)
    check("no morning list when no warning stands", len(r.got["discord-morning-list"]), 0)
print("PASS: what Alertmanager sends")
