#!/usr/bin/env python3
"""Runs k8s/platform/observability/files/grafana-private-org.sh against a
stand-in OpenBao and Grafana, and checks what it wrote, what it refuses and
that no secret reaches its output or a command line.

The stand-in behaves as Grafana 12.4 does where the script depends on it: a
request acts on the organization named by X-Grafana-Org-Id, and on the main
one without it. Needs sh, curl and jq. Run: python3 scripts/ci-tests/grafana-private-org-test.py
"""

import base64
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "k8s/platform/observability/files/grafana-private-org.sh"
DASHBOARD = ROOT / "k8s/platform/observability/files/private-orgs/schwab-account.json"
MONTHLY = DASHBOARD.with_name("monthly-ranking.json")
TEMPLATE = ROOT / "k8s/platform/observability/templates/grafana-private-org.yaml"
# The characters curl's config syntax and JSON both treat specially.
ADMIN_PASSWORD = 'ad"min\\pa:ss $HOME'
DB_PASSWORD = 'db"pass\\word'
KV = "/v1/secret/data/"
DB_PATH = "schwab-ddowell/timescaledb/grafana_schwab_ddowell"

METRICS_OK = {"frames": [{"schema": {}, "data": {"values": [[1797693408000], [60]]}}]}
METRICS_BAD = {
    "unreachable": {"error": "connection refused", "frames": []},
    "an error beside a sample": {"error": "partial answer", **METRICS_OK},
    "no frame": {"frames": []},
    "a frame without a sample": {"frames": [{"schema": {}, "data": {"values": []}}]},
    "empty columns": {"frames": [{"schema": {}, "data": {"values": [[], []]}}]},
}


class World:
    """The state behind both stand-ins."""

    def __init__(self):
        self.orgs = {1: "Main Org."}
        self.next_org = 2
        self.datasources = {}
        self.dashboards = {}
        self.prefs = {}
        self.logins_refused = 0
        self.unreadable = 0
        self.db_login = None  # who the database says is connected, when not the datasource's user
        self.metrics = [METRICS_OK]  # the store's answers in turn, the last one repeated
        self.ignore_org_header = False
        self.secrets = {
            "platform/grafana/admin-password": {"admin-user": "admin", "admin-password": ADMIN_PASSWORD},
            DB_PATH: {"password": DB_PASSWORD},
        }
        self.writes = []
        self.probes = []


def handler(world):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def answer(self, status, body):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def handle_any(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length)) if length else None
            if self.path.startswith("/v1/"):
                return self.bao(body)
            return self.grafana(body)

        do_GET = do_POST = do_PUT = do_PATCH = handle_any

        def bao(self, body):
            if self.path == "/v1/auth/kubernetes/login":
                if world.logins_refused:
                    world.logins_refused -= 1
                    return self.answer(400, {"errors": ["invalid role name"]})
                if body != {"role": "grafana-private-org-role", "jwt": "the-jwt"}:
                    return self.answer(403, {"errors": ["wrong login"]})
                return self.answer(200, {"auth": {"client_token": "bao-token"}})
            if self.headers.get("X-Vault-Token") != "bao-token":
                return self.answer(403, {"errors": ["permission denied"]})
            secret = world.secrets.get(self.path[len(KV) :])
            if secret is None:
                return self.answer(404, {"errors": []})
            return self.answer(200, {"data": {"data": secret}})

        def grafana(self, body):
            if self.path == "/api/health":
                return self.answer(200, {"database": "ok"})
            want = base64.b64encode(f"admin:{ADMIN_PASSWORD}".encode()).decode()
            if self.headers.get("Authorization") != f"Basic {want}":
                return self.answer(401, {"message": "Invalid username or password"})
            org = 1 if world.ignore_org_header else int(self.headers.get("X-Grafana-Org-Id") or 1)
            if self.command != "GET":
                world.writes.append((org, self.command, self.path))
            if self.path.startswith("/api/orgs/name/"):
                for number, name in world.orgs.items():
                    if self.path.rsplit("/", 1)[1] == name:
                        return self.answer(200, {"id": number, "name": name})
                return self.answer(404, {"message": "Organization not found"})
            if self.path == "/api/orgs" and self.command == "POST":
                number, world.next_org = world.next_org, world.next_org + 1
                world.orgs[number] = body["name"]
                return self.answer(200, {"orgId": number, "message": "Organization created"})
            if self.path == "/api/org":
                return self.answer(200, {"id": org, "name": world.orgs[org]})
            if self.path == "/api/ds/query":
                world.writes.pop()  # a read, though it is a POST
                query = body["queries"][0]
                if self.headers.get("X-Grafana-NoCache") != "true":
                    return self.answer(500, {"message": "answered from the cache"})
                source = world.datasources[(org, query["datasource"]["uid"])]
                if source["type"] == "prometheus":
                    if query["expr"] != "count(up)" or source["url"] != "http://metrics:8428":
                        return self.answer(400, {"message": f"not modelled: {query['expr']} at {source['url']}"})
                    answer = world.metrics.pop(0) if len(world.metrics) > 1 else world.metrics[0]
                    return self.answer(200, {"results": {"A": answer}})
                world.probes.append(query["rawSql"])
                login = world.db_login or source["user"]
                reads = not world.unreadable
                world.unreadable = max(0, world.unreadable - 1)
                return self.answer(200, {"results": {"A": {"frames": [{"data": {"values": [[login], [reads]]}}]}}})
            if self.path.startswith("/api/datasources"):
                key = (org, self.path.rsplit("/", 1)[1] if "/uid/" in self.path else body["uid"])
                if self.command == "GET":
                    return self.answer(200 if key in world.datasources else 404, {"message": "Data source not found"})
                if self.command == "POST" and key in world.datasources:
                    return self.answer(409, {"message": "data source with the same name already exists"})
                world.datasources[key] = body
                return self.answer(200, {"message": "ok"})
            if self.path == "/api/dashboards/db":
                world.dashboards[(org, body["dashboard"]["uid"])] = body
                return self.answer(200, {"uid": body["dashboard"]["uid"], "status": "success"})
            if self.path == "/api/org/preferences" and self.command == "PATCH":
                world.prefs[org] = body
                return self.answer(200, {"message": "Preferences updated"})
            return self.answer(500, {"message": f"not modelled: {self.command} {self.path}"})

    return Handler


class PrivateOrg(unittest.TestCase):
    def setUp(self):
        self.world = World()
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler(self.world))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        (self.tmp / "jwt").write_text("the-jwt\n")
        # curl and jq record their arguments, as a process list would show them.
        (self.tmp / "bin").mkdir()
        (self.tmp / "args").touch()
        for tool in ("curl", "jq"):
            shim = self.tmp / "bin" / tool
            shim.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" >>"{self.tmp}/args"\nexec "{shutil.which(tool)}" "$@"\n')
            shim.chmod(0o755)

    def run_script(self, **env):
        url = f"http://127.0.0.1:{self.server.server_port}"
        base = {
            "PATH": f"{self.tmp}/bin:{os.environ['PATH']}",
            "TMPDIR": str(self.tmp),
            "NO_PROXY": "*",
            "GRAFANA_URL": url,
            "BAO_ADDR": url,
            "SA_TOKEN_FILE": str(self.tmp / "jwt"),
            "WAIT_TRIES": "3",
            "WAIT_SECONDS": "0",
            "ORG_NAME": "schwab-ddowell",
            "ORG_ID": "2",
            "DS_UID": "schwab-account",
            "DS_NAME": "Schwab Account",
            "DB_URL": "db:5432",
            "DB_NAME": "market",
            "DB_TABLES": "account_snapshots orders",
            "METRICS_UID": "VictoriaMetrics",
            "METRICS_URL": "http://metrics:8428",
            "DB_USER": "grafana_schwab_ddowell",
            "DB_KV_PATH": DB_PATH,
            "DASHBOARD_FILES": f"{DASHBOARD} {MONTHLY}",
        }
        done = subprocess.run(["sh", str(SCRIPT)], env={**base, **env}, capture_output=True, text=True, timeout=60)
        seen = done.stdout + done.stderr + (self.tmp / "args").read_text()
        held = [v for secret in self.world.secrets.values() for k, v in secret.items() if k != "admin-user" and v]
        basic = base64.b64encode(f"admin:{ADMIN_PASSWORD}".encode()).decode()
        for secret in (*held, basic, "bao-token", "the-jwt"):
            self.assertNotIn(secret, seen)
            self.assertNotIn(json.dumps(secret)[1:-1], seen)
        self.assertEqual([p.name for p in self.tmp.glob("tmp.*")], [], "the work directory was left behind")
        return done

    def assert_fails(self, done, text):
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn(text, done.stderr)

    def test_first_run_makes_everything_in_the_new_organization_only(self):
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("organization schwab-ddowell: created, id 2", done.stdout)
        source = self.world.datasources[(2, "schwab-account")]
        self.assertEqual(source["user"], "grafana_schwab_ddowell")
        self.assertEqual(source["secureJsonData"], {"password": DB_PASSWORD})
        self.assertEqual(source["jsonData"]["database"], "market")
        metrics = self.world.datasources[(2, "VictoriaMetrics")]
        self.assertEqual(
            (metrics["type"], metrics["url"], metrics["isDefault"]), ("prometheus", "http://metrics:8428", False)
        )
        sent = self.world.dashboards[(2, "schwab-account")]
        self.assertTrue(sent["overwrite"])
        used = set(
            re.findall(r'"uid": "([^"]+)"', json.dumps([p.get("datasource") for p in sent["dashboard"]["panels"]]))
        )
        self.assertEqual(
            {(2, uid) for uid in used}, set(self.world.datasources), "a panel's datasource is not made here"
        )
        self.assertIsNone(sent["dashboard"]["id"])
        self.assertEqual(sent["dashboard"]["panels"], json.loads(DASHBOARD.read_text())["panels"])
        monthly = self.world.dashboards[(2, "monthly-ranking")]
        self.assertEqual(monthly["dashboard"]["panels"], json.loads(MONTHLY.read_text())["panels"])
        self.assertEqual(set(self.world.dashboards), {(2, "schwab-account"), (2, "monthly-ranking")})
        self.assertEqual(self.world.prefs, {2: {"homeDashboardUID": "schwab-account"}})
        self.assertEqual([w for w in self.world.writes if w[0] == 1], [(1, "POST", "/api/orgs")])

    def test_second_run_updates_in_place(self):
        self.run_script()
        self.world.secrets[DB_PATH] = {"password": "rotated"}
        done = self.run_script(ORG_ID="2")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(self.world.orgs), 2)
        self.assertEqual(self.world.datasources[(2, "schwab-account")]["secureJsonData"], {"password": "rotated"})

    def test_waits_for_the_openbao_role_and_the_database_login(self):
        self.world.logins_refused = 2
        self.world.unreadable = 2
        self.assertEqual(self.run_script().returncode, 0)

    def test_waits_for_the_metrics_store(self):
        self.world.metrics = [*METRICS_BAD.values(), METRICS_OK]
        self.assertEqual(self.run_script(WAIT_TRIES="6").returncode, 0)
        self.assertIn((2, "schwab-account"), self.world.dashboards)

    def test_writes_no_dashboard_while_the_metrics_store_has_nothing(self):
        for name, answer in METRICS_BAD.items():
            with self.subTest(name):
                self.world.metrics = [answer]
                self.assert_fails(self.run_script(), "the metrics store behind VictoriaMetrics: not ready")
                self.assertEqual((self.world.dashboards, self.world.prefs), ({}, {}))

    def test_fails_and_writes_no_dashboard_when_the_tables_stay_unreadable(self):
        self.world.unreadable = 99
        self.assert_fails(self.run_script(), "the database login grafana_schwab_ddowell to read its tables: not ready")
        self.assertEqual(self.world.dashboards, {})
        self.assertIn("string_to_array('account_snapshots orders', ' ')", self.world.probes[0])

    def test_another_database_login_gets_no_dashboard(self):
        self.world.db_login = "postgres"
        self.assert_fails(self.run_script(), "the database login grafana_schwab_ddowell to read its tables: not ready")
        self.assertEqual(self.world.dashboards, {})

    def test_an_empty_list_of_tables_stops_it_at_once(self):
        self.assert_fails(self.run_script(DB_TABLES=""), "name the tables the login must read")
        self.assertEqual(self.world.writes, [])

    def test_no_dashboards_stops_it_at_once(self):
        self.assert_fails(self.run_script(DASHBOARD_FILES=""), "name the dashboards")
        self.assertEqual(self.world.writes, [])

    def test_the_job_names_every_private_dashboard_and_mounts_it(self):
        text = TEMPLATE.read_text()
        files = re.search(r'name: DASHBOARD_FILES\n +value: "(.*)"', text).group(1).split()
        self.assertEqual(files[0], "/config/schwab-account.json", "the first is the home page")
        self.assertEqual({pathlib.Path(f).name for f in files}, {p.name for p in DASHBOARD.parent.glob("*.json")})
        for name in (pathlib.Path(f).name for f in files):
            self.assertIn(f'{{{{ .Files.Get "files/private-orgs/{name}" | indent 4 }}}}', text)

    def test_another_id_than_org_mapping_names_fails_before_any_write_to_it(self):
        self.world.orgs = {1: "Main Org.", 5: "schwab-ddowell"}
        self.assert_fails(self.run_script(ORG_ID="2"), "has id 5, but ORG_ID says 2")
        self.assertEqual(self.world.writes, [])

    def test_a_rebuilt_grafana_that_numbers_it_differently_gets_no_datasource(self):
        self.world.next_org = 7
        self.assert_fails(self.run_script(ORG_ID="2"), "has id 7, but ORG_ID says 2")
        self.assertEqual(self.world.writes, [(1, "POST", "/api/orgs")])
        # A second run finds that organization and makes no other.
        self.assert_fails(self.run_script(ORG_ID="2"), "has id 7")
        self.assertEqual(len(self.world.orgs), 2)

    def test_refuses_to_run_without_the_id(self):
        done = self.run_script(ORG_ID="")
        self.assert_fails(done, "set grafanaPrivateOrg.id")
        self.assertEqual(self.world.orgs, {1: "Main Org."})

    def test_never_writes_to_the_main_organization(self):
        self.world.orgs = {1: "schwab-ddowell"}
        self.assert_fails(self.run_script(), "is the main organization")
        self.assertEqual(self.world.writes, [])

    def test_stops_when_grafana_acts_in_another_organization(self):
        self.world.orgs[2] = "schwab-ddowell"
        self.world.ignore_org_header = True
        self.assert_fails(self.run_script(), "answered for another organization")
        self.assertEqual(self.world.writes, [])

    def test_a_missing_or_empty_database_password_fails_before_grafana(self):
        del self.world.secrets[DB_PATH]
        self.assert_fails(self.run_script(), "seed it")
        self.world.secrets[DB_PATH] = {"password": ""}
        self.assert_fails(self.run_script(), "has no password property")
        self.assertEqual(self.world.writes, [])

    def test_a_refused_admin_login_is_reported(self):
        self.world.secrets["platform/grafana/admin-password"]["admin-password"] = "stale"
        self.assert_fails(self.run_script(), "HTTP 401 Invalid username or password")


class Columns(unittest.TestCase):
    """Grafana names a merged table's value columns "Value #<refId>": a name that matches no query leaves a raw column."""

    def test_every_value_column_belongs_to_a_query_and_is_renamed(self):
        seen = 0
        for panel in json.loads(DASHBOARD.read_text())["panels"]:
            for step in panel.get("transformations", []):
                if step["id"] == "organize":
                    seen += 1
                    want = {f"Value #{t['refId']}" for t in panel["targets"]} | {"symbol"}
                    self.assertEqual(set(step["options"]["renameByName"]), want)
                    self.assertEqual(set(step["options"]["indexByName"]), want)
                    self.assertTrue(all(t["format"] == "table" and t["instant"] for t in panel["targets"]))
                    titles = set(step["options"]["renameByName"].values())
                    for override in panel["fieldConfig"]["overrides"]:
                        self.assertIn(override["matcher"]["options"], titles)
        self.assertEqual(seen, 1)


class MainOrganization(unittest.TestCase):
    """Every member of the main organization can query its datasources, so nothing there may hold the live account or the forward log."""

    METRIC = re.compile(r"schwab_(account|position)_\w+")
    TABLE = re.compile(
        r"\b(?:FROM|JOIN)\s+(?:\"?public\"?\.)?\"?(account_snapshots|position_snapshots|order_status_history"
        r"|account_message_rejects|orders|transactions|forward_log_\w+|volatility_fifth_outcomes|volatility_fifth_history_v|monthly_report_v|simple_list_\w+)\b",
        re.I,
    )

    def queries(self, node):
        if isinstance(node, dict):
            for key, value in node.items():
                if key in ("rawSql", "query", "definition") and isinstance(value, str):
                    yield value
                else:
                    yield from self.queries(value)
        elif isinstance(node, list):
            for value in node:
                yield from self.queries(value)

    def test_no_dashboard_or_rule_outside_the_private_organization_uses_account_data(self):
        seen = set()
        for path in sorted((ROOT / "k8s").rglob("*")):
            if (
                path.suffix not in (".json", ".yaml", ".yml")
                or "private-orgs" in path.parts
                or path.name == "vmservicescrape.yaml"
            ):
                continue
            text = path.read_text()
            self.assertIsNone(self.METRIC.search(text), path)
            if path.suffix == ".json" and '"panels"' in text:
                seen.add(path.name)
                for query in self.queries(json.loads(text)):
                    self.assertIsNone(self.TABLE.search(query), path)
            elif "rawSql" in text:  # a dashboard inside a template
                self.assertIsNone(self.TABLE.search(text), path)
        self.assertLessEqual({"schwab-trading.json", "schwab-feed.json", "paper-trading.json"}, seen)

    def test_the_checks_would_see_it(self):
        for query in (
            "SELECT 1\nFROM orders WHERE x",
            'SELECT 1 FROM "public"."orders"',
            "SELECT 1 FROM a JOIN public.transactions t",
        ):
            self.assertTrue(self.TABLE.search(query), query)
        self.assertFalse(self.TABLE.search("SELECT 1 FROM paper_orders"))
        self.assertTrue(self.METRIC.search('sum(schwab_position_value{a="b"})'))
        self.assertTrue(self.TABLE.search(DASHBOARD.read_text()))

    def test_the_feed_scrape_drops_the_account_metrics(self):
        text = (ROOT / "k8s/apps/schwab/go-schwab-feed/templates/vmservicescrape.yaml").read_text()
        rule = re.search(
            r"metricRelabelConfigs:\n +- action: drop\n +sourceLabels: \[__name__\]\n +regex: (\S+)\n", text
        )
        self.assertIsNotNone(rule)
        self.assertEqual(text.count("- port:"), 1, "another endpoint needs the rule too")
        scrapes = [
            p.name
            for p in (ROOT / "k8s").rglob("*.y*ml")
            if re.search(r"kind: (VM\w*Scrape|ServiceMonitor|PodMonitor)\b", p.read_text())
            and "go-schwab-feed" in p.read_text()
        ]
        self.assertEqual(scrapes, ["vmservicescrape.yaml"], "another scrape of the feed needs the rule too")
        for name in (
            "account_value",
            "account_day_gain_loss",
            "account_buying_power",
            "position_value",
            "position_day_gain_loss",
            "position_avg_price",
            "position_unrealized_pl",
        ):
            self.assertTrue(re.fullmatch(rule[1], f"schwab_{name}"), name)
        for name in ("quote_price", "feed_last_poll_timestamp"):
            self.assertFalse(re.fullmatch(rule[1], f"schwab_{name}"), name)


class LoginMapping(unittest.TestCase):
    """Grafana's settings name an organization id and groups that are set elsewhere; a mismatch locks logins out."""

    def setUp(self):
        text = (ROOT / "k8s/platform/observability/values.yaml").read_text()
        self.oauth = text[text.index("auth.generic_oauth:") : text.index("skip_org_role_sync:")]
        mapping = re.search(r'^ *org_mapping: "(.*)"$', self.oauth, re.M).group(1)
        self.mapping = [tuple(entry.split(":")) for entry in mapping.split()]
        self.private_id = re.search(r'^grafanaPrivateOrg:\n(?:  .*\n)*?  id: "(\d+)"$', text, re.M).group(1)

    def test_only_the_tenants_group_reaches_the_private_organization(self):
        self.assertEqual(
            self.mapping, [("grafana-admin", "1", "Admin"), ("grafana-schwab-ddowell", self.private_id, "Admin")]
        )

    def test_the_monthly_message_links_to_the_page_in_this_organization(self):
        values = (ROOT / "k8s/apps/schwab/go-notify/values.yaml").read_text()
        [link] = re.findall(r'^  pageUrl: "(.*)"$', values, re.M)
        page = json.loads(MONTHLY.read_text())
        self.assertEqual(link, f"https://grafana.chalupatech.com/d/{page['uid']}?orgId={self.private_id}")
        self.assertEqual(
            [v["name"] for v in page["templating"]["list"] if not v["skipUrlSync"]],
            ["period"],
            "go-notify adds var-period, and no address sets another",
        )

    def test_a_login_in_no_group_is_refused(self):
        self.assertRegex(self.oauth, r"(?m)^ *role_attribute_strict: true$")
        self.assertRegex(self.oauth, r"(?m)^ *org_attribute_path: groups$")
        self.assertNotRegex(self.oauth, r"(?m)^ *role_attribute_path:")

    def test_openbao_makes_the_groups(self):
        inventory = (ROOT / "ansible/inventory/group_vars/all/vars.yml").read_text()
        made = re.search(r"^openbao_login_groups:\n((?:  - .*\n)+)", inventory, re.M).group(1)
        self.assertLessEqual({group for group, _, _ in self.mapping}, set(re.findall(r"^  - (\S+)", made, re.M)))


if __name__ == "__main__":
    unittest.main(verbosity=2)
