#!/usr/bin/env python3
"""scripts/openbao/secret.py against a stand-in for OpenBao: what it stores, what it refuses,
that running it again changes nothing, and that no value and no token is ever printed.

    openbao_secret_test.py                                   the stand-in, in this process
    OPENBAO_DEV=http://127.0.0.1:8200 openbao_secret_test.py  the same cases on a real `bao server -dev`
                                                              whose root token is ROOT below (CI does this)

Every value here is made up. The real OpenBao, Ansible Vault and git are never called.
"""

import contextlib
import email.message
import importlib.util
import io
import json
import os
import pty
import re
import select
import ssl
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request
import urllib.response
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("scripts.openbao.secret", REPO / "scripts/openbao/secret.py")
secret = importlib.util.module_from_spec(spec)
spec.loader.exec_module(secret)

ROOT, MINE = "made-up-root-token", "made-up-own-token"
TLS = ssl.create_default_context()  # one for the whole run: each takes a tenth of a second
DEV = os.environ.get("OPENBAO_DEV")
VAULT = f'vault_other: "made-up-other"\nvault_openbao_root_token: "{ROOT}"\nvault_openbao_unseal_key: made-up-unseal\n'
OWN_POLICY = """
path "secret/data/schwab-test/*" { capabilities = ["create", "read", "update", "delete", "list"] }
path "secret/metadata/schwab-test/*" { capabilities = ["read", "list"] }
"""
A, B = "schwab-test/vendor", "schwab-test/other"
LICENSED = "sharadar/made-up"


class StandIn(urllib.request.HTTPSHandler):
    """OpenBao's KV version 2 and its accounts, as far as the script uses them."""

    handler_order = 100  # before the script's own HTTPS handler, so nothing leaves this process

    def __init__(self):
        super().__init__(context=TLS)
        self.kv: dict[str, list] = {}
        self.accounts: dict[str, str] = {}  # "userpass/<name>": password
        self.signed_in: dict[str, str] = {}  # token: the path it was made under
        self.calls: list[tuple[str, str]] = []
        self.before = lambda method, api: None  # a test changes something, or answers, just before a call

    def https_open(self, req):
        api = req.full_url.removeprefix(f"{secret.ADDR}/v1/")
        method = req.get_method()
        self.calls.append((method, api))
        status, body = self.before(method, api) or self.answer(
            method, api, req.get_header("X-vault-token"), json.loads(req.data or b"{}")
        )
        headers = email.message.Message()
        if status == 307:
            headers["Location"] = "https://elsewhere.invalid/v1/" + api
        r = urllib.response.addinfourl(
            io.BytesIO(json.dumps(body).encode() if body else b""), headers, req.full_url, status
        )
        r.msg = "made up"
        return r

    def account(self, method, api, token, body):
        """auth/<mount>/users/<name>[/password], auth/<mount>/login/<name>, and ending tokens."""
        if made := re.fullmatch(r"auth/(\w+)/login/([\w-]+)", api):
            if (
                self.accounts.get(f"{made[1]}/{made[2].lower()}") != body["password"]
            ):  # any capitals, but the token is filed as typed
                return 400, {"errors": ["invalid username or password"]}
            new = f"s.made-up-{len(self.calls)}"
            self.signed_in[new] = api + "/"
            return 200, {"auth": {"client_token": new, "accessor": "of-" + new}}
        if api == "auth/token/lookup-self" and token in self.signed_in:
            return 200, {"data": {"policies": ["default"]}}
        if token != ROOT:
            return 403, {"errors": ["permission denied"]}
        if api == "auth/token/revoke-accessor":
            return (204 if self.signed_in.pop(body["accessor"].removeprefix("of-"), None) else 403), None
        if api == "auth/userpass/users" and method == "LIST":
            return 200, {"data": {"keys": [a.split("/")[1] for a in self.accounts if a.startswith("userpass/")]}}
        if api.startswith("sys/leases/revoke-prefix/"):
            under = api.removeprefix("sys/leases/revoke-prefix/") + "/"
            self.signed_in = {t: p for t, p in self.signed_in.items() if not p.startswith(under)}
            return (204 if body.get("sync") else 202), None
        mount, name = re.fullmatch(r"auth/(\w+)/users/([\w-]+)(?:/password)?", api).groups()
        if method == "POST":
            self.accounts[f"{mount}/{name}"] = body["password"]
            return 204, None
        if method == "DELETE":
            self.accounts.pop(f"{mount}/{name}", None)
            return 204, None
        return (200, {"data": {}}) if f"{mount}/{name}" in self.accounts else (404, {"errors": []})

    def answer(self, method, api, token, body):
        if api.startswith(("auth/", "sys/")) and (token not in (ROOT, MINE) or api != "auth/token/lookup-self"):
            return self.account(method, api, token, body)
        if token not in (ROOT, MINE):
            return 403, {"errors": ["permission denied"]}
        if api == "auth/token/lookup-self":
            return 200, {"data": {"policies": ["root"] if token == ROOT else ["default", "user-test-policy"]}}
        kind, path = api.removeprefix("secret/").split("/", 1)
        if token == MINE and not (path.startswith("schwab-test/") and (kind == "data" or method == "GET")):
            return 403, {"errors": ["permission denied"]}
        versions = self.kv.get(path)
        if kind == "metadata":
            if method == "DELETE":
                self.kv.pop(path, None)
                return 204, None
            if method == "POST":
                self.kv.setdefault(path, [])
                return 204, None
            return (404, {"errors": []}) if versions is None else (200, {"data": {"current_version": len(versions)}})
        if method == "POST":
            if body["options"]["cas"] != len(versions or []):
                return 400, {"errors": ["check-and-set parameter did not match the current version"]}
            self.kv.setdefault(path, []).append(body["data"])
            return 200, {"data": {"version": len(self.kv[path])}}
        if method == "DELETE":
            versions[-1] = None
            return 204, None
        if not versions:
            return 404, {"errors": []}
        gone = versions[-1] is None
        return 404 if gone else 200, {"data": {"data": versions[-1], "metadata": {"version": len(versions)}}}


class Case(unittest.TestCase):
    def setUp(self):
        self.vault_reads, self.token, self.main_names = 0, MINE, ([], [])
        self.typed: list[str] = []
        for target, name, new in (
            (secret, "run_quiet", self.run_quiet),
            (secret, "named_in_repo", self.named_in_repo),
            (secret.time, "sleep", lambda s: None),
            (secret, "hidden", self.hidden),
            (secret, "unseen", contextlib.nullcontext),
            (secret, "echoes", lambda: True),
        ):
            self.patch(mock.patch.object(target, name, new))
        if DEV:
            self.patch(mock.patch.object(secret, "ADDR", DEV))
            self.api("PUT", "sys/policies/acl/user-test-policy", {"policy": OWN_POLICY})
            self.api("POST", "auth/token/create", {"id": MINE, "policies": ["user-test-policy"]})
            for path in (A, B, LICENSED, "sharadar/new"):
                self.api("DELETE", f"secret/metadata/{path}")
        else:
            self.bao = StandIn()
            real = urllib.request.build_opener
            self.patch(mock.patch.object(urllib.request, "build_opener", lambda *h: real(*h, self.bao)))

    def patch(self, p):
        p.start()
        self.addCleanup(p.stop)

    def run_quiet(self, *argv, cwd=None, stderr=None):
        if argv == ("bao", "print", "token"):
            return self.token + "\n"
        assert argv == ("ansible-vault", "view", "inventory/group_vars/all/vault.yml") and cwd == REPO / "ansible", argv
        self.vault_reads += 1
        return VAULT

    def named_in_repo(self, path):
        assert path == A, "it must look for the path to delete"
        return self.main_names

    def hidden(self, prompt):
        return self.typed.pop(0)

    def api(self, method, api, body=None):
        return secret.Bao(ROOT, "the test").call(method, api, body)

    def seed(self, path, fields):
        version, _ = secret.Bao(ROOT, "the test").read(path)
        return secret.Bao(ROOT, "the test").write(path, fields, version)

    def there(self, path):
        return secret.Bao(ROOT, "the test").read(path)

    def run_it(self, *argv, hidden=(), answers=(), code=0):
        """Run one command; whatever it does, no value and no token may be in its output."""
        self.typed = list(hidden)
        out, stdin = io.StringIO(), io.StringIO("".join(a + "\n" for a in answers))
        stdin.isatty = lambda: True
        with (
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(out),
            mock.patch.object(secret.sys, "stdin", stdin),
        ):
            got = secret.main(list(argv))
        text = out.getvalue()
        for never in (ROOT, MINE, "made-up-other", "made-up-unseal", *hidden, *self.values()):
            self.assertNotIn(never, text) if never else None
        self.assertEqual(got, code, text)
        self.assertEqual(stdin.read(), "", "a question was not asked")
        self.assertEqual(self.typed, [], "a value was not asked for")
        return text

    def values(self):
        return [v for p in (A, B, LICENSED) for v in (self.there(p)[1] or {}).values()]


class Save(Case):
    def test_a_new_value_is_stored_with_ones_own_login_and_no_question(self):
        text = self.run_it("save", f"secret/{A}", "api_key", hidden=["k-1234567=="])
        self.assertEqual(self.there(A), (1, {"api_key": "k-1234567=="}))
        self.assertIn("your own OpenBao login, because secret/schwab-<name>/ is what personal logins are for", text)
        self.assertIn("api_key (11 characters). Read back: matches", text)
        self.assertEqual(self.vault_reads, 0)

    def test_the_path_works_without_the_mount_and_with_two_fields(self):
        self.run_it("save", A, "client_id", "client_secret", hidden=["id-1", "se-2"])
        self.assertEqual(self.there(A), (1, {"client_id": "id-1", "client_secret": "se-2"}))

    def test_the_same_value_again_writes_nothing(self):
        self.seed(A, {"api_key": "v-1"})
        self.assertIn("Already there", self.run_it("save", A, "api_key", hidden=["v-1"]))
        self.assertEqual(self.there(A)[0], 1)

    def test_a_different_value_needs_replace_and_other_fields_stay(self):
        self.seed(A, {"api_key": "v-1", "other": "o-1"})
        self.assertIn("--replace", self.run_it("save", A, "api_key", hidden=["v-2"], code=1))
        self.assertEqual(self.there(A), (1, {"api_key": "v-1", "other": "o-1"}))
        self.run_it("save", A, "api_key", "--replace", hidden=["v-2"])
        self.assertEqual(self.there(A), (2, {"api_key": "v-2", "other": "o-1"}))

    def test_a_new_field_on_a_path_in_use_needs_replace(self):
        self.seed(A, {"api_key": "v-1"})
        self.run_it("save", A, "password", hidden=["p-1"], code=1)
        self.assertEqual(self.there(A), (1, {"api_key": "v-1"}))

    def test_generate_stores_a_password_once(self):
        self.run_it("save", A, "password", "--generate")
        first = self.there(A)
        self.assertRegex(first[1]["password"], "^[0-9a-f]{48}$")
        self.assertIn("nothing was generated", self.run_it("save", A, "password", "--generate"))
        self.assertEqual(self.there(A), first)
        self.run_it("save", A, "password", "--generate", "--replace")
        self.assertEqual(self.there(A)[0], 2)
        self.assertNotEqual(self.there(A)[1], first[1])

    def test_a_path_whose_newest_version_is_deleted_can_be_saved_again(self):
        self.seed(A, {"api_key": "v-1"})
        self.api("DELETE", f"secret/data/{A}")
        self.assertEqual(self.there(A), (1, None))
        self.run_it("save", A, "api_key", hidden=["v-2"])
        self.assertEqual(self.there(A), (2, {"api_key": "v-2"}))

    def test_a_bad_value_is_not_written(self):
        for bad in ("", " v-1", "v-1\t", "v\x1b[Dx", "x" * 1001):
            self.run_it("save", A, "api_key", hidden=[bad], code=1)
        self.assertEqual(self.there(A), (0, None))
        self.run_it("save", A, "api_key", hidden=["x" * 1000])

    def test_the_order_of_the_fields_does_not_matter(self):
        self.seed(A, {"client_id": "id-1", "client_secret": "se-2"})
        self.seed(B, {"client_secret": "se-2", "client_id": "id-1"})
        self.assertIn("Already there", self.run_it("copy", A, B))

    def test_ctrl_c_says_how_to_go_on(self):
        def stop(prompt):
            raise KeyboardInterrupt

        with mock.patch.object(secret, "hidden", stop):
            self.assertIn("STOPPED. Run the same command again", self.run_it("save", A, "api_key", code=130))
        self.assertEqual(self.there(A), (0, None))

    def test_paths_and_fields_it_refuses_and_never_repeats(self):
        for path in (
            "made-up-vendor",
            "secret/data/schwab-test/x",
            "gitea/db",
            "schwab-test/../sharadar/made-up",
            "schwab-test/a?b",
            "a/b/c/d/e",
            "SECRETVALUE",
        ):
            text = self.run_it("save", path, "api_key", code=1)
            self.assertNotIn(path, text)
        for field in ("api_key=SECRETVALUE", "SECRETVALUEab", "SECRETVALUE7", "x" * 33, "-"):
            self.assertNotIn("SECRETVALUE", self.run_it("save", A, field, code=1))
        self.run_it("save", A, "a", "a", code=1)
        self.run_it("save", A, "a", "b", "--generate", code=1)
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()) as err:
            secret.main(["save", A, "api_key", "--SECRETVALUE"])
        self.assertNotIn("SECRETVALUE", err.getvalue())

    def test_paths_that_something_else_writes_are_refused(self):
        for path in (
            "schwab-test/tokens/individual",
            "schwab-test/nats/go-notify",
            "schwab-test/timescaledb/backup",
            "schwab-test/report-texts",
            "sharadar/backup",
            "platform/nats/operator",
            "platform/grafana/admin-password",
            "platform/telemetry/gh-actions",
            "platform/openbao-snapshot/minio",
            "platform/longhorn-backup",
            "platform/offsite-copy",
            "platform/gitea-backup",
        ):
            self.assertIn("not by hand", self.run_it("save", path, "password", code=1))


class Logins(Case):
    def test_the_admin_token_is_explained_and_asked_for_first(self):
        text = self.run_it("save", LICENSED, "api_key", hidden=["v-1"], answers=["yes"])
        self.assertIn("the admin token from Ansible Vault, because no personal login may open secret/sharadar/", text)
        self.assertLess(text.index("admin token"), text.index("Type yes"))
        self.assertEqual((self.vault_reads, self.there(LICENSED)), (1, (1, {"api_key": "v-1"})))

    def test_anything_but_yes_does_not_read_the_admin_token(self):
        for answer in ("", "y", "no", "YES"):
            self.assertIn("stopped", self.run_it("save", LICENSED, "api_key", answers=[answer], code=1))
        self.assertEqual((self.vault_reads, self.there(LICENSED)), (0, (0, None)))

    def test_an_ended_login_says_how_to_log_in(self):
        self.token = "made-up-ended-token"
        self.assertIn(
            "bao login -address=https://openbao.chalupatech.com -method=oidc -no-print",
            self.run_it("save", A, "api_key", code=1),
        )
        self.token = ""
        self.assertIn("not logged in", self.run_it("save", A, "api_key", code=1))

    def test_an_admin_token_saved_as_ones_own_login_is_refused(self):
        self.token = ROOT
        self.assertIn("is the admin token", self.run_it("save", A, "api_key", code=1))

    def test_a_login_that_is_not_a_token_is_not_sent_or_shown(self):
        self.token = "made-up-first-line\nmade-up-second-line"
        self.assertNotIn("made-up", self.run_it("save", A, "api_key", code=1))

    def test_a_vault_without_the_token_shows_nothing_of_it(self):
        with mock.patch.dict(globals(), VAULT="vault_other: made-up-other\n"):
            self.assertIn("could not be read", self.run_it("save", LICENSED, "api_key", answers=["yes"], code=1))

    def test_it_needs_a_terminal(self):
        with mock.patch.object(secret.sys, "stdin", io.StringIO()), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(secret.main(["save", A, "api_key"]), 1)
        self.assertIn("own terminal", out.getvalue())


class Copy(Case):
    def test_a_copy_is_compared_and_a_second_run_writes_nothing(self):
        self.seed(A, {"api_key": "v-1"})
        self.assertIn("The two match", self.run_it("copy", f"secret/{A}", "secret/sharadar/new", answers=["yes"]))
        self.assertEqual(self.there("sharadar/new"), (1, {"api_key": "v-1"}))
        self.assertIn("Already there", self.run_it("copy", A, "sharadar/new", answers=["yes"]))
        self.assertEqual(self.there("sharadar/new")[0], 1)
        self.assertEqual(self.there(A), (1, {"api_key": "v-1"}))

    def test_between_ones_own_paths_ones_own_login_is_enough(self):
        self.seed(A, {"api_key": "v-1"})
        self.run_it("copy", A, B)
        self.assertEqual((self.vault_reads, self.there(B)), (0, (1, {"api_key": "v-1"})))

    def test_a_copy_does_not_open_a_closed_credential(self):
        self.seed(LICENSED, {"api_key": "v-1"})
        self.assertIn("every pod in schwab-test could then read", self.run_it("copy", LICENSED, A, code=1))
        self.assertIn("every pod in observability", self.run_it("copy", LICENSED, "observability/made-up", code=1))
        self.assertEqual((self.vault_reads, self.there(A)), (0, (0, None)))

    def test_a_copy_to_a_path_with_other_readers_asks(self):
        self.seed(A, {"api_key": "v-1"})
        with mock.patch.object(secret, "granted", lambda: {B}):
            self.assertIn("another namespace", self.run_it("copy", A, B, answers=["no"], code=1))
            self.assertEqual(self.there(B), (0, None))
            self.run_it("copy", A, B, answers=["yes"])
        self.assertEqual(self.there(B), (1, {"api_key": "v-1"}))

    def test_a_target_in_use_needs_replace_and_loses_no_field(self):
        self.seed(A, {"api_key": "v-1"})
        self.seed(B, {"api_key": "w-1"})
        self.run_it("copy", A, B, code=1)
        self.assertEqual(self.there(B), (1, {"api_key": "w-1"}))
        self.run_it("copy", A, B, "--replace")
        self.assertEqual(self.there(B), (2, {"api_key": "v-1"}))
        self.seed(B, {"api_key": "w-1", "more": "m-1"})
        self.assertIn("would drop", self.run_it("copy", A, B, "--replace", code=1))
        self.assertEqual(self.there(B)[0], 3)

    def test_an_empty_source_or_the_same_path_is_refused(self):
        self.assertIn("nothing to copy", self.run_it("copy", A, B, code=1))
        self.run_it("copy", A, f"secret/{A}", code=1)


class Delete(Case):
    def setUp(self):
        super().setUp()
        self.seed(A, {"api_key": "v-0"})
        self.seed(A, {"api_key": "v-1"})
        self.seed(LICENSED, {"api_key": "v-1", "more": "m-1"})

    def go(self, *answers, code=0, new=LICENSED, quiet=True):
        with contextlib.nullcontext() if quiet else mock.patch.object(Case, "values", lambda self: []):
            return self.run_it("delete", f"secret/{A}", "--replacement", new, answers=answers, code=code)

    def test_every_version_goes_and_a_second_run_says_so(self):
        text = self.go("yes", "synced", A)
        self.assertIn("cannot be undone", text)
        self.assertEqual(self.api("GET", f"secret/metadata/{A}")[0], 404)
        self.assertEqual(self.there(LICENSED), (1, {"api_key": "v-1", "more": "m-1"}))
        self.assertIn("deleted earlier, or the path is mistyped", self.go("yes"))

    def test_the_wrong_path_typed_or_no_yes_deletes_nothing(self):
        for answers in (
            ("no",),
            ("yes", ""),
            ("yes", "yes"),
            ("yes", "synced", "yes"),
            ("yes", "synced", ""),
            ("yes", "synced", LICENSED),
        ):
            self.assertIn("stopped", self.go(*answers, code=1))
        self.assertEqual(self.there(A), (2, {"api_key": "v-1"}))

    def test_a_replacement_that_differs_or_is_missing_stops_it(self):
        self.seed(LICENSED, {"api_key": "v-2"})
        self.assertIn("does not hold the same api_key", self.go("yes", code=1))
        self.seed(LICENSED, {"key": "v-1"})
        self.go("yes", code=1)
        self.assertIn("holds nothing", self.go("yes", code=1, new=B))
        self.go(code=1, new=A)
        self.assertEqual(self.there(A), (2, {"api_key": "v-1"}))

    def test_a_deleted_newest_version_cannot_be_compared(self):
        self.api("DELETE", f"secret/data/{A}")
        self.assertIn("cannot be compared", self.go("yes", code=1))
        self.seed(A, {})
        self.assertIn("cannot be compared", self.go("yes", code=1))
        self.assertEqual(self.api("GET", f"secret/metadata/{A}")[0], 200)

    def test_a_path_still_named_in_the_repo_stops_it_before_the_token(self):
        self.main_names = (["k8s/x.yaml:3: key: it"], [])
        self.assertIn("k8s/x.yaml:3", self.go(code=1))
        self.assertEqual(self.vault_reads, 0)

    def test_a_template_that_could_be_the_path_is_shown(self):
        self.main_names = ([], ["k8s/y.yaml:9: templated"])
        self.assertIn("k8s/y.yaml:9", self.go("yes", "", code=1))
        self.assertEqual(self.there(A), (2, {"api_key": "v-1"}))
        self.go("yes", "none", "synced", A)
        self.assertEqual(self.there(A), (0, None))

    def test_settings_without_a_value_are_not_called_gone(self):
        self.api("DELETE", f"secret/metadata/{A}")
        self.api("POST", f"secret/metadata/{A}", {"max_versions": 5})
        self.assertIn("its settings are there", self.go("yes", code=1))

    def test_a_value_that_is_not_text_is_refused(self):
        self.api("POST", f"secret/data/{A}", {"data": {"n": 0.1}, "options": {"cas": 2}})
        self.assertIn("not text", self.go("yes", code=1, quiet=False))
        self.api("DELETE", f"secret/metadata/{A}")


OLD, NEW = "made-up-old-password", "made-up-new-password"


class Password(Case):
    def setUp(self):
        super().setUp()
        for mount in (
            ("userpass", "oidc") if DEV else ()
        ):  # accounts at auth/oidc too: they make the same kind of token there
            self.api("POST", f"sys/auth/{mount}", {"type": "userpass"})
        if DEV:  # the cluster's own, which gives a token less than the one OpenBao comes with
            policy = (REPO / "ansible/roles/openbao_setup/templates/policy-default.hcl.j2").read_text()
            self.assertNotIn("{{", policy)
            self.assertEqual(self.api("PUT", "sys/policies/acl/default", {"policy": policy})[0], 204)
        # A name of its own for each test: a real server closes an account for a while after some wrong passwords.
        self.who = "t" + re.sub("[^a-z]", "-", self._testMethodName)[-20:]
        for name in (self.who, self.who + "-b"):
            self.api("DELETE", f"auth/userpass/users/{name}")
        for mount, name in (("userpass", self.who), ("userpass", self.who + "-b"), ("oidc", "someone")):
            self.assertEqual(self.api("POST", f"auth/{mount}/users/{name}", {"password": OLD})[0], 204)

    def sign_in(self, name=None, password=OLD, mount="userpass"):
        status, answer = self.api("POST", f"auth/{mount}/login/{name or self.who}", {"password": password})
        return answer["auth"]["client_token"] if status == 200 else None

    def alive(self, token):
        try:
            return secret.Bao(token, "the test").call("GET", "auth/token/lookup-self")[0] == 200
        except secret.Refused:
            return False

    def change(self, *typed, code=0, answers=("yes",), flags=()):
        return self.run_it("password", self.who, *flags, hidden=typed, answers=answers, code=code)

    def test_the_password_changes_and_what_was_signed_in_ends(self):
        tokens = [
            self.sign_in(),
            self.sign_in(self.who.title()),
            self.sign_in(self.who.upper()),
            self.sign_in("someone", mount="oidc"),
            self.sign_in(self.who + "-b"),
        ]
        self.assertEqual([self.alive(t) for t in tokens], [True] * 5)
        text = self.change(OLD, NEW, NEW)
        self.assertIn("The old one worked before, and is refused now", text)
        self.assertTrue(text.endswith(f"ALL DONE for {self.who}.\n"), text)
        self.assertEqual([self.alive(t) for t in tokens], [False] * 5)
        self.assertIsNone(self.sign_in())
        self.assertTrue(self.sign_in(password=NEW))
        self.assertTrue(self.sign_in(self.who + "-b"), "another account's password must stay")

    def test_it_can_be_run_again_with_the_same_new_password(self):
        self.change(OLD, NEW, NEW)
        token = self.sign_in(password=NEW)
        text = self.change(OLD, NEW, NEW, answers=("yes", "repeat"))
        self.assertIn("ALL DONE for", text)
        self.assertIn("this run did not see it work before", text)
        self.assertFalse(self.alive(token))

    def test_a_password_in_use_already_is_not_called_a_change(self):
        """Left unsaid, the old password typed as the new one would end in ALL DONE."""
        token = self.sign_in()
        text = self.change("", OLD, OLD, answers=("yes", ""), code=1)
        self.assertIn("the password of " + self.who + " already", text)
        self.assertIn("choose another password: nothing was changed", text)
        self.assertTrue(self.alive(token))

    def test_a_wrong_old_password_changes_nothing(self):
        """It would be refused afterwards whatever happened, which proves nothing."""
        self.assertIn("does not work now, and nothing was changed", self.change("made-up-wrong", NEW, NEW, code=1))
        self.assertTrue(self.sign_in())
        self.assertIn("does not work now", self.change("made-up-wrong", flags=["--generate"], code=1))

    def test_the_shortest_and_the_longest(self):
        self.change(OLD, "x" * 16, "x" * 16)
        self.assertTrue(self.sign_in(password="x" * 16))
        self.change("x" * 16, "y" * 72, "y" * 72)
        self.assertTrue(self.sign_in(password="y" * 72))
        for long in ("z" * 73, "\u00e9" * 37):
            self.assertIn("16 to 72 characters: nothing was changed", self.change("y" * 72, long, code=1))

    def test_an_unknown_old_password_is_said_not_to_have_been_tried(self):
        text = self.change("", NEW, NEW)
        self.assertIn("was NOT tried", text)
        self.assertNotIn("is refused", text)
        self.assertIsNone(self.sign_in())

    def test_a_random_password_is_told_to_nobody(self):
        with mock.patch.object(secret.secrets, "token_hex", lambda n: "made-up-random" * 2):
            text = self.change(OLD, flags=["--generate"])
        self.assertNotIn("made-up-random", text)
        self.assertIn("nobody knows its password", text)
        self.assertIsNone(self.sign_in())
        self.assertTrue(self.sign_in(password="made-up-random" * 2))

    def test_what_changes_nothing(self):
        for typed, why in (
            ((OLD, NEW, NEW + "x"), "differ"),
            ((OLD, "x" * 15), "16 to 72 characters"),
            ((OLD, OLD), "is the old one"),
            ((OLD, ""), "is empty"),
            ((OLD, " " + NEW), "a space at an end"),
        ):
            self.assertIn(why, self.change(*typed, code=1))
        self.assertIn("the admin token was not read", self.change(code=1, answers=["no"]))
        with mock.patch.dict(globals(), VAULT=""):  # a wrong vault password gives no text
            self.assertIn("could not be read", self.change(code=1))
        self.assertTrue(self.sign_in())

    def test_an_account_that_is_not_there_is_not_made(self):
        self.assertIn("no account of that name", self.run_it("password", "nobody-here", answers=["yes"], code=1))
        self.assertEqual(self.api("GET", "auth/userpass/users/nobody-here")[0], 404)
        self.assertNotIn("nobody-here", self.run_it("password", "nobody-here", answers=["yes"], code=1))
        for name in ("SECRETVALUE", "a/b", "../x", "a b", "", self.who + "/../x", self.who + "?x"):
            text = self.run_it("password", name, code=1)
            self.assertIn("an account is a short name", text)
            self.assertNotIn("SECRETVALUE", text)

    def after_the_change(self, api, answer):
        """Calls to `api` get `answer`, from the change of the password on. The change itself may be such a call."""
        self.changed = False

        def before(method, called):
            if called.endswith("/password"):
                self.changed = True
                self.assertIn(
                    "Until ALL DONE appears",
                    secret.sys.stdout.getvalue(),
                    "said before the change, for a run that is killed",
                )
            return answer(method, called) if self.changed and api in called else None

        self.bao.before = before

    @unittest.skipIf(DEV, "needs the stand-in's hook")
    def test_a_step_that_fails_is_never_called_done(self):
        """Each call from the change on fails in turn: refused, answered oddly, unanswered, or stopped by the operator."""

        def raises(error):
            def lost(method, api):
                raise error

            return lost

        for api in (
            "/password",
            "revoke-prefix/auth/userpass",
            "revoke-prefix/auth/oidc",
            "auth/userpass/login/",
            "auth/token/revoke-accessor",
        ):
            for answer in (
                lambda *_: (500, {"errors": ["repeats " + NEW]}),
                lambda *_: (202, None),
                lambda *_: (403, {}),
                lambda *_: (400, [NEW]),
                lambda *_: (200, {"auth": NEW}),
                raises(TimeoutError),
                raises(KeyboardInterrupt),
            ):
                self.api("POST", f"auth/userpass/users/{self.who}", {"password": OLD})
                token = self.sign_in()
                self.after_the_change(api, answer)
                text = self.change(OLD, NEW, NEW, code=1)
                self.assertIn(
                    "the password is changed, and" if api != "/password" else "the password may be changed or not, and",
                    text,
                )
                self.assertNotIn(". .", text)
                self.assertIn("may still work. Run the same command again, with the same new password", text)
                self.assertNotIn("ALL DONE for", text)
                self.assertNotIn("othing was changed", text)
                self.assertEqual("1 of 4" in text, api != "/password")
                if api in ("auth/userpass/login/", "auth/token/revoke-accessor"):
                    self.assertNotIn(token, self.bao.signed_in, "what was signed in must be ended before the checks")
                self.bao.before = lambda *_: None

    @unittest.skipIf(DEV, "needs the stand-in's hook")
    def test_a_sign_in_under_way_during_the_change_is_ended_too(self):
        self.after_the_change(
            "auth/userpass/login/", lambda *_: self.bao.signed_in.update(late="auth/userpass/login/x/")
        )
        self.change(OLD, NEW, NEW)
        self.assertEqual(self.bao.signed_in, {})

    @unittest.skipIf(DEV, "needs the stand-in's hook")
    def test_a_stop_before_the_change_says_so(self):
        def stop(prompt):
            raise KeyboardInterrupt

        with mock.patch.object(secret, "hidden", stop):
            self.assertIn("STOPPED. Nothing was changed", self.change(code=130))

    @unittest.skipIf(DEV, "needs the stand-in's hook")
    def test_only_the_servers_own_words_count_as_a_refused_password(self):
        for answer in (
            (400, {"errors": ["missing password"]}),
            (400, {}),
            (500, {"errors": ["invalid username or password"]}),
        ):
            self.api("POST", f"auth/userpass/users/{self.who}", {"password": OLD})
            self.after_the_change("auth/userpass/login/", lambda *_, answer=answer: answer)
            text = self.change(OLD, NEW, NEW, code=1)
            self.assertIn(f"a test sign-in as {self.who} answered {answer[0]}", text)
            self.assertNotIn("is refused", text)
            self.bao.before = lambda *_: None

    @unittest.skipIf(DEV, "needs the stand-in's hook")
    def test_a_server_error_is_not_called_a_missing_account(self):
        self.bao.before = lambda method, api: (503, {}) if api.endswith("/users") else None
        text = self.change(code=1)
        self.assertIn("answered 503, and nothing was changed", text)
        self.assertNotIn("no account", text)

    def test_an_admin_token_that_is_no_longer_valid(self):
        with mock.patch.dict(globals(), VAULT="vault_openbao_root_token: made-up-ended-token"):
            self.assertIn("or is no longer valid: then put the new one in Ansible Vault", self.change(code=1))

    def test_a_closed_account_is_said_to_be_closed(self):
        """On a real server too: five wrong passwords close it, and a sign-in then answers 403 whatever the password."""
        if DEV:
            for _ in range(5):
                self.api("POST", f"auth/userpass/login/{self.who}", {"password": "made-up-wrong"})
        else:
            self.bao.before = lambda method, api: (403, {}) if api.startswith("auth/userpass/login/") else None
        text = self.change(OLD, NEW, NEW, code=1)
        self.assertIn("wait 15 minutes first. Nothing was changed", text)
        self.assertEqual(self.api("GET", f"auth/userpass/users/{self.who}")[0], 200)
        self.assertNotIn("the admin token may not", text)

    @unittest.skipIf(DEV, "needs the stand-in's hook")
    def test_a_change_that_did_not_take_is_noticed(self):
        self.bao.before = lambda method, api: (204, None) if api.endswith("/password") else None
        self.assertIn("the new password is refused", self.change(OLD, NEW, NEW, code=1))

    @unittest.skipIf(DEV, "needs the stand-in's hook")
    def test_an_old_password_that_still_works_is_said_and_leaves_no_token(self):
        real = self.bao.account

        def both(method, api, token, body):
            if api.startswith("auth/userpass/login/") and body["password"] == OLD:
                body = {"password": self.bao.accounts[f"userpass/{self.who}"]}
            return real(method, api, token, body)

        self.bao.account = both
        text = self.change(OLD, NEW, NEW, code=1)
        self.assertIn("THE OLD PASSWORD STILL WORKS", text)
        self.assertNotIn("ALL DONE for", text)
        self.assertEqual(self.bao.signed_in, {})


@unittest.skipIf(DEV, "needs the stand-in's hook")
class Between(Case):
    """What happens between the script's own calls."""

    def test_a_change_between_the_read_and_the_write_is_not_overwritten(self):
        self.seed(A, {"api_key": "v-1"})

        def other(method, api):
            if method == "POST":
                self.bao.before = lambda *_: None
                self.bao.kv[A].append({"api_key": "someone-else"})

        self.bao.before = other
        self.assertIn("it changed since", self.run_it("save", A, "api_key", "--replace", hidden=["v-2"], code=1))
        self.assertEqual(self.there(A), (2, {"api_key": "someone-else"}))

    def test_a_change_while_the_path_is_typed_stops_the_delete(self):
        self.seed(A, {"api_key": "v-1"})
        self.seed(LICENSED, {"api_key": "v-1"})
        real = secret.ask

        def slow(question):
            if "delete it" in question:
                self.bao.kv[A].append({"api_key": "someone-else"})
            return real(question)

        with mock.patch.object(secret, "ask", slow):
            self.assertIn(
                "changed meanwhile",
                self.run_it("delete", A, "--replacement", LICENSED, answers=["yes", "synced", A], code=1),
            )
        self.assertIn(A, self.bao.kv)

    def test_a_lost_answer_is_finished_by_running_it_again(self):
        def lost(method, api):
            if method == "POST":
                self.bao.before = lambda *_: None
                self.bao.kv[A] = [{"api_key": "v-1"}]
                raise TimeoutError

        self.bao.before = lost
        self.assertIn("Run the same command again", self.run_it("save", A, "api_key", hidden=["v-1"], code=1))
        self.assertIn("Already there", self.run_it("save", A, "api_key", hidden=["v-1"]))
        self.assertEqual(self.there(A)[0], 1)

    def test_a_lost_answer_to_a_replacement_does_not_advise_replacing_again(self):
        self.seed(A, {"password": "p-1"})
        self.seed(B, {"password": "p-2"})
        self.bao.before = lambda method, api: (500, {}) if method == "POST" else None
        for argv, hidden in (
            (("save", A, "password", "--generate"), []),
            (("save", A, "password"), ["p-3"]),
            (("copy", B, A), []),
        ):
            text = self.run_it(*argv, "--replace", hidden=hidden, code=1)
            self.assertIn("WITHOUT --replace", text)
            self.assertNotIn("same command", text)

    def test_a_source_that_changes_during_the_copy_is_noticed(self):
        self.seed(A, {"api_key": "v-1"})

        def rotate(method, api):
            if method == "POST":
                self.bao.kv[A].append({"api_key": "v-2"})

        self.bao.before = rotate
        text = self.run_it("copy", A, B, code=1)
        self.assertIn("changed while it was copied", text)
        self.assertNotIn("The two match", text)

    def test_a_value_that_reads_back_differently_is_not_called_stored(self):
        def garble(method, api):
            if method == "GET" and self.bao.kv.get(A):
                return 200, {"data": {"data": {"api_key": "v-"}, "metadata": {"version": 1}}}

        self.bao.before = garble
        text = self.run_it("save", A, "api_key", hidden=["v-1"], code=1)
        self.assertIn("does NOT read back as written", text)
        self.assertNotIn("Stored", text)

    def test_a_version_written_on_top_at_once_is_noticed(self):
        def other(method, api):
            if method == "GET" and len(self.bao.kv.get(A, [])) == 1:
                self.bao.kv[A].append({"api_key": "v-1"})

        self.bao.before = other
        self.assertIn("does NOT read back", self.run_it("save", A, "api_key", hidden=["v-1"], code=1))

    def test_a_write_that_never_shows_is_not_called_stored(self):
        self.bao.before = lambda method, api: (200, {"data": {"version": 1}}) if method == "POST" else None
        self.assertIn("does not show yet", self.run_it("save", A, "api_key", hidden=["v-1"], code=1))

    def test_a_delete_that_did_not_take_is_not_called_deleted(self):
        self.seed(A, {"api_key": "v-1"})
        self.seed(LICENSED, {"api_key": "v-1"})
        self.bao.before = lambda method, api: (204, None) if method == "DELETE" else None
        text = self.run_it("delete", A, "--replacement", LICENSED, answers=["yes", "synced", A], code=1)
        self.assertIn("still there after the delete", text)
        self.assertNotIn("Deleted:", text)

    def test_a_standby_a_moment_behind_is_waited_for(self):
        stale = [2]

        def behind(method, api):
            if method == "GET" and self.bao.kv.get(A) and stale[0]:
                stale[0] -= 1
                return 404, {"errors": []}

        self.bao.before = behind
        self.assertIn("Read back: matches", self.run_it("save", A, "api_key", hidden=["v-1"]))

    def test_a_redirect_is_not_followed(self):
        self.bao.before = lambda method, api: (307, {}) if "data/" in api else None
        with mock.patch.object(Case, "values", lambda self: []):
            self.assertIn("answered 307", self.run_it("save", A, "api_key", code=1))
        self.assertEqual({api for _, api in self.bao.calls}, {"auth/token/lookup-self", f"secret/data/{A}"})

    def test_the_servers_error_text_is_not_shown(self):
        self.bao.before = lambda method, api: (500, {"errors": ["repeats v-1"]}) if method == "POST" else None
        self.assertNotIn("repeats", self.run_it("save", A, "api_key", hidden=["v-1"], code=1))


class Readers(unittest.TestCase):
    """named_in_repo, on a made-up repository."""

    LINES = {
        "exact.yaml": "key: secret/data/schwab-test/vendor\n",
        "bare.yaml": 'openbaoPath: "schwab-test/bare"\n',
        "policy.yml": 'path "secret/data/schwab-test/tree/*" {\n',
        "longer.yaml": "a: secret/schwab-test/prefix/deeper\nb: secret/schwab-test/prefix_two\nc: x-schwab-test/prefix\n",
        "template.yaml": "key: secret/data/{{ .Release.Namespace }}/discord\nkey: secret/data/sharadar/{{ .path }}\nkey: {{ .Values.secretPath }}\nkey: secret/data/{{ item.path }}\n",
        "bare-template.yaml": "key: {{ .Release.Namespace }}/webhook\n",
        "script.sh": 'curl "$BAO_ADDR/v1/secret/data/${NS}/token"\n',
    }

    FETCHED = "0123456789" * 4

    def git(self, argv, origin="git@github.com:Chalupa-Tech/chalupa-infra.git"):
        answers = {"get-url": origin, "ls-remote": self.FETCHED + "\trefs/heads/main"}
        return subprocess.CompletedProcess(argv, 0, next((answers[a] for a in argv if a in answers), "") + "\n")

    def look(self, path):
        def fake(argv, **_):
            if "grep" not in argv:
                return self.git(argv)
            assert argv[-1] == self.FETCHED, "it must search the commit it fetched"
            hits = [
                f"{self.FETCHED}:{f}:{n}:{line}"
                for f, text in self.LINES.items()
                for n, line in enumerate(text.splitlines(), 1)
                if re.search(argv[-2], line)
            ]
            return subprocess.CompletedProcess(argv, 0 if hits else 1, "\n".join(hits))

        with mock.patch.object(subprocess, "run", fake):
            return [[line.split(":")[0] for line in group] for group in secret.named_in_repo(path)]

    def test_who_names_a_path(self):
        self.assertEqual(self.look("schwab-test/vendor"), [["exact.yaml"], []])
        self.assertEqual(self.look("schwab-test/bare"), [["bare.yaml"], []])
        self.assertEqual(self.look("schwab-test/tree"), [["policy.yml"], []])
        self.assertEqual(self.look("schwab-test/prefix"), [[], []])
        self.assertEqual(self.look("schwab-test/discord"), [[], ["template.yaml"]])
        self.assertEqual(self.look("sharadar/made-up"), [[], ["template.yaml"]])
        self.assertEqual(self.look("schwab-test/webhook"), [[], ["bare-template.yaml"]])
        self.assertEqual(self.look("schwab-test/token"), [[], ["script.sh"]])

    def test_git_itself_reads_the_same_patterns(self):
        """The fake above uses Python's patterns; git grep must agree on a path this repository does name.
        The real paths are put together here: written out, they would count as readers and stop a real delete."""
        real = subprocess.run

        def local(argv, **kw):
            if "grep" not in argv:
                return self.git(argv)
            return real([a if a != self.FETCHED else "HEAD" for a in argv], **kw)

        with mock.patch.object(subprocess, "run", local):
            exact, _ = secret.named_in_repo("/".join(("schwab-ddowell", "timescaledb", "rig_reader")))
            none, maybe = secret.named_in_repo("made-up/tailscale-operator".replace("made-up", "somebody"))
            parent, _ = secret.named_in_repo("/".join(("schwab-ddowell", "timescaledb", "rig")))
        self.assertTrue(any("openbao_setup/tasks/platform_setup.yml" in line for line in exact), exact)
        self.assertEqual((none, parent), ([], []))
        self.assertTrue(any("openbao_setup/templates/policy-user-tailscale.hcl.j2" in line for line in maybe), maybe)

    def test_an_unknown_main_stops_it(self):
        def fails(word):
            return lambda argv, **_: subprocess.CompletedProcess(argv, 1, "") if word in argv else self.git(argv)

        other = [
            lambda argv, origin=o, **_: self.git(argv, origin) for o in ("git@github.com:someone/chalupa-infra.git", "")
        ]
        for run in (fails("fetch"), fails("ls-remote"), *other):
            with (
                mock.patch.object(subprocess, "run", run),
                self.assertRaisesRegex(secret.Refused, "readers are unknown"),
            ):
                secret.named_in_repo(A)


class Outside(unittest.TestCase):
    def test_no_proxy_is_used(self):
        with mock.patch.dict(os.environ, HTTPS_PROXY="http://proxy.invalid:1", https_proxy="http://proxy.invalid:1"):
            handlers = secret.Bao(ROOT, "the test")._open.__self__.handlers
        self.assertEqual([h.proxies for h in handlers if isinstance(h, urllib.request.ProxyHandler)], [])

    def test_the_cluster_commands_fail_loudly(self):
        """The first of the two printed commands, with a kubectl that fails, and with one that lists a reader."""
        out = io.StringIO()
        reads = iter([(1, {"k": "v"}), (1, {"k": "v"})])
        bao = mock.Mock(read=lambda path: next(reads))
        with (
            mock.patch.object(secret, "admin_login", lambda why: bao),
            mock.patch.object(secret, "named_in_repo", lambda path: ([], [])),
            mock.patch.object(secret, "ask", lambda q: ""),
            contextlib.redirect_stdout(out),
            self.assertRaises(secret.Refused),
        ):
            secret.delete(A, LICENSED)
        command = next(line for line in out.getvalue().splitlines() if line.startswith("  all="))
        self.assertIn(secret.LIVE, command)
        for listing, expected in (
            ("false", ""),
            (f"echo key: secret/data/{A}", "1"),
            (f"echo key: secret/data/{A}/deeper", "0"),
        ):
            fake = f"listing() {{ {listing}; }}; " + command.replace(secret.LIVE, "listing")
            self.assertEqual(
                subprocess.run(["bash", "-c", fake], stdout=subprocess.PIPE, text=True, check=False).stdout.strip(),
                expected,
            )

    def test_programs_get_no_token_and_their_failure_shows_nothing(self):
        exported = dict.fromkeys(
            ("BAO_TOKEN", "VAULT_TOKEN", "ANSIBLE_VAULT_PASSWORD", "GIT_CONFIG_VALUE_0", "GH_PAT", "DATABASE_URL"), ROOT
        )
        with mock.patch.dict(os.environ, exported), mock.patch.object(subprocess, "run") as run:
            for program, gets in (
                ("bao", set()),
                ("git", {"GIT_CONFIG_VALUE_0"}),
                ("ansible-vault", {"ANSIBLE_VAULT_PASSWORD"}),
            ):
                secret.child(program)
                env = run.call_args.kwargs["env"]
                self.assertEqual({k for k, v in env.items() if v == ROOT}, gets, program)
                self.assertIn("PATH", env)
        self.assertIsNone(secret.run_quiet(sys.executable, "-c", "print('made-up-other'); raise SystemExit(1)"))
        with self.assertRaises(secret.Refused):
            secret.run_quiet("no-such-program-here")
        source = (REPO / "scripts/openbao/secret.py").read_text()
        self.assertEqual(source.count("subprocess.run("), 1, "every program goes through child()")
        self.assertEqual(
            source.count("self._token"), 2, "the token is used in one more place: is it still only a request header?"
        )

    def test_the_keys_to_the_traffic_are_not_saved(self):
        self.addCleanup(secret.tls.cache_clear)
        secret.tls.cache_clear()
        with (
            tempfile.TemporaryDirectory() as d,
            mock.patch.dict(os.environ, SSLKEYLOGFILE=f"{d}/keys"),
            mock.patch.object(urllib.request, "HTTPSHandler") as handler,
            mock.patch.object(urllib.request, "build_opener"),
        ):
            secret.Bao(ROOT, "the test")
        context = handler.call_args.kwargs["context"]
        self.assertIsNone(context.keylog_filename)
        self.assertTrue(context.check_hostname and context.verify_mode == ssl.CERT_REQUIRED)

    def test_the_paths_with_their_own_policy_are_known(self):
        found = secret.granted()
        self.assertIn("/".join(("schwab-ddowell", "timescaledb", "rig_reader")), found)
        self.assertNotIn(A, found)

    def test_the_paths_ansible_writes_are_refused(self):
        """A path a role writes to, or generates, is in MACHINE (gitea/ is no prefix this script takes)."""
        roles = REPO / "ansible/roles/openbao_setup/tasks"
        text = "\n".join(p.read_text() for p in roles.glob("*.yml"))
        written = set(re.findall(r'url: "\{\{ openbao_url \}\}/v1/secret/data/([A-Za-z0-9_/-]+)"', text)) | set(
            re.findall(r"path: ([A-Za-z0-9_-]+/nats/[A-Za-z0-9_-]+) \}", text)
        )
        apps = (
            (REPO / "ansible/inventory/group_vars/all/vars.yml")
            .read_text()
            .split("\nmanaged_apps:")[1]
            .split("\n\n")[0]
        )
        seeded = re.findall(r"- path: (\S+)", apps)
        self.assertTrue(seeded)
        written |= set(seeded)
        self.assertGreater(len(written), 8)
        for path in written:
            self.assertRegex(path, secret.MACHINE)


def in_a_terminal():
    """The program Terminal runs: the real command line and the real hidden(), over the stand-in."""
    bao, real = StandIn(), urllib.request.build_opener
    programs = {"bao": MINE, "ansible-vault": VAULT}
    with (
        mock.patch.object(urllib.request, "build_opener", lambda *h: real(*h, bao)),
        mock.patch.object(secret, "run_quiet", lambda *argv, **_: programs[argv[0]]),
    ):
        code = secret.main(sys.argv[2:])
    print("exit", code, "holds", {path: [len(v) for v in versions[-1].values()] for path, versions in bao.kv.items()})


def terminals():
    try:
        for fd in pty.openpty():
            os.close(fd)
    except OSError:
        return False
    return True


@unittest.skipUnless(terminals() or os.environ.get("CI"), "a session's sandbox has no terminals; CI has")
class Terminal(unittest.TestCase):
    """What a person sees, in a real terminal, with the output also going to a log as the operator's commands do."""

    def see(self, path, *typed):
        with tempfile.TemporaryDirectory() as d:
            pid, fd = pty.fork()
            if pid == 0:
                os.environ["PYTHONUNBUFFERED"] = "1"
                os.execvp(
                    "bash",
                    [
                        "bash",
                        "-c",
                        '"$0" "$1" --in-a-terminal save "$2" api_key 2>&1 | tee "$3"',
                        sys.executable,
                        __file__,
                        path,
                        f"{d}/log",
                    ],
                )
            seen, typed, end = b"", list(typed), time.monotonic() + 30
            while time.monotonic() < end:
                if select.select([fd], [], [], 0.1)[0]:
                    try:
                        got = os.read(fd, 4096)
                    except OSError:
                        got = b""
                    if not got:
                        break
                    seen += got
                if typed and typed[0][0] in seen:
                    os.write(fd, typed.pop(0)[1])
            os.close(fd)
            os.waitpid(pid, 0)
            self.assertEqual(typed, [], seen)
            return seen.decode(), Path(f"{d}/log").read_text()

    def test_a_pasted_value_is_stored_and_never_shown(self):
        for path, first in ((A, []), (LICENSED, [(b"Type yes:", b"yes\n")])):
            for text in self.see(f"secret/{path}", *first, (b"press Enter", b"PASTED-VALUE-1\n")):
                self.assertNotIn("PASTED", text)
                self.assertIn(f"exit 0 holds {{'{path}': [14]}}", text)

    def test_a_paste_of_several_lines_is_refused_and_never_shown(self):
        for paste in (b"PASTED-1\nPASTED-2\nPASTED-3\n", b"PASTED-1\nPASTED-UNFINISHED", b"PASTED-1\r\nPASTED-2"):
            for text in self.see(A, (b"press Enter", paste)):
                self.assertNotIn("PASTED", text)
                self.assertIn("more than one line", text)
                self.assertIn("exit 1 holds {}", text)

    def test_what_was_pasted_before_the_question_is_refused(self):
        for early in (b"yes\nPASTED-EARLY\n", b"yes\nPASTED-EA"):
            for text in self.see(LICENSED, (b"Type yes:", early)):
                self.assertNotIn("PASTED", text)
                self.assertIn("before the question", text)
                self.assertIn("exit 1 holds {}", text)

    def test_a_line_without_an_end_writes_nothing(self):
        for typed in (b"\x04", b"PASTED-HALF\x04"):
            for text in self.see(A, (b"press Enter", typed)):
                self.assertNotIn("PASTED", text)
                self.assertIn("no whole line", text)
                self.assertIn("exit 1 holds {}", text)


if __name__ == "__main__":
    in_a_terminal() if sys.argv[1:2] == ["--in-a-terminal"] else unittest.main()
