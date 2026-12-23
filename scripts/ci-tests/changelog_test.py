#!/usr/bin/env python3
"""Tests of scripts/ci/changelog.py: what Enforce Changelog accepts, and that
both shared CI workflows run it. What the release makes of the entries is
release-detect-version-test.sh; a promotion's class is change_scope_test.py."""
import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.dont_write_bytecode = True
import changelog as cl

BASE = "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-01\n\n- first\n"
ENTRY = "### Added\n\n- second\n"
OLD_FORM = BASE.replace("## [Unreleased]\n", "## [Unreleased]\n\n- second\n")
CUT = BASE.replace("## [Unreleased]\n", "## [Unreleased]\n\n## [0.2.0] - 2026-02-01\n\n- second\n")
CODE = {"app.py": "x = 2\n"}


class Case(unittest.TestCase):
    def setUp(self):
        self.addCleanup(os.chdir, os.getcwd())
        self.fresh()

    def fresh(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        os.chdir(tmp.name)
        self.git("init", "-q", "-b", "main")

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
                       check=True, capture_output=True)

    def commit(self, files):
        for path, data in files.items():
            if data is None:
                Path(path).unlink()
                continue
            Path(path).parent.mkdir(parents=True, exist_ok=True)
            Path(path).write_bytes(data.encode())
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "x")


class Check(Case):
    def run_check(self, change, base=None, files=True, gate=False, labels="[]", branch="session-1/a-change"):
        self.fresh()
        self.commit({"CHANGELOG.md": BASE, "app.py": "x = 1\n", **(base or {})})
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.commit(change)
        env = {"BASE_REF": "main", "CHANGELOG_FILES": str(files).lower(), "RELEASE_GATE": str(gate).lower(),
               "PR_LABELS": labels, "GITHUB_HEAD_REF": branch}
        os.environ.update(env)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = cl.main(["check"])
        self.assertEqual(out.getvalue().startswith("::error::"), rc == 1)
        return rc, out.getvalue()

    def passes(self, change, **kw):
        rc, out = self.run_check(change, **kw)
        self.assertEqual(rc, 0, out)

    def fails(self, why, change, **kw):
        rc, out = self.run_check(change, **kw)
        self.assertEqual(rc, 1, out)
        self.assertIn(why, out)

    # A repository that has not moved.
    def test_old_form_entry(self):
        self.passes({**CODE, "CHANGELOG.md": OLD_FORM}, files=False)

    def test_old_form_no_entry(self):
        self.fails("must be modified", CODE, files=False)

    def test_a_nested_changelog_does_not_count(self):
        self.fails("must be modified", {**CODE, "docs/CHANGELOG.md": "x\n"}, files=False)

    def test_a_file_where_the_release_may_not_read_it(self):
        self.fails("go under", {**CODE, "changes/a.md": ENTRY}, files=False)

    def test_a_file_beside_an_old_form_entry(self):
        self.fails("go under", {**CODE, "CHANGELOG.md": OLD_FORM, "changes/a.md": ENTRY}, files=False)

    def test_only_ci_files(self):
        for files in (True, False):
            with self.subTest(files=files):
                self.passes({".github/workflows/ci.yml": f"on: push # {files}\n"}, files=files)

    def test_changelog_deleted(self):
        self.fails("must be a regular file", {**CODE, "CHANGELOG.md": None}, files=False)

    # A repository that has.
    def test_file(self):
        self.passes({**CODE, "changes/a.md": ENTRY})

    def test_no_entry(self):
        self.fails("add changes/session-1-a-change.md", CODE)

    def test_an_entry_already_there_is_not_this_changes(self):
        self.fails("Every PR needs", CODE, base={"changes/other.md": ENTRY})

    def test_deleting_an_entry_is_not_an_entry(self):
        self.fails("Every PR needs", {**CODE, "changes/other.md": None}, base={"changes/other.md": ENTRY})

    def test_a_touched_changelog_is_not_an_entry(self):
        self.fails("Every PR needs", {**CODE, "CHANGELOG.md": BASE.replace("first", "First")})

    def test_old_form_after_the_move(self):
        self.fails("Move them to a file", {**CODE, "CHANGELOG.md": OLD_FORM})

    def test_both_forms_after_the_move(self):
        self.fails("Move them to a file", {**CODE, "CHANGELOG.md": OLD_FORM, "changes/a.md": ENTRY})

    def test_lines_left_from_before_the_move(self):
        self.passes({**CODE, "changes/a.md": ENTRY}, base={"CHANGELOG.md": OLD_FORM})

    def test_an_entry_reworded_or_withdrawn_alone(self):
        for text in (ENTRY + "- more\n", None):
            with self.subTest(text=text):
                self.passes({"changes/other.md": text}, base={"changes/other.md": ENTRY})

    def test_a_promotion(self):
        self.passes({"CHANGELOG.md": CUT, "changes/a.md": None}, base={"changes/a.md": ENTRY})

    def test_a_version_cut_by_hand(self):
        self.passes({**CODE, "CHANGELOG.md": CUT})

    def test_a_version_cut_over_a_waiting_entry(self):
        self.fails("changes/a.md", {**CODE, "CHANGELOG.md": CUT}, base={"changes/a.md": ENTRY})

    def test_a_file_that_is_no_entry(self):
        for why, name, text in (
            ("must start with a section", "a.md", "- second\n"),
            ("has a '##' heading", "a.md", ENTRY + "\n## [9.9.9]\n"),
            ("not an entry's name", "a b.md", ENTRY),
            ("not an entry's name", "a.MD", ENTRY),
            ("carriage returns", "a.md", ENTRY.replace("\n", "\r\n")),
            ("NUL byte", "a.md", ENTRY + "\0"),
            ("is empty", "a.md", "\n"),
        ):
            with self.subTest(why=why, name=name):
                self.fails(why, {**CODE, f"changes/{name}": text})

    def test_a_line_that_starts_with_a_number_sign(self):
        self.passes({**CODE, "changes/a.md": ENTRY + "  Follows\n#82.\n\n```bash\n# a comment\nls\n```\n"})

    def test_another_changes_entry_reworded_or_renamed(self):
        for change in ({"changes/other.md": ENTRY + "- more\n"}, {"changes/other.md": None, "changes/mine.md": ENTRY}):
            with self.subTest(change=change):
                self.fails("Every PR needs", {**CODE, **change}, base={"changes/other.md": ENTRY})

    def test_the_name_it_suggests_is_one_it_accepts(self):
        for branch in ("_wip", "feat/a b", "-.x."):
            with self.subTest(branch=branch):
                _, out = self.run_check(CODE, branch=branch)
                name = out.split("add changes/")[1].split(",")[0]
                self.passes({**CODE, f"changes/{name}": ENTRY})

    # The release gate, in both forms.
    def test_release_gate(self):
        for files, entry in ((True, {"changes/a.md": ENTRY}), (False, {"CHANGELOG.md": OLD_FORM})):
            with self.subTest(files=files):
                self.fails("release-deferred", {**CODE, **entry}, files=files, gate=True)
                self.passes({**CODE, **entry}, files=files, gate=True, labels='["release-deferred"]')
                self.passes({**CODE, "CHANGELOG.md": CUT}, files=files, gate=True)

    def test_a_test_merge_is_judged_against_its_own_base(self):
        # origin/main moved on; the entry merged since is not this change's.
        self.commit({"CHANGELOG.md": BASE, "app.py": "x = 1\n"})
        self.git("switch", "-qc", "pr")
        self.commit(CODE)
        self.git("switch", "-q", "main")
        self.commit({"changes/other.md": ENTRY})
        self.git("update-ref", "refs/remotes/origin/main", "HEAD~1")
        self.git("merge", "-q", "--no-ff", "-m", "m", "pr")
        with self.assertRaisesRegex(cl.Bad, "Every PR needs"):
            cl.check(cl.base_of("main"), True, False, [], "pr")


class Promote(Case):
    def promote(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = cl.main(["promote", "--version", "0.2.0", "--date", "2026-02-01"])
        return rc, out.getvalue()

    def test_a_heading_with_more_blanks_keeps_its_lines(self):
        for blanks in ("  ", "\t"):
            with self.subTest(blanks=blanks):
                self.fresh()
                self.commit({"CHANGELOG.md": OLD_FORM.replace("## [Unr", f"##{blanks}[Unr"), "changes/a.md": "### Fixed\n\n- a\n"})
                self.assertEqual(self.promote(), (0, ""))
                self.assertEqual(Path("CHANGELOG.md").read_text(),
                                 CUT.replace("- second\n", "- second\n\n### Fixed\n\n- a\n"))
                self.assertFalse(Path("changes").exists())

    def test_an_edit_not_committed_is_not_lost(self):
        for path in ("CHANGELOG.md", "changes/a.md", "changes/new.md"):
            with self.subTest(path=path):
                self.fresh()
                self.commit({"CHANGELOG.md": BASE, "changes/a.md": ENTRY})
                Path(path).write_text("mine\n")
                rc, out = self.promote()
                self.assertEqual(rc, 1)
                self.assertIn("not committed", out)
                self.assertEqual(Path(path).read_text(), "mine\n")


class Workflows(unittest.TestCase):
    def test_both_run_the_script_of_their_own_commit(self):
        jobs = []
        for name in ("go", "python"):
            wf = yaml.safe_load((ROOT / f".github/workflows/{name}-ci-reusable.yml").read_text())
            self.assertIs(wf[True]["workflow_call"]["inputs"]["changelog_files"]["default"], False)
            job = wf["jobs"]["check-changelog"]
            self.assertEqual(job["name"], "Enforce Changelog")
            self.assertEqual(job["steps"][0]["with"]["fetch-depth"], 0)
            jobs.append(job["steps"][1:])
        self.assertEqual(*jobs)
        tools, run = jobs[0]
        self.assertEqual(tools["with"]["ref"], "${{ job.workflow_sha }}")
        self.assertEqual(run["env"]["CHANGELOG_FILES"], "${{ inputs.changelog_files }}")
        self.assertEqual(run["env"]["RELEASE_GATE"], "${{ inputs.changelog_release_gate }}")
        self.assertEqual(run["run"], f"python3 -I {tools['with']['path']}/scripts/ci/changelog.py check")


if __name__ == "__main__":
    unittest.main()
