#!/usr/bin/env python3
"""Put a credential into OpenBao, copy one, delete an old copy, or change an account's password. The operator runs it.

    secret.py save PATH FIELD [FIELD ...]     ask for each value (hidden) and store it
    secret.py save PATH FIELD --generate      store a new random password instead of asking
    secret.py copy FROM TO                    copy a whole path and compare the two
    secret.py delete OLD --replacement NEW    delete every version of OLD, once NEW holds the same
    secret.py password ACCOUNT                give a person's OpenBao account a new password (asked for, hidden),
                                              check both, and end every person's sign-in to OpenBao itself
    secret.py password ACCOUNT --generate     the same with a random password that nobody is told: closes the account

PATH is secret/<namespace that reads it>/<vendor or service>, one credential per path.
Each command can be run again: what is already done is said and left alone. The exceptions are
--generate --replace, which makes another password each time, and password, which does all its steps again. A different value is replaced
only with --replace.

No value and no token is printed, logged, or given to another program: the script talks to
OpenBao itself. It says which login it uses and why, and asks before it uses the admin token.
Procedure, and the table of credentials: chalupa-brain docs/secret-storage.md.
"""

import argparse
import contextlib
import functools
import hmac
import http.client
import json
import os
import re
import secrets
import select
import ssl
import subprocess
import sys
import termios
import time
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
# Fixed on purpose: a setting in the environment could send a token elsewhere.
ADDR = "https://openbao.chalupatech.com"
MOUNT = "secret"

SEGMENT = r"[A-Za-z0-9][A-Za-z0-9_-]*"
PATH = re.compile(rf"(?:{MOUNT}/)?({SEGMENT}(?:/{SEGMENT}){{1,3}})")
FIELD = re.compile(
    r"(?=.{1,32}$)([a-z]+([_-][a-z]+)*|[A-Z]+([_-][A-Z]+)*)"
)  # words only, so a key put here by mistake is refused
OWN = re.compile(r"schwab-[a-z0-9]+/.+")  # what policy-user.hcl.j2 lets a person's own login write
ADMIN = re.compile(r"(sharadar|platform|observability)/.+")
# Written by Ansible, a Job or a service: a value put there by hand is overwritten, or breaks its writer.
MACHINE = re.compile(
    r"schwab-[a-z0-9]+/(tokens|nats)(/.+)?|schwab-[a-z0-9]+/(timescaledb/backup|report-texts)|sharadar/backup"
    r"|platform/(nats|grafana|telemetry|openbao-snapshot)(/.+)?|platform/(longhorn-backup|offsite-copy|gitea-backup)"
)
# A terminal holds about 1024 bytes that no one has read yet (macOS), so a much longer paste could arrive cut.
LONGEST = 1000
LIVE = (
    "sudo -u k8sadmin kubectl --kubeconfig=/Users/k8sadmin/.kube/config"  # sees every namespace; the operator runs it
)
KINDS = "externalsecret,pod,rollout,deployment,statefulset,daemonset,cronjob,job,configmap"  # some services read OpenBao themselves
COLUMNS = (
    "NS:.metadata.namespace,NAME:.metadata.name,GEN:.metadata.generation,SYNCED:.status.syncedResourceVersion,"
    "WHY:.status.conditions[0].reason,PATHS:.spec.data[*].remoteRef.key"
)
ACCOUNT = re.compile(r"[a-z][a-z0-9_-]{0,31}")
SHORTEST, MOST = 16, 72  # characters in a person's new password; and bytes, of which bcrypt takes no more
LOG_IN = f"run `bao login -address={ADDR} -method=oidc -no-print`, then this command again"


class Refused(Exception):
    pass


def need(ok, why: str) -> None:
    if not ok:
        raise Refused(why)


# ---------------------------------------------------------------- OpenBao


class AnyStatus(urllib.request.HTTPErrorProcessor):
    """Every status is an answer. So no redirect is followed either: it would carry the token to another address."""

    def http_response(self, request, response):
        return response

    https_response = http_response


@functools.cache
def tls() -> ssl.SSLContext:
    context = ssl.create_default_context()
    context.keylog_filename = None  # SSLKEYLOGFILE in the environment would save the keys to this traffic
    return context


class Bao:
    again = ""  # what to do when it is not known whether a write arrived; main() sets it

    def __init__(self, token: str, login: str):
        need(re.fullmatch(r"[A-Za-z0-9._-]+", token), f"{login} is not a token OpenBao gives")
        self._token, self.login = token, login
        # No proxy from the environment: one that opens the traffic would see the token.
        self._open = urllib.request.build_opener(
            AnyStatus, urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=tls())
        ).open

    def call(self, method: str, api: str, body: dict | None = None) -> tuple[int, dict]:
        """The status and the answer. The server's own error text is never shown: it could repeat a value."""
        req = urllib.request.Request(
            f"{ADDR}/v1/{api}",
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"X-Vault-Token": self._token, "Content-Type": "application/json"},
        )
        try:
            with self._open(req, timeout=30) as r:
                status, raw = r.status, r.read()
        except (OSError, http.client.HTTPException) as e:
            raise Refused(f"no answer from {ADDR} ({type(e).__name__}). Is Tailscale on? {self.again}") from None
        if status == 403:
            raise Refused(
                f"{self.login} may not {method} {api} (403)"
                + (
                    ", or is no longer valid: then put the new one in Ansible Vault"
                    if self.login == "the admin token"
                    else ""
                )
            )
        try:
            return status, json.loads(raw or b"{}")
        except ValueError:
            raise Refused(f"{ADDR} answered {method} {api} with {status} and no JSON") from None

    def read(self, path: str) -> tuple[int, dict | None]:
        """(version, fields). (0, None): nothing was ever there. (n, None): version n is deleted."""
        status, answer = self.call("GET", f"{MOUNT}/data/{path}")
        data = answer.get("data") or {}
        version = (data.get("metadata") or {}).get("version", 0)
        if status == 404:
            return version, None
        need(status == 200 and version and isinstance(data.get("data"), dict), f"reading {path} answered {status}")
        need(
            all(isinstance(v, str) for v in data["data"].values()),
            f"{path} holds a value that is not text, which this script does not handle",
        )
        return version, data["data"]

    def write(self, path: str, fields: dict, over: int) -> int:
        """Write only if the path is still at version `over`, and read it back."""
        status, answer = self.call("POST", f"{MOUNT}/data/{path}", {"data": fields, "options": {"cas": over}})
        need(status != 400, f"{path} was not written: it changed since it was read. {self.again}")
        need(status == 200, f"writing {path} answered {status}. {self.again}")
        written = answer["data"]["version"]
        need(
            settles(lambda: self.read(path)[0] >= written),
            f"{path} version {written} was written and does not show yet. {self.again}",
        )
        version, stored = self.read(path)
        need(version == written and same(stored, fields), f"{path} does NOT read back as written. {self.again}")
        return version

    def delete(self, path: str) -> None:
        status, _ = self.call("DELETE", f"{MOUNT}/metadata/{path}")
        need(status == 204, f"deleting {path} answered {status}")
        need(
            settles(lambda: self.call("GET", f"{MOUNT}/metadata/{path}")[0] == 404),
            f"{path} is still there after the delete. {self.again}",
        )

    def end_logins(self) -> None:
        """End every token that a person's sign-in made. Not for one account: a token is filed under the name as it was typed,
        and OpenBao takes any capitals (path_login.go of userpass). With sync, the answer comes when they are ended."""
        for under in ("userpass", "oidc"):
            status, _ = self.call("POST", f"sys/leases/revoke-prefix/auth/{under}", {"sync": True})
            need(status == 204, f"ending the sign-ins under auth/{under} answered {status}")

    def lets_in(self, account: str, password: str) -> bool:
        """Whether the password signs in. The token that gives is ended at once, by this login: our default policy lets no token end itself."""
        try:
            status, answer = self.call("POST", f"auth/userpass/login/{account}", {"password": password})
        except Refused as e:
            raise Refused(
                f"OpenBao did not try the test sign-in as {account} (403). It closes an account for a while after several wrong "
                f"passwords: wait 15 minutes first. {self.again}"
                if "(403)" in str(e)
                else str(e)
            ) from None
        if status == 400 and "invalid username or password" in (answer.get("errors") or []):
            return False
        accessor = (answer.get("auth") or {}).get("accessor")
        need(status == 200 and accessor, f"a test sign-in as {account} answered {status}. {self.again}")
        status, _ = self.call("POST", "auth/token/revoke-accessor", {"accessor": accessor})
        need(status == 204, f"ending the test sign-in answered {status}. {self.again}")
        return True


def settles(ready) -> bool:
    """A standby member may answer a read, a moment behind the member that took the write."""
    for _ in range(5):
        if ready():
            return True
        time.sleep(1)
    return False


def same(a: dict | None, b: dict | None) -> bool:
    return (
        a is not None
        and b is not None
        and hmac.compare_digest(json.dumps(a, sort_keys=True).encode(), json.dumps(b, sort_keys=True).encode())
    )


# ---------------------------------------------------------------- logins


def echoes() -> bool:
    return bool(termios.tcgetattr(sys.stdin.fileno())[3] & termios.ECHO)


@contextlib.contextmanager
def unseen():
    """Nothing typed is shown, from the first question to the end: a value may be pasted a question too early."""
    fd = sys.stdin.fileno()
    before = termios.tcgetattr(fd)
    try:
        termios.tcsetattr(fd, termios.TCSANOW, [*before[:3], before[3] & ~termios.ECHO, *before[4:]])
        yield
    finally:
        termios.tcsetattr(fd, termios.TCSAFLUSH, before)


def ask(question: str) -> str:
    shown = echoes()
    print(question if shown else f"{question} (not shown)", end=" ", flush=True)
    answer = sys.stdin.readline().strip()
    if not shown:
        print(flush=True)
    return answer


def child(*argv: str, **how) -> subprocess.CompletedProcess:
    """Run a program without what else this shell has exported, which may be a credential."""
    own = {"git": "|(GIT|SSH)_.*|(?i:(https?|all|no)_proxy)", "ansible-vault": "|ANSIBLE_.*"}.get(argv[0], "")
    env = {
        k: v
        for k, v in os.environ.items()
        if re.fullmatch(f"PATH|HOME|USER|LOGNAME|SHELL|TERM|TMPDIR|LANG|LC_.*{own}", k)
    }
    return subprocess.run(argv, env=env, stdout=subprocess.PIPE, text=True, check=False, **how)


def run_quiet(*argv: str, **how) -> str | None:
    """A program's output, or None if it failed. Its output holds a credential: no error may show it."""
    try:
        done = child(*argv, **how)
    except FileNotFoundError:
        raise Refused(f"{argv[0]} is not installed, or not on this shell's PATH") from None
    return done.stdout if done.returncode == 0 else None


def own_login(why: str) -> Bao:
    print(f"Login: your own OpenBao login, because {why}.")
    token = (run_quiet("bao", "print", "token", stderr=subprocess.DEVNULL) or "").strip()
    need(token, f"you are not logged in to OpenBao: {LOG_IN}")
    bao = Bao(token, "your own login")
    try:
        status, answer = bao.call("GET", "auth/token/lookup-self")
    except Refused as e:
        raise Refused(f"your OpenBao login has ended: {LOG_IN}" if "(403)" in str(e) else str(e)) from None
    policies = (answer.get("data") or {}).get("policies")
    need(status == 200 and policies, f"OpenBao did not say what your login may do ({status})")
    need("root" not in policies, f"the login saved on this machine is the admin token, not yours: {LOG_IN}")
    return bao


def admin_login(why: str) -> Bao:
    print(f"Login: the admin token from Ansible Vault, because {why}.")
    print(
        "It can do anything in OpenBao. This run keeps it in memory, and never prints it, saves it or gives it to another program."
    )
    need(
        ask("Use the admin token for this run? Type yes:") == "yes",
        "stopped: the admin token was not read, and nothing changed",
    )
    text = run_quiet("ansible-vault", "view", "inventory/group_vars/all/vault.yml", cwd=REPO / "ansible") or ""
    found = re.search(r"""^vault_openbao_root_token:[ \t]*(["']?)([^\s"']+)\1[ \t]*$""", text, re.M)
    need(found, "the admin token could not be read from Ansible Vault")
    return Bao(found[2], "the admin token")


def login_for(*paths: str) -> Bao:
    closed = sorted({p.split("/")[0] for p in paths if not OWN.fullmatch(p)})
    if closed:
        return admin_login(f"no personal login may open {MOUNT}/{closed[0]}/")
    return own_login(f"{MOUNT}/schwab-<name>/ is what personal logins are for")


# ---------------------------------------------------------------- what is asked for


def path_of(text: str) -> str:
    # What was typed is not repeated in a refusal: it may be a value put in the wrong place.
    m = PATH.fullmatch(text)
    need(m, f"a path looks like {MOUNT}/<namespace>/<vendor or service>")
    need(
        OWN.fullmatch(m[1]) or ADMIN.fullmatch(m[1]),
        f"a path starts with {MOUNT}/schwab-<name>/, {MOUNT}/sharadar/, {MOUNT}/platform/ or {MOUNT}/observability/",
    )
    return m[1]


def writable(path: str) -> str:
    need(
        not MACHINE.fullmatch(path),
        f"{MOUNT}/{path} is written by Ansible, a Job or a service, not by hand: change it there",
    )
    return path


def hidden(prompt: str) -> str:
    """One line, not shown. getpass would take the first line of a longer paste and drop the rest unsaid."""
    fd = sys.stdin.fileno()
    shown = termios.tcgetattr(fd)
    silent = [
        *shown[:3],
        shown[3] & ~(termios.ECHO | termios.ICANON),
        *shown[4:],
    ]  # not by the line: an unfinished one shows too
    silent[6] = [*shown[6]]
    silent[6][termios.VMIN], silent[6][termios.VTIME] = 1, 0
    typed = b""
    try:
        termios.tcsetattr(fd, termios.TCSANOW, silent)
        need(
            not select.select([fd], [], [], 0)[0],
            "something was typed or pasted before the question: nothing was written",
        )
        need(not termios.tcgetattr(fd)[3] & termios.ECHO, "this terminal cannot hide what is typed")
        print(prompt, end=" ", flush=True)
        while not re.search(b"[\n\x04]", typed) or select.select([fd], [], [], 1)[0]:
            got = os.read(fd, 4096)
            typed += got
            if not got:
                break
    finally:
        termios.tcsetattr(fd, termios.TCSAFLUSH, shown)  # drops what was not read, so none of it reaches the shell
        print(flush=True)
    line, _, more = typed.partition(b"\n")
    need(not more, "more than one line was pasted: nothing was written")
    need(typed.endswith(b"\n"), "no whole line was given: nothing was written")
    try:
        return line.decode()
    except UnicodeDecodeError:
        raise Refused("what was pasted is not text: nothing was written") from None


def value_for(field: str) -> str:
    value = hidden(f"{field} (hidden; paste it and press Enter):")
    need(value, f"{field} is empty: nothing was written")
    need(
        value.isprintable() and value == value.strip(),
        f"{field} has a space at an end, or a character that does not print: copy it again. Nothing was written",
    )
    need(
        len(value.encode()) <= LONGEST,
        f"{field} is longer than {LONGEST} bytes, which a terminal may cut off: nothing was written",
    )
    return value


def size(fields: dict, names=None) -> str:
    return ", ".join(f"{n} ({len(fields[n])} characters)" for n in sorted(names or fields))


# ---------------------------------------------------------------- the operations


def save(path: str, fields: list[str], *, generate: bool, replace: bool) -> None:
    writable(path)
    need(
        all(FIELD.fullmatch(f) for f in fields),
        "a field is a short name such as api_key. The value is asked for, never given on the command line",
    )
    need(len(set(fields)) == len(fields), "a field is named twice")
    need(not generate or len(fields) == 1, "--generate makes one password, for one field")
    bao = login_for(path)
    version, now = bao.read(path)
    now = now or {}
    if now:
        print(f"{MOUNT}/{path} is at version {version}: {size(now)}.")
    if generate and fields[0] in now and not replace:
        print("Already there, and nothing was generated. --replace makes a new password.")
        return
    new = {f: secrets.token_hex(24) if generate else value_for(f) for f in fields}
    if same(now, {**now, **new}):
        print(f"Already there: the same value{'s' if len(new) > 1 else ''}. Nothing was written.")
        return
    need(
        replace or not now,
        f"{MOUNT}/{path} already holds something else, and nothing was written. Is the path right? "
        "--replace changes the fields you name and keeps the others",
    )
    version = bao.write(path, {**now, **new}, version)
    print(f"Stored {MOUNT}/{path} version {version}: {size(new)}. Read back: matches.")


def copy(source: str, target: str, *, replace: bool) -> None:
    writable(target)
    need(source != target, "the two paths are the same")
    here, there = source.split("/")[0], target.split("/")[0]
    need(
        here == there or there in ("sharadar", "platform"),
        f"every pod in {there} could then read {MOUNT}/{source}. Give the second reader a policy for that one path instead",
    )
    if target in granted():
        print(
            f"chalupa-infra gives another namespace, or one service, its own policy for {MOUNT}/{target} (ansible/roles/openbao_setup). It could then read this credential."
        )
        need(ask("Copy it there? Type yes:") == "yes", "stopped: nothing was copied")
    bao = login_for(source, target)
    source_version, fields = bao.read(source)
    need(fields, f"{MOUNT}/{source} holds nothing to copy")
    version, now = bao.read(target)
    if same(now, fields):
        print(
            f"Already there: {MOUNT}/{target} version {version} matches {MOUNT}/{source} version {source_version}. Nothing was written."
        )
        return
    if now:
        print(f"{MOUNT}/{target} is at version {version}: {size(now)}.")
        need(
            replace, f"{MOUNT}/{target} already holds something else, and nothing was written. --replace overwrites it"
        )
        lost = sorted(set(now) - set(fields))
        need(
            not lost,
            f"{MOUNT}/{target} has fields that {MOUNT}/{source} lacks ({', '.join(lost)}), and a copy would drop them",
        )
    version = bao.write(target, fields, version)
    need(
        bao.read(source) == (source_version, fields),
        f"{MOUNT}/{source} changed while it was copied, so {MOUNT}/{target} holds the older value. {bao.again}",
    )
    print(
        f"Copied {MOUNT}/{source} version {source_version} to {MOUNT}/{target} version {version}: {size(fields)}. The two match."
    )


def granted() -> set[str]:
    """The paths that have a policy of their own, so readers besides their namespace."""
    tasks = (REPO / "ansible/roles/openbao_setup/tasks").glob("*.yml")
    return {p for f in tasks for p in re.findall(rf'path "{MOUNT}/data/([A-Za-z0-9_/-]+)"', f.read_text())}


def named_in_repo(path: str) -> tuple[list[str], list[str]]:
    """Where chalupa-infra's main names the path, and the templated paths that could stand for it."""
    git = ("git", "-C", str(REPO))
    origin = child(*git, "remote", "get-url", "origin").stdout.strip()
    need(
        re.search(r"[:/]Chalupa-Tech/chalupa-infra(\.git)?/?$", origin),
        "this checkout's origin is not Chalupa-Tech/chalupa-infra, so the path's readers are unknown",
    )
    main_now = child(*git, "ls-remote", "origin", "refs/heads/main").stdout.partition("\t")[
        0
    ]  # a local name for it may be old
    need(
        re.fullmatch("[0-9a-f]{40,64}", main_now) and child(*git, "fetch", "--quiet", "origin", "main").returncode == 0,
        "chalupa-infra's main could not be fetched, so the path's readers are unknown",
    )

    def grep(pattern: str) -> list[str]:
        done = child(*git, "grep", "-nIE", pattern, main_now)
        need(done.returncode in (0, 1), "git grep failed, so the path's readers are unknown")
        return [line.removeprefix(f"{main_now}:") for line in done.stdout.splitlines()]

    exact = grep(rf"(^|[^A-Za-z0-9_-]){path}($|[^A-Za-z0-9_/-]|/($|[^A-Za-z0-9_{{-]))")
    maybe = []
    filled_in = r"\{\{.*?\}\}|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"  # by Helm, Ansible or a shell
    for line in grep(r"(\{\{|\$).*/|/.*(\{\{|\$)"):
        for m in re.finditer(rf"(?:{filled_in}|[A-Za-z0-9_/-])+", line.split(":", 2)[2]):
            literal = [re.escape(p) for p in re.split(filled_in, re.split(rf"(?:^|/){MOUNT}/(?:data/)?", m[0])[-1])]
            # One that is all template says nothing here: what fills it in is a literal somewhere else.
            if (
                len(literal) > 1
                and re.search("[A-Za-z0-9]", "".join(literal))
                and re.fullmatch(".+".join(literal), path)
            ):
                maybe.append(line)
                break
    return exact, maybe


def delete(old: str, new: str) -> None:
    writable(old)
    need(old != new, "the replacement is the path to delete")
    exact, maybe = named_in_repo(old)
    where = "\n".join(f"  {line[:160]}" for line in exact[:10])
    need(not exact, f"chalupa-infra's main still names {old} ({len(exact)} lines), so something may read it:\n{where}")
    bao = admin_login("no personal login may delete every version of a secret")
    version, gone = bao.read(old)
    if not version:
        need(
            bao.call("GET", f"{MOUNT}/metadata/{old}")[0] == 404,
            f"{MOUNT}/{old} never held a value, but its settings are there. This script leaves them alone",
        )
        print(f"Nothing to delete: nothing is at {MOUNT}/{old}. It was deleted earlier, or the path is mistyped.")
        return
    need(
        gone, f"the newest version of {MOUNT}/{old} is deleted or empty, so it cannot be compared with the replacement"
    )
    kept_version, kept = bao.read(new)
    need(kept is not None, f"{MOUNT}/{new} holds nothing: it does not replace {MOUNT}/{old}")
    differ = sorted(f for f in gone if f not in kept or not same({f: gone[f]}, {f: kept[f]}))
    need(not differ, f"{MOUNT}/{new} does not hold the same {', '.join(differ)} as {MOUNT}/{old}")
    print(f"{MOUNT}/{new} version {kept_version} holds the same {size(gone)}.")
    if maybe:
        print(f"These lines of chalupa-infra build a path from a template, and it could be {MOUNT}/{old}:")
        print("\n".join(f"  {line}" for line in maybe))
        need(
            ask("Look at what each one fills in. Type none if none of them reads it:") == "none",
            "stopped: something may still read it, and nothing was deleted",
        )
    print(
        f"The cluster may still run what main no longer says. This must print 0, and no error:\n"
        f"  all=$({LIVE} get {KINDS} -A -o yaml) && printf %s \"$all\" | grep -cE '{old}([^A-Za-z0-9_/-]|$)'"
    )
    print(
        f"Every reader of {MOUNT}/{new} must be listed here with SecretSynced, and with SYNCED starting with the number under GEN "
        f"(else it synced the old path):\n  {LIVE} get externalsecret -A -o custom-columns='{COLUMNS}' | grep -E 'GEN|{new}'"
    )
    need(
        ask("Type synced if both hold:") == "synced",
        "stopped: something in the cluster may still read it, and nothing was deleted",
    )
    print(f"This deletes every version of {MOUNT}/{old} and cannot be undone.")
    need(
        ask("Type the path to delete it:") in (old, f"{MOUNT}/{old}"),
        "stopped: that is not the path, and nothing was deleted",
    )
    need(
        bao.read(old) == (version, gone) and bao.read(new) == (kept_version, kept),
        "one of the two changed meanwhile, and nothing was deleted. Run the same command again",
    )
    bao.delete(old)
    print(f"Deleted: {MOUNT}/{old} is gone, with every version.")


def new_password(account: str, *, generate: bool) -> None:
    need(
        ACCOUNT.fullmatch(account),
        "an account is a short name in small letters. The password is asked for, never given on the command line",
    )
    bao = admin_login("only it may change the password of an account")
    # Compared here, so that a password typed in place of the name goes no further.
    status, answer = bao.call("LIST", "auth/userpass/users")
    need(status == 200, f"listing the accounts answered {status}, and nothing was changed")
    need(account in answer["data"]["keys"], "OpenBao has no account of that name, and nothing was changed")
    old = hidden(
        f"Old password of {account}, to check that it works now and is refused afterwards (hidden; only Enter if you do not know it):"
    )
    repeated = False
    if generate:
        new = secrets.token_hex(24)
    else:
        new = value_for(f"New password of {account}")
        need(
            len(new) >= SHORTEST and len(new.encode()) <= MOST,
            f"use {SHORTEST} to {MOST} characters: nothing was changed",
        )
        need(new != old, "the new password is the old one: nothing was changed")
        need(hidden("The new password again (hidden):") == new, "the two entries differ: nothing was changed")
        repeated = bao.lets_in(account, new)
    if repeated:
        print(f"That is the password of {account} already.")
        need(
            ask("Type repeat if an earlier run of this command set it:") == "repeat",
            "choose another password: nothing was changed",
        )
    elif old:
        need(
            bao.lets_in(account, old),
            "the old password you gave does not work now, and nothing was changed. If you do not know it, or an earlier run changed it, press only Enter there",
        )
    # From here on every stop, whatever it is, must say what may still be open.
    state = "may be changed or not"
    print(
        "Changing it now. Until ALL DONE appears below, the old password and what was signed in with it may still work.",
        flush=True,
    )  # a killed run says no more
    try:
        Bao.again = ""
        status, _ = bao.call("POST", f"auth/userpass/users/{account}/password", {"password": new})
        need(status == 204, f"changing the password answered {status}")
        state = "is changed"
        print("1 of 4: the password is changed.")
        bao.end_logins()
        print(
            "2 of 4: every sign-in to OpenBao with a password, and every `bao login` through the browser, is ended, for every account."
        )
        need(bao.lets_in(account, new), "the new password is refused")
        need(not old or not bao.lets_in(account, old), "THE OLD PASSWORD STILL WORKS")
        print(
            "3 of 4: the new password works. "
            + (
                "The old one was not given, so it was NOT tried."
                if not old
                else "The old one you gave is refused, but this run did not see it work before."
                if repeated
                else "The old one worked before, and is refused now."
            )
        )
        bao.end_logins()
        print("4 of 4: the same sign-ins are ended once more, for one that was under way during the change.")
    except (Exception, KeyboardInterrupt) as e:  # noqa: BLE001 - whatever stopped it, the operator must be told the password may be half changed
        what = str(e) if isinstance(e, Refused) else "stopped" if isinstance(e, KeyboardInterrupt) else type(e).__name__
        raise Refused(
            f"{what.rstrip('. ')}. This did not finish: the password {state}, and the old one, or what was signed in with it, may still work. "
            "Run the same command again" + ("" if generate else ", with the same new password")
        ) from None
    Bao.again = "It was all done"
    print(
        "If someone else had the old password: a browser sign-in they had under way can still finish for 5 minutes, so run this once more after that.\n"
        "Grafana, Gitea and Argo CD keep sign-ins of their own, which this does not end: end those there."
    )
    print(f"ALL DONE for {account}" + (": nobody knows its password now." if generate else "."))


# ---------------------------------------------------------------- command line


class Parser(argparse.ArgumentParser):
    def error(self, message):  # argparse repeats what it did not understand, which may be a value
        self.exit(
            2, f"{self.format_usage()}the arguments were not understood. A value is never given on the command line\n"
        )


def main(argv: list[str]) -> int:
    parser = Parser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True, metavar="save | copy | delete | password")
    p = commands.add_parser("save", allow_abbrev=False)
    p.add_argument("path")
    p.add_argument("fields", nargs="+", metavar="field")
    p.add_argument("--generate", action="store_true", help="store a new random password")
    p.add_argument("--replace", action="store_true", help="change a value that is there")
    p = commands.add_parser("copy", allow_abbrev=False)
    p.add_argument("source")
    p.add_argument("target")
    p.add_argument("--replace", action="store_true", help="overwrite what the target holds")
    p = commands.add_parser("delete", allow_abbrev=False)
    p.add_argument("old")
    p.add_argument("--replacement", required=True, metavar="NEW")
    p = commands.add_parser("password", allow_abbrev=False)
    p.add_argument("account")
    p.add_argument("--generate", action="store_true", help="a random password that nobody is told")
    a = parser.parse_args(argv)
    Bao.again = "Run the same command again: it says what is there"
    if getattr(a, "replace", False):  # a repeat would replace what someone saved since
        Bao.again = "Run it again WITHOUT --replace: it says what is there, and writes only where nothing is"
    if a.command == "password":
        Bao.again = "Nothing was changed"
    try:
        need(sys.stdin.isatty(), "this runs in the operator's own terminal: it asks questions")
        if a.command == "save":
            with unseen():
                save(path_of(a.path), a.fields, generate=a.generate, replace=a.replace)
        elif a.command == "password":
            with unseen():
                new_password(a.account, generate=a.generate)
        elif a.command == "copy":
            copy(path_of(a.source), path_of(a.target), replace=a.replace)
        else:
            delete(path_of(a.old), path_of(a.replacement))
    except Refused as e:
        print(f"REFUSED: {e}")
        return 1
    except KeyboardInterrupt:
        print(f"\nSTOPPED. {Bao.again}.")
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
