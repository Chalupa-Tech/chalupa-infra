#!/usr/bin/env python3
"""Tests of scripts/ci/change_scope.py: what each kind of diff is classed as,
and when a heavy job is skipped. Run by ci-change-scope-test.sh.

Each case builds a repository the way a pull_request run checks it out: a
test merge commit (HEAD) whose first parent is the base and whose second is
the pull request's head, and an `origin` holding refs/pull/<n>/head. GitHub is
a fake behind the script's own GitHub.get, so its paging runs too.
"""

import contextlib
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "ci"))
sys.dont_write_bytecode = True  # no __pycache__ beside the script
import change_scope as cs

CONFIG = "a" * 64
OTHER_CONFIG = "b" * 64
RUN_ID = "5000"

CHANGELOG = """# Changelog

## [Unreleased]

### Fixed
- A thing.

## [0.1.0] - 2026-12-01

### Added
- The first thing.
"""


def sh(*args, cwd):
    return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class Repo:
    """A repository on a base commit, a pull request on top, and the test
    merge commit checked out."""

    def __init__(self, root):
        self.root = Path(root)
        self.origin = self.root / "origin.git"
        self.work = self.root / "work"
        sh("git", "init", "-q", "--bare", str(self.origin), cwd=self.root)
        sh("git", "init", "-q", "-b", "main", str(self.work), cwd=self.root)
        for k, v in (("user.name", "t"), ("user.email", "t@t"), ("commit.gpgsign", "false")):
            sh("git", "config", k, v, cwd=self.work)
        sh("git", "remote", "add", "origin", str(self.origin), cwd=self.work)

    def write(self, files):
        for path, data in files.items():
            p = self.work / path
            if data is None:
                sh("git", "rm", "-q", path, cwd=self.work)
                continue
            p.parent.mkdir(parents=True, exist_ok=True)
            if p.is_dir() and not p.is_symlink():
                p.rmdir()  # a gitlink's empty checkout directory
            elif p.exists() or p.is_symlink():
                p.unlink()
            if isinstance(data, tuple) and data[0] == "symlink":
                p.symlink_to(data[1])
            elif isinstance(data, tuple) and data[0] == "gitlink":
                if p.is_dir():
                    p.rmdir()
                sh("git", "update-index", "--add", "--cacheinfo", f"160000,{data[1]},{path}", cwd=self.work)
                continue
            elif isinstance(data, tuple) and data[0] == "exec":
                p.write_text(data[1])
                p.chmod(0o755)
                sh("git", "add", path, cwd=self.work)
                sh("git", "update-index", "--chmod=+x", path, cwd=self.work)
                continue
            elif isinstance(data, bytes):
                p.write_bytes(data)
            else:
                p.write_text(data)
            sh("git", "add", path, cwd=self.work)

    def commit(self, msg):
        sh("git", "commit", "-q", "--allow-empty", "-m", msg, cwd=self.work)
        return sh("git", "rev-parse", "HEAD", cwd=self.work)

    def setup(self, base_files, pr_files, base_subject="feat: the base (#7)", merged_pr_head=True, extra_commits=0):
        """Returns (base sha, pr head sha, merged PR's head sha or None)."""
        self.write({"go.mod": "module x\n", "CHANGELOG.md": CHANGELOG})
        self.commit("chore: first")
        # The pull request #7 whose squash is the base.
        sh("git", "checkout", "-q", "-b", "pr7", cwd=self.work)
        self.write(base_files)
        m_head = self.commit("feat: the base")
        sh("git", "checkout", "-q", "main", cwd=self.work)
        sh("git", "merge", "-q", "--squash", "pr7", cwd=self.work)
        base = self.commit(base_subject)
        if merged_pr_head:
            sh("git", "push", "-q", "origin", f"{m_head}:refs/pull/7/head", cwd=self.work)
        sh("git", "checkout", "-q", "-b", "pr", cwd=self.work)
        self.write(pr_files)
        head = self.commit("chore: the change")
        for i in range(extra_commits):
            head = self.commit(f"chore: empty {i}")
        sh("git", "checkout", "-q", "--detach", base, cwd=self.work)
        sh("git", "merge", "-q", "--no-ff", "-m", "Merge pr into main", head, cwd=self.work)
        return base, head, m_head if merged_pr_head else None

    def tree(self, rev):
        return sh("git", "rev-parse", f"{rev}^{{tree}}", cwd=self.work)


class FakeGitHub(cs.GitHub):
    """Check runs and annotations, served through GitHub.get as the API pages
    them."""

    def __init__(self):
        super().__init__("https://api.invalid", "o/r", "x")
        self.runs = {}  # sha -> [check run]
        self.notes = {}  # check run id -> [annotation]
        self.next_id = 100
        self.clock = 0
        self.fail = None
        self.total = {}  # sha -> total_count to report, if not the true one
        self.listings = {}  # sha -> times its check runs were listed

    def add(
        self,
        sha,
        name,
        conclusion,
        record=None,
        status="completed",
        run_id="4000",
        app="github-actions",
        completed_at=None,
        extra_notes=0,
    ):
        """A check run, created after every earlier one and, unless
        completed_at says otherwise, completed after them too; `record` =
        (job, tree, config) adds the record annotation after `extra_notes`
        other annotations."""
        self.next_id += 1
        self.clock += 1
        cid = self.next_id
        notes = [{"title": "other", "message": f"note {i}"} for i in range(extra_notes)]
        if record:
            job, tree, config = record
            notes.append({"title": cs.RECORD_TITLE, "message": f"{job} tree={tree} config={config}"})
        self.notes[cid] = notes
        done = status == "completed"
        self.runs.setdefault(sha, []).append(
            {
                "id": cid,
                "name": name,
                "status": status,
                "conclusion": conclusion if done else None,
                "completed_at": (
                    completed_at
                    or (datetime(2026, 12, 13, 10) + timedelta(seconds=self.clock)).strftime("%Y-%m-%dT%H:%M:%SZ")
                )
                if done
                else None,
                "app": {"slug": app},
                "details_url": f"https://github.com/o/r/actions/runs/{run_id}/job/{cid}",
                "output": {"annotations_count": len(notes)},
            }
        )
        return cid

    def filler(self, sha, n):
        """n check runs of another job, to push the job's onto later pages."""
        for _ in range(n):
            self.add(sha, "ci / Something Else", "success")

    def get(self, path):
        if self.fail:
            raise cs.Unknown(self.fail)
        page = int(re.search(r"[?&]page=(\d+)", path)[1])
        per = int(re.search(r"[?&]per_page=(\d+)", path)[1])
        m = re.match(r"commits/([0-9a-f]{40})/check-runs\?filter=all&", path)
        if m:
            if page == 1:
                self.listings[m[1]] = self.listings.get(m[1], 0) + 1
            items = self.runs.get(m[1], [])
            for c in items:  # as GitHub reports it, unless a test says otherwise
                if c["id"] in self.notes and "fixed_count" not in c:
                    c["output"] = {"annotations_count": len(self.notes[c["id"]])}
            return {"total_count": self.total.get(m[1], len(items)), "check_runs": items[(page - 1) * per : page * per]}
        m = re.match(r"check-runs/(\d+)/annotations\?", path)
        if m:
            return self.notes.get(int(m[1]), [])[(page - 1) * per : page * per]
        raise AssertionError(f"unexpected API path {path}")


JOBS = {"build": "Build & Test", "lint": "Lint"}


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(self.tmp.name)
        self.old_cwd = os.getcwd()

    def tearDown(self):
        os.chdir(self.old_cwd)
        self.tmp.cleanup()

    def build(self, pr_files, base_files=None, **kw):
        self.base, self.head, self.m_head = self.repo.setup(base_files or {"main.go": "package main\n"}, pr_files, **kw)
        os.chdir(self.repo.work)
        self.tree = self.repo.tree("HEAD")
        self.base_tree = self.repo.tree(self.base)

    def klass(self):
        return cs.classify(self.base, "HEAD")[0]

    def decide(self, gh, **env):
        e = {
            "GITHUB_EVENT_NAME": "pull_request",
            "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_RUN_ID": RUN_ID,
            "PR_HEAD_SHA": self.head,
        }
        e.update(env)
        # This job's own check run: the one the test made, else a new one.
        mine = [
            c["id"]
            for c in gh.runs.get(self.head, [])
            if cs.own_run(c, e["GITHUB_RUN_ID"]) and c["name"].endswith(cs.SCOPE_NAME)
        ]
        if not mine:
            mine = [gh.add(self.head, "ci / Change Scope", None, status="in_progress", run_id=e["GITHUB_RUN_ID"])]
        if "SCOPE_CHECK_RUN_ID" not in e and len(mine) == 1:
            e["SCOPE_CHECK_RUN_ID"] = str(mine[0])
        out, klass, _ = cs.decide(e, JOBS, CONFIG, gh)
        return {k: d for k, (d, _) in out.items()}, klass


VERSION = {"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [0.2.0] - 2026-12-13")}
CODE = {"main.go": "package main\n// x\n"}


class Classes(Case):
    def promotion(self, **change):
        """A pull request that promotes two entry files, as changelog.py does
        it but for `change`."""
        entries = {"changes/a.md": "### Added\n\n- a\n", "changes/b.md": "### Fixed\n\n- b\n"}
        promoted = cs.changelog.join(CHANGELOG, entries, "0.2.0", "2026-12-13")
        self.build(
            {"CHANGELOG.md": promoted, **dict.fromkeys(entries), **change},
            base_files={"main.go": "package main\n", "CHANGELOG.md": CHANGELOG, **entries},
        )
        return promoted

    def test_a_promotion_of_entry_files(self):
        self.promotion()
        self.assertEqual(self.klass(), "version-only")

    def test_a_promotion_that_does_anything_else_is_code(self):
        promoted = self.promotion()
        for change in (
            {"CHANGELOG.md": promoted.replace("- b", "- c")},
            {"changes/b.md": "### Fixed\n\n- b2\n"},
            CODE,
            {"CHANGELOG.md": promoted + "\n"},
        ):
            with self.subTest(change=change):
                self.tearDown()
                self.setUp()
                self.promotion(**change)
                self.assertEqual(self.klass(), "code")

    def test_a_new_entry_file_is_code(self):
        self.build({"changes/a.md": "### Added\n\n- a\n"})
        self.assertEqual(self.klass(), "code")

    def test_version_heading_inserted_under_unreleased(self):
        self.build(
            {"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]\n", "## [Unreleased]\n\n## [0.2.0] - 2026-12-13\n")}
        )
        self.assertEqual(self.klass(), "version-only")

    def test_unreleased_renamed_to_the_version(self):
        self.build(VERSION)
        self.assertEqual(self.klass(), "version-only")

    def test_link_references_for_the_headings(self):
        self.build(
            {"CHANGELOG.md": VERSION["CHANGELOG.md"] + "\n[0.2.0]: https://github.com/o/r/compare/v0.1.0...v0.2.0\n"}
        )
        self.assertEqual(self.klass(), "version-only")

    def test_a_removed_line_that_looks_like_a_patch_header_is_code(self):
        # A diff shows its removal as "---..."; the files are compared instead.
        base = CHANGELOG.replace("### Fixed\n", "### Fixed\n-- rule --\n")
        self.build(
            {"CHANGELOG.md": base.replace("-- rule --\n", "").replace("## [Unreleased]", "## [0.2.0] - 2026-12-13")},
            base_files={"main.go": "package main\n", "CHANGELOG.md": base},
        )
        self.assertEqual(self.klass(), "code")

    def test_a_unicode_line_separator_does_not_split_a_line(self):
        # Split at U+2028 it would read as a heading and a blank line.
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [0.2.0] - 2026-12-13\u2028")})
        self.assertEqual(self.klass(), "code")

    def test_a_line_of_other_white_space_is_code(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]\n", "## [0.2.0] - 2026-12-13\n\u00a0\n")})
        self.assertEqual(self.klass(), "code")

    def test_blank_lines_alone_are_code(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]\n", "## [Unreleased]\n\n\n")})
        self.assertEqual(self.klass(), "code")

    def test_a_link_reference_alone_is_code(self):
        self.build({"CHANGELOG.md": CHANGELOG + "\n[0.1.0]: https://github.com/o/r/releases/v0.1.0\n"})
        self.assertEqual(self.klass(), "code")

    def test_a_submodule_marked_ignore_still_counts(self):
        modules = '[submodule "sub"]\n\tpath = sub\n\turl = ./sub\n\tignore = all\n'
        self.build(
            {"sub": ("gitlink", "1" * 40), **VERSION},
            base_files={"main.go": "package main\n", ".gitmodules": modules, "sub": ("gitlink", "2" * 40)},
        )
        self.assertEqual(self.klass(), "code")

    def test_changelog_entry_text_is_code(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("- A thing.", "- A thing, reworded.")})
        self.assertEqual(self.klass(), "code")

    def test_a_heading_that_is_not_a_version(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [Unreleased]\n\n## Notes")})
        self.assertEqual(self.klass(), "code")

    def test_changelog_and_code(self):
        self.build({"CHANGELOG.md": VERSION["CHANGELOG.md"], **CODE})
        self.assertEqual(self.klass(), "code")

    def test_changelog_made_a_symlink(self):
        self.build({"CHANGELOG.md": ("symlink", "go.mod")})
        self.assertEqual(self.klass(), "code")

    def test_changelog_made_a_symlink_to_a_version_heading(self):
        # A link's blob is its target's path: here a line that reads as a
        # version heading, so only the mode tells it from one.
        self.build(
            {"CHANGELOG.md": ("symlink", "## [0.2.0]")},
            base_files={"main.go": "package main\n", "CHANGELOG.md": "## [Unreleased]"},
        )
        self.assertEqual(self.klass(), "code")

    def test_changelog_made_executable_is_code(self):
        self.build({"CHANGELOG.md": ("exec", VERSION["CHANGELOG.md"])})
        self.assertEqual(self.klass(), "code")

    def test_changelog_not_utf8(self):
        self.build({"CHANGELOG.md": CHANGELOG.encode() + b"\n## [0.2.0] \xff\n"})
        self.assertEqual(self.klass(), "code")

    def test_markdown_is_code(self):
        # Prose is not a class: a glob or a `COPY . .` can read any file.
        self.build({"README.md": "# x\n", "docs/a.md": "x\n"})
        self.assertEqual(self.klass(), "code")

    def test_workflow_change_is_code(self):
        self.build({".github/workflows/ci.yml": "on: push\n"})
        self.assertEqual(self.klass(), "code")

    def test_nothing_changed(self):
        self.build({})
        self.assertEqual(self.klass(), "unchanged")


class Decisions(Case):
    def test_not_a_pull_request_runs_everything(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh, GITHUB_EVENT_NAME="push")[0], {"build": "run", "lint": "run"})

    def test_a_rerun_attempt_runs_everything(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh, GITHUB_RUN_ATTEMPT="2")[0]["build"], "run")

    def test_a_merge_commit_of_another_head_runs_everything(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add("c" * 40, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh, PR_HEAD_SHA="c" * 40)[0]["build"], "run")

    def test_edited_title_skips_what_passed_on_this_tree(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Lint", "failure", ("lint", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0], {"build": "skip", "lint": "run"})

    def test_a_later_failure_on_this_tree_is_not_hidden(self):
        # The stop condition: a skip must never replace a failed result.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_later_failure_before_its_record_is_not_hidden(self):
        # A checkout or setup failure ends the job before the record step.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", "failure")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_an_earlier_run_that_failed_last_is_not_hidden(self):
        # Created first, completed after the later run's pass.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(
            self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        gh.add(
            self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), completed_at="2026-12-13T10:30:00Z"
        )
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_failure_completed_in_the_same_second_is_not_hidden(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(
            self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        gh.add(
            self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_runs_tied_on_completion_that_all_passed_skip(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(
            self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        gh.add(
            self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        self.assertEqual(self.decide(gh)[0]["build"], "skip")

    def test_a_finished_run_without_a_completion_time_runs(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.runs[self.head][0]["completed_at"] = None
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_another_runs_unfinished_change_scope_runs_everything(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Change Scope", None, status="in_progress", run_id="4001")
        self.assertEqual(self.decide(gh)[0], {"build": "run", "lint": "run"})

    def test_the_times_order_past_an_hour_of_runs(self):
        # The fake's clock: a run completed later sorts later, however many.
        self.build(CODE)
        gh = FakeGitHub()
        for _ in range(110):  # on another commit: the clock is shared
            gh.add(self.m_head, "ci / Lint", "success")
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG))
        gh.runs[self.head][-1]["id"] = 1  # created first, completed last
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_failure_created_last_runs_though_an_older_pass_finished_later(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(
            self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        gh.add(
            self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), completed_at="2026-12-13T12:00:00Z"
        )
        gh.runs[self.head][0]["id"], gh.runs[self.head][1]["id"] = (
            gh.runs[self.head][1]["id"],
            gh.runs[self.head][0]["id"],
        )
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_tied_pass_of_another_tree_runs(self):
        # Every run tied for the latest completion needs the record, not only the newest.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(
            self.head, "ci / Build & Test", "success", ("build", "0" * 40, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        gh.add(
            self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), completed_at="2026-12-13T11:00:00Z"
        )
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_two_identical_records_record_nothing(self):
        self.build(CODE)
        gh = FakeGitHub()
        cid = gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.notes[cid].append(dict(gh.notes[cid][-1]))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_annotations_short_of_their_count_record_nothing(self):
        self.build(CODE)
        gh = FakeGitHub()
        cid = gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        c = gh.runs[self.head][-1]
        c["fixed_count"] = True
        c["output"] = {"annotations_count": 2}
        with self.assertRaises(cs.Unknown):
            self.decide(gh)

    def test_check_runs_without_a_total_are_unknown(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.total[self.head] = None
        with self.assertRaises(cs.Unknown):
            self.decide(gh)

    def test_check_runs_short_of_their_total_are_unknown(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.total[self.head] = 5
        with self.assertRaises(cs.Unknown):
            self.decide(gh)

    def test_two_caller_jobs_with_one_name_in_a_run_are_unknown(self):
        self.build(CODE)
        gh = FakeGitHub()
        mine = gh.add(self.head, "ci / Change Scope", "success", run_id=RUN_ID)
        gh.add(self.head, "ci / Change Scope", "success", run_id=RUN_ID)
        with self.assertRaises(cs.Unknown):
            cs.caller_prefix(gh, self.head, RUN_ID, str(mine))

    def test_each_commit_is_listed_once_per_decision(self):
        # The guards and the evidence read one listing, so a Change Scope
        # visible to one is visible to the other.
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "skip")
        self.assertEqual(gh.listings, {self.head: 1, self.m_head: 1})

    def test_a_cancelled_latest_run_is_run_again(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", "cancelled", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_an_earlier_skip_is_not_a_run(self):
        # A skipped check run (an earlier Change Scope's) is not evidence.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", "skipped")
        self.assertEqual(self.decide(gh)[0]["build"], "skip")

    def test_a_pass_on_another_tree_does_not_count(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_pass_with_another_configuration_does_not_count(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, OTHER_CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_record_of_another_job_does_not_count(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("lint", self.tree, CONFIG))
        gh.add(self.head, "ci / Lint", "success", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0], {"build": "run", "lint": "run"})

    def test_a_success_without_a_record_does_not_count(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_check_run_of_another_app_does_not_count(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), app="someone-else")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_an_unfinished_run_of_the_job_runs_it(self):
        # Its failure could land after this run's skipped check run.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", None, status="in_progress")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_this_runs_own_check_runs_are_ignored(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test", None, status="queued", run_id=RUN_ID)
        self.assertEqual(self.decide(gh)[0]["build"], "skip")

    def test_check_runs_past_one_page_are_unknown(self):
        # Pages of a live listing can shift between reads and drop a failure.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.filler(self.head, 97)  # 99 rows with this job's own Change Scope
        self.assertEqual(self.decide(gh)[0]["build"], "skip")
        gh.filler(self.head, 1)  # 100: there may be a second page
        with self.assertRaises(cs.Unknown):
            self.decide(gh)

    def test_a_record_on_a_later_page_of_annotations_is_read(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG), extra_notes=120)
        self.assertEqual(self.decide(gh)[0]["build"], "skip")

    def test_version_only_skips_what_passed_on_the_base(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        gh.add(self.m_head, "ci / Lint", "success", ("lint", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh), ({"build": "skip", "lint": "skip"}, "version-only"))

    def test_an_unfinished_run_on_the_base_pull_request_runs_it(self):
        self.build(VERSION)
        gh = FakeGitHub()
        # Queued before the pass finished: an older id, no completion time.
        gh.add(self.m_head, "ci / Build & Test", None, status="queued")
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def release_head_runs(self, head_note):
        # The release tree's own runs, if any, decide: a pass under another
        # configuration or a run with two records does not open the fallback.
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        if head_note == "other config":
            gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, "b" * 64))
        elif head_note == "two records":
            cid = gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
            gh.notes[cid].append(dict(gh.notes[cid][-1]))
        elif head_note == "pending":
            gh.add(self.head, "ci / Build & Test", None, status="in_progress")
        elif head_note == "skipped":
            gh.add(self.head, "ci / Build & Test", "skipped")
            gh.add(self.head, "ci / Build & Test", "skipped")
        else:
            gh.add(self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG))
        return self.decide(gh)[0]["build"]

    def test_a_release_head_passed_under_another_config_does_not_use_the_base(self):
        self.assertEqual(self.release_head_runs("other config"), "run")

    def test_a_release_head_with_two_records_does_not_use_the_base(self):
        self.assertEqual(self.release_head_runs("two records"), "run")

    def test_a_release_head_with_an_unfinished_run_does_not_use_the_base(self):
        self.assertEqual(self.release_head_runs("pending"), "run")

    def test_a_release_head_with_only_skipped_runs_uses_the_base(self):
        # A skipped check run executed nothing: the head is still untested.
        self.assertEqual(self.release_head_runs("skipped"), "skip")

    def test_a_release_head_that_failed_does_not_use_the_base(self):
        self.assertEqual(self.release_head_runs("failure"), "run")

    def test_an_unchanged_tree_does_not_use_the_base(self):
        # Only a release PR borrows the base's pass.
        self.build({})
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh), ({"build": "run", "lint": "run"}, "unchanged"))

    def test_an_unfinished_change_scope_on_the_base_pull_request_runs_it(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "skip")
        gh.add(self.m_head, "ci / Change Scope", None, status="in_progress", run_id="4002")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_second_unfinished_change_scope_of_this_run_counts(self):
        # Only this job's own check run is left out, not the whole run.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        mine = gh.add(self.head, "ci / Change Scope", None, status="in_progress", run_id=RUN_ID)
        gh.add(self.head, "ci / Change Scope", None, status="queued", run_id=RUN_ID)
        with self.assertRaises(cs.Unknown):  # main answers run for every job
            self.decide(gh, SCOPE_CHECK_RUN_ID=str(mine))

    def test_a_run_with_two_records_records_nothing(self):
        self.build(CODE)
        gh = FakeGitHub()
        cid = gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        # Before and after the true record: neither one may win.
        other = {"title": cs.RECORD_TITLE, "message": f"build tree={'0' * 40} config={CONFIG}"}
        gh.notes[cid].insert(0, other)
        self.assertEqual(self.decide(gh)[0]["build"], "run")
        gh.notes[cid] = gh.notes[cid][1:] + [other]
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_no_check_run_id_runs_everything(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        for missing in ("", "ci / Change Scope"):
            with self.assertRaises(cs.Unknown):
                cs.caller_prefix(gh, self.head, RUN_ID, missing)

    def test_version_only_with_a_second_commit_does_not_use_the_base(self):
        # An empty commit after a failure on this tree must not launder it.
        self.build(VERSION, extra_commits=1)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_version_only_runs_when_the_base_was_not_tested(self):
        # The merged pull request passed on another tree: it was behind main.
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", "c" * 40, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_version_only_runs_when_the_base_failed_last(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        gh.add(self.m_head, "ci / Build & Test", "failure")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_failure_on_this_head_outweighs_a_pass_on_the_base(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "failure")
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_code_never_uses_the_base(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh), ({"build": "run", "lint": "run"}, "code"))

    def test_a_base_that_names_no_pull_request(self):
        self.build(VERSION, base_subject="chore: pushed straight to main")
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_base_whose_pull_request_head_is_gone(self):
        self.build(VERSION, merged_pr_head=False)
        self.assertEqual(self.decide(FakeGitHub())[0]["build"], "run")

    def test_not_a_test_merge_commit(self):
        self.build(VERSION)
        sh("git", "checkout", "-q", "--detach", self.head, cwd=self.repo.work)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.repo.tree(self.head), CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_only_the_same_caller_jobs_runs_count(self):
        # Another caller job of the same workflow, same configuration: its
        # later pass does not hide this caller's failure.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "failure", ("build", self.tree, CONFIG))
        gh.add(self.head, "nightly / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "ci / Build & Test (race)", "success", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "skip")

    def test_a_workflow_run_directly_has_no_prefix(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "Change Scope", None, status="in_progress", run_id=RUN_ID)
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "run")
        gh.add(self.head, "Build & Test", "success", ("build", self.tree, CONFIG))
        self.assertEqual(self.decide(gh)[0]["build"], "skip")

    def test_two_callers_in_one_run_are_told_apart_by_check_run_id(self):
        # The rig: ci (python-ci) and Image (image-check) in one run.
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        gh.add(self.head, "Image / Build & Test", "failure", ("build", self.tree, CONFIG))
        ci = gh.add(self.head, "ci / Change Scope", None, status="in_progress", run_id=RUN_ID)
        image = gh.add(self.head, "Image / Change Scope", None, status="in_progress", run_id=RUN_ID)
        self.assertEqual(self.decide(gh, SCOPE_CHECK_RUN_ID=str(ci))[0]["build"], "skip")
        self.assertEqual(self.decide(gh, SCOPE_CHECK_RUN_ID=str(image))[0]["build"], "run")
        with self.assertRaises(cs.Unknown):
            cs.caller_prefix(gh, self.head, RUN_ID, "")
        for wrong in ("1", str(gh.add(self.head, "ci / Lint", "success", run_id=RUN_ID))):
            with self.assertRaises(cs.Unknown):
                cs.caller_prefix(gh, self.head, RUN_ID, wrong)

    def test_an_unknown_caller_raises(self):
        # Two callers of the reusable in one run, or none visible: Unknown, so main runs everything.
        self.build(CODE)
        for names in ([], ["ci / Change Scope", "image / Change Scope"]):
            gh = FakeGitHub()
            for n in names:
                gh.add(self.head, n, None, status="in_progress", run_id=RUN_ID)
            gh.add(self.head, "other / Change Scope", "success", run_id="4000")
            with self.assertRaises(cs.Unknown):
                cs.caller_prefix(gh, self.head, RUN_ID)


class Main(Case):
    """The script as the workflow runs it: it never fails, and anything it
    cannot establish answers "run"."""

    ENV = {"SCOPE_INPUTS": '{"race": true}', "SCOPE_RUNNER": "chalupa-fw", "SCOPE_HAS_TOKEN": "true"}

    def run_main(self, extra_env, rules_paths=("wf.yml",), summary=None):
        rules = Path(self.tmp.name) / "rules"
        rules.mkdir(exist_ok=True)
        (rules / "wf.yml").write_text("x\n")
        out = Path(self.tmp.name) / "github_output"
        out.write_text("")
        env = {
            "GITHUB_EVENT_NAME": "pull_request",
            "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_RUN_ID": RUN_ID,
            "GITHUB_REPOSITORY": "o/r",
            "GH_TOKEN": "x",
            "PR_HEAD_SHA": self.head,
            "GITHUB_OUTPUT": str(out),
            "GITHUB_API_URL": "file:///nonexistent-api",
            **self.ENV,
        }
        if summary:
            env["GITHUB_STEP_SUMMARY"] = summary
        env.update(extra_env)
        env = {k: v for k, v in env.items() if v is not None}
        args = (
            ["--rules-dir", str(rules)]
            + sum((["--rules-path", p] for p in rules_paths), [])
            + ["--job", "build=Build & Test", "--job", "lint=Lint"]
        )
        old = os.environ.copy()
        os.environ.clear()
        os.environ.update(env)
        os.environ["PATH"] = old.get("PATH", "")
        buf = io.StringIO()
        try:
            with contextlib.redirect_stdout(buf):
                rc = cs.main(args)
        finally:
            os.environ.clear()
            os.environ.update(old)
        lines = dict(l.split("=", 1) for l in out.read_text().splitlines())
        return rc, lines, buf.getvalue()

    def test_an_api_it_cannot_read_runs_everything(self):
        self.build(VERSION)
        rc, out, log = self.run_main({})
        self.assertEqual(rc, 0)
        self.assertEqual((out["build"], out["lint"]), ("run", "run"))
        self.assertIn("::notice title=Change Scope::Running every job", log)

    def test_missing_rules_run_everything(self):
        self.build(VERSION)
        rc, out, _ = self.run_main({}, rules_paths=("absent",))
        self.assertEqual((rc, out["build"], out["config"]), (0, "run", ""))

    def test_missing_configuration_runs_everything(self):
        self.build(VERSION)
        rc, out, log = self.run_main({"SCOPE_INPUTS": None})
        self.assertEqual((rc, out["build"], out["config"]), (0, "run", ""))
        self.assertIn("SCOPE_INPUTS is not set", log)

    def test_a_pass_on_this_tree_is_written_as_skip(self):
        # The whole path: main() reads GitHub, decides and writes the answer.
        self.build(CODE)
        _, first, _ = self.run_main({})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, first["config"]))
        mine = gh.add(self.head, "ci / Change Scope", None, status="in_progress", run_id=RUN_ID)
        real = cs.GitHub
        cs.GitHub = lambda *a, **k: gh
        try:
            rc, out, log = self.run_main({"SCOPE_CHECK_RUN_ID": str(mine)})
        finally:
            cs.GitHub = real
        self.assertEqual(
            (rc, out["class"], out["build"], out["lint"], out["config"]),
            (0, "code", "skip", "run", first["config"]),
            log,
        )

    def test_no_pull_request_head_runs_everything(self):
        self.build(CODE)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, CONFIG))
        for bad in ("", "not-a-sha", self.head.upper()):
            self.assertEqual(self.decide(gh, PR_HEAD_SHA=bad)[0], {"build": "run", "lint": "run"})

    def test_an_unwritable_summary_still_answers(self):
        self.build(VERSION)
        rc, out, log = self.run_main({}, summary=str(Path(self.tmp.name) / "no-such-dir" / "summary"))
        self.assertEqual((rc, out["build"]), (0, "run"))

    def test_config_follows_files_and_configuration(self):
        d = Path(self.tmp.name) / "r"
        (d / "lint").mkdir(parents=True)
        (d / "wf.yml").write_text("a\n")
        (d / "lint" / "x.yml").write_text("b\n")
        one = cs.config_id(d, ["wf.yml", "lint"], self.ENV)
        self.assertEqual(one, cs.config_id(d, ["lint", "wf.yml"], self.ENV))
        self.assertRegex(one, r"^[0-9a-f]{64}$")
        for key, value in (
            ("SCOPE_INPUTS", '{"race": false}'),
            ("SCOPE_RUNNER", "ubuntu-latest"),
            ("SCOPE_HAS_TOKEN", "false"),
        ):
            self.assertNotEqual(one, cs.config_id(d, ["wf.yml", "lint"], {**self.ENV, key: value}), key)
        (d / "lint" / "x.yml").chmod(0o755)
        self.assertNotEqual(one, cs.config_id(d, ["wf.yml", "lint"], self.ENV), "executable bit")
        (d / "lint" / "x.yml").chmod(0o644)
        (d / "lint" / "x.yml").write_text("c\n")
        self.assertNotEqual(one, cs.config_id(d, ["wf.yml", "lint"], self.ENV))

    def test_a_symbolic_link_in_the_rules_is_unknown(self):
        # Where it points depends on where the job puts the rules.
        d = Path(self.tmp.name) / "s"
        (d / "lint").mkdir(parents=True)
        (d / "lint" / "b.yml").write_text("a\n")
        (d / "lint" / "c.yml").symlink_to("b.yml")
        with self.assertRaises(cs.Unknown):
            cs.config_id(d, ["lint"], self.ENV)
        (d / "lint" / "c.yml").unlink()
        (d / "lint" / "d").symlink_to(".")
        with self.assertRaises(cs.Unknown):
            cs.config_id(d, ["lint"], self.ENV)
        (d / "lint" / "d").unlink()
        self.assertTrue(cs.config_id(d, ["lint"], self.ENV))
        # A link above a rules path is not read through either.
        (d / "real" / "workflows").mkdir(parents=True)
        (d / "real" / "workflows" / "wf.yml").write_text("x\n")
        (d / ".github").symlink_to("real")
        with self.assertRaises(cs.Unknown):
            cs.config_id(d, [".github/workflows/wf.yml"], self.ENV)

    def test_a_check_run_without_a_name_is_not_ours(self):
        self.build(CODE)
        gh = FakeGitHub()
        mine = gh.add(self.head, "ci / Change Scope", None, status="in_progress", run_id=RUN_ID)
        gh.runs[self.head].insert(0, {**gh.runs[self.head][0], "id": 1, "name": None})
        self.assertEqual(cs.caller_prefix(gh, self.head, RUN_ID, str(mine)), "ci / ")

    def test_config_has_no_ambiguous_boundaries(self):
        # One file holding what two files would serialise to, without lengths.
        one, two = Path(self.tmp.name) / "one", Path(self.tmp.name) / "two"
        one.mkdir()
        two.mkdir()
        # Without lengths, a and b would serialise as "file\0a\0-\0x\0file\0b\0-\0y\0".
        (one / "a").write_bytes(b"x\0file\0b\0-\0y")
        (two / "a").write_bytes(b"x")
        (two / "b").write_bytes(b"y")
        self.assertNotEqual(cs.config_id(one, ["a"], self.ENV), cs.config_id(two, ["a", "b"], self.ENV))


if __name__ == "__main__":
    unittest.main(verbosity=1)
