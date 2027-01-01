#!/usr/bin/env python3
"""Decide which of a shared CI workflow's heavy jobs a pull request still needs.

Run by the "Change Scope" job of go-ci-reusable.yml, python-ci-reusable.yml and
image-check-reusable.yml, in the caller's checkout of the test merge commit
(github.sha, full history). Design: chalupa-brain
workstreams/platform/prompts/phase-126-ci-runs-only-what-the-change-needs.md.

A heavy job is skipped only when a run of that same job has already passed on
the exact tree it would test now, with the same configuration (the workflow
file, the shared rules, the call's inputs, the runner label, whether a token
was given):

- the pull request's own tree (HEAD's), on the pull request's head commit: a
  title or description edit, or a re-push of the same head, does not run the
  job again;
- for a change no build or test reads, the base's tree, on the head of the
  pull request whose squash made the base. Two changes qualify: a CHANGELOG.md
  whose changed lines are all version headings, their link references or blank
  lines, and one that is, byte for byte, what changelog.py makes of the base
  (the entries in changes/ moved under a version's heading), in a pull request
  of one commit (a second commit, even an empty one, could follow a failure on
  this tree that the base's pass would otherwise hide).

Evidence is GitHub's check runs of this caller's own job: the exact name
"<caller prefix>/ <job name>", the prefix read from this job's own check run
(job.check_run_id). Each heavy job, when it runs, records
`ci-tested-tree: <job> tree=<tree> config=<config>` as a notice annotation on
its own check run. On a commit, the job's executed runs (completed and not
skipped) are read: the one created last and every one tied for the latest
completion must be successes carrying exactly one record, of this tree and
configuration, or the job runs. A failure that recorded nothing (it failed
before the record step) therefore blocks a skip, as does any unfinished run of
the job, or another unfinished Change Scope of this caller, on a commit whose
evidence is used. The base's pass is used only when the job never executed on
the pull request's head.

Anything this script cannot establish means "run": not a pull request, a
re-run attempt, no configuration, no test merge commit, an API or git error
(the caller's workflow must grant `checks: read`), more history than it reads.
It never fails the job; it prints why and answers "run". A job reads its answer
only when this job succeeded, and only on attempt 1 (a re-run of failed jobs
reuses this job's outputs without running it again).

Writes `<job>=run|skip`, `config=<id>` and `class=<class>` to $GITHUB_OUTPUT
and a table to $GITHUB_STEP_SUMMARY.

Known limits (accepted in platform phase-126's review):
- Evidence is bound to the tree and configuration, not to one workflow file
  or pull request: a pass from another caller workflow whose job has the same
  name, or from a pull request wrongly named by a squash subject's "(#N)",
  counts only if it tested the identical tree with the identical
  configuration, which is the same test.
- A record printed on purpose by the pull request's own code is not guarded
  against: code that can do that can as easily make its tests pass.
- Inputs that move outside the workflow (action tags such as @v6, the runner
  image, toolchain downloads, the token's value) are not in the configuration,
  as they are not between two runs of one commit.
- A concurrent run whose Change Scope has finished but whose heavy check run
  does not exist yet is not seen; a skip then rests on an earlier pass of the
  identical tree.
- A commit's check runs are read from one page: a commit with more than 99
  (about a dozen runs of a workflow) answers run, never a paged listing that
  could shift between reads.

Usage:
  change_scope.py --rules-dir DIR --rules-path PATH [--rules-path PATH]...
                  --job KEY=DISPLAY NAME [--job KEY=DISPLAY NAME]...

Environment (set by Actions or the step): GITHUB_REPOSITORY, GITHUB_EVENT_NAME,
GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_API_URL, GH_TOKEN, PR_HEAD_SHA, and
the configuration: SCOPE_INPUTS (toJSON(inputs)), SCOPE_RUNNER (the runner
label, or labels), SCOPE_HAS_TOKEN (whether a private-module token was given).
"""

import argparse
import difflib
import hashlib
import os
import re
import subprocess
import sys
import json
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # python3 -I leaves it out
import changelog

RECORD_TITLE = "ci-tested-tree"
SCOPE_NAME = "Change Scope"  # the job's name in all three workflows
RECORD_RE = re.compile(r"^(?P<job>[a-z][a-z0-9_]*) tree=(?P<tree>[0-9a-f]{40}) config=(?P<config>[0-9a-f]{64})$")

# A version heading, as the release workflow reads it, or the Unreleased one.
HEADING_RE = re.compile(
    r"^##[ \t]+\[(Unreleased|[0-9]+\.[0-9]+\.[0-9]+)\]([ \t]+-[ \t]+[0-9]{4}-[0-9]{2}-[0-9]{2})?[ \t]*$"
)
# A Keep a Changelog link reference for one of those headings.
LINK_RE = re.compile(r"^\[(Unreleased|[0-9]+\.[0-9]+\.[0-9]+)\]:[ \t]+\S+[ \t]*$")
# The first version heading under [Unreleased], as changelog.py writes it.
PROMOTED_RE = re.compile(r"^## \[Unreleased\]\n\n## \[([0-9]+\.[0-9]+\.[0-9]+)\] - ([0-9]{4}-[0-9]{2}-[0-9]{2})$", re.M)
# The squash-merge subject GitHub writes: "<title> (#<number>)".
SQUASH_RE = re.compile(r"\(#([0-9]+)\)$")

REGULAR = "100644"
MAX_PAGES = 10


class Unknown(Exception):
    """Something this script cannot establish: the answer is "run"."""


# --- git -------------------------------------------------------------------


def git(*args, check=True):
    p = subprocess.run(["git", *args], capture_output=True)
    if check and p.returncode != 0:
        raise Unknown(f"git {' '.join(args)}: {p.stderr.decode(errors='replace').strip()}")
    return p


def git_out(*args):
    return git(*args).stdout.decode().strip()


def mode(rev, path):
    """A path's mode at a revision, or None if absent."""
    entry = git("ls-tree", "-z", rev, "--", path).stdout.decode().rstrip("\0")
    return entry.split(" ", 1)[0] if entry else None


def changed_paths(base, head):
    # --ignore-submodules=none: a gitlink .gitmodules marks `ignore` still counts.
    out = git(
        "diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", "--ignore-submodules=none", base, head
    ).stdout.decode()
    return [p for p in out.split("\0") if p]


def blob_lines(rev, path):
    """A file's lines at a revision, split on LF only, or None if it is not
    UTF-8."""
    data = git("cat-file", "blob", f"{rev}:{path}").stdout
    try:
        return data.decode("utf-8").split("\n")
    except UnicodeDecodeError:
        return None


# --- classes ---------------------------------------------------------------


def is_version_only(base, head, paths):
    """CHANGELOG.md, a regular file on both sides, is the only changed file,
    and the two versions differ only in lines that are version headings, their
    link references or blank, at least one of them a heading. Compared line by
    line from the two files, so no patch syntax is parsed."""
    if paths != ["CHANGELOG.md"]:
        return False
    if mode(base, "CHANGELOG.md") != REGULAR or mode(head, "CHANGELOG.md") != REGULAR:
        return False
    a, b = blob_lines(base, "CHANGELOG.md"), blob_lines(head, "CHANGELOG.md")
    if a is None or b is None:
        return False
    headings = 0
    for op, i1, i2, j1, j2 in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if op == "equal":
            continue
        for line in a[i1:i2] + b[j1:j2]:
            if HEADING_RE.match(line):
                headings += 1
            elif line.strip(" \t") and not LINK_RE.match(line):
                return False
    return headings > 0


def is_promotion(base, head, paths):
    """The change is exactly the release's own: every entry in changes/ moved
    under one new version heading of CHANGELOG.md, by changelog.py."""
    try:
        entries = changelog.read_entries(base)
        if not entries or sorted(paths) != sorted(["CHANGELOG.md", *entries]):
            return False
        if mode(base, "CHANGELOG.md") != REGULAR or mode(head, "CHANGELOG.md") != REGULAR:
            return False
        if changelog.read_entries(head):
            return False
        new = changelog.read_changelog(head)
        cut = PROMOTED_RE.search(new)
        return bool(cut) and new == changelog.join(changelog.read_changelog(base), entries, *cut.groups())
    except changelog.Bad:
        return False


def classify(base, head):
    """(class, reason). Classes: unchanged, version-only, code."""
    paths = changed_paths(base, head)
    if not paths:
        return "unchanged", "the pull request changes no file"
    if is_version_only(base, head, paths):
        return "version-only", "only CHANGELOG.md's version headings change"
    if is_promotion(base, head, paths):
        return "version-only", "the entries in changes/ move under a version heading of CHANGELOG.md"
    return "code", f"changes {', '.join(paths[:5])}" + (" ..." if len(paths) > 5 else "")


# --- configuration ---------------------------------------------------------


def config_id(rules_dir, rules_paths, env):
    """sha256 over the named files and directories of the workflow's own
    commit and the call's configuration: a change to any of them makes every
    earlier record stale."""
    root = Path(rules_dir)
    h = hashlib.sha256()

    def field(data):
        # Length-prefixed, so no content can be read as a boundary.
        h.update(len(data).to_bytes(8, "big") + data)

    for rel in sorted(rules_paths):
        top = root / rel
        if not top.exists():
            raise Unknown(f"rules path {rel} is missing from {rules_dir}")
        for parent in [*reversed(top.relative_to(root).parents)][1:]:
            if (root / parent).is_symlink():
                raise Unknown(f"{parent} is a symbolic link")
        # Every entry, a directory by its name alone; no symbolic links.
        entries = [top] if not top.is_dir() or top.is_symlink() else sorted(top.rglob("*"))
        for f in entries:
            field(f.relative_to(root).as_posix().encode())
            if f.is_symlink():
                # Where it points depends on where the job puts the rules.
                raise Unknown(f"{f.relative_to(root)} is a symbolic link")
            if f.is_dir():
                field(b"dir")
            elif f.is_file():
                field(b"file-x" if os.access(f, os.X_OK) else b"file")
                field(f.read_bytes())
            else:
                raise Unknown(f"{f} is neither a file, a directory nor a link")
    for key in ("SCOPE_INPUTS", "SCOPE_RUNNER", "SCOPE_HAS_TOKEN"):
        if key not in env:
            raise Unknown(f"{key} is not set")
        field(key.encode())
        field(env[key].encode())
    return h.hexdigest()


# --- GitHub ----------------------------------------------------------------


class GitHub:
    def __init__(self, api_url, repo, token):
        self.api_url, self.repo, self.token = api_url.rstrip("/"), repo, token

    def get(self, path):
        req = urllib.request.Request(
            f"{self.api_url}/repos/{self.repo}/{path}",
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": f"Bearer {self.token}",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            hint = " (the caller's workflow must grant `checks: read`)" if e.code in (403, 404) else ""
            raise Unknown(f"GET {path}: HTTP {e.code}{hint}") from None
        except (urllib.error.URLError, OSError, ValueError) as e:
            raise Unknown(f"GET {path}: {e}") from None

    def pages(self, path, key=None, expect=None, max_pages=MAX_PAGES):
        """Every item of a paged list; Unknown past max_pages, or if the
        count differs from `expect` (or, with `key`, from the list's own
        total_count)."""
        items = []
        for page in range(1, max_pages + 1):
            body = self.get(f"{path}{'&' if '?' in path else '?'}per_page=100&page={page}")
            got = body[key] if key else body
            if key and expect is None:
                expect = body.get("total_count")
                if not isinstance(expect, int):
                    raise Unknown(f"{path}: no total_count")
            items.extend(got)
            if len(got) < 100:
                break
        else:
            raise Unknown(f"{path}: more than {max_pages * 100 - 1} items")
        if expect is not None and len(items) != expect:
            raise Unknown(f"{path}: read {len(items)} items of {expect}")
        return items

    def check_runs(self, sha):
        # One page only: a commit's check runs change while they are read
        # (new runs arrive first), so pages read in turn can skip or repeat
        # rows. A commit with more than 99 answers run.
        return self.pages(f"commits/{sha}/check-runs?filter=all", "check_runs", max_pages=1)

    def annotations(self, check_run_id, count):
        return self.pages(f"check-runs/{check_run_id}/annotations", expect=count)


class Snapshot:
    """One listing of each commit's check runs for a whole decision, so the
    guards and the evidence judge the same rows."""

    def __init__(self, gh):
        self.gh = gh
        self.runs = {}

    def check_runs(self, sha):
        if sha not in self.runs:
            self.runs[sha] = self.gh.check_runs(sha)
        return self.runs[sha]

    def annotations(self, check_run_id, count):
        return self.gh.annotations(check_run_id, count)


def own_run(check_run, run_id):
    return f"/actions/runs/{run_id}/" in (check_run.get("details_url") or "")


def actions_runs(gh, sha):
    return [c for c in gh.check_runs(sha) if (c.get("app") or {}).get("slug") == "github-actions"]


def caller_prefix(gh, head_sha, run_id, check_run_id=""):
    """The prefix GitHub puts before this caller's job names ("ci / ", or ""
    for a workflow run directly), read from this job's own check run, so
    evidence comes only from the same caller job. That check run is the one
    with id `check_run_id` (job.check_run_id); Unknown without it, or if it is
    not a Change Scope check run of this run on the head."""
    if not re.fullmatch(r"[0-9]+", check_run_id or ""):
        raise Unknown("no check run id for this job (job.check_run_id)")
    mine = [
        c
        for c in actions_runs(gh, head_sha)
        if own_run(c, run_id)
        and str(c.get("id")) == check_run_id
        and ((c.get("name") or "") == SCOPE_NAME or (c.get("name") or "").endswith(" / " + SCOPE_NAME))
    ]
    if len(mine) != 1:
        raise Unknown(f"check run {check_run_id} is not a {SCOPE_NAME} check run of this run on the head")
    # Another caller job of this run with the same name would share the
    # prefix, and this run's checks are left out of the evidence.
    twins = [c for c in actions_runs(gh, head_sha) if own_run(c, run_id) and c.get("name") == mine[0]["name"]]
    if len(twins) != 1:
        raise Unknown(f"{len(twins)} check runs of this run are named {mine[0]['name']!r}")
    return mine[0]["name"][: -len(SCOPE_NAME)]


def deciding(gh, sha, name, check_run_id):
    """Whether another Change Scope of this caller on a commit is unfinished:
    a job it runs could land after this run's skipped check run."""
    return any(
        c.get("name") == name and c.get("status") != "completed" and str(c.get("id")) != check_run_id
        for c in actions_runs(gh, sha)
    )


def job_runs(gh, sha, name, run_id):
    """The check runs on a commit, made by Actions outside this run, of the
    job with exactly this name."""
    return [c for c in actions_runs(gh, sha) if not own_run(c, run_id) and c.get("name") == name]


def records(gh, check_run):
    """The (job, tree, config) records of a check run."""
    count = (check_run.get("output") or {}).get("annotations_count")
    if not isinstance(count, int) or count < 1:
        return set()
    notes = [a for a in gh.annotations(check_run["id"], count) if a.get("title") == RECORD_TITLE]
    # A job records once; more than one record says nothing about which tree
    # its result is for.
    if len(notes) != 1:
        return set()
    m = RECORD_RE.match((notes[0].get("message") or "").strip())
    return {(m["job"], m["tree"], m["config"])} if m else set()


def evidence(gh, runs, job, tree, config):
    """("pass" | "fail" | "pending" | "none" | "absent", why) for one
    commit's runs of the job.

    pending: a run of the job is not finished (its result could land after
    this run's skipped check run). pass: the executed run created last and
    every run tied for the latest completion are successes that recorded this
    job, tree and configuration. fail: one of them is not a success. none:
    the latest passed on another tree or configuration. absent: no run of the
    job executed on the commit (the only state that lets a release PR use
    its base's pass)."""
    if any(c.get("status") != "completed" for c in runs):
        return "pending", "a run of the job is not finished"
    executed = [c for c in runs if c.get("conclusion") != "skipped"]
    if not executed:
        return "absent", "no run"
    if not all(c.get("completed_at") for c in executed):
        return "fail", "a finished run has no completion time, so its order is unknown"
    last_done = max(c.get("completed_at") or "" for c in executed)
    latest = [max(executed, key=lambda c: c["id"])]
    latest += [c for c in executed if (c.get("completed_at") or "") == last_done and c is not latest[0]]
    for c in latest:
        if c.get("conclusion") != "success":
            return "fail", f"its latest run ended {c.get('conclusion')}"
    for c in latest:
        if (job, tree, config) not in records(gh, c):
            return "none", "its latest run tested another tree or configuration"
    return "pass", "passed"


def squash_pr_head(base):
    """The head commit of the pull request whose squash made `base`, or None."""
    subject = git_out("log", "-1", "--format=%s", base)
    m = SQUASH_RE.search(subject)
    if not m:
        return None, f"the base's subject names no pull request: {subject!r}"
    ref = f"refs/pull/{m[1]}/head"
    out = git_out("ls-remote", "origin", ref)
    if not out:
        return None, f"{ref} not found"
    return out.split()[0], f"#{m[1]}"


# --- decision --------------------------------------------------------------


def decide(env, jobs, config, gh):
    """{job: (decision, reason)}, class, class reason."""
    run_all = lambda why: ({k: ("run", why) for k in jobs}, "unknown", why)
    if env.get("GITHUB_EVENT_NAME") != "pull_request":
        return run_all("not a pull request")
    if env.get("GITHUB_RUN_ATTEMPT", "1") != "1":
        return run_all("a re-run attempt runs everything")
    head_sha = env.get("PR_HEAD_SHA") or ""
    if not re.fullmatch(r"[0-9a-f]{40}", head_sha):
        return run_all("no pull request head commit")
    if git("rev-parse", "--verify", "--quiet", "HEAD^2^{commit}", check=False).returncode != 0:
        return run_all("HEAD is not a test merge commit")
    if git_out("rev-parse", "HEAD^2") != head_sha:
        return run_all("the test merge commit is not of the pull request's head")
    gh = Snapshot(gh)
    run_id = env.get("GITHUB_RUN_ID", "")
    check_run_id = env.get("SCOPE_CHECK_RUN_ID", "")
    prefix = caller_prefix(gh, head_sha, run_id, check_run_id)
    if deciding(gh, head_sha, prefix + SCOPE_NAME, check_run_id):
        return run_all(f"another {SCOPE_NAME} of this caller on this head is not finished")
    base = git_out("rev-parse", "HEAD^1")
    tree = git_out("rev-parse", "HEAD^{tree}")
    klass, why = classify(base, "HEAD")

    base_lookup, base_note = None, ""
    if klass == "version-only":
        commits = int(git_out("rev-list", "--count", "HEAD^1..HEAD^2"))
        if commits != 1:
            base_note = f"the pull request has {commits} commits, so the base's pass is not used"
        else:
            m_head, base_note = squash_pr_head(base)
            if m_head and deciding(gh, m_head, prefix + SCOPE_NAME, check_run_id):
                base_note = f"a {SCOPE_NAME} on {base_note} is not finished"
            elif m_head:
                base_lookup = (m_head, git_out("rev-parse", f"{base}^{{tree}}"))

    out = {}
    for job, display in jobs.items():
        state, reason = evidence(gh, job_runs(gh, head_sha, prefix + display, run_id), job, tree, config)
        if state == "pass":
            out[job] = ("skip", "passed on this tree")
            continue
        if state != "absent":
            # A run of the job on this tree that is not a clean pass here
            # is never replaced by the base's pass.
            out[job] = ("run", f"on this head, {reason}")
            continue
        if base_lookup is None:
            out[job] = ("run", f"no pass on this tree ({reason})" + (f"; {base_note}" if base_note else ""))
            continue
        m_head, base_tree = base_lookup
        m_state, m_reason = evidence(gh, job_runs(gh, m_head, prefix + display, run_id), job, base_tree, config)
        if m_state == "pass":
            out[job] = ("skip", f"passed on the base's tree, on {base_note}")
        else:
            out[job] = ("run", f"on the base's tree ({base_note}), {m_reason}")
    return out, klass, why


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--rules-dir", required=True)
    ap.add_argument("--rules-path", action="append", required=True)
    ap.add_argument("--job", action="append", required=True, help="KEY=DISPLAY NAME")
    a = ap.parse_args(argv)
    jobs = {}
    for spec in a.job:
        key, _, display = spec.partition("=")
        if not re.fullmatch(r"[a-z][a-z0-9_]*", key) or not display:
            ap.error(f"--job {spec!r} is not KEY=DISPLAY NAME")
        jobs[key] = display

    env = os.environ
    config = ""
    try:
        config = config_id(a.rules_dir, a.rules_path, env)
        gh = GitHub(
            env.get("GITHUB_API_URL", "https://api.github.com"), env["GITHUB_REPOSITORY"], env.get("GH_TOKEN", "")
        )
        decisions, klass, why = decide(env, jobs, config, gh)
    except (Unknown, KeyError, ValueError) as e:
        print(f"::notice title=Change Scope::Running every job: {e}")
        decisions, klass, why = {k: ("run", f"undecided: {e}") for k in jobs}, "unknown", str(e)

    summary = [f"### Change scope: {klass}", "", why, "", "| Job | Decision | Why |", "| --- | --- | --- |"]
    summary += [f"| {jobs[k]} | {d} | {r} |" for k, (d, r) in decisions.items()]
    print("\n".join(summary))
    if env.get("GITHUB_STEP_SUMMARY"):
        try:
            with open(env["GITHUB_STEP_SUMMARY"], "a") as f:
                f.write("\n".join(summary) + "\n")
        except OSError as e:
            print(f"::notice title=Change Scope::No job summary: {e}")
    # Last, so nothing after it can fail the step with the answers written.
    lines = [f"config={config}", f"class={klass}"] + [f"{k}={d}" for k, (d, _) in decisions.items()]
    print("\n".join(lines))
    if env.get("GITHUB_OUTPUT"):
        with open(env["GITHUB_OUTPUT"], "a") as f:
            f.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
