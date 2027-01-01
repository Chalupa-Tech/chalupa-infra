#!/usr/bin/env python3
"""Tests scripts/ci/release_fixed.py: real git repositories, a stand-in `gh`.

Each run is in a fresh clone of main, as the workflow's checkout makes it.
The last class reads the workflows: what is tagged, built and deployed is the
commit the script hands on, and a service that does not ask gets today's way.
"""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

sys.dont_write_bytecode = True  # a module loaded below is no file of this repository's
ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/ci/release_fixed.py"
CHECK = "ci / Full Test Suite"
DEPLOY = yaml.safe_load((ROOT / ".github/workflows/release-reusable.yml").read_text())["jobs"]["deploy"]["name"]

GH = """#!/usr/bin/env python3
import json, os, re, subprocess, sys
p = os.environ["GH_STATE"]; s = json.load(open(p)); a = sys.argv[1:]
def opt(name): return a[a.index(name) + 1]
def ref(n, sha): subprocess.run(["git", "--git-dir", os.environ["GH_ORIGIN"], "update-ref", f"refs/pull/{n}/head", sha], check=True)
def head(b): return subprocess.run(["git", "--git-dir", os.environ["GH_ORIGIN"], "rev-parse", f"refs/heads/{b}"], check=True, capture_output=True, text=True).stdout.strip()
def missing(): print("gh: Not Found (HTTP 404)", file=sys.stderr); sys.exit(1)
if s.get("down"): print("HTTP 502", file=sys.stderr); sys.exit(1)
if a[:2] == ["pr", "list"]:
    print(json.dumps([{k: q[k] for k in ("number", "url", "headRefName", "headRefOid", "isCrossRepository")} for q in s["prs"] if q["state"] == "open"]))
elif a[:2] == ["pr", "close"]:
    next(q for q in s["prs"] if str(q["number"]) == a[2])["state"] = "closed"
elif a[:2] == ["pr", "create"]:
    n = len(s["prs"]) + 1; sha = head(opt("--head")); ref(n, sha)
    s["prs"].append({"number": n, "url": f"https://x/pull/{n}", "headRefName": opt("--head"), "headRefOid": sha, "isCrossRepository": False,
                     "state": "open", "title": opt("--title"), "body": opt("--body"), "merged": None})
    print(f"https://x/pull/{n}")
elif a[0] == "api" and (m := re.fullmatch("repos/o/r/commits/([0-9a-f]+)/pulls[?]per_page=100", a[1])):
    print(json.dumps([{"number": q["number"], "merge_commit_sha": q["merged"], "body": q["body"], "base": {"ref": "main"},
                       "head": {"ref": q["headRefName"], "sha": q["headRefOid"], "repo": {"full_name": "o/r"}}} for q in s["prs"] if q["merged"] == m[1]]))
elif a[0] == "api" and (m := re.match("repos/o/r/commits/([0-9a-f]+)/check-runs[?]check_name=ci[+]%2F[+]Full[+]Test[+]Suite&", a[1])):
    got = s["checks"].get(m[1], []); print(json.dumps({"total_count": len(got) + s.get("more", 0), "check_runs": got}))
elif a[0] == "api" and a[1].startswith("repos/o/r/actions/runs?"):
    assert os.environ["GH_TOKEN"] == "job"; print(json.dumps({"total_count": len(s["runs"]), "workflow_runs": list(s["runs"].values())}))
elif a[0] == "api" and (m := re.fullmatch("repos/o/r/actions/runs/([0-9]+)/jobs[?]filter=all&per_page=100", a[1])):
    got = [{"name": "release-deploy / " + n, "conclusion": c} for n, c in s["jobs"].get(m[1], [])]; print(json.dumps({"total_count": len(got), "jobs": got}))
elif a[0] == "api" and (m := re.fullmatch("repos/o/r/releases/tags/(v.*)", a[1])):
    print(json.dumps({"body": s["releases"][m[1]]})) if m[1] in s["releases"] else missing()
else: sys.exit(f"stand-in gh: {a}")
json.dump(s, open(p, "w"))
"""


def run(*cmd, cwd, check=True, **env):
    p = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, env={**os.environ, **env})
    if check and p.returncode:
        raise AssertionError(f"{cmd}: {p.stdout}{p.stderr}")
    return p


class Case(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.origin, self.dev, self.runs = self.tmp / "origin.git", self.tmp / "dev", 0
        (self.tmp / "bin").mkdir()
        (self.tmp / "bin/gh").write_text(GH)
        (self.tmp / "bin/gh").chmod(0o755)
        self.state = self.tmp / "state.json"
        self.save({"prs": [], "checks": {}, "runs": {}, "jobs": {}, "releases": {"v0.1.0": "old"}})
        run("git", "init", "-q", "--bare", "-b", "main", str(self.origin), cwd=self.tmp)
        run("git", "init", "-q", "-b", "main", str(self.dev), cwd=self.tmp)
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "t")
        self.git("remote", "add", "origin", str(self.origin))
        (self.dev / "CHANGELOG.md").write_text("# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-12-01\n\n- old\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "chore: promote Unreleased to v0.1.0 (#1)")
        self.git("tag", "-a", "v0.1.0", "-m", "r", "-m", "release-run: 1")
        self.git("push", "-q", "origin", "main", "v0.1.0")

    def git(self, *args):
        return run("git", *args, cwd=self.dev).stdout.strip()

    def load(self):
        return json.loads(self.state.read_text())

    def save(self, s):
        self.state.write_text(json.dumps(s))

    def change(self, name, title=None, entry=True):
        """A change merged to main; its commit."""
        (self.dev / f"{name}.py").write_text(name)
        if entry:
            (self.dev / "changes").mkdir(exist_ok=True)
            (self.dev / f"changes/{name}.md").write_text(f"### Added\n\n- {name}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", title or f"feat: {name} (#9)")
        self.git("push", "-q", "origin", "main")
        return self.git("rev-parse", "HEAD")

    def workflow(self, *args, ok=True, **env):
        """One run of the workflow's step; its outputs. `at`: the commit of an
        earlier run that is repeated."""
        self.runs += 1
        here = self.tmp / f"run{self.runs}"
        run("git", "clone", "-q", str(self.origin), str(here), cwd=self.tmp)
        if at := env.pop("at", None):
            run("git", "update-ref", "refs/remotes/origin/main", at, cwd=here)
            run("git", "reset", "-q", "--hard", at, cwd=here)
        if stale := env.pop("stale_tag", None):
            run(
                "git",
                "-c",
                "user.name=t",
                "-c",
                "user.email=t@example.com",
                "tag",
                "-a",
                "v0.2.0",
                "-m",
                "release-run: 7",
                stale,
                cwd=here,
            )
        out, summary = self.tmp / f"out{self.runs}", self.tmp / f"sum{self.runs}"
        out.touch()
        p = run(sys.executable, "-I", str(SCRIPT), *args, cwd=here, check=False, GITHUB_OUTPUT=str(out), GITHUB_STEP_SUMMARY=str(summary),
                GITHUB_REF=env.pop("ref", "refs/heads/main"), REPO="o/r", GH_TOKEN="pat", READ_TOKEN="job",
                GITHUB_RUN_ID=env.pop("run_id", "7"), GITHUB_RUN_ATTEMPT=env.pop("attempt", "1"), GH_STATE=str(self.state), GH_ORIGIN=str(self.origin),
                PATH=f"{self.tmp / 'bin'}:{os.environ['PATH']}")  # fmt: skip
        self.log = p.stdout + p.stderr
        self.assertEqual(p.returncode, 0 if ok else 1, self.log)
        got = dict(line.split("=", 1) for line in out.read_text().splitlines())
        if not ok:
            self.assertIn("::error title=No release::", self.log)
            self.assertEqual(got, {}, "a refusal hands nothing on")
        return got

    def cut(self, commit="", **kw):
        self.assertEqual(self.workflow("cut", "--commit", commit, **kw), {"skip": "true"} if kw.get("ok", True) else {})
        return self.load()["prs"][-1] if self.load()["prs"] else None

    def publish(self, **kw):
        return self.workflow("publish", "--check", CHECK, "--notes", str(self.tmp / "notes.md"), **kw)

    def passed(self, pr, conclusion="success", status="completed", n=1, **made):
        s = self.load()
        s["runs"][str(n)] = {"run_started_at": f"2027-01-01T00:0{n}:00Z","id": n, "status": status, "conclusion": conclusion, "event": "pull_request", "head_sha": pr["headRefOid"], "head_branch": pr["headRefName"],
                             "head_repository": {"full_name": "o/r"}, "path": ".github/workflows/ci.yml", **made}  # fmt: skip
        s["checks"].setdefault(pr["headRefOid"], []).append(
            {
                "id": n,
                "name": CHECK,
                "status": status,
                "conclusion": conclusion,
                "app": {"slug": "github-actions"},
                "details_url": f"https://github.com/o/r/actions/runs/{n}/job/5",
            }
        )
        self.save(s)

    def merge(self, pr):
        """GitHub's squash merge; the commit it makes on main."""
        self.git("fetch", "-q", "origin", f"refs/pull/{pr['number']}/head")
        self.git("merge", "-q", "--squash", "FETCH_HEAD")
        self.git("commit", "-qm", f"{pr['title']} (#{pr['number']})")
        self.git("push", "-q", "origin", "main")
        s = self.load()
        s["prs"][pr["number"] - 1].update(state="merged", merged=self.git("rev-parse", "HEAD"))
        self.save(s)
        return self.git("rev-parse", "HEAD")

    def release(self, got):
        """What the workflow's later steps do with the script's answer."""
        if got["tagged"] == "false":
            self.git("tag", "-a", "v" + got["version"], "-m", "r", "-m", "release-run: 7", got["commit"])
            self.git("push", "-q", "origin", "v" + got["version"])
        s = self.load()
        s["releases"]["v" + got["version"]] = (self.tmp / "notes.md").read_text()
        self.save(s)

    def notes(self, rev):
        return [x for x in self.git("show", f"{rev}:CHANGELOG.md").split("\n") if x.startswith(("- ", "## "))]


class TheWay(Case):
    def test_two_merges_beside_a_waiting_release_change_nothing_of_it(self):
        commit = self.change("one")
        pr = self.cut()
        self.assertEqual((pr["title"], pr["headRefName"]), ("chore: promote Unreleased to v0.2.0", "ci/promote-v0.2.0"))
        self.assertIn(commit, pr["body"])
        self.passed(pr)
        before = self.load()
        for name in ("two", "three"):
            self.change(name)
            self.assertEqual(self.publish(), {"skip": "true"})
        self.assertEqual(self.load(), before, "the same pull request, head and tests")
        merged = self.merge(pr)
        got = self.publish()
        self.assertEqual(
            (got["skip"], got["version"], got["commit"], got["tagged"]), ("false", "0.2.0", commit, "false")
        )
        self.assertNotEqual(got["commit"], merged)
        self.assertEqual((self.tmp / "notes.md").read_text(), "### Added\n\n- one\n\n<!-- release-run: 7 -->\n")
        self.release(got)
        # main keeps both changes and their entries, and the next release has each of them once.
        self.assertEqual(sorted(p.name for p in (self.dev / "changes").iterdir()), ["three.md", "two.md"])
        self.assertEqual(self.publish(run_id="8"), {"skip": "true"})
        following = self.cut()
        self.git("fetch", "-q", "origin", following["headRefName"])
        self.assertEqual(
            self.notes("FETCH_HEAD")[1:],
            [
                self.notes("FETCH_HEAD")[1],
                "- three",
                "- two",
                self.notes("FETCH_HEAD")[4],
                "- one",
                "## [0.1.0] - 2026-12-01",
                "- old",
            ],
        )
        self.assertEqual(following["title"], "chore: promote Unreleased to v0.3.0")

    def test_a_push_makes_no_release_pull_request(self):
        self.change("one")
        self.assertEqual(self.publish(), {"skip": "true"})
        self.assertEqual(self.load()["prs"], [])

    def test_a_chosen_commit_is_released_without_what_came_after_it(self):
        commit = self.change("one")
        self.change("two", "feat!: two (#9)")
        pr = self.cut(commit)
        self.assertEqual(pr["title"], "chore: promote Unreleased to v0.2.0")
        self.assertIn("1 newer commit(s)", pr["body"])
        self.passed(pr)
        self.merge(pr)
        self.assertEqual(self.publish()["commit"], commit)

    def test_the_merges_own_run_was_replaced_by_a_later_pushs(self):
        commit = self.change("one")
        pr = self.cut()
        self.passed(pr)
        self.merge(pr)
        self.change("two")
        self.change("three")
        self.assertEqual(self.publish()["commit"], commit)

    def test_a_newer_release_asked_for_while_one_waits(self):
        self.change("one")
        old = self.cut()
        self.passed(old)
        commit = self.change("two")
        new = self.cut()
        states = [p["state"] for p in self.load()["prs"]]
        self.assertEqual(states, ["closed", "open"])
        self.assertNotEqual(new["headRefOid"], old["headRefOid"])
        self.passed(new)
        self.merge(new)
        self.assertEqual(self.publish()["commit"], commit)

    def test_the_same_release_asked_for_twice_is_one(self):
        self.change("one")
        self.cut()
        before = self.load()
        self.cut()
        self.assertEqual(self.load(), before)

    def test_a_run_that_stopped_after_the_tag_goes_on_with_the_same_one(self):
        commit = self.change("one")
        pr = self.cut()
        self.passed(pr)
        self.merge(pr)
        self.publish()
        self.git("tag", "-a", "v0.2.0", "-m", "r", "-m", "release-run: 7", commit)
        self.git("push", "-q", "origin", "v0.2.0")
        self.change("two")
        for run_id in ("7", "8"):
            got = self.publish(run_id=run_id)
            self.assertEqual((got["version"], got["commit"], got["tagged"]), ("0.2.0", commit, "true"))
        self.cut(ok=False)
        self.assertIn("has no GitHub release", self.log)
        # Run 8 went on, made the GitHub release and stopped: 8 finishes, though 7 set the tag.
        self.release(got)
        self.assertEqual(self.publish(run_id="7", attempt="2"), {"skip": "true"})
        self.assertEqual(self.publish(run_id="9"), {"skip": "true"})
        for jobs in ([], [("Deploy", "failure")]):
            self.save({**self.load(), "jobs": {"8": [(DEPLOY, c) for _, c in jobs]}})
            self.assertEqual(self.publish(run_id="8", attempt="2")["commit"], commit)
        # It is deployed: repeated once more, the run does not build it again.
        self.save({**self.load(), "jobs": {"8": [(DEPLOY, "failure"), (DEPLOY, "success")]}})
        self.assertEqual(self.publish(run_id="8", attempt="3"), {"skip": "true"})

    def test_a_note_that_quotes_the_runs_mark_is_not_it(self):
        (self.dev / "changes").mkdir()
        (self.dev / "changes/quote.md").write_text("### Added\n\n- `<!-- release-run: 1 -->`\n")
        self.change("one")
        pr = self.cut()
        self.passed(pr)
        self.merge(pr)
        self.release(self.publish())
        self.assertEqual(self.publish(run_id="7", attempt="2")["skip"], "false")

    def test_a_branch_with_a_like_name_is_left_alone(self):
        self.change("one")
        s = self.load()
        s["prs"].append({"number": 1, "url": "u", "headRefName": "ci/promote-vault", "headRefOid": self.git("rev-parse", "HEAD"),
                         "isCrossRepository": False, "state": "open", "title": "t", "merged": None})  # fmt: skip
        self.save(s)
        self.cut()
        self.assertEqual([p["state"] for p in self.load()["prs"]], ["open", "open"])

    def test_the_size_of_the_step(self):
        for title, want in (
            ("fix: a (#9)", "0.1.1"),
            ("docs: a (#9)", "0.1.1"),
            ("feat(x): a (#9)", "0.2.0"),
            ("fix!: a (#9)", "1.0.0"),
        ):
            with self.subTest(title):
                self.setUp()
                self.change("one", title)
                self.assertEqual(self.cut()["title"], f"chore: promote Unreleased to v{want}")


class Refused(Case):
    def waiting(self):
        self.change("one")
        return self.cut()

    def test_a_commit_that_may_not_be_released(self):
        first = self.change("one")
        between = self.change("two")
        self.cut("abc", ok=False)
        self.cut(self.git("rev-parse", "v0.1.0^{commit}"), ok=False)
        self.git("switch", "-qc", "side")
        side = self.change_on_side()
        self.cut(side, ok=False)
        self.assertIn("is not on main's own line", self.log)
        self.cut(ok=False, ref="refs/heads/side")
        self.assertEqual(self.load()["prs"], [])
        pr = self.cut(first)
        self.passed(pr)
        self.merge(pr)
        self.release(self.publish())
        # Its changes/ still holds the entry of `one`, which 0.2.0 took.
        self.cut(between, ok=False)
        self.assertIn("take a commit from after", self.log)
        self.cut(first, ok=False)
        self.assertIn("is not newer than v0.2.0", self.log)

    def change_on_side(self):
        (self.dev / "side.py").write_text("x")
        self.git("add", "-A")
        self.git("commit", "-qm", "feat: side")
        self.git("push", "-q", "origin", "side")
        sha = self.git("rev-parse", "HEAD")
        self.git("switch", "-q", "main")
        return sha

    def test_nothing_to_release(self):
        self.cut(ok=False)
        self.change("one", entry=False)
        self.cut(ok=False)
        self.assertIn("no changelog entry", self.log)

    def test_tests_that_failed_are_missing_or_still_run(self):
        pr = self.waiting()
        self.merge(pr)
        self.publish(ok=False)
        self.assertIn("never ran", self.log)
        self.passed(pr, n=1)
        self.passed(pr, "failure", n=2)
        self.publish(ok=False)
        self.assertIn("the check failure", self.log)
        self.passed(pr, n=3)
        # Asked for again: the new run is no pass before it ends, its check there or not.
        self.passed(pr, None, "in_progress", n=4)
        self.publish(ok=False)
        self.assertIn("still run", self.log)
        s = self.load()
        s["checks"][pr["headRefOid"]].pop()
        s["runs"]["4"]["status"] = "queued"
        self.save(s)
        self.publish(ok=False)
        self.assertIn("still run", self.log)
        s["runs"]["4"].update(status="completed", conclusion="cancelled")
        self.save(s)
        self.publish(ok=False)
        self.assertIn("ended cancelled, the check never", self.log)
        # An older run that is repeated is the newest by its start, not by its number.
        s["runs"]["4"].update(conclusion="success", run_started_at="2027-01-01T00:00:00Z")
        s["runs"]["2"]["run_started_at"] = "2027-01-01T00:09:00Z"
        for status, says in (("in_progress", "still run"), ("completed", "the check failure")):
            s["runs"]["2"]["status"] = status
            self.save(s)
            self.publish(ok=False)
            self.assertIn(says, self.log)
        s["runs"]["2"]["run_started_at"] = "2027-01-01T00:02:00Z"
        # The same run again, cancelled: GitHub still has the check of its first attempt.
        s["runs"]["3"].update(conclusion="cancelled")
        del s["runs"]["4"]
        self.save(s)
        self.publish(ok=False)
        self.assertIn("ended cancelled, the check success", self.log)

    def test_a_pass_that_is_not_this_pull_requests_ci(self):
        pr = self.waiting()
        self.merge(pr)
        for made in (
            {"event": "push"},
            {"head_branch": "x"},
            {"head_sha": "0" * 40},
            {"head_repository": {"full_name": "f/r"}},
        ):
            self.save({**self.load(), "checks": {}, "runs": {}})
            self.passed(pr, **made)
            self.publish(ok=False)
            self.assertIn("never ran for pull request", self.log)
        self.passed(pr, "failure", n=2)
        self.passed(pr, n=3, path=".github/workflows/other.yml")
        self.publish(ok=False)
        self.assertIn("which one counts is not known", self.log)
        self.save({**self.load(), "checks": {}, "runs": {}, "more": 1})
        self.publish(ok=False)
        self.assertIn("than one page holds", self.log)

    def test_an_old_run_repeated_sees_main_as_it_is(self):
        self.change("one")
        pr = self.cut()
        self.passed(pr, "failure")
        merge = self.merge(pr)
        self.publish(ok=False)
        self.git("revert", "--no-edit", "HEAD")
        self.git("push", "-q", "origin", "main")
        self.passed(pr, n=2)
        self.assertEqual(self.publish(at=merge, attempt="2"), {"skip": "true"})
        self.cut(ok=False, attempt="2")
        self.assertIn("start a new one", self.log)

    def test_a_run_from_before_the_merge_repeated(self):
        before = self.change("one")
        pr = self.cut()
        self.passed(pr)
        self.merge(pr)
        self.assertEqual(self.publish(at=before, attempt="2"), {"skip": "true"})
        self.assertIn("was merged after this run", self.log)
        self.assertEqual(self.publish()["skip"], "false")

    def test_no_other_release_while_a_merged_one_is_not_out(self):
        commit = self.change("one")
        self.merge(self.cut())
        before = self.load()
        for asked in (commit, self.change("two")):
            self.cut(asked, ok=False)
            self.assertIn("that release goes out first", self.log)
        self.assertEqual(self.load(), before)

    def test_a_release_moved_onto_another_commit(self):
        pr = self.waiting()
        self.change("two", entry=False)
        self.git("fetch", "-q", "origin", pr["headRefName"])
        self.git("switch", "-q", "--detach", "main")
        self.git("cherry-pick", "FETCH_HEAD")
        pr = self.in_place(pr)
        self.passed(pr)
        self.merge(pr)
        self.publish(ok=False)
        self.assertIn("and stands on", self.log)

    def test_a_release_made_again_by_hand_on_a_newer_commit(self):
        pr = self.waiting()
        newer = self.change("two", entry=False)
        self.git("fetch", "-q", "origin", pr["headRefName"])
        self.git("switch", "-q", "--detach", "main")
        self.git("cherry-pick", "FETCH_HEAD")
        self.git("commit", "-q", "--amend", "-m", pr["title"], "-m", f"Release-Commit: {newer}")
        pr = self.in_place(pr)
        self.passed(pr)
        self.merge(pr)
        self.publish(ok=False)
        self.assertIn("its commit was replaced", self.log)

    def test_a_tag_that_github_no_longer_has(self):
        commit = self.change("one")
        pr = self.cut()
        self.passed(pr)
        self.merge(pr)
        self.assertEqual(self.publish(stale_tag=commit)["tagged"], "false")

    def test_a_tag_set_by_hand(self):
        pr = self.waiting()
        self.passed(pr)
        self.merge(pr)
        self.git("tag", "-a", "v0.2.0", "-m", "mine", pr["headRefOid"] + "^")
        self.git("push", "-q", "origin", "v0.2.0")
        self.publish(ok=False)
        self.assertIn("was tagged by hand", self.log)

    def test_a_pass_of_a_rerun_counts(self):
        pr = self.waiting()
        self.passed(pr, "failure", n=1)
        self.passed(pr, "success", n=2)
        self.merge(pr)
        self.assertEqual(self.publish()["skip"], "false")

    def pushed(self, pr, *files):
        """Another commit in place of the release's own, with these files changed too."""
        self.git("fetch", "-q", "origin", pr["headRefName"])
        self.git("switch", "-q", "--detach", "FETCH_HEAD")
        for f, text in files:
            (self.dev / f).parent.mkdir(exist_ok=True)
            (self.dev / f).write_text(text)
        self.git("add", "-A")
        self.git("commit", "-q", "--amend", "--no-edit")
        return self.in_place(pr)

    def in_place(self, pr):
        """The checkout's commit becomes the pull request's head."""
        sha = self.git("rev-parse", "HEAD")
        self.git(
            "push",
            "-q",
            "--force",
            "origin",
            f"HEAD:refs/heads/{pr['headRefName']}",
            f"HEAD:refs/pull/{pr['number']}/head",
        )
        self.git("switch", "-q", "main")
        s = self.load()
        s["prs"][pr["number"] - 1]["headRefOid"] = sha
        self.save(s)
        return s["prs"][pr["number"] - 1]

    def test_anything_besides_the_notes(self):
        for files in (
            (("one.py", "changed"),),
            (("changes/one.md", "### Added\n\n- kept\n"),),
            (("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.2.0] - 2027-01-01\n\n- other\n"),),
        ):
            with self.subTest(files[0][0]):
                self.setUp()
                pr = self.pushed(self.waiting(), *files)
                self.passed(pr)
                self.merge(pr)
                self.publish(ok=False)
                self.assertIn(
                    "is not what the entries give"
                    if files[0][0] == "CHANGELOG.md"
                    else "does not move the notes and no more",
                    self.log,
                )

    def test_a_version_that_no_release_pull_request_brought(self):
        self.change("one", "chore: promote Unreleased to v0.2.0 (#77)")
        self.assertEqual(self.publish(), {"skip": "true"}, "a title alone releases nothing")
        log = (self.dev / "CHANGELOG.md").read_text()
        (self.dev / "CHANGELOG.md").write_text(
            log.replace("## [0.1.0]", "## [0.2.0] - 2027-01-01\n\n- by hand\n\n## [0.1.0]")
        )
        self.change("two")
        self.publish(ok=False)
        self.assertIn("0 release pull requests made it", self.log)

    def test_a_merged_release_that_cannot_go_out_is_withdrawn_by_a_revert(self):
        pr = self.waiting()
        self.passed(pr, "failure")
        self.merge(pr)
        self.publish(ok=False)
        self.cut(ok=False)
        self.git("revert", "--no-edit", "HEAD")
        self.git("push", "-q", "origin", "main")
        self.assertEqual(self.publish(), {"skip": "true"})
        commit = self.change("repair", "fix: repair (#9)")
        again = self.cut()
        self.assertEqual(again["title"], pr["title"])
        self.passed(again)
        self.merge(again)
        self.assertEqual(self.publish()["commit"], commit)

    def test_a_merge_with_another_title_is_still_the_release(self):
        commit = self.change("one")
        pr = self.cut()
        self.passed(pr)
        self.merge({**pr, "title": "chore: out it goes"})
        self.assertEqual(self.publish()["commit"], commit)

    def test_a_tag_that_stands_elsewhere(self):
        pr = self.waiting()
        self.passed(pr)
        self.git("tag", "-a", "v0.2.0", "-m", "r", self.merge(pr))
        self.git("push", "-q", "origin", "v0.2.0")
        self.publish(ok=False)
        self.assertIn("is tagged on", self.log)

    def test_github_does_not_answer(self):
        pr = self.waiting()
        self.passed(pr)
        self.merge(pr)
        self.save({**self.load(), "down": True})
        self.publish(ok=False)


class TheWorkflows(unittest.TestCase):
    def setUp(self):
        load = lambda name: yaml.safe_load((ROOT / f".github/workflows/{name}-reusable.yml").read_text())
        self.release, self.build, self.ci, self.image = (
            load(n) for n in ("release", "build-push", "python-ci", "image-check")
        )

    def step(self, job, name):
        return next(s for s in job["steps"] if s.get("name") == name)

    def test_off_unless_asked_for(self):
        for wf, name in ((self.release, "fixed_commit"), (self.ci, "fixed_release"), (self.image, "fixed_release")):
            self.assertIs(wf[True]["workflow_call"]["inputs"][name]["default"], False)
        job = self.release["jobs"]["release"]
        self.assertEqual(self.step(job, "Release one commit of main")["if"], "inputs.fixed_commit")
        self.assertEqual(self.step(job, "Auto-promote and detect version")["if"], "${{ !inputs.fixed_commit }}")

    def test_the_released_commit_is_tagged_built_and_deployed(self):
        jobs = self.release["jobs"]
        commit = "${{ steps.fixed.outputs.commit }}"
        self.assertEqual(jobs["release"]["outputs"]["commit"], commit)
        tag = self.step(jobs["release"], "Create Tag")
        self.assertEqual(tag["env"]["COMMIT"], commit)
        self.assertRegex(tag["run"], r'git tag -a "v\$VERSION" .* \$\{COMMIT:\+"\$COMMIT"\}\n')
        self.assertEqual(jobs["build-push"]["with"]["commit"], "${{ needs.release.outputs.commit }}")
        self.assertEqual(
            jobs["build-push"]["with"]["build_args"],
            "${{ inputs.fixed_commit && needs.release.outputs.build_args || inputs.build_args }}",
        )
        self.assertEqual(
            self.step(jobs["deploy"], "Checkout the released version")["with"]["ref"],
            "${{ needs.release.outputs.commit || github.sha }}",
        )
        checkouts = [
            s
            for s in self.build["jobs"]["build-push"]["steps"]
            if str(s.get("uses", "")).startswith("actions/checkout")
        ]
        self.assertEqual([s["with"]["ref"] for s in checkouts], ["${{ inputs.commit }}"])

    def test_the_released_commits_own_context_is_checked_before_the_tag(self):
        steps = self.release["jobs"]["release"]["steps"]
        names = [s.get("name") for s in steps]
        order = [
            "Release one commit of main",
            "Stand on the released commit",
            "Check the released commit's build context",
            "Create Tag",
        ]
        self.assertEqual(sorted(order, key=names.index), order)
        mine, first = self.step({"steps": steps}, order[2]), self.step({"steps": steps}, "Check the build context")
        self.assertEqual((mine["run"], mine["env"]), (first["run"], first["env"]))
        for name in order[1:3]:
            self.assertEqual(self.step({"steps": steps}, name)["if"], "steps.fixed.outputs.skip == 'false'")

    def args(self, args, commit, sha="b" * 40):
        step = self.step(self.release["jobs"]["release"], "Name the commit in the build arguments")
        with tempfile.NamedTemporaryFile() as out:
            p = run(
                "bash",
                "-c",
                step["run"],
                cwd="/",
                check=False,
                BUILD_ARGS=args,
                COMMIT=commit,
                GITHUB_SHA=sha,
                GITHUB_OUTPUT=out.name,
            )
            lines = Path(out.name).read_text().split("\n")
        return p.returncode, "\n".join(lines[1:-2])

    def test_the_commit_in_the_build_arguments(self):
        a, b = "a" * 40, "b" * 40
        self.assertEqual(self.args("X=1\nRIG_COMMIT={commit}\n", a), (0, f"X=1\nRIG_COMMIT={a}\n"))
        self.assertEqual(self.args(f"RIG_COMMIT={b}\n", a)[0], 1, "the merge's commit is refused")
        self.assertEqual(self.args("", a), (0, ""))

    def test_ci_judges_the_release_alone_and_tests_what_it_releases(self):
        mine = "inputs.fixed_release && startsWith(github.head_ref, 'ci/promote-')"
        spec = importlib.util.spec_from_file_location("workflow_job", ROOT / "scripts/ci-tests/workflow-job.py")
        wj = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(wj)

        def at(step, fixed, branch):
            """The ref and depth checkout is given; '' is the merge with main, and 1 its own depth."""
            ctx = wj.Ctx(
                {
                    "inputs": {"fixed_release": fixed},
                    "github": {"head_ref": branch, "event": {"pull_request": {"head": {"sha": "H"}}}},
                }
            )
            return ctx.render(step["with"]["ref"]), ctx.render(str(step["with"].get("fetch-depth", 1)))

        stand = self.step(self.ci["jobs"]["tests"], "Stand on the released commit")["run"]
        ours = [(self.ci, n) for n in ("scope", "tests", "test-part", "db-tests", "lint")] + [
            (self.image, n) for n in ("scope", "image-check")
        ]
        for wf, name in ours:
            steps = wf["jobs"][name]["steps"]
            i = next(i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/checkout"))
            self.assertEqual(
                steps[i]["with"]["ref"], "${{ " + mine + " && github.event.pull_request.head.sha || '' }}", name
            )
            depth = at(steps[i], False, "feat/x")[1]
            self.assertEqual(depth, {"scope": "0", "tests": "0", "test-part": "0"}.get(name, "1"), name)
            for fixed, branch in ((False, "ci/promote-v1.2.3"), (True, "feat/x")):
                self.assertEqual(at(steps[i], fixed, branch), ("", depth), name)
            self.assertEqual(at(steps[i], True, "ci/promote-v1.2.3")[0], "H", name)
            if name not in ("scope", "lint"):
                self.assertIn(at(steps[i], True, "ci/promote-v1.2.3")[1], ("0", "2"), name)
                self.assertEqual(
                    {k: v for k, v in steps[i + 1].items() if k != "name"}, {"if": mine, "run": stand}, name
                )


if __name__ == "__main__":
    print(textwrap.dedent(__doc__).split("\n")[0])
    unittest.main()
