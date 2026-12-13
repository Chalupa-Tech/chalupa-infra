#!/usr/bin/env python3
"""Decide which of a shared CI workflow's heavy jobs a pull request still needs.

Run by the "Change Scope" job of go-ci-reusable.yml, python-ci-reusable.yml and
image-check-reusable.yml, in the caller's checkout of the test merge commit
(github.sha, depth 2). Design: chalupa-brain
workstreams/platform/prompts/phase-126-ci-runs-only-what-the-change-needs.md.

A heavy job is skipped only when a run of that same job has already passed on
the exact tree it would test now, under the same shared rules:

- the pull request's own tree (HEAD's), found on the pull request's head
  commit: a title or description edit, or a push that changes nothing, does not
  run the job again;
- for a change that cannot affect the job (a CHANGELOG.md version heading, or
  prose no build or test reads), also the base's tree, found on the head of the
  pull request whose squash made the base.

"Passed" is read from GitHub's check runs: each heavy job, when it runs,
records `ci-tested-tree: <job> tree=<tree> rules=<rules>` as a notice
annotation on its own check run. Of the completed check runs carrying the
record for this job, tree and rules, the latest decides, and only a success
skips. Any check run of the job still in progress on the pull request's head
(another run) means the job runs: a skipped job's check run could otherwise
land after it and hide its failure under the same name.

Anything this script cannot establish means "run": not a pull request, a
re-run attempt, no rules, no test merge commit, an API error (the caller's
workflow must grant `checks: read`), an unrecognised change. It never fails the
job; it prints why and answers "run".

Writes `<job>=run|skip`, `rules=<id>` and `class=<class>` to $GITHUB_OUTPUT and
a table to $GITHUB_STEP_SUMMARY.

Usage:
  change_scope.py --rules-dir DIR --rules-path PATH [--rules-path PATH]...
                  --job KEY=DISPLAY NAME [--job KEY=DISPLAY NAME]...

Environment (set by Actions or the step): GITHUB_REPOSITORY, GITHUB_EVENT_NAME,
GITHUB_RUN_ID, GITHUB_RUN_ATTEMPT, GITHUB_API_URL, GH_TOKEN, PR_HEAD_SHA.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

RECORD_TITLE = "ci-tested-tree"
RECORD_RE = re.compile(r"^(?P<job>[a-z][a-z0-9_]*) tree=(?P<tree>[0-9a-f]{40}) rules=(?P<rules>[0-9a-f]{64})$")

# A version heading, as the release workflow reads it, or the Unreleased one.
HEADING_RE = re.compile(r"^##[ \t]+\[(Unreleased|[0-9]+\.[0-9]+\.[0-9]+)\]([ \t]+-[ \t]+[0-9]{4}-[0-9]{2}-[0-9]{2})?[ \t]*$")
# A Keep a Changelog link reference for one of those headings.
LINK_RE = re.compile(r"^\[(Unreleased|[0-9]+\.[0-9]+\.[0-9]+)\]:[ \t]+\S+[ \t]*$")
# The squash-merge subject GitHub writes: "<title> (#<number>)".
SQUASH_RE = re.compile(r"\(#([0-9]+)\)$")

# Prose: Markdown at the repository root or under docs/. Anything else (a
# criteria file the rig reads, a template under .github/, Markdown inside a
# package) is not prose, whatever its extension.
PROSE_ROOTS = ("docs/",)

REGULAR = "100644"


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


def blob(rev, path):
    """(mode, bytes) of a path at a revision, or (None, None) if absent."""
    p = git("ls-tree", "-z", rev, "--", path)
    entry = p.stdout.decode().rstrip("\0")
    if not entry:
        return None, None
    mode = entry.split(" ", 1)[0]
    return mode, git("cat-file", "blob", f"{rev}:{path}").stdout


def changed_paths(base, head):
    out = git("diff", "--name-only", "-z", "--no-renames", base, head).stdout.decode()
    return [p for p in out.split("\0") if p]


# --- classes ---------------------------------------------------------------

def changelog_body(data):
    """The changelog's lines with version headings, their link references and
    blank lines left out."""
    lines = data.decode("utf-8", errors="strict").splitlines()
    return [l for l in lines if l.strip() and not HEADING_RE.match(l) and not LINK_RE.match(l)]


def is_version_only(base, head, paths):
    if paths != ["CHANGELOG.md"]:
        return False
    bmode, bdata = blob(base, "CHANGELOG.md")
    hmode, hdata = blob(head, "CHANGELOG.md")
    if bmode != REGULAR or hmode != REGULAR:
        return False
    try:
        return changelog_body(bdata) == changelog_body(hdata)
    except UnicodeDecodeError:
        return False


def embed_dirs(head):
    """Directories holding a Go file with a go:embed directive: it can read any
    file in its directory or below."""
    p = git("grep", "-l", "-I", "-F", "go:embed", head, "--", "*.go", check=False)
    if p.returncode not in (0, 1):
        raise Unknown("git grep for go:embed failed")
    dirs = set()
    for line in p.stdout.decode().splitlines():
        path = line.split(":", 1)[1]
        dirs.add(os.path.dirname(path))
    return dirs


def mentioned(head, needle):
    """Whether any tracked file that is not Markdown names `needle`."""
    p = git("grep", "-l", "-I", "-F", "-e", needle, head, "--", ".", ":(exclude)*.md", check=False)
    if p.returncode not in (0, 1):
        raise Unknown(f"git grep for {needle} failed")
    return p.returncode == 0


def prose_refusal(base, head, paths):
    """None when every path is prose no build or test reads; else the reason."""
    embeds = None
    for path in paths:
        if not path.endswith(".md"):
            return f"{path} is not Markdown"
        if "/" in path and not path.startswith(PROSE_ROOTS):
            return f"{path} is neither at the root nor under docs/"
        if "testdata" in path.split("/")[:-1]:
            return f"{path} is under testdata/"
        for rev in (base, head):
            mode, _ = blob(rev, path)
            if mode not in (None, REGULAR):
                return f"{path} is not a regular file at {rev[:8]}"
        if embeds is None:
            embeds = embed_dirs(head)
        d = os.path.dirname(path)
        for e in embeds:
            if e == "" or d == e or d.startswith(e + "/"):
                return f"{path} is where a go:embed in {e or '.'}/ can read it"
        for needle in {path, os.path.basename(path)}:
            if mentioned(head, needle):
                return f"a file that is not Markdown names {needle}"
    return None


def classify(base, head):
    """(class, reason). Classes: unchanged, version-only, prose, code."""
    paths = changed_paths(base, head)
    if not paths:
        return "unchanged", "the pull request changes no file"
    if is_version_only(base, head, paths):
        return "version-only", "only CHANGELOG.md's version headings change"
    refusal = prose_refusal(base, head, paths)
    if refusal is None:
        return "prose", f"only prose no build or test reads: {', '.join(paths[:5])}"
    return "code", refusal


# --- rules -----------------------------------------------------------------

def rules_id(rules_dir, rules_paths):
    """sha256 over the named files and directories of the workflow's own
    commit: a change to the workflow or its shared rules makes every earlier
    record stale."""
    root = Path(rules_dir)
    h = hashlib.sha256()
    for rel in sorted(rules_paths):
        top = root / rel
        if not top.exists():
            raise Unknown(f"rules path {rel} is missing from {rules_dir}")
        files = [top] if top.is_file() else sorted(p for p in top.rglob("*") if p.is_file())
        for f in files:
            h.update(f.relative_to(root).as_posix().encode() + b"\0" + f.read_bytes() + b"\0")
    return h.hexdigest()


# --- GitHub ----------------------------------------------------------------

class GitHub:
    def __init__(self, api_url, repo, token):
        self.api_url, self.repo, self.token = api_url.rstrip("/"), repo, token

    def get(self, path):
        req = urllib.request.Request(f"{self.api_url}/repos/{self.repo}/{path}", headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {self.token}",
            "X-GitHub-Api-Version": "2022-11-28",
        })
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            hint = " (the caller's workflow must grant `checks: read`)" if e.code in (403, 404) else ""
            raise Unknown(f"GET {path}: HTTP {e.code}{hint}") from None
        except (urllib.error.URLError, OSError, ValueError) as e:
            raise Unknown(f"GET {path}: {e}") from None

    def check_runs(self, sha):
        runs = []
        for page in range(1, 11):
            got = self.get(f"commits/{sha}/check-runs?filter=all&per_page=100&page={page}")["check_runs"]
            runs.extend(got)
            if len(got) < 100:
                return runs
        raise Unknown(f"more than 1000 check runs on {sha[:8]}")

    def annotations(self, check_run_id):
        return self.get(f"check-runs/{check_run_id}/annotations?per_page=100")


def own_run(check_run, run_id):
    return f"/actions/runs/{run_id}/" in (check_run.get("details_url") or "")


def is_job(check_run, display):
    name = check_run.get("name") or ""
    return name == display or name.endswith(" / " + display)


def actions_runs(gh, sha, run_id):
    return [c for c in gh.check_runs(sha)
            if (c.get("app") or {}).get("slug") == "github-actions" and not own_run(c, run_id)]


def latest_record(gh, runs, job, display, tree, rules):
    """The conclusion of the latest completed check run of `job` that recorded
    this tree and rules, or None if there is none."""
    found = []
    for c in runs:
        if not is_job(c, display) or c.get("status") != "completed":
            continue
        if not (c.get("output") or {}).get("annotations_count"):
            continue
        for a in gh.annotations(c["id"]):
            if a.get("title") != RECORD_TITLE:
                continue
            m = RECORD_RE.match((a.get("message") or "").strip())
            if m and m["job"] == job and m["tree"] == tree and m["rules"] == rules:
                found.append(c)
                break
    if not found:
        return None
    return max(found, key=lambda c: c["id"])["conclusion"]


def pending(runs, display):
    return [c for c in runs if is_job(c, display) and c.get("status") != "completed"]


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

def decide(env, jobs, rules, gh):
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
    run_id = env.get("GITHUB_RUN_ID", "")
    base = git_out("rev-parse", "HEAD^1")
    tree = git_out("rev-parse", "HEAD^{tree}")
    klass, why = classify(base, "HEAD")

    head_runs = actions_runs(gh, head_sha, run_id)
    candidates = [("this tree", head_runs, tree)]
    base_note = ""
    if klass in ("unchanged", "version-only", "prose"):
        m_head, base_note = squash_pr_head(base)
        if m_head:
            candidates.append((f"the base's tree, on {base_note}", actions_runs(gh, m_head, run_id),
                               git_out("rev-parse", f"{base}^{{tree}}")))

    out = {}
    for job, display in jobs.items():
        if pending(head_runs, display):
            out[job] = ("run", f"another {display} run on this head is not finished")
            continue
        decision = ("run", "no passing run on this tree" + (f" or the base's ({base_note})" if base_note else ""))
        for label, runs, t in candidates:
            conclusion = latest_record(gh, runs, job, display, t, rules)
            if conclusion == "success":
                decision = ("skip", f"passed on {label}")
                break
            if conclusion is not None:
                decision = ("run", f"its latest run on {label} ended {conclusion}")
                if label == "this tree":
                    break
        out[job] = decision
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
    rules = ""
    try:
        rules = rules_id(a.rules_dir, a.rules_path)
        gh = GitHub(env.get("GITHUB_API_URL", "https://api.github.com"), env["GITHUB_REPOSITORY"], env.get("GH_TOKEN", ""))
        decisions, klass, why = decide(env, jobs, rules, gh)
    except (Unknown, KeyError) as e:
        print(f"::notice title=Change Scope::Running every job: {e}")
        decisions, klass, why = {k: ("run", f"undecided: {e}") for k in jobs}, "unknown", str(e)

    lines = [f"rules={rules}", f"class={klass}"] + [f"{k}={d}" for k, (d, _) in decisions.items()]
    print("\n".join(lines))
    if env.get("GITHUB_OUTPUT"):
        with open(env["GITHUB_OUTPUT"], "a") as f:
            f.write("\n".join(lines) + "\n")
    summary = [f"### Change scope: {klass}", "", why, "", "| Job | Decision | Why |", "| --- | --- | --- |"]
    summary += [f"| {jobs[k]} | {d} | {r} |" for k, (d, r) in decisions.items()]
    print("\n".join(summary))
    if env.get("GITHUB_STEP_SUMMARY"):
        with open(env["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write("\n".join(summary) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
