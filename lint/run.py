#!/usr/bin/env python3
"""Run a linter over this repository and say what it read.

    python3 lint/run.py fix
    python3 lint/run.py layout|yaml|shell|ansible|python|sql
    python3 lint/run.py rendered <folder of `helm template` output>
    python3 lint/run.py policies <the same folder>
    python3 lint/run.py policy-tests <folder of a kyverno-test.yaml>

`fix` is the one to run before a commit: it lays out Python, shell and Go
(ruff format, shfmt, gofmt; the settings are ruff.toml and .editorconfig at the
root), makes the fixes ruff itself calls safe, and then runs the other five. A
second run changes nothing. Every other command changes nothing either; `layout`
is what CI runs, and fails on a file `fix` would change.

A linter that is pointed at nothing passes: from 2026-03-28 to 2026-12-31
`ansible-lint --profile production .` read one file, and said "passed". So the
list of files comes from git, each linter is asked which of them it reads, and
a file it leaves out fails the run unless SKIPPED gives the reason. A file
whose name a tool could take for an option, a pattern or two lines of its
output is refused (NAME), so that a path in an answer is that file.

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

#: A path every tool reads as that path: it cannot start with a dash.
NAME = re.compile(r"[\w.@+=~,][\w.@+=~,/-]*", re.ASCII)

#: A template is skipped only inside a chart: a folder with a Chart.yaml.
HELM = "a chart's templates/"

DEPLOYED = "a change there reaches the cluster when it merges, and layout is not worth that (ruff.toml)"

#: Files a linter leaves out on purpose: a pattern of the path, and why.
SKIPPED = {
    "layout of python": [
        (r"^(k8s|ansible)/", DEPLOYED),
        (r"^lint/semgrep/rules\.py$", "a case of a Semgrep rule is a comment and the line right under it"),
    ],
    "layout of shell": [(r"^(k8s|ansible)/", DEPLOYED)],
    "layout of go": [(r"^(k8s|ansible)/", DEPLOYED)],
    "yaml": [
        (
            HELM,
            "Helm templates are not YAML until they are rendered; `rendered` reads the output of the app charts, and nothing that of the platform charts",
        ),
        (r"^ansible/.*\.ya?ml\.j2$", "Jinja templates are not YAML until Ansible fills them in"),
    ],
    "ansible": [
        (r"^ansible/playbooks/demote-server\.yml$", "its hosts come from -e at run time (ansible/.ansible-lint)"),
        (
            r"^ansible/playbooks/rejoin-node\.yml$",
            "its hosts come from -e at run time, so its syntax check fails (ansible/.ansible-lint-ignore)",
        ),
    ],
    "rendered": [
        (
            r"^k8s/apps/ranking-rig/templates/cronjob-rehearse\.yaml$",
            "rendered only while monthly.plan is set; model-table-alert-rules-test.sh renders it and holds its pod to rig-monthly's, which is read",
        ),
        (
            r"^k8s/apps/schwab/go-event-feed/templates/earnings-history\.yaml$",
            "a one-time load, rendered only while earningsHistory.run is set",
        ),
        (
            r"^k8s/apps/schwab/go-market-store/templates/row-check-cronjob\.yaml$",
            "rendered only beside go-market-store v0.36.0 or later, whose image holds the program; read from that release on",
        ),
    ],
    "sql": [
        (
            r"^k8s/apps/(schwab/timescaledb/checks|sharadar/db/files)/restricted-grants\.sql$",
            "written for psql, whose variables squawk cannot read; CI runs each on a real database",
        ),
    ],
    "python": [(r"(^|/)tests/", "lint/ruff.toml leaves out folders named tests")],
}

#: What the Kyverno policies check (`matchConstraints` in lint/kyverno/policies).
CHECKED = {
    ("v1", "Pod"),
    ("batch/v1", "Job"),
    ("batch/v1", "CronJob"),
    ("argoproj.io/v1alpha1", "Rollout"),
    ("postgresql.cnpg.io/v1", "Cluster"),
    *(("apps/v1", k) for k in ("Deployment", "StatefulSet", "DaemonSet")),
}


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", **kw)


def tracked() -> list[str]:
    """The files git tracks, from the repository's root. Not a link, whose
    target is tracked itself, nor a submodule: git's own mode says which."""
    r = subprocess.run(["git", "ls-files", "-s", "-z"], capture_output=True)
    if r.returncode != 0:
        sys.exit(f"git ls-files: {os.fsdecode(r.stderr).strip()}")
    rows = (row.split(b"\t", 1) for row in r.stdout.split(b"\0") if row)
    return [os.fsdecode(path) for about, path in rows if about.startswith(b"100")]


def with_shebang(files: list[str], word: str) -> list[str]:
    """Files, whatever their name, whose first line names an interpreter like `word`."""
    found = []
    for f in files:
        try:
            with open(f, "rb") as h:
                first = h.readline(200)
        except OSError:
            found.append(f)  # what it is cannot be told: `fit` refuses it
            continue
        if re.match(rb"#!.*\b" + word.encode() + rb"[0-9.]*\b", first):
            found.append(f)
    return found


def unfit(f: str) -> str:
    """Why no linter's answer about this file could be trusted, or ""."""
    if not NAME.fullmatch(f):
        return "its name could be taken for an option, a pattern or more than one path: rename it"
    # A tool follows a link, and would write to what is behind it.
    if Path(f).resolve() != Path.cwd().resolve() / f:
        return "git tracks it as a file, and here it is behind a link"
    try:
        with open(f, "rb") as h:
            h.read(1)
    except OSError as e:
        return f"it is tracked and cannot be read ({e.strerror})"
    return ""


def fit(name: str, want: list[str]) -> bool:
    bad = [(f, why) for f in want if (why := unfit(f))]
    for f, why in bad:
        print(f"::error::{name}: {f!r}: {why}")
    return not bad


def reason(name: str, f: str, files: set[str]) -> str | None:
    if (
        name == "rendered"
        and f.endswith("/templates/wait-for-migrations.yaml")
        and f.replace("templates/wait-for-migrations", "needs") not in files
    ):
        return "rendered only while the chart has a needs.yaml"
    for pattern, why in SKIPPED.get(name, []):
        if pattern == HELM:
            chart, templates, _ = f.partition("/templates/")
            if templates and f"{chart}/Chart.yaml" in files:
                return why
        elif re.search(pattern, f):
            return why
    return None


def account(name: str, want: list[str], read: set[str]) -> bool:
    """Print what was read and what was not. False when that is not enough."""
    files = set(tracked()) if name in SKIPPED else set()
    left: dict[str, int] = {}
    unexplained = []
    for f in want:
        if f in read:
            continue
        why = reason(name, f, files)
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
    want = [f for f in files if re.search(r"\.ya?ml(\.j2)?$|(^|/)\.(yamllint|ansible-lint)$", f)]
    asked = [f for f in want if not f.endswith(".j2")]
    if not fit("yaml", want):
        return False
    if not asked:
        return account("yaml", want, set())
    listed = run(["yamllint", "--list-files", *asked])
    if listed.returncode != 0:
        show(listed)
        return False
    ok = account("yaml", want, {f.removeprefix("./") for f in listed.stdout.splitlines()})
    r = run(["yamllint", "-f", "parsable", *asked])
    show(r)
    return ok and r.returncode == 0


def rendered_files(folder: str) -> list[Path]:
    return sorted(f for f in Path(folder).iterdir() if f.suffix in (".yaml", ".yml"))


def rendered(folder: str) -> bool:
    """Rendered charts: a key written twice, of which Kubernetes keeps one and
    drops the other, and containers in a kind the policies do not look at."""
    import yaml as pyyaml

    every = rendered_files(folder)
    files = [str(f) for f in every if f.stat().st_size]
    print(f"rendered: {len(every) - len(files)} of {len(every)} charts rendered nothing")
    if not files:
        return account("rendered", [], set())
    conf = ["-c", str(LINT / "yamllint-rendered.yml")]
    listed = run(["yamllint", *conf, "--list-files", *files])
    r = run(["yamllint", *conf, "-f", "parsable", *files])
    show(r)
    ok = r.returncode == 0 and listed.returncode == 0
    for f in files:
        try:
            docs = [d for d in pyyaml.safe_load_all(Path(f).read_text()) if isinstance(d, dict)]
        except pyyaml.YAMLError as e:
            print(f"::error::{f}: {' '.join(str(e).split())}")
            ok = False
            continue
        for d in docs:
            what = (d.get("apiVersion"), d.get("kind"))
            if what not in CHECKED and has_containers(d):
                print(
                    f"::error::{Path(f).name}: {what[0]} {what[1]} runs containers, and lint/kyverno/policies does not check that kind"
                )
                ok = False
    ok = account("rendered", files, set(listed.stdout.splitlines())) and ok
    # `yaml` skips the app charts' templates because they are read here, so one
    # that the charts' own values switch off must be named.
    sources = {m for f in files for m in re.findall(r"^# Source: (\S+)", Path(f).read_text(), re.M)}
    templates = {}
    for f in tracked():
        chart, inside, rest = f.partition("/templates/")
        if (
            inside
            and f.startswith("k8s/apps/")
            and re.search(r"\.ya?ml$", rest)
            and os.path.isfile(f"{chart}/Chart.yaml")
        ):
            name = pyyaml.safe_load(Path(f"{chart}/Chart.yaml").read_text())["name"]
            templates[f] = f"{name}/templates/{rest}"
    if templates:
        print("The app charts' templates, by the charts' output:")
        ok = account("rendered", list(templates), {f for f, source in templates.items() if source in sources}) and ok
    return ok


def policies(folder: str) -> bool:
    """The Kyverno policies over rendered charts. Not a pipe in a workflow
    step: GitHub's default shell has no pipefail, and `kyverno apply | tee`
    hid every failure until platform phase 203."""
    import yaml as pyyaml

    # With them, every manifest of k8s/apps that no chart renders: what Argo CD
    # applies as it is, and the Jobs a person applies from a chart's jobs/.
    files = tracked()
    charts = {str(PurePosixPath(f).parent) for f in files if PurePosixPath(f).name == "Chart.yaml"}
    plain = [
        f
        for f in files
        if f.startswith("k8s/apps/")
        and re.search(r"\.ya?ml$", f)
        and str(PurePosixPath(f).parent) not in charts
        and f.partition("/templates/")[0] not in charts
        and re.search(r"^kind:", Path(f).read_text(), re.M)
    ]
    print(f"policies: the rendered charts and {len(plain)} manifests no chart renders: {' '.join(plain)}")
    # File by file: after a folder, Kyverno ignores every other --resource and
    # says nothing. So what it says it read is compared with what it was given.
    given = [str(f) for f in rendered_files(folder)] + plain
    count = sum(
        1 for f in given for d in pyyaml.safe_load_all(Path(f).read_text()) if isinstance(d, dict) and d.get("kind")
    )
    r = run(["kyverno", "apply", str(LINT / "kyverno/policies"), *(a for f in given for a in ("--resource", f))])
    show(r)
    read = re.search(r"to (\d+) resource\(s\)", r.stdout)
    if not read or int(read[1]) != count:
        print(f"::error::policies: Kyverno says it read {read[1] if read else 'no'} resources, and was given {count}")
        return False
    said = re.search(r"pass: (\d+), fail: (\d+), warn: \d+, error: (\d+)", r.stdout)
    if not said or int(said[1]) < 1:
        print("::error::policies: no workload passed a policy, so none may have been read")
        return False
    return r.returncode == 0 and said[2] == said[3] == "0"


def policy_tests(folder: str) -> bool:
    """`kyverno test`, where a case its policy does not cover is a failure.
    Kyverno calls that row "Excluded" and counts it as passed, whatever result
    the case expects, so a policy could lose a kind and keep its tests green."""
    r = run(["kyverno", "test", "--require-tests", folder])
    show(r)
    lost = [line for line in r.stdout.splitlines() if re.search(r"│\s*Excluded\s*│\s*$", line)]
    for line in lost:
        print(
            f"::error::policy-tests: the policy does not cover this workload: {' '.join(line.replace('│', ' ').split())}"
        )
    said = re.search(r"(\d+) tests? passed and (\d+) tests? failed", r.stdout)
    return r.returncode == 0 and not lost and said is not None and int(said[1]) > 0 and said[2] == "0"


def has_containers(node: object) -> bool:
    if isinstance(node, dict):
        c = node.get("containers")
        if isinstance(c, list) and any(isinstance(x, dict) and "image" in x for x in c):
            return True
        return any(has_containers(v) for v in node.values())
    return isinstance(node, list) and any(has_containers(v) for v in node)


def shell_files(files: list[str]) -> list[str]:
    return sorted(
        {f for f in files if re.search(r"\.(sh|bash|bats)(\.\w+)?$", f)} | set(with_shebang(files, "(?:ba|da|a|k)?sh"))
    )


def python_files(files: list[str]) -> list[str]:
    return sorted(
        {f for f in files if f.endswith((".py", ".pyi", ".ipynb"))} | set(with_shebang(files, "(?:python|uv)"))
    )


def eligible(name: str, want: list[str]) -> list[str]:
    """The files a formatter is given: SKIPPED decides, not the tool's settings."""
    files = set(tracked())
    return [f for f in want if reason(name, f, files) is None]


def nearer_settings(files: list[str]) -> str:
    """An .editorconfig, tracked or not, in a folder between a file and the root."""
    folders = {d for f in files for d in PurePosixPath(f).parents if d != PurePosixPath(".")}
    return next((str(d / ".editorconfig") for d in sorted(folders) if Path(d, ".editorconfig").exists()), "")


def layout(write: bool = False) -> bool:
    """Whether each file is laid out as its formatter does it; `write` does it."""
    files = tracked()
    zsh = {f for f in files if re.search(r"\.(zsh|mksh)$", f)} | set(with_shebang(files, "(?:z|mk)sh"))
    # --config, or ruff takes lint/ruff.toml for the files in lint/. shfmt takes
    # .editorconfig only while it is given no option about the layout.
    ruff = ["ruff", "format", "--no-cache", "--force-exclude", "--config", "ruff.toml"]
    tools = [
        ("layout of python", python_files(files), [*ruff, "--check", "--output-format", "concise"], ruff),
        ("layout of shell", sorted({*shell_files(files), *zsh}), ["shfmt", "-l"], ["shfmt", "-w"]),
        ("layout of go", [f for f in files if f.endswith(".go")], ["gofmt", "-l"], ["gofmt", "-w"]),
    ]
    # shfmt also reads a settings file in the home folder, root = true or not.
    env = {k: v for k, v in os.environ.items() if k not in ("HOME", "XDG_CONFIG_HOME")}
    ok = True
    for name, want, check, change in tools:
        if not fit(name, want):
            ok = False
            continue
        if not want:
            continue  # a language this repository has no file of
        asked = eligible(name, want)
        if check[0] == "shfmt" and (nested := nearer_settings(asked)):
            print(f"::error::{name}: {nested} would be used instead of the .editorconfig at the root")
            ok = False
            continue
        r = run([*(change if write else check), *asked], env=env if check[0] == "shfmt" else None) if asked else None
        if r is None:
            read = set()
        elif check[0] == "ruff":
            # Its settings can leave out a file it was given, and its count says so.
            count = sum(int(n) for n in re.findall(r"(\d+) files? (?:already|left|would be|reformatted)", r.stdout))
            read = set(asked) if count == len(asked) else set()
            if count != len(asked) and r.returncode in (0, 1):
                print(f"::error::{name}: ruff read {count} of the {len(asked)} files it was given")
        else:
            read = set(asked)  # both read every file they are given by name
        ok = (account(name, want, read) if asked else True) and ok
        if r is None:
            continue
        show(r)
        # gofmt ends in 0 when it lists a file.
        if r.returncode != 0 or (check[0] == "gofmt" and r.stdout.strip()):
            ok = False
            if not write:
                print(f"::error::{name}: the files above are not laid out. Run: python3 lint/run.py fix")
    return ok


def fix() -> bool:
    ok = layout(write=True)
    ok = python(write=True) and ok
    ok = layout(write=True) and ok  # a fix can leave a line to be laid out
    return all([ok, yaml(), shell(), sql(), ansible()])


def shell() -> bool:
    want = shell_files(tracked())
    if not fit("shell", want):
        return False
    with ThreadPoolExecutor(4) as pool:
        results = list(pool.map(lambda f: run(["shellcheck", "--severity=warning", "--format=gcc", f]), want))
    read = set()
    for f, r in zip(want, results, strict=True):
        show(r)
        if r.returncode in (0, 1):  # 2 and up: the file could not be read
            read.add(f)
    return account("shell", want, read) and all(r.returncode == 0 for r in results)


def ansible() -> bool:
    want = [f for f in tracked() if f.startswith("ansible/") and re.search(r"\.ya?ml$", f)]
    if not fit("ansible", want):
        return False
    # No path: with one, ansible-lint looks at that path alone and not for
    # playbooks and roles. The syntax check opens the vault, so the password
    # script is given a stand-in, never the real one.
    env = {**os.environ, "ANSIBLE_VAULT_PASSWORD": "not-the-password"}
    offline = ["--offline"] if os.environ.get("LINT_OFFLINE") else []
    r = run(
        ["ansible-lint", "-vv", "--nocolor", "--format=pep8", "--profile", "production", *offline],
        cwd="ansible",
        env=env,
    )
    lines = (r.stdout + "\n" + r.stderr).splitlines()
    read = {f"ansible/{m[1]}" for ln in lines if (m := re.search(r"\bExamining (\S+) of type ", ln))}
    print("\n".join(ln for ln in lines if ln.strip() and not ln.startswith(("DEBUG", "INFO"))))
    ok = account("ansible", want, read)
    return ok and r.returncode == 0


def python(write: bool = False) -> bool:
    want = python_files(tracked())
    if not fit("python", want):
        return False
    if not want:
        return account("python", want, set())
    # E902: a file ruff cannot read is a finding, not a warning.
    args = [
        "ruff",
        "check",
        "--no-cache",
        "--force-exclude",
        "--extend-select",
        "E902",
        "--config",
        str(LINT / "ruff.toml"),
        "--target-version",
        "py312",
    ]
    listed = run([*args, "--show-files", *want])
    if listed.returncode != 0:
        show(listed)
        return False
    ok = account("python", want, {os.path.relpath(f) for f in listed.stdout.splitlines()})
    args += ["--output-format", "concise", "--no-unsafe-fixes", "--no-fix-only"]
    if write and (mine := eligible("layout of python", want)):
        fixed = run([*args, "--fix", *mine])
        if fixed.returncode not in (0, 1):  # 1: a finding is left, which the check below says
            show(fixed)
            ok = False
    r = run([*args, "--no-fix", *want])
    show(r)
    return ok and r.returncode == 0


def sql() -> bool:
    want = [f for f in tracked() if f.endswith(".sql")]
    if not fit("sql", want):
        return False
    files = set(tracked())
    asked = [f for f in want if reason("sql", f, files) is None]
    if not asked:
        return account("sql", want, set())
    r = run(["squawk", "--config", str(LINT / "squawk.toml"), *asked])
    show(r)
    # It counts what it checked and does not count what squawk.toml excludes, by
    # name. Only a file that is still the one reviewed is excused here.
    import hashlib
    import tomllib

    excluded = set(tomllib.loads((LINT / "squawk.toml").read_text())["excluded_paths"])
    reviewed = {tuple(ln.split("  ", 1)) for ln in (LINT / "squawk-excluded.sha256").read_text().splitlines()}
    left_out = [f for f in asked if PurePosixPath(f).name in excluded]
    changed = [f for f in left_out if (hashlib.sha256(Path(f).read_bytes()).hexdigest(), f) not in reviewed]
    for f in changed:
        print(
            f"::error file={f}::sql: squawk.toml excludes this name, and lint/squawk-excluded.sha256 does not have this file as it is now"
        )
    checked = [f for f in asked if f not in left_out]
    said = re.search(r"checked (\d+) source file|Found 0 issues in (\d+) file", r.stdout + r.stderr)
    count = int(said[1] or said[2]) if said else 0
    if count != len(checked):
        print(f"::error::sql: squawk says it checked {count} files, and there are {len(checked)}")
        return False
    print(f"sql: skipped {len(left_out)}: applied and reviewed (lint/squawk-excluded.sha256)")
    return account("sql", [f for f in want if f not in left_out], set(checked)) and not changed and r.returncode == 0


def main(argv: list[str]) -> int:
    checks = {
        "fix": fix,
        "layout": layout,
        "yaml": yaml,
        "shell": shell,
        "ansible": ansible,
        "python": python,
        "sql": sql,
    }
    of_a_folder = {"rendered": rendered, "policies": policies, "policy-tests": policy_tests}
    if len(argv) == 2 and argv[0] in of_a_folder:
        return 0 if of_a_folder[argv[0]](argv[1]) else 1
    if len(argv) != 1 or argv[0] not in checks:
        print(__doc__, file=sys.stderr)
        return 2
    # git lists paths from the folder it is run in, and SKIPPED has them from the root.
    top = run(["git", "rev-parse", "--show-toplevel"])
    if top.returncode != 0:
        show(top)
        return 1
    os.chdir(top.stdout.removesuffix("\n"))
    return 0 if checks[argv[0]]() else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
