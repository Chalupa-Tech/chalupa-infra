#!/usr/bin/env python3
"""Tests of scripts/ci/change_scope.py: what each kind of diff is classed as,
and when a heavy job is skipped. Run by ci-change-scope-test.sh.

Each case builds a repository the way a pull_request run checks it out: a
test merge commit (HEAD) whose first parent is the base and whose second is
the pull request's head, and an `origin` holding refs/pull/<n>/head. GitHub is
a fake holding check runs and their annotations.
"""
import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "ci"))
import change_scope as cs  # noqa: E402

RULES = "a" * 64
OTHER_RULES = "b" * 64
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
            if isinstance(data, tuple) and data[0] == "symlink":
                if p.exists() or p.is_symlink():
                    p.unlink()
                p.symlink_to(data[1])
            else:
                p.write_text(data)
            sh("git", "add", path, cwd=self.work)

    def commit(self, msg):
        sh("git", "commit", "-q", "--allow-empty", "-m", msg, cwd=self.work)
        return sh("git", "rev-parse", "HEAD", cwd=self.work)

    def setup(self, base_files, pr_files, base_subject="feat: the base (#7)", merged_pr_head=True):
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
        sh("git", "checkout", "-q", "--detach", base, cwd=self.work)
        sh("git", "merge", "-q", "--no-ff", "-m", "Merge pr into main", head, cwd=self.work)
        return base, head, m_head if merged_pr_head else None

    def tree(self, rev):
        return sh("git", "rev-parse", f"{rev}^{{tree}}", cwd=self.work)


class FakeGitHub:
    def __init__(self):
        self.runs = {}  # sha -> [check run]
        self.notes = {}  # check run id -> [annotation]
        self.next_id = 100
        self.fail = None

    def add(self, sha, name, conclusion, record=None, status="completed", run_id="4000", app="github-actions"):
        """A check run; `record` = (job, tree, rules) adds the record annotation."""
        self.next_id += 1
        cid = self.next_id
        notes = []
        if record:
            job, tree, rules = record
            notes.append({"title": cs.RECORD_TITLE, "message": f"{job} tree={tree} rules={rules}"})
        self.notes[cid] = notes
        self.runs.setdefault(sha, []).append({
            "id": cid, "name": name, "status": status,
            "conclusion": conclusion if status == "completed" else None,
            "app": {"slug": app},
            "details_url": f"https://github.com/o/r/actions/runs/{run_id}/job/{cid}",
            "output": {"annotations_count": len(notes)},
        })
        return cid

    def check_runs(self, sha):
        if self.fail:
            raise cs.Unknown(self.fail)
        return list(self.runs.get(sha, []))

    def annotations(self, cid):
        return list(self.notes.get(cid, []))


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
        e = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_RUN_ATTEMPT": "1",
             "GITHUB_RUN_ID": RUN_ID, "PR_HEAD_SHA": self.head}
        e.update(env)
        out, klass, _ = cs.decide(e, JOBS, RULES, gh)
        return {k: d for k, (d, _) in out.items()}, klass


class Classes(Case):
    def test_version_heading_inserted_under_unreleased(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]\n", "## [Unreleased]\n\n## [0.2.0] - 2026-12-13\n")})
        self.assertEqual(self.klass(), "version-only")

    def test_unreleased_renamed_to_the_version(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [0.2.0] - 2026-12-13")})
        self.assertEqual(self.klass(), "version-only")

    def test_link_references_for_the_headings(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [0.2.0] - 2026-12-13")
                    + "\n[0.2.0]: https://github.com/o/r/compare/v0.1.0...v0.2.0\n"})
        self.assertEqual(self.klass(), "version-only")

    def test_changelog_entry_text_is_prose_not_version(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("- A thing.", "- A thing, reworded.")})
        self.assertEqual(self.klass(), "prose")

    def test_a_heading_that_is_not_a_version(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [Unreleased]\n\n## Notes")})
        self.assertEqual(self.klass(), "prose")

    def test_changelog_and_code(self):
        self.build({"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [0.2.0] - 2026-12-13"),
                    "main.go": "package main\n// x\n"})
        self.assertEqual(self.klass(), "code")

    def test_changelog_made_a_symlink(self):
        self.build({"CHANGELOG.md": ("symlink", "go.mod")})
        self.assertEqual(self.klass(), "code")

    def test_changelog_made_a_symlink_whose_target_reads_the_same(self):
        # A link's blob is its target's path: here the same text as the file
        # it replaces, so only the mode tells them apart.
        self.build({"CHANGELOG.md": ("symlink", "docs/CHANGELOG.md")},
                   base_files={"main.go": "package main\n", "CHANGELOG.md": "docs/CHANGELOG.md"})
        self.assertNotEqual(self.klass(), "version-only")

    def test_changelog_not_utf8(self):
        self.build({"CHANGELOG.md": None})
        (self.repo.work / "CHANGELOG.md").write_bytes(b"\xff\xfe")
        sh("git", "add", "CHANGELOG.md", cwd=self.repo.work)
        sh("git", "commit", "-q", "--amend", "--no-edit", cwd=self.repo.work)
        # Rebuild the merge on the amended head.
        head = sh("git", "rev-parse", "HEAD", cwd=self.repo.work)
        sh("git", "checkout", "-q", "--detach", self.base, cwd=self.repo.work)
        sh("git", "merge", "-q", "--no-ff", "-m", "m", head, cwd=self.repo.work)
        self.assertNotEqual(self.klass(), "version-only")

    def test_root_and_docs_markdown_is_prose(self):
        self.build({"README.md": "# x\n", "CLAUDE.md": "x\n", "docs/guide/a.md": "x\n"})
        self.assertEqual(self.klass(), "prose")

    def test_deleted_markdown_is_prose(self):
        self.build({"README.md": None}, base_files={"main.go": "package main\n", "README.md": "x\n"})
        self.assertEqual(self.klass(), "prose")

    def test_markdown_elsewhere_is_code(self):
        # The rig reads criteria/**/*.md; a .md inside a package may be data.
        self.build({"criteria/monthly/a.md": "x\n"})
        self.assertEqual(self.klass(), "code")

    def test_markdown_under_testdata_is_code(self):
        self.build({"docs/testdata/a.md": "x\n"})
        self.assertEqual(self.klass(), "code")

    def test_markdown_a_go_embed_can_read_is_code(self):
        self.build({"README.md": "y\n"}, base_files={"main.go": "package main\n\nimport _ \"embed\"\n\n//go:embed README.md\nvar s string\n"})
        self.assertEqual(self.klass(), "code")

    def test_docs_markdown_under_an_embedding_package_is_code(self):
        self.build({"docs/a.md": "y\n"}, base_files={"docs/docs.go": "package docs\n\n//go:embed *.md\nvar fs embed.FS\n"})
        self.assertEqual(self.klass(), "code")

    def test_an_embed_in_a_parent_directory_reaches_below(self):
        self.build({"docs/guide/a.md": "y\n"}, base_files={"docs/docs.go": "package docs\n\n//go:embed guide\nvar fs embed.FS\n"})
        self.assertEqual(self.klass(), "code")

    def test_a_root_embed_reaches_docs(self):
        self.build({"docs/a.md": "y\n"}, base_files={"main.go": "package main\n\n//go:embed docs\nvar fs embed.FS\n"})
        self.assertEqual(self.klass(), "code")

    def test_an_embed_elsewhere_does_not_reach_docs(self):
        self.build({"docs/a.md": "y\n"}, base_files={"internal/x/x.go": "package x\n\n//go:embed data.csv\nvar s string\n"})
        self.assertEqual(self.klass(), "prose")

    def test_markdown_named_by_code_is_code(self):
        self.build({"README.md": "y\n"}, base_files={"setup.py": "open('README.md').read()\n"})
        self.assertEqual(self.klass(), "code")

    def test_markdown_named_only_by_markdown_is_prose(self):
        self.build({"docs/a.md": "y\n"}, base_files={"README.md": "see docs/a.md\n"})
        self.assertEqual(self.klass(), "prose")

    def test_workflow_change_is_code(self):
        self.build({".github/workflows/ci.yml": "on: push\n"})
        self.assertEqual(self.klass(), "code")

    def test_template_markdown_under_github_is_code(self):
        self.build({".github/pull_request_template.md": "x\n"})
        self.assertEqual(self.klass(), "code")

    def test_nothing_changed(self):
        self.build({})
        self.assertEqual(self.klass(), "unchanged")


VERSION = {"CHANGELOG.md": CHANGELOG.replace("## [Unreleased]", "## [0.2.0] - 2026-12-13")}


class Decisions(Case):
    def test_not_a_pull_request_runs_everything(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        self.assertEqual(self.decide(gh, GITHUB_EVENT_NAME="push")[0], {"build": "run", "lint": "run"})

    def test_a_rerun_attempt_runs_everything(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, RULES))
        self.assertEqual(self.decide(gh, GITHUB_RUN_ATTEMPT="2")[0]["build"], "run")

    def test_edited_title_skips_what_passed_on_this_tree(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, RULES))
        gh.add(self.head, "ci / Lint", "failure", ("lint", self.tree, RULES))
        self.assertEqual(self.decide(gh)[0], {"build": "skip", "lint": "run"})

    def test_a_later_failure_on_this_tree_is_not_hidden(self):
        # The stop condition: a skip must never replace a failed result.
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, RULES))
        gh.add(self.head, "ci / Build & Test", "failure", ("build", self.tree, RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_cancelled_latest_run_is_run_again(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, RULES))
        gh.add(self.head, "ci / Build & Test", "cancelled", ("build", self.tree, RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_pass_on_another_tree_does_not_count(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_pass_under_other_rules_does_not_count(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, OTHER_RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_record_of_another_job_does_not_count(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("lint", self.tree, RULES))
        gh.add(self.head, "ci / Lint", "success", ("build", self.tree, RULES))
        self.assertEqual(self.decide(gh)[0], {"build": "run", "lint": "run"})

    def test_a_success_without_a_record_does_not_count(self):
        # A run that skipped the job (or a step) recorded nothing.
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_check_run_of_another_app_does_not_count(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, RULES), app="someone-else")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_an_unfinished_run_of_the_job_runs_it(self):
        # Its failure could land after this run's skipped check run.
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, RULES))
        gh.add(self.head, "ci / Build & Test", None, status="in_progress")
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_this_runs_own_check_runs_are_ignored(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.tree, RULES))
        gh.add(self.head, "ci / Build & Test", None, status="queued", run_id=RUN_ID)
        self.assertEqual(self.decide(gh)[0]["build"], "skip")

    def test_version_only_skips_what_passed_on_the_base(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        gh.add(self.m_head, "ci / Lint", "success", ("lint", self.base_tree, RULES))
        self.assertEqual(self.decide(gh), ({"build": "skip", "lint": "skip"}, "version-only"))

    def test_version_only_runs_when_the_base_was_not_tested(self):
        # The merged pull request passed on another tree: it was behind main.
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", "c" * 40, RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_version_only_runs_when_the_base_failed_last(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        gh.add(self.m_head, "ci / Build & Test", "failure", ("build", self.base_tree, RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_failure_on_this_tree_outweighs_a_pass_on_the_base(self):
        self.build(VERSION)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "failure", ("build", self.tree, RULES))
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_prose_skips_what_passed_on_the_base(self):
        self.build({"README.md": "# x\n"})
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        self.assertEqual(self.decide(gh), ({"build": "skip", "lint": "run"}, "prose"))

    def test_code_never_uses_the_base(self):
        self.build({"main.go": "package main\n// x\n"})
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        self.assertEqual(self.decide(gh), ({"build": "run", "lint": "run"}, "code"))

    def test_a_base_that_names_no_pull_request(self):
        self.build(VERSION, base_subject="chore: pushed straight to main")
        gh = FakeGitHub()
        gh.add(self.m_head, "ci / Build & Test", "success", ("build", self.base_tree, RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_a_base_whose_pull_request_head_is_gone(self):
        self.build(VERSION, merged_pr_head=False)
        gh = FakeGitHub()
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_not_a_test_merge_commit(self):
        self.build(VERSION)
        sh("git", "checkout", "-q", "--detach", self.head, cwd=self.repo.work)
        gh = FakeGitHub()
        gh.add(self.head, "ci / Build & Test", "success", ("build", self.repo.tree(self.head), RULES))
        self.assertEqual(self.decide(gh)[0]["build"], "run")

    def test_check_run_names_with_or_without_the_caller_prefix(self):
        c = {"name": "Build & Test"}
        self.assertTrue(cs.is_job(c, "Build & Test"))
        self.assertTrue(cs.is_job({"name": "ci / Build & Test"}, "Build & Test"))
        self.assertFalse(cs.is_job({"name": "ci / Build & Test (race)"}, "Build & Test"))


class Main(Case):
    """The script as the workflow runs it: it never fails, and anything it
    cannot establish answers "run"."""

    def run_main(self, extra_env, rules_paths=("wf.yml",)):
        rules = Path(self.tmp.name) / "rules"
        rules.mkdir(exist_ok=True)
        (rules / "wf.yml").write_text("x\n")
        out = Path(self.tmp.name) / "github_output"
        env = {"GITHUB_EVENT_NAME": "pull_request", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_RUN_ID": RUN_ID,
               "GITHUB_REPOSITORY": "o/r", "GH_TOKEN": "x", "PR_HEAD_SHA": self.head,
               "GITHUB_OUTPUT": str(out)}
        env.update(extra_env)
        args = ["--rules-dir", str(rules)] + sum((["--rules-path", p] for p in rules_paths), []) \
            + ["--job", "build=Build & Test", "--job", "lint=Lint"]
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
        rc, out, log = self.run_main({"GITHUB_API_URL": "file:///nonexistent-api"})
        self.assertEqual(rc, 0)
        self.assertEqual((out["build"], out["lint"]), ("run", "run"))
        self.assertIn("::notice title=Change Scope::Running every job", log)

    def test_missing_rules_run_everything(self):
        self.build(VERSION)
        rc, out, _ = self.run_main({"GITHUB_API_URL": "file:///nonexistent-api"}, rules_paths=("absent",))
        self.assertEqual((rc, out["build"], out["rules"]), (0, "run", ""))

    def test_rules_id_follows_the_files(self):
        d = Path(self.tmp.name) / "r"
        (d / "lint").mkdir(parents=True)
        (d / "wf.yml").write_text("a\n")
        (d / "lint" / "x.yml").write_text("b\n")
        one = cs.rules_id(d, ["wf.yml", "lint"])
        self.assertEqual(one, cs.rules_id(d, ["lint", "wf.yml"]))
        (d / "lint" / "x.yml").write_text("c\n")
        self.assertNotEqual(one, cs.rules_id(d, ["wf.yml", "lint"]))
        self.assertRegex(one, r"^[0-9a-f]{64}$")


if __name__ == "__main__":
    unittest.main(verbosity=1)
