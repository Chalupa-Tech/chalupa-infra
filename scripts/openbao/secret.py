#!/usr/bin/env python3
"""Put a credential into OpenBao, copy one, or delete an old copy. The operator runs it.

    secret.py save PATH FIELD [FIELD ...]     ask for each value (hidden) and store it
    secret.py save PATH FIELD --generate      store a new random password instead of asking
    secret.py copy FROM TO                    copy a whole path and compare the two
    secret.py delete OLD --replacement NEW    delete every version of OLD, once NEW holds the same

PATH is secret/<namespace that reads it>/<vendor or service>, one credential per path.
Each command can be run again: what is already done is said and left alone. The exception is
--generate --replace, which makes another password each time. A different value is replaced
only with --replace.

No value and no token is printed, logged, or given to another program: the script talks to
OpenBao itself. It says which login it uses and why, and asks before it uses the admin token.
Procedure, and the table of credentials: chalupa-brain docs/secret-storage.md.
"""
import argparse
import getpass
import hmac
import http.client
import json
import re
import secrets
import subprocess
import sys
import time
import urllib.request
import warnings
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
# Fixed on purpose: a setting in the environment could send a token elsewhere.
ADDR = "https://openbao.chalupatech.com"
MOUNT = "secret"

SEGMENT = r"[A-Za-z0-9][A-Za-z0-9_-]*"
PATH = re.compile(rf"(?:{MOUNT}/)?({SEGMENT}(?:/{SEGMENT}){{1,3}})")
FIELD = re.compile(r"[A-Za-z][A-Za-z0-9_-]{0,31}")
OWN = re.compile(r"schwab-[a-z0-9]+/.+")          # what policy-user.hcl.j2 lets a person's own login write
ADMIN = re.compile(r"(sharadar|platform|observability)/.+")
# Written by Ansible, a Job or a service: a value put there by hand is overwritten, or breaks its writer.
MACHINE = re.compile(
    r"schwab-[a-z0-9]+/(tokens|nats)(/.+)?|schwab-[a-z0-9]+/timescaledb/backup|sharadar/backup"
    r"|platform/(nats|grafana|telemetry|openbao-snapshot)(/.+)?|platform/(longhorn-backup|offsite-copy)")
# A terminal hands over at most 1024 bytes of one line (macOS), so a longer paste arrives cut.
LONGEST = 1000
LOG_IN = (f"run `bao login -address={ADDR} -method=oidc -no-print`, then this command again. "
          "If BAO_TOKEN or VAULT_TOKEN is set in this shell, unset it first: it is used in place of a login")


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


class Bao:
    again = ""      # what to do when it is not known whether a write arrived; main() and save() set it

    def __init__(self, token: str, login: str):
        self._token, self.login = token, login
        self._open = urllib.request.build_opener(AnyStatus).open

    def call(self, method: str, api: str, body: dict | None = None) -> tuple[int, dict]:
        """The status and the answer. The server's own error text is never shown: it could repeat a value."""
        req = urllib.request.Request(f"{ADDR}/v1/{api}", method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"X-Vault-Token": self._token, "Content-Type": "application/json"})
        try:
            with self._open(req, timeout=30) as r:
                status, raw = r.status, r.read()
        except (OSError, http.client.HTTPException) as e:
            raise Refused(f"no answer from {ADDR} ({type(e).__name__}). Is Tailscale on? {self.again}") from None
        if status == 403:
            raise Refused(f"{self.login} may not {method} {api} (403)")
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
        return version, data["data"]

    def write(self, path: str, fields: dict, over: int) -> int:
        """Write only if the path is still at version `over`, and read it back."""
        status, answer = self.call("POST", f"{MOUNT}/data/{path}", {"data": fields, "options": {"cas": over}})
        need(status != 400, f"{path} was not written: it changed since it was read. {self.again}")
        need(status == 200, f"writing {path} answered {status}. {self.again}")
        written = answer["data"]["version"]
        need(settles(lambda: self.read(path)[0] >= written), f"{path} version {written} was written and does not show yet. {self.again}")
        version, stored = self.read(path)
        need(version == written and same(stored, fields), f"{path} does NOT read back as written. {self.again}")
        return version

    def delete(self, path: str) -> None:
        status, _ = self.call("DELETE", f"{MOUNT}/metadata/{path}")
        need(status == 204, f"deleting {path} answered {status}")
        need(settles(lambda: self.call("GET", f"{MOUNT}/metadata/{path}")[0] == 404), f"{path} is still there after the delete. {self.again}")


def settles(ready) -> bool:
    """A standby member may answer a read, a moment behind the member that took the write."""
    for _ in range(5):
        if ready():
            return True
        time.sleep(1)
    return False


def same(a: dict | None, b: dict | None) -> bool:
    return a is not None and b is not None and hmac.compare_digest(
        json.dumps(a, sort_keys=True).encode(), json.dumps(b, sort_keys=True).encode())


# ---------------------------------------------------------------- logins


def ask(question: str) -> str:
    print(question, end=" ", flush=True)
    return sys.stdin.readline().strip()


def run_quiet(*argv: str, cwd: Path | None = None) -> str | None:
    """A program's output, or None if it failed. Its output holds a credential: no error may show it."""
    try:
        done = subprocess.run(argv, cwd=cwd, stdout=subprocess.PIPE, text=True, check=False)
    except FileNotFoundError:
        raise Refused(f"{argv[0]} is not installed, or not on this shell's PATH") from None
    return done.stdout if done.returncode == 0 else None


def own_login(why: str) -> Bao:
    print(f"Login: your own OpenBao login, because {why}.")
    token = (run_quiet("bao", "print", "token") or "").strip()
    need(token, f"you are not logged in to OpenBao: {LOG_IN}")
    bao = Bao(token, "your own login")
    try:
        status, answer = bao.call("GET", "auth/token/lookup-self")
    except Refused as e:
        raise Refused(f"your OpenBao login has ended: {LOG_IN}" if "(403)" in str(e) else str(e)) from None
    need(status == 200, f"asking OpenBao about your login answered {status}")
    need("root" not in (answer.get("data") or {}).get("policies", []), f"the login saved on this machine is the admin token, not yours: {LOG_IN}")
    return bao


def admin_login(why: str) -> Bao:
    print(f"Login: the admin token from Ansible Vault, because {why}.")
    print("It can do anything in OpenBao. This run keeps it in memory, and never prints it, saves it or gives it to another program.")
    need(ask("Use the admin token for this run? Type yes:") == "yes", "stopped: the admin token was not read, and nothing changed")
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
    need(OWN.fullmatch(m[1]) or ADMIN.fullmatch(m[1]), f"a path starts with {MOUNT}/schwab-<name>/, {MOUNT}/sharadar/, {MOUNT}/platform/ or {MOUNT}/observability/")
    return m[1]


def writable(path: str) -> str:
    need(not MACHINE.fullmatch(path), f"{MOUNT}/{path} is written by Ansible, a Job or a service, not by hand: change it there")
    return path


def value_for(field: str) -> str:
    with warnings.catch_warnings():
        warnings.simplefilter("error", getpass.GetPassWarning)
        try:
            value = getpass.getpass(f"{field} (hidden; paste it and press Enter): ")
        except getpass.GetPassWarning:
            raise Refused("this terminal cannot hide what is typed") from None
        except EOFError:
            raise Refused(f"{field} was not given: nothing was written") from None
    need(value, f"{field} is empty: nothing was written")
    need(value.isprintable() and value == value.strip(), f"{field} has a space at an end, or a character that does not print: copy it again. Nothing was written")
    need(len(value.encode()) <= LONGEST, f"{field} is longer than {LONGEST} bytes, which a terminal cuts off: nothing was written")
    return value


def size(fields: dict, names=None) -> str:
    return ", ".join(f"{n} ({len(str(fields[n]))} characters)" for n in sorted(names or fields))


# ---------------------------------------------------------------- the three operations


def save(path: str, fields: list[str], *, generate: bool, replace: bool) -> None:
    writable(path)
    need(all(FIELD.fullmatch(f) for f in fields), "a field is a short name such as api_key. The value is asked for, never given on the command line")
    need(len(set(fields)) == len(fields), "a field is named twice")
    need(not generate or len(fields) == 1, "--generate makes one password, for one field")
    if generate and replace:
        Bao.again = "Run it again WITHOUT --replace: it shows the version and changes nothing. With --replace it would make another password"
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
    need(replace or not now, f"{MOUNT}/{path} already holds something else, and nothing was written. Is the path right? "
         "--replace changes the fields you name and keeps the others")
    version = bao.write(path, {**now, **new}, version)
    print(f"Stored {MOUNT}/{path} version {version}: {size(new)}. Read back: matches.")


def copy(source: str, target: str, *, replace: bool) -> None:
    writable(target)
    need(source != target, "the two paths are the same")
    bao = login_for(source, target)
    _, fields = bao.read(source)
    need(fields, f"{MOUNT}/{source} holds nothing to copy")
    version, now = bao.read(target)
    if same(now, fields):
        print(f"Already there: {MOUNT}/{target} version {version} matches {MOUNT}/{source}. Nothing was written.")
        return
    if now:
        print(f"{MOUNT}/{target} is at version {version}: {size(now)}.")
        need(replace, f"{MOUNT}/{target} already holds something else, and nothing was written. --replace overwrites it")
        lost = sorted(set(now) - set(fields))
        need(not lost, f"{MOUNT}/{target} has fields that {MOUNT}/{source} lacks ({', '.join(lost)}), and a copy would drop them")
    version = bao.write(target, fields, version)
    print(f"Copied to {MOUNT}/{target} version {version}: {size(fields)}. The two match.")


def named_in_repo(path: str) -> tuple[list[str], list[str]]:
    """Where chalupa-infra's main names the path, and the templated paths that could stand for it."""
    git = ("git", "-C", str(REPO))
    need(subprocess.run([*git, "fetch", "--quiet", "origin", "main"], check=False).returncode == 0, "chalupa-infra's main could not be fetched, so its readers are unknown")

    def grep(pattern: str) -> list[str]:
        done = subprocess.run([*git, "grep", "-nIE", pattern, "origin/main"], stdout=subprocess.PIPE, text=True, check=False)
        need(done.returncode in (0, 1), "git grep failed, so the path's readers are unknown")
        return [line.removeprefix("origin/main:") for line in done.stdout.splitlines()]

    exact = grep(rf"(^|[^A-Za-z0-9_-]){path}($|[^A-Za-z0-9_/-]|/($|[^A-Za-z0-9_{{-]))")
    maybe = []
    for line in grep(rf"{MOUNT}/(data/)?[^ ]*\{{\{{"):
        for m in re.finditer(rf"{MOUNT}/(?:data/)?((?:\{{\{{.*?\}}\}}|[A-Za-z0-9_/-])+)", line):
            literal = [re.escape(p) for p in re.split(r"\{\{.*?\}\}", m[1])]
            if any(literal) and re.fullmatch(".+".join(literal), path):
                maybe.append(line)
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
        print(f"Nothing to delete: nothing is at {MOUNT}/{old}. It was deleted earlier, or the path is mistyped.")
        return
    need(gone is not None, f"the newest version of {MOUNT}/{old} is itself deleted, so it cannot be compared with the replacement")
    kept_version, kept = bao.read(new)
    need(kept is not None, f"{MOUNT}/{new} holds nothing: it does not replace {MOUNT}/{old}")
    differ = sorted(f for f in gone if f not in kept or not same({f: gone[f]}, {f: kept[f]}))
    need(not differ, f"{MOUNT}/{new} does not hold the same {', '.join(differ)} as {MOUNT}/{old}")
    print(f"{MOUNT}/{new} version {kept_version} holds the same {size(gone)}.")
    if maybe:
        print("These lines of chalupa-infra build a path from a template that could be this one. Look before you go on:")
        print("\n".join(f"  {line[:160]}" for line in maybe[:10]))
    print("Has every reader of the new path synced (`kubectl -n <namespace> get externalsecret` says SecretSynced)?")
    print(f"This deletes every version of {MOUNT}/{old} and cannot be undone.")
    need(ask("Type the path to delete it:") in (old, f"{MOUNT}/{old}"), "stopped: that is not the path, and nothing was deleted")
    need(bao.read(old) == (version, gone) and bao.read(new) == (kept_version, kept), "one of the two changed meanwhile, and nothing was deleted. Run the same command again")
    bao.delete(old)
    print(f"Deleted: {MOUNT}/{old} is gone, with every version.")


# ---------------------------------------------------------------- command line


class Parser(argparse.ArgumentParser):
    def error(self, message):       # argparse repeats what it did not understand, which may be a value
        self.exit(2, f"{self.format_usage()}the arguments were not understood. A value is never given on the command line\n")


def main(argv: list[str]) -> int:
    parser = Parser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter, allow_abbrev=False)
    commands = parser.add_subparsers(dest="command", required=True, metavar="save | copy | delete")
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
    a = parser.parse_args(argv)
    Bao.again = "Run the same command again: it says what is there"
    try:
        need(sys.stdin.isatty(), "this runs in the operator's own terminal: it asks questions")
        if a.command == "save":
            save(path_of(a.path), a.fields, generate=a.generate, replace=a.replace)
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
