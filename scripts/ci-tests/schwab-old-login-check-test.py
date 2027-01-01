#!/usr/bin/env python3
"""The old-login check (k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml)
against a pretend Schwab, OpenBao and clock. Nothing is called."""

import base64
import contextlib
import io
import json
import os
import unittest
import urllib.parse
from pathlib import Path
from unittest import mock

import yaml

JOB = Path(__file__).resolve().parents[2] / "k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml"
POD = yaml.safe_load(JOB.read_text())["spec"]["template"]["spec"]["containers"][0]
ENV = {e["name"]: e["value"] for e in POD["env"]}
SECRETS = [
    "OLD-REFRESH",
    "NEW-REFRESH",
    "ACCESS-",
    "APP-KEY",
    "APP-SECRET",
    "VAULT-TOKEN",
    "POD-JWT",
    "HASH-1",
    "FIRST-REFRESH",
    "THIRD-REFRESH",
    "secretword",
]


class World:
    """The login is replaced at login_at; old_dies and old_access_dies are
    seconds after it (None: never)."""

    def __init__(
        self,
        login_at=700,
        old_dies=None,
        old_access_dies=None,
        new_dies=None,
        new_refresh="NEW-REFRESH",
        outage=(),
        refresh_status=400,
        store_down=(),
        versions=None,
        unreadable=(),
        new_no_verdict=(),
        dead=(),
        refusal=None,
        old_end="2027-01-01T00:00:00Z",
        third_at=None,
        accounts_down=(),
    ):
        self.now, self.start = 1_000_000.0, 1_000_000.0
        self.login_at, self.old_dies, self.old_access_dies = login_at, old_dies, old_access_dies
        self.new_dies, self.new_refresh, self.outage = new_dies, new_refresh, outage
        self.refresh_status, self.store_down = refresh_status, store_down
        self.access, self.calls = {}, []
        self.unreadable = unreadable  # versions OpenBao answers 503 for
        self.new_no_verdict = new_no_verdict  # which tries of the new login get a 503
        self.new_tries = 0
        self.dead_tokens = dead
        self.old_end, self.accounts_down = old_end, accounts_down
        self.third_at = third_at  # seconds after the new login, when one more is stored
        self.refusal = refusal  # the error code of a refused login
        self.versions = versions  # {number: (refresh token, its end, stored at)}, the highest current

    def since_login(self):
        return self.now - self.start - self.login_at

    def dead(self, after):
        return after is not None and self.since_login() >= after

    def down(self, spans):
        return any(a <= self.now - self.start < b for a, b in spans)

    def send(self, url, headers=None, data=None):
        self.now += 0.2
        self.calls.append((self.now, url))
        if url.startswith(ENV["VAULT_ADDR"]):
            return self.openbao(url, headers, data)
        if self.down(self.outage):
            return 503, b"OLD-REFRESH"
        if url == "https://api.schwabapi.com/v1/oauth/token":
            basic = base64.b64decode(headers["Authorization"].split()[1]).decode()
            assert basic == "APP-KEY:APP-SECRET"
            token = urllib.parse.parse_qs(data.decode())["refresh_token"][0]
            if token == "NEW-REFRESH":
                self.new_tries += 1
                if self.new_tries in self.new_no_verdict:
                    return 503, b""
            if token in self.dead_tokens or self.dead(self.old_dies if token == "OLD-REFRESH" else self.new_dies):
                return self.refresh_status, json.dumps(
                    {"error": self.refusal or "invalid_grant", "error_description": token}
                ).encode()
            access = f"ACCESS-{len(self.access)}"
            self.access[access] = (token, self.now + 1800)
            return 200, json.dumps({"access_token": access, "refresh_token": token, "expires_in": 1800}).encode()
        assert url == "https://api.schwabapi.com/trader/v1/accounts/accountNumbers", url
        token, ends = self.access[headers["Authorization"].split()[1]]
        if self.down(self.accounts_down):
            return 401, b""
        if self.now > ends or (token == "OLD-REFRESH" and self.dead(self.old_access_dies)):
            return 401, b"no"
        return 200, b'[{"accountNumber": "HASH-1"}]'

    def openbao(self, url, headers, data):
        if self.down(self.store_down):
            return 503, b""
        if url.endswith("auth/kubernetes/login"):
            assert json.loads(data) == {"role": ENV["VAULT_KUBE_ROLE"], "jwt": "POD-JWT"}
            return 200, b'{"auth": {"client_token": "VAULT-TOKEN"}}'
        assert headers["X-Vault-Token"] == "VAULT-TOKEN"
        version, created = 1, "1970-01-12T13:00:00.123456789Z"
        if url.endswith(ENV["KEY_PATH"]):
            fields = {"api_key": "APP-KEY", "api_secret": "APP-SECRET"}
        elif self.versions:
            path, _, asked = url.partition("?version=")
            assert path.endswith(ENV["TOKEN_PATH"])
            version = int(asked or max(self.versions))
            if version in self.unreadable:
                return 503, b""
            if version not in self.versions:
                return 404, b'{"data": {"data": null, "metadata": {"version": 1}}}'
            token, ends, *stored = self.versions[version]
            created = (stored or ["1970-01-12T13:00:00.123456789Z"])[0]  # the pretend day
            fields = {"refresh_token": token, "expires_at": ends, "issued_at": f"2026-12-28T16:20:{version:02}Z"}
        else:
            assert url.endswith(ENV["TOKEN_PATH"])
            done = self.since_login() >= 0
            fields = {
                "refresh_token": self.new_refresh if done else "OLD-REFRESH",
                "expires_at": self.old_end if not done or self.new_refresh == "OLD-REFRESH" else "2027-01-04T16:20:01Z",
            }
            if self.third_at is not None and self.since_login() >= self.third_at:
                fields["refresh_token"] = "THIRD-REFRESH"
        return 200, json.dumps(
            {"data": {"data": fields, "metadata": {"version": version, "created_time": created}}}
        ).encode()


def run(world, mode="watch"):
    check = {"__name__": "check"}
    exec(compile(POD["args"][0], "check.py", "exec"), check)
    check["send"] = world.send
    check["open"] = lambda path: io.StringIO("POD-JWT")

    def sleep(seconds):
        world.now += seconds

    out = io.StringIO()
    with (
        mock.patch.dict(os.environ, {**ENV, "MODE": mode}),
        contextlib.redirect_stdout(out),
        mock.patch("time.time", lambda: world.now),
        mock.patch("time.sleep", sleep),
    ):
        code = check["main"]()
    text = out.getvalue()
    for secret in SECRETS:
        assert secret not in text, f"{secret} was printed"
    return code, text


class OldLoginCheck(unittest.TestCase):
    def test_once_tries_the_stored_login_and_stops(self):
        world = World()
        code, text = run(world, "once")
        self.assertEqual(code, 0)
        self.assertIn("stored login accepted (200)", text)
        self.assertIn("access token accepted (200)", text)
        self.assertNotIn("waiting", text)

    def test_a_login_that_ends_the_old_one_at_once(self):
        code, text = run(World(old_dies=0, old_access_dies=0))
        self.assertEqual(code, 0)
        self.assertIn("old login REFUSED (400 invalid_grant)", text)
        self.assertIn("old access token REFUSED (401)", text)
        self.assertTrue(text.rstrip().endswith("DONE: the new login ended the old one"))

    def test_the_access_token_is_watched_after_the_login_has_died(self):
        code, text = run(World(old_dies=0))
        self.assertEqual(code, 0)
        self.assertIn("old access token ran out by itself", text)
        # Renewed within 5 minutes of the login, so at least 25 are watched.
        self.assertGreaterEqual(text.count("old access token accepted"), 24)

    def test_a_login_that_dies_later_gives_the_minute(self):
        _, text = run(World(old_dies=600, old_access_dies=600))
        first = next(line for line in text.splitlines() if "old login REFUSED" in line)
        seconds = int(first.split("+")[1].split(" s")[0])
        self.assertTrue(590 <= seconds <= 670, first)

    def test_an_old_login_that_lives_on_is_watched_to_the_end(self):
        world = World()
        code, text = run(world)
        self.assertEqual(code, 0)
        self.assertNotIn("old login REFUSED", text)
        self.assertIn("DONE: the watch is over, and the old login still works", text)
        self.assertGreater(world.since_login(), 7 * 3600)

    def test_a_refused_new_login_stops_the_check(self):
        code, text = run(World(new_dies=120))
        self.assertEqual(code, 2)
        self.assertEqual(text.count("new login REFUSED"), 2)
        self.assertIn("STOP: THE NEW LOGIN IS REFUSED", text)

    def test_schwab_being_down_is_no_verdict(self):
        _, text = run(World(outage=[(700, 2000)]))
        self.assertIn("old login no verdict (503)", text)
        self.assertNotIn("REFUSED", text)

    def test_refusals_of_both_are_not_taken_for_the_old_one_ending(self):
        code, text = run(World(old_dies=0, old_access_dies=0, new_dies=0))
        self.assertEqual(code, 2)
        self.assertNotIn("ended the old one", text)

    def test_only_a_refusal_beside_a_working_new_login_counts(self):
        code, text = run(World(old_dies=0, old_access_dies=0, new_no_verdict=(1, 2, 3)))
        self.assertEqual(code, 0)
        self.assertEqual(text.count("old login REFUSED"), 6)
        self.assertEqual(text.count("new login accepted"), 3)

    def test_an_unclear_minute_starts_the_count_again(self):
        code, text = run(World(old_dies=0, old_access_dies=0, new_no_verdict=(3,)))
        self.assertEqual(code, 0)
        self.assertEqual(text.count("old login REFUSED"), 6)

    def test_only_known_codes_are_printed(self):
        _, text = run(World(old_dies=0, old_access_dies=0, refusal="secretword"))
        self.assertIn("old login REFUSED (400 another code)", text)

    def test_a_refusal_of_the_app_or_the_request_is_no_verdict_on_the_login(self):
        for code in ("invalid_client", "unauthorized_client", "invalid_request", "unsupported_grant_type"):
            exit_code, text = run(World(old_dies=0, old_access_dies=0, refusal=code))
            self.assertEqual(exit_code, 1)
            self.assertIn(f"old login no verdict (400 {code})", text)
            self.assertNotIn("old login REFUSED", text)
            self.assertIn("STOP: the watch is over without a clear answer", text)

    def test_a_renewal_of_the_stored_login_is_not_a_new_login(self):
        code, text = run(World(new_refresh="OLD-REFRESH"))
        self.assertEqual(code, 1)
        self.assertIn("STOP: no new login came: the store still holds the same refresh token", text)
        self.assertNotIn("NEW LOGIN stored", text)

    def test_openbao_away_to_the_end_is_not_called_no_login(self):
        code, text = run(World(store_down=[(300, 10**6)]))
        self.assertEqual(code, 1)
        self.assertIn("STOP: OpenBao gives no login, so a new one may have come unseen", text)

    def test_a_401_for_everybody_is_no_verdict_on_the_old_access_token(self):
        _, text = run(World(old_dies=0, accounts_down=[(700, 1000)]))
        self.assertIn("old access token no verdict (401)", text)
        self.assertNotIn("old access token REFUSED", text)
        self.assertIn("old access token accepted (200)", text)

    def test_an_old_login_that_ran_out_is_not_said_to_be_ended(self):
        code, text = run(World(old_dies=0, old_end="1970-01-12T14:00:00Z"))
        self.assertEqual(code, 1)
        self.assertIn("STOP: the old login has now run out by itself", text)
        self.assertNotIn("ended the old one", text)

    def test_one_more_login_during_the_watch_is_not_a_refused_new_one(self):
        code, text = run(World(new_dies=120, third_at=100))
        self.assertEqual(code, 1)
        self.assertIn("STOP: another login was stored meanwhile", text)
        self.assertNotIn("THE NEW LOGIN IS REFUSED", text)

    def test_once_fails_when_the_access_token_does_not_work(self):
        code, text = run(World(accounts_down=[(0, 100)]), "once")
        self.assertEqual(code, 1)
        self.assertIn("STOP: its access token does not work", text)

    def test_openbao_away_while_waiting_is_ridden_out(self):
        code, text = run(World(old_dies=0, old_access_dies=0, store_down=[(300, 900)]))
        self.assertEqual(code, 0)
        self.assertIn("NEW LOGIN stored", text)

    def test_no_login_ends_the_wait(self):
        code, text = run(World(login_at=10**6))
        self.assertEqual(code, 1)
        self.assertIn("STOP: no new login came", text)

    def test_a_dead_stored_login_stops_at_the_start(self):
        code, text = run(World(login_at=0, new_dies=0))
        self.assertEqual(code, 1)
        self.assertNotIn("ready", text)

    def test_schwab_is_asked_little(self):
        world = World()
        run(world)
        asked = [at for at, url in world.calls if "schwabapi" in url]
        for at in asked:
            self.assertLessEqual(sum(at <= other < at + 60 for other in asked), 4)

    LATER, GONE = "2027-01-04T16:20:01Z", "1970-01-02T00:00:00Z"
    LONG_AGO = ("FIRST-REFRESH", GONE, "1970-01-02T00:00:00.5Z")  # nothing below it is read

    def after_login(self, versions=None, **kw):
        versions = versions or {5: self.LONG_AGO, 6: ("OLD-REFRESH", self.LATER), 7: ("NEW-REFRESH", self.LATER)}
        return run(World(login_at=0, versions=versions, **kw), "previous")

    def test_previous_says_that_the_old_login_still_works(self):
        code, text = self.after_login()
        self.assertEqual(code, 1)
        self.assertTrue(text.rstrip().endswith("VERDICT: NOT CLEAR: count the old login as alive"))
        self.assertEqual(text.count("version 6 accepted (200)"), 3)
        self.assertEqual(text.count("current login accepted (200)"), 3)
        self.assertIn("RESULT: version 6 is STILL ALIVE", text)

    def test_previous_says_that_the_old_login_has_ended(self):
        code, text = self.after_login(old_dies=0)
        self.assertEqual(code, 0)
        self.assertEqual(text.count("version 6 REFUSED (400 invalid_grant)"), 3)
        self.assertIn(
            "VERDICT: ALL DEAD but the current login, first stored at 1970-01-12T13:00:00Z", text.splitlines()[-1]
        )
        self.assertIn("RESULT: version 6 is dead", text)

    def test_previous_finds_a_stolen_login_that_outlives_two_new_ones(self):
        code, text = self.after_login(
            {
                4: self.LONG_AGO,
                5: ("OLD-REFRESH", self.LATER),
                6: ("FIRST-REFRESH", self.LATER),
                7: ("NEW-REFRESH", self.LATER),
            },
            dead=("FIRST-REFRESH",),
        )
        self.assertEqual(code, 1)
        self.assertNotIn("ALL DEAD", text)
        self.assertIn("RESULT: version 6 is dead", text)
        self.assertIn("RESULT: version 5 is STILL ALIVE", text)

    def test_previous_finds_a_living_login_below_one_that_ran_out(self):
        _, text = self.after_login(
            {
                4: self.LONG_AGO,
                5: ("OLD-REFRESH", self.LATER),
                6: ("FIRST-REFRESH", self.GONE),
                7: ("NEW-REFRESH", self.LATER),
            },
            dead=("FIRST-REFRESH",),
        )
        self.assertIn("RESULT: version 6 is dead (it ran out by itself)", text)
        self.assertIn("RESULT: version 5 is STILL ALIVE", text)

    def test_previous_dates_the_current_login_by_its_first_copy(self):
        """Stored again, by a renewal or because step 3 gave the same login: the
        verdict names the first time, so an old login never looks new."""
        code, text = self.after_login(
            {
                4: self.LONG_AGO,
                5: ("OLD-REFRESH", self.LATER, "1970-01-06T00:00:00Z"),
                6: ("NEW-REFRESH", self.LATER, "1970-01-07T01:02:03.4Z"),
                7: ("NEW-REFRESH", self.LATER),
            },
            old_dies=0,
        )
        self.assertEqual(code, 0)
        self.assertIn("RESULT: version 5 is dead", text)
        self.assertNotIn("version 6", text)
        self.assertIn("ALL DEAD but the current login, first stored at 1970-01-07T01:02:03Z", text.splitlines()[-1])

    def test_previous_reads_back_eight_days_and_no_further(self):
        world = World(
            login_at=0,
            old_dies=0,
            versions={
                4: self.LONG_AGO,
                5: self.LONG_AGO,
                6: ("OLD-REFRESH", self.LATER, "1970-01-05T00:00:00Z"),
                7: ("NEW-REFRESH", self.LATER),
            },
        )
        code, text = run(world, "previous")
        self.assertEqual(code, 0)
        self.assertIn("RESULT: version 6 is dead", text)
        self.assertFalse([url for _, url in world.calls if url.endswith("?version=4")])

    def test_previous_with_no_earlier_version_says_so(self):
        for versions in ({1: ("NEW-REFRESH", self.LATER)}, {6: self.LONG_AGO, 7: ("NEW-REFRESH", self.LATER)}):
            code, text = self.after_login(versions)
            self.assertEqual(code, 1)
            self.assertIn("RESULT: no other login from the last 8 days was tried", text)

    def test_previous_never_passes_over_a_version_it_cannot_read(self):
        gone = {5: ("OLD-REFRESH", self.LATER), 7: ("NEW-REFRESH", self.LATER)}
        kept = {6: ("FIRST-REFRESH", self.LATER), **gone}
        for versions, unreadable in ((gone, ()), (kept, (6,))):
            code, text = self.after_login(versions, unreadable=unreadable, old_dies=0)
            self.assertEqual(code, 1)
            self.assertIn("RESULT: OpenBao gave no login for version 6", text)
            self.assertIn("VERDICT: NOT CLEAR", text)

    def test_previous_wants_every_version_read_before_all_dead(self):
        code, text = self.after_login(
            {5: ("FIRST-REFRESH", self.LATER), 6: ("OLD-REFRESH", self.LATER), 7: ("NEW-REFRESH", self.LATER)},
            old_dies=0,
            unreadable=(5,),
        )
        self.assertEqual(code, 1)
        self.assertIn("RESULT: version 6 is dead", text)
        self.assertNotIn("ALL DEAD", text)

    def test_previous_calls_nothing_dead_while_schwab_is_unclear(self):
        code, text = self.after_login(old_dies=0, new_no_verdict=(2,))
        self.assertEqual(code, 1)
        self.assertIn("RESULT: version 6 has no answer", text)

    def test_previous_says_when_each_login_was_stored(self):
        _, text = self.after_login(
            {
                5: self.LONG_AGO,
                6: ("OLD-REFRESH", self.LATER, "1970-01-07T01:02:03.4Z"),
                7: ("NEW-REFRESH", self.LATER, "1970-01-12T04:05:06.7Z"),
            }
        )
        self.assertIn("the current login was first stored at 1970-01-12T04:05:06Z", text)
        self.assertIn("version 6 was stored at 1970-01-07T01:02:03Z", text)

    def test_previous_goes_by_the_first_copy_of_a_login_stored_twice(self):
        _, text = self.after_login(
            {
                4: self.LONG_AGO,
                5: ("OLD-REFRESH", self.GONE),
                6: ("OLD-REFRESH", self.LATER),
                7: ("NEW-REFRESH", self.LATER),
            },
            old_dies=0,
        )
        self.assertIn("RESULT: version 5 is dead (it ran out by itself)", text)
        self.assertNotIn("version 6", text)

    def test_previous_stops_at_once_when_the_new_login_is_refused(self):
        code, text = self.after_login(new_dies=0)
        self.assertEqual(code, 2)
        self.assertEqual(text.count("current login REFUSED"), 1)
        self.assertIn("STOP: THE NEW LOGIN IS REFUSED", text)
        self.assertNotIn("VERDICT", text)


if __name__ == "__main__":
    unittest.main()
