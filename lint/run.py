#!/usr/bin/env python3
"""Run a linter over this repository and say what it read.

    python3 lint/run.py yaml|shell|ansible|python|sql
    python3 lint/run.py rendered <folder of `helm template` output>

A linter that is pointed at nothing passes: from 2026-03-28 to 2026-12-31
`ansible-lint --profile production .` read one file, and said "passed". So the
list of files comes from git, each linter is asked which of them it reads, and
a file it leaves out fails the run unless SKIPPED gives the reason.

Exit 0: every file was read and nothing was found. 1: a finding, a file left
out without a reason, or nothing to read. The tools: lint/requirements.txt.
lint/test_run.py plants a fault in each kind of file for each of them.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path, PurePosixPath

LINT = Path(__file__).resolve().parent

MIGRATIONS = ("k8s/apps/schwab/timescaledb/migrations", "k8s/apps/sharadar/db/migrations")

#: Files a linter leaves out on purpose: a pattern of the path, and why.
SKIPPED = {
    "yaml": [
        (r"^k8s/.*/templates/", "Helm templates are not YAML until they are rendered; `rendered` reads the output of the app charts, and nothing that of the platform charts"),
        (r"\.j2$", "Jinja templates are not YAML until Ansible fills them in"),
    ],
    "ansible": [
        (r"^ansible/playbooks/demote-server\.yml$", "its hosts come from -e at run time (ansible/.ansible-lint)"),
        (r"^ansible/playbooks/rejoin-node\.yml$", "its hosts come from -e at run time, so its syntax check fails (ansible/.ansible-lint-ignore)"),
    ],
    "python": [(r"(^|/)tests/", "lint/ruff.toml leaves out folders named tests")],
}

#: The kinds whose containers the Kyverno policies check (lint/kyverno/policies).
CHECKED_KINDS = {"Pod", "Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "Rollout", "Cluster"}


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", **kw)


def tracked() -> list[str]:
    """What git tracks and the checkout has, from the repository's root."""
    r = run(["git", "ls-files", "-z"])
    if r.returncode != 0:
        sys.exit(f"git ls-files: {r.stderr.strip()}")
    return [f for f in r.stdout.split("\0") if f and os.path.isfile(f)]


def with_shebang(files: list[str], word: str) -> list[str]:
    """Files with no extension whose first line names an interpreter like `word`."""
    found = []
    for f in files:
        if PurePosixPath(f).suffix:
            continue
        with open(f, "rb") as h:
            first = h.readline(200)
        if re.match(rb"#!.*\b" + word.encode() + rb"[0-9.]*\b", first):
            found.append(f)
    return found


def account(name: str, want: list[str], read: set[str]) -> bool:
    """Print what was read and what was not. False when that is not enough."""
    reasons = SKIPPED.get(name, [])
    left: dict[str, int] = {}
    unexplained = []
    for f in want:
        if f in read:
            continue
        why = next((w for pattern, w in reasons if re.search(pattern, f)), None)
        if why is None:
            unexplained.append(f)
        else:
            left[why] = left.get(why, 0) + 1
    count = len(read & set(want))
    print(f"{name}: read {count} of {len(want)} files")
    for why, n in left.items():
        print(f"{name}: skipped {n}: {why}")
    for f in unexplained:
        print(f"::error file={f}::{name}: the linter did not read this file, and lint/run.py gives no reason")
    if not count:
        print(f"::error::{name}: the linter read no file")
    return bool(count) and not unexplained


def show(r: subprocess.CompletedProcess) -> None:
    for text in (r.stdout, r.stderr):
        if text.strip():
            print(text.rstrip())


def yaml() -> bool:
    files = tracked()
    want = [f for f in files if re.search(r"\.ya?ml(\.j2)?$|(^|/)\.yamllint$", f)]
    asked = [f for f in want if not f.endswith(".j2")]
    if not asked:
        return account("yaml", want, set())
    listed = run(["yamllint", "--list-files", *asked])
    if listed.returncode != 0:
        show(listed)
        return False
    ok = account("yaml", want, {f.removeprefix("./") for f in listed.stdout.splitlines()})
    r = run(["yamllint", *asked])
    show(r)
    return ok and r.returncode == 0


def rendered(folder: str) -> bool:
    """Rendered charts: a key written twice, of which Kubernetes keeps one and
    drops the other, and containers in a kind the policies do not look at."""
    import yaml as pyyaml

    files = sorted(str(f) for f in Path(folder).glob("*.yaml") if f.stat().st_size)
    if not files:
        return account("rendered", [], set())
    r = run(["yamllint", "-c", str(LINT / "yamllint-rendered.yml"), *files])
    show(r)
    ok = r.returncode == 0
    for f in files:
        try:
            docs = [d for d in pyyaml.safe_load_all(Path(f).read_text()) if isinstance(d, dict)]
        except pyyaml.YAMLError as e:
            print(f"::error::{f}: {' '.join(str(e).split())}")
            ok = False
            continue
        for d in docs:
            if d.get("kind") not in CHECKED_KINDS and has_containers(d):
                print(f"::error::{Path(f).name}: {d.get('kind')} runs containers, and lint/kyverno/policies does not check that kind")
                ok = False
    return account("rendered", files, set(files)) and ok


def has_containers(node: object) -> bool:
    if isinstance(node, dict):
        c = node.get("containers")
        if isinstance(c, list) and any(isinstance(x, dict) and "image" in x for x in c):
            return True
        return any(has_containers(v) for v in node.values())
    return isinstance(node, list) and any(has_containers(v) for v in node)


def shell() -> bool:
    files = tracked()
    want = sorted({f for f in files if f.endswith((".sh", ".bash"))} | set(with_shebang(files, "(?:ba|da|k)?sh")))
    with ThreadPoolExecutor(4) as pool:
        results = list(pool.map(lambda f: run(["shellcheck", "--severity=error", "--format=gcc", f]), want))
    read = set()
    for f, r in zip(want, results, strict=True):
        show(r)
        if r.returncode in (0, 1):  # 2 and up: the file could not be read
            read.add(f)
    return account("shell", want, read) and all(r.returncode == 0 for r in results)


def ansible() -> bool:
    want = [f for f in tracked() if f.startswith("ansible/") and re.search(r"\.ya?ml$", f)]
    # No path: with one, ansible-lint looks at that path alone and not for
    # playbooks and roles. The syntax check opens the vault, so the password
    # script is given a stand-in, never the real one.
    env = {**os.environ, "ANSIBLE_VAULT_PASSWORD": "not-the-password"}
    offline = ["--offline"] if os.environ.get("LINT_OFFLINE") else []
    r = run(["ansible-lint", "-vv", "--nocolor", "--profile", "production", *offline], cwd="ansible", env=env)
    lines = (r.stdout + "\n" + r.stderr).splitlines()
    read = {f"ansible/{m[1]}" for ln in lines if (m := re.search(r"\bExamining (\S+) of type ", ln))}
    print("\n".join(ln for ln in lines if ln.strip() and not ln.startswith(("DEBUG", "INFO"))))
    ok = account("ansible", want, read)
    return ok and r.returncode == 0


def python() -> bool:
    files = tracked()
    want = sorted({f for f in files if f.endswith(".py")} | set(with_shebang(files, "python")))
    if not want:
        return account("python", want, set())
    args = ["ruff", "check", "--no-cache", "--force-exclude", "--config", str(LINT / "ruff.toml"), "--target-version", "py312"]
    listed = run([*args, "--show-files", *want])
    if listed.returncode != 0:
        show(listed)
        return False
    ok = account("python", want, {os.path.relpath(f) for f in listed.stdout.splitlines()})
    r = run([*args, "--output-format", "concise", *want])
    show(r)
    return ok and r.returncode == 0


def sql() -> bool:
    want = [f for f in tracked() if f.endswith(".sql") and str(PurePosixPath(f).parent) in MIGRATIONS]
    if not want:
        return account("sql", want, set())
    r = run(["squawk", "--config", str(LINT / "squawk.toml"), *want])
    show(r)
    # It counts what it checked and does not count what squawk.toml excludes.
    import tomllib

    excluded = set(tomllib.loads((LINT / "squawk.toml").read_text())["excluded_paths"])
    checked = [f for f in want if PurePosixPath(f).name not in excluded]
    said = re.search(r"checked (\d+) source file|Found 0 issues in (\d+) file", r.stdout + r.stderr)
    count = int(said[1] or said[2]) if said else 0
    if count != len(checked):
        print(f"::error::sql: squawk says it checked {count} files, and there are {len(checked)}")
        return False
    print(f"sql: skipped {len(want) - len(checked)}: applied and reviewed (lint/squawk-excluded.sha256)")
    return account("sql", checked, set(checked)) and r.returncode == 0


def main(argv: list[str]) -> int:
    checks = {"yaml": yaml, "shell": shell, "ansible": ansible, "python": python, "sql": sql}
    if len(argv) == 2 and argv[0] == "rendered":
        return 0 if rendered(argv[1]) else 1
    if len(argv) != 1 or argv[0] not in checks:
        print(__doc__, file=sys.stderr)
        return 2
    return 0 if checks[argv[0]]() else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
