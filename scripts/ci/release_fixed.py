#!/usr/bin/env python3
"""A release made from one commit of main (release-reusable.yml, fixed_commit).

The release is C, a commit of main, chosen when somebody asks for a release.
Its pull request holds one commit H on top of C: the entries in changes/ at C
moved under the version's heading, and nothing else. Later merges change
neither. Merging it makes a commit M on main, whose push publishes C: C is
tagged and built, never M, which holds the later merges too.

  release_fixed.py cut [--commit <id>]   open the pull request for C (the
                                         newest commit of main when not named)
  release_fixed.py publish               hand on the version whose pull
                                         request is merged and not yet released

`publish` runs on every push to main and asks whether the newest version in
main's CHANGELOG.md is released, not what the newest commit is: GitHub keeps one
waiting run of a group, so the run of M can be replaced by that of a later push.
Reverting M takes the version out of CHANGELOG.md, so a release that cannot be
published is withdrawn that way, and another can be asked for.

Design: chalupa-brain workstreams/platform/briefs/
2027-01-rig-release-from-a-fixed-commit.md. Tests:
scripts/ci-tests/release_fixed_test.py. How to use it: docs/fixed-commit-release.md.
"""

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import changelog
from changelog import Bad, git

TAG_RE = re.compile(r"v([0-9]+)\.([0-9]+)\.([0-9]+)")
ID_RE = re.compile(r"[0-9a-f]{40}")
PROMOTE_RE = re.compile(r"chore: promote Unreleased to v([0-9]+\.[0-9]+\.[0-9]+)( \(#[0-9]+\))?")
HEADING_RE = re.compile(r"^## \[Unreleased\]\n\n## \[([0-9]+\.[0-9]+\.[0-9]+)\] - ([0-9]{4}-[0-9]{2}-[0-9]{2})$", re.M)
BRANCH = "ci/promote-v"
BRANCH_RE = re.compile(r"ci/promote-v[0-9]+\.[0-9]+\.[0-9]+")
RUN_RE = re.compile(r"https://[^/]+/[^/]+/[^/]+/actions/runs/([0-9]+)/job/")
MADE_RE = re.compile(r"<!-- release-run: ([0-9]+) -->")
DEPLOY_JOB = "Update Image Tag in chalupa-infra"  # its name in release-reusable.yml
MAIN = "refs/remotes/origin/main"
# The types of change, as the workflow's own version step reads them.
BREAKING_RE = re.compile(r"[a-z]+(\([^)]+\))?!:\s")
FEATURE_RE = re.compile(r"feat(\([^)]+\))?:\s")


def text(*args):
    return git(*args).decode("utf-8", "replace").strip()


def gh(*args, token="GH_TOKEN"):
    """`token`: the variable that holds the token to ask with. What CI did is
    read with the job's own, whose permissions the caller's workflow names."""
    env = {**os.environ, "GH_TOKEN": os.environ[token]}
    p = subprocess.run(["gh", *args], capture_output=True, text=True, env=env)
    if p.returncode != 0:
        raise Bad(f"gh {' '.join(args[:3])}: {(p.stderr or p.stdout).strip()}")
    return p.stdout


def api(path, token="GH_TOKEN"):
    return json.loads(gh("api", path, token=token))


def refresh():
    """main and the tags as they are now: a run that is repeated checks out the
    commit it was first started for, and main may have withdrawn a release since."""
    # Pruned: a tag that was taken off GitHub is not kept from the checkout.
    git("fetch", "--quiet", "--prune", "origin", f"+refs/heads/main:{MAIN}", "+refs/tags/*:refs/tags/*")


def number(version):
    return tuple(int(x) for x in version.split("."))


def line_of(rev):
    """The commits of main's own line up to `rev`, newest first."""
    return text("rev-list", "--first-parent", rev).split()


def releases():
    """{version: commit} of every release tag. One that git cannot read stops
    everything: it could be the newest."""
    out = {}
    for tag in text("tag", "-l").split("\n"):
        if TAG_RE.fullmatch(tag):
            try:
                out[tag[1:]] = text("rev-parse", "--verify", "--quiet", f"refs/tags/{tag}^{{commit}}")
            except Bad:
                raise Bad(
                    f"Release tag {tag} does not resolve to a commit, so the last release is not known."
                ) from None
    return out


def last(done):
    if not done:
        raise Bad("There is no release tag yet: cut the first release by hand.")
    return max(done, key=number)


def may_release(commit, main_line, previous, done):
    """Raises unless `commit` is one that may be released after `previous`."""
    short = commit[:12]
    if commit not in main_line:
        raise Bad(f"{short} is not on main's own line of commits.")
    if commit == done[previous] or done[previous] not in line_of(commit):
        raise Bad(f"{short} is not newer than v{previous}, the last release.")
    # Between a release's commit and its pull request's merge, changes/ still
    # holds the entries that release took: a version cut there repeats them.
    top, _ = changelog.newest(changelog.read_changelog(commit))
    if top != previous:
        raise Bad(
            f"The newest version in CHANGELOG.md at {short} is {top}, and the last release is v{previous}: "
            f"take a commit from after that release's pull request was merged."
        )


def notes_only(head):
    """(commit, version, notes) of a release's own commit H. Raises when it is
    anything besides the commit it names and the notes."""
    parents = text("rev-list", "--parents", "-n", "1", head).split()[1:]
    if len(parents) != 1:
        raise Bad(f"The release's commit {head[:12]} has {len(parents)} parents, not one.")
    commit = parents[0]
    # A rebase keeps the message and not the parent, so this is what was asked for.
    named = text("log", "-1", "--format=%(trailers:key=Release-Commit,valueonly)", head)
    if named != commit:
        raise Bad(f"The release's commit {head[:12]} names {named[:12] or 'no commit'} and stands on {commit[:12]}.")
    entries = changelog.read_entries(commit)
    fields = git("diff", "--name-status", "-z", "--no-renames", "--no-ext-diff", commit, head)
    fields = fields.decode("utf-8", "surrogateescape").split("\0")[:-1]
    changed = sorted(zip(fields[1::2], fields[::2], strict=True))
    if changed != sorted([(changelog.CHANGELOG, "M"), *((e, "D") for e in entries)]):
        what = ", ".join(p for p, _ in changed) or "nothing"
        raise Bad(f"The release's commit {head[:12]} does not move the notes and no more: it changes {what}.")
    after = changelog.read_changelog(head)
    cut = HEADING_RE.search(after)
    if not cut or after != changelog.join(changelog.read_changelog(commit), entries, *cut.groups()):
        raise Bad(f"CHANGELOG.md in the release's commit {head[:12]} is not what the entries give.")
    if changelog.tree(head)[changelog.CHANGELOG][0] != changelog.tree(commit)[changelog.CHANGELOG][0]:
        raise Bad(f"The release's commit {head[:12]} changes the mode of CHANGELOG.md.")
    return commit, cut[1], changelog.newest(after)[1].strip("\n")


def next_version(previous, since, commit):
    """The version after `previous`, by the titles merged since. It was asked
    for, so changes with neither a feat: nor a breaking one make a patch."""
    subjects = [
        (sha, text("log", "-1", "--format=%s", sha))
        for sha in text("rev-list", "--first-parent", f"{since}..{commit}").split()
    ]
    changes = [(sha, s) for sha, s in subjects if not PROMOTE_RE.fullmatch(s)]
    if not changes:
        raise Bad(f"Nothing was merged since v{previous}.")
    major, minor, patch = number(previous)
    bodies = [text("log", "-1", "--format=%b", sha) for sha, _ in changes]
    if any(BREAKING_RE.match(s) for _, s in changes) or any(re.search(r"^BREAKING CHANGE:", b, re.M) for b in bodies):
        return f"{major + 1}.0.0", changes
    if any(FEATURE_RE.match(s) for _, s in changes):
        return f"{major}.{minor + 1}.0", changes
    return f"{major}.{minor}.{patch + 1}", changes


def output(**values):
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as f:
        for key, value in values.items():
            f.write(f"{key}={value}\n")


def say(title, *lines):
    print(f"::notice title={title}::{lines[0]}")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
        f.write("\n\n".join([f"### {title}", *lines]) + "\n")


def open_releases(repo):
    """This repository's own open release pull requests into main."""
    found = json.loads(
        gh("pr", "list", "-R", repo, "--base", "main", "--state", "open", "--limit", "1000",
           "--json", "number,url,headRefName,headRefOid,isCrossRepository")
    )  # fmt: skip
    return [p for p in found if BRANCH_RE.fullmatch(p["headRefName"]) and not p["isCrossRepository"]]


def nothing_merged_since(previous):
    top, _ = changelog.newest(changelog.read_changelog(MAIN))
    if top != previous:
        raise Bad(f"v{top} is the newest version on main and v{previous} the newest tag: that release goes out first.")


def cut(repo, named):
    if os.environ.get("GITHUB_REF") != "refs/heads/main":
        raise Bad("A release is asked for on main: start the workflow with main as its branch.")
    if os.environ["GITHUB_RUN_ATTEMPT"] != "1":
        raise Bad("This run is a repeat of an earlier request, which a newer one may have replaced: start a new one.")
    refresh()
    main_line = line_of(MAIN)
    commit = named or main_line[0]
    if not ID_RE.fullmatch(commit):
        raise Bad(f"{commit!r} is not a full commit id (40 characters).")
    done = releases()
    previous = last(done)
    nothing_merged_since(previous)
    if not release_run(repo, previous)[0]:
        raise Bad(f"v{previous} is tagged and has no GitHub release: run the failed jobs of its run again first.")
    may_release(commit, main_line, previous, done)
    version, changes = next_version(previous, done[previous], commit)
    entries = changelog.read_entries(commit)
    if not entries and not changelog.unreleased(changelog.read_changelog(commit)):
        raise Bad(f"{commit[:12]} has no changelog entry since v{previous}, so the release would have no notes.")

    waiting = open_releases(repo)
    for pr in waiting:
        git("fetch", "--quiet", "origin", pr["headRefOid"])
        try:
            same = pr["headRefName"] == BRANCH + version and notes_only(pr["headRefOid"])[:2] == (commit, version)
        except Bad:
            same = False
        if same and len(waiting) == 1:
            say("Release waits already", f"{pr['url']} releases {commit} as v{version}.")
            return output(skip="true")

    branch, title = BRANCH + version, f"chore: promote Unreleased to v{version}"
    git("switch", "--quiet", "--force-create", branch, commit)
    run = [sys.executable, "-I", changelog.__file__, "promote", "--version", version]
    p = subprocess.run([*run, "--date", dt.datetime.now(dt.UTC).strftime("%Y-%m-%d")], capture_output=True, text=True)
    if p.returncode != 0:
        raise Bad(p.stdout.strip().removeprefix("::error::") or p.stderr.strip())
    git("-c", "user.name=github-actions[bot]", "-c", "user.email=github-actions[bot]@users.noreply.github.com",
        "commit", "--quiet", "-m", title, "-m", f"Release-Commit: {commit}")  # fmt: skip
    notes_only("HEAD")

    refresh()  # the waiting one may have been merged by now
    nothing_merged_since(previous)
    # Closed before the new one exists, so that two are never open: a yes to
    # the old one names a closed pull request and a commit that is gone.
    for pr in waiting:
        gh("pr", "close", str(pr["number"]), "-R", repo, "--comment", f"A newer release was asked for, of {commit}.")
    git("push", "--quiet", "--force", "origin", f"HEAD:refs/heads/{branch}")
    later = main_line.index(commit)
    body = "\n\n".join([
        f"Releases `{commit}` of `main` as v{version}. Merging this publishes that commit, whatever `main` holds then.",
        "This pull request holds the release notes alone. Its tests run on that commit.",
        f"Changes since v{previous}:\n\n" + "\n".join(f"- {s}" for _, s in changes),
        f"Left for the next release when this was made: {later} newer commit(s) on `main`.",
    ])  # fmt: skip
    url = gh("pr", "create", "-R", repo, "--title", title, "--body", body, "--head", branch, "--base", "main").strip()
    say(f"Release v{version} asked for", f"{url} releases {commit}. It changes only when a release is asked for again.")
    return output(skip="true")


def whole(found, what):
    """The one page GitHub gave, when it holds everything."""
    rows = found[what]
    if found["total_count"] > len(rows):
        raise Bad(f"GitHub has more {what.replace('_', ' ')} here than one page holds, so the newest is not known.")
    return rows


def tests_passed(repo, number, branch, head, name):
    """Raises unless the check `name` succeeded in the newest CI run of that
    pull request on `head`. A check's name alone is no proof, since another
    workflow can give a job the same one, and an older run's pass is none
    either, once the tests were asked for again."""
    query = urllib.parse.urlencode({"head_sha": head, "event": "pull_request", "branch": branch, "per_page": 100})
    runs = {
        r["id"]: r
        for r in whole(api(f"repos/{repo}/actions/runs?{query}", "READ_TOKEN"), "workflow_runs")
        if r["head_sha"] == head and r["head_branch"] == branch and r["event"] == "pull_request"
        and (r.get("head_repository") or {}).get("full_name") == repo
    }  # fmt: skip
    query = urllib.parse.urlencode({"check_name": name, "per_page": 100})
    checks = {}
    for check in whole(api(f"repos/{repo}/commits/{head}/check-runs?{query}", "READ_TOKEN"), "check_runs"):
        m = RUN_RE.match(check.get("details_url") or "")
        if (
            check["name"] == name
            and (check.get("app") or {}).get("slug") == "github-actions"
            and m
            and int(m[1]) in runs
        ):
            checks.setdefault(int(m[1]), []).append(check)
    where = f"pull request #{number} on the release's commit {head[:12]}"
    workflows = {runs[r]["path"] for r in checks}
    if not checks:
        raise Bad(f"'{name}' never ran for {where}.")
    if len(workflows) > 1:
        raise Bad(f"'{name}' is a check of {' and of '.join(sorted(workflows))}: which one counts is not known.")
    # By when they were last started: an older run that is repeated keeps its id.
    ours = [r for r in runs if runs[r]["path"] in workflows]
    newest = max(ours, key=lambda r: (runs[r]["run_started_at"], r))
    if any(runs[r]["status"] != "completed" for r in ours):
        raise Bad(f"The tests still run for {where}. Run this again when they have ended.")
    ended = [c["conclusion"] for c in checks.get(newest, [])] or ["never"]
    # The run too: one that was started again and cancelled keeps the checks of before.
    if set(ended) != {"success"} or runs[newest]["conclusion"] != "success":
        raise Bad(
            f"'{name}' did not pass for {where}: its newest run ended {runs[newest]['conclusion']}, the check {', '.join(map(str, ended))}."
        )


def tag_run(version):
    """The workflow run that set the tag, as Create Tag writes it there. None for
    a tag set by hand."""
    m = re.search(r"^release-run: ([0-9]+)$", text("tag", "-l", "--format=%(contents)", f"v{version}"), re.M)
    return m[1] if m else None


def release_run(repo, version):
    """(is there a GitHub release, the workflow run that made it or None)."""
    try:
        body = api(f"repos/{repo}/releases/tags/v{version}").get("body") or ""
    except Bad as e:
        if "HTTP 404" in str(e):
            return False, None
        raise
    m = MADE_RE.search(body)
    return True, m[1] if m else None


def deployed(repo, run):
    """Did the Deploy job of this workflow run end well, in any attempt?"""
    jobs = whole(api(f"repos/{repo}/actions/runs/{run}/jobs?filter=all&per_page=100", "READ_TOKEN"), "jobs")
    return any(j["name"].split(" / ")[-1] == DEPLOY_JOB and j["conclusion"] == "success" for j in jobs)


def brought(version, rev):
    """The commit on main's own line that put `version` on top of CHANGELOG.md."""
    for sha in text("log", "--first-parent", "--format=%H", rev, "--", changelog.CHANGELOG).split():
        before = subprocess.run(["git", "show", f"{sha}^:{changelog.CHANGELOG}"], capture_output=True, text=True).stdout
        if changelog.newest(before)[0] != version:
            return sha
    raise Bad(f"No commit on main brought v{version} into {changelog.CHANGELOG}.")


def publish(repo, checks, notes_path):
    if os.environ.get("GITHUB_REF") != "refs/heads/main":
        raise Bad("A release is published by a push to main.")
    refresh()
    main_line = line_of(MAIN)
    done = releases()
    last(done)
    version, _ = changelog.newest(changelog.read_changelog(MAIN))
    if not version:
        raise Bad(f"{changelog.CHANGELOG} on main names no version.")
    # The run that made the GitHub release builds and deploys it, and no other:
    # repeated, it goes on until its deploy ended well, and never builds after.
    run = os.environ["GITHUB_RUN_ID"]
    out, maker = release_run(repo, version) if version in done else (False, None)
    if out and (maker != run or deployed(repo, run)):
        say(
            "No release",
            f"v{version}, the newest in {changelog.CHANGELOG}, has its GitHub release. The next one is made when it is "
            "asked for: start the Release workflow by hand, on main.",
            f"If the image or the deploy of v{version} is missing, run the failed jobs of run {maker or 'that made it'} again.",
        )
        return output(skip="true")
    sha = brought(version, MAIN)
    # A run of an earlier push, repeated, has the release.yml of then.
    if sha not in line_of("HEAD"):
        say(
            "No release",
            f"v{version} was merged after this run's commit. The run of that merge, or a later one, does it.",
        )
        return output(skip="true")

    pulls = [
        p for p in api(f"repos/{repo}/commits/{sha}/pulls?per_page=100")
        if p.get("merge_commit_sha") == sha and p["base"]["ref"] == "main" and p["head"]["ref"] == BRANCH + version
        and (p["head"].get("repo") or {}).get("full_name") == repo
    ]  # fmt: skip
    if len(pulls) != 1:
        raise Bad(
            f"{sha[:12]} put v{version} into {changelog.CHANGELOG}, and {len(pulls)} release pull requests made it."
        )
    head = pulls[0]["head"]["sha"]
    git("fetch", "--quiet", "origin", f"refs/pull/{pulls[0]['number']}/head")
    if text("rev-parse", "FETCH_HEAD") != head:
        raise Bad(f"Pull request #{pulls[0]['number']} was pushed to after it was merged.")
    commit, named, notes = notes_only(head)
    if f"`{commit}`" not in (pulls[0].get("body") or ""):
        raise Bad(f"The merged pull request does not say that it releases {commit}: its commit was replaced.")
    if named != version:
        raise Bad(f"The merged pull request names v{version}, and its notes v{named}.")
    before = {v: c for v, c in done.items() if v != version}
    may_release(commit, main_line, last(before), before)
    if number(version) <= number(last(before)):
        raise Bad(f"v{version} is not newer than v{last(before)}.")
    for check in checks:
        tests_passed(repo, pulls[0]["number"], BRANCH + version, head, check)
    if version in done and done[version] != commit:
        raise Bad(f"v{version} is tagged on {done[version][:12]}, and its pull request releases {commit[:12]}.")
    if version in done and not tag_run(version):
        raise Bad(f"v{version} was tagged by hand, so whoever did that finishes it: no run of this workflow does.")
    with open(notes_path, "w", encoding="utf-8") as f:
        notes = notes.replace("<!-- release-run:", "&lt;!-- release-run:")  # one that an entry quotes
        f.write(f"{notes}\n\n<!-- release-run: {run} -->\n")
    say(f"Releasing v{version}", f"Its tests passed, so {commit} is to be tagged and built as v{version}.")
    return output(skip="false", version=version, commit=commit, tagged=str(version in done).lower(), notes=notes_path)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="command", required=True)
    sub.add_parser("cut").add_argument("--commit", default="")
    p = sub.add_parser("publish")
    p.add_argument("--check", required=True, help="the checks that say every test passed, one a line")
    p.add_argument("--notes", required=True, help="the file the release's notes are written to")
    args = ap.parse_args(argv)
    repo = os.environ["REPO"]
    try:
        if args.command == "cut":
            cut(repo, args.commit.strip())
        else:
            checks = [c.strip() for c in args.check.split("\n") if c.strip()]
            if not checks:
                raise Bad("No check is named that says the tests passed.")
            publish(repo, checks, args.notes)
    except Bad as e:
        print(f"::error title=No release::{e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
