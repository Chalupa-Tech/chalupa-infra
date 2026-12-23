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
OTHER = "### Fixed\n\n- other\n"
OWN = "changes/a.md"  # the entry of the branch `a`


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
    def run_check(self, change, base=None, files=True, gate=False, labels="[]", branch="a", tag=None):
        self.fresh()
        self.commit({"CHANGELOG.md": BASE, "app.py": "x = 1\n", **(base or {})})
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        if tag:
            self.git("tag", tag)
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
        self.fails("go under", {**CODE, OWN: ENTRY}, files=False)

    def test_a_file_beside_an_old_form_entry(self):
        self.fails("go under", {**CODE, "CHANGELOG.md": OLD_FORM, OWN: ENTRY}, files=False)

    def test_a_folder_of_that_name_that_was_there(self):
        self.passes({**CODE, "CHANGELOG.md": OLD_FORM}, base={"changes/notes.txt": "x\n"}, files=False)

    def test_only_ci_files(self):
        for files in (True, False):
            with self.subTest(files=files):
                self.passes({".github/workflows/ci.yml": f"on: push # {files}\n"}, files=files)

    def test_changelog_deleted(self):
        self.fails("must be a regular file", {**CODE, "CHANGELOG.md": None}, files=False)

    # A repository that has.
    def test_file(self):
        self.passes({**CODE, OWN: ENTRY})

    def test_no_entry(self):
        self.fails("add changes/a.md,", CODE)

    def test_an_entry_already_there_is_not_this_changes(self):
        self.fails("Every PR needs", CODE, base={"changes/other.md": ENTRY})

    def test_withdrawing_an_entry_is_not_an_entry(self):
        self.fails("Every PR needs", {**CODE, "changes/other.md": None}, base={"changes/other.md": ENTRY},
                   labels='["changelog-entry-withdrawn"]')

    def test_a_touched_changelog_is_not_an_entry(self):
        self.fails("Every PR needs", {**CODE, "CHANGELOG.md": BASE.replace("first", "First")})

    def test_old_form_after_the_move(self):
        self.fails("Move them to a file", {**CODE, "CHANGELOG.md": OLD_FORM})

    def test_both_forms_after_the_move(self):
        self.fails("Move them to a file", {**CODE, "CHANGELOG.md": OLD_FORM, OWN: ENTRY})

    def test_lines_left_from_before_the_move(self):
        self.passes({**CODE, OWN: ENTRY}, base={"CHANGELOG.md": OLD_FORM})

    def test_an_entry_reworded_or_withdrawn_alone(self):
        self.passes({"changes/other.md": ENTRY}, base={"changes/other.md": OTHER})
        for change in ({}, CODE):
            with self.subTest(change=change):
                gone = {**change, OWN: ENTRY, "changes/other.md": None}
                self.fails("released without its note", gone, base={"changes/other.md": OTHER})
                self.passes(gone, base={"changes/other.md": OTHER}, labels='["changelog-entry-withdrawn"]')

    def test_an_entry_moved_under_its_version(self):
        # The recovery the failed release asks for, and the same without the text.
        moved = CUT.replace("- second\n", "- second\n\n" + OTHER)
        self.passes({"CHANGELOG.md": moved, "changes/other.md": None}, base={"CHANGELOG.md": CUT, "changes/other.md": OTHER})
        self.fails("released without its note", {"changes/other.md": None}, base={"CHANGELOG.md": CUT, "changes/other.md": OTHER})
        # Under the version before, or one already tagged, no release names it.
        older = CUT.replace("- first\n", "- first\n\n" + OTHER)
        self.fails("released without its note", {"CHANGELOG.md": older, "changes/other.md": None},
                   base={"CHANGELOG.md": CUT, "changes/other.md": OTHER})
        self.fails("released without its note", {"CHANGELOG.md": moved, "changes/other.md": None},
                   base={"CHANGELOG.md": CUT, "changes/other.md": OTHER}, tag="v0.2.0")

    def test_a_version_with_no_notes_is_not_a_release(self):
        empty = BASE.replace("## [0.1.0]", "## [0.2.0] - 2026-02-01\n\n### Added\n\n## [0.1.0]")
        self.fails("Every PR needs", {**CODE, "CHANGELOG.md": empty})

    def test_undoing_the_move(self):
        back = {".github/workflows/ci.yml": "on: push\n", "CHANGELOG.md": BASE + "\n", OWN: None}
        self.fails("released without its note", back, base={OWN: ENTRY}, files=False)
        self.passes(back, base={OWN: ENTRY}, files=False, labels='["changelog-entry-withdrawn"]')

    def test_another_entry_rewritten_beside_a_change_of_ones_own(self):
        self.fails("released without its note", {**CODE, OWN: ENTRY, "changes/other.md": ENTRY},
                   base={"changes/other.md": OTHER})

    def test_a_version_already_tagged_is_not_a_release(self):
        self.fails("Every PR needs", {**CODE, "CHANGELOG.md": CUT}, tag="v0.2.0")

    def test_the_same_text_as_another_entry(self):
        self.passes({**CODE, OWN: ENTRY}, base={"changes/other.md": ENTRY})

    def test_an_older_version_added_is_not_a_release(self):
        self.fails("Every PR needs", {**CODE, "CHANGELOG.md": BASE + "\n## [0.0.9] - 2025-01-01\n\n- x\n"})

    def test_a_promotion(self):
        text = cl.join(BASE, {"changes/other.md": OTHER, OWN: ENTRY}, "0.2.0", "2026-02-01")
        self.passes({"CHANGELOG.md": text, "changes/other.md": None, OWN: None}, base={"changes/other.md": OTHER, OWN: ENTRY},
                    branch="ci/promote-v0.2.0")

    def test_a_version_cut_by_hand(self):
        self.passes({**CODE, "CHANGELOG.md": CUT})

    def test_a_version_cut_over_a_waiting_entry(self):
        self.fails(OWN, {**CODE, "CHANGELOG.md": CUT}, base={OWN: ENTRY})

    def test_a_file_that_is_no_entry(self):
        for why, name, text in (
            ("must start with a section", "a.md", "- second\n"),
            ("has a '##' heading", "a.md", ENTRY + "\n## [9.9.9]\n"),
            ("not an entry's name", "a b.md", ENTRY),
            ("not an entry's name", "a.MD", ENTRY),
            ("carriage returns", "a.md", ENTRY.replace("\n", "\r\n")),
            ("NUL byte", "a.md", ENTRY + "\0"),
            ("is empty", "a.md", "\n"),
            ("headings alone", "a.md", "### Added\n\n#### More\n"),
        ):
            with self.subTest(why=why, name=name):
                self.fails(why, {**CODE, f"changes/{name}": text})

    def test_a_line_that_starts_with_a_number_sign(self):
        self.passes({**CODE, OWN: ENTRY + "  Follows\n#82.\n\n```bash\n# a comment\nls\n```\n"})

    def test_another_changes_entry_reworded_or_renamed(self):
        self.fails("Every PR needs", {**CODE, "changes/other.md": ENTRY + "- more\n"}, base={"changes/other.md": ENTRY})
        for text in (ENTRY, ENTRY + "- more\n"):
            with self.subTest(text=text):
                self.fails("released without its note", {**CODE, "changes/other.md": None, OWN: text},
                           base={"changes/other.md": ENTRY})

    def test_the_name_it_suggests_is_one_it_accepts(self):
        for branch in ("_wip", "feat/a b", "-.x."):
            with self.subTest(branch=branch):
                _, out = self.run_check(CODE, branch=branch)
                name = out.split("add changes/")[1].split(",")[0]
                self.passes({**CODE, f"changes/{name}": ENTRY}, branch=branch)

    # The release gate, in both forms.
    def test_release_gate(self):
        for files, entry in ((True, {OWN: ENTRY}), (False, {"CHANGELOG.md": OLD_FORM})):
            with self.subTest(files=files):
                self.fails("release-deferred", {**CODE, **entry}, files=files, gate=True)
                self.passes({**CODE, **entry}, files=files, gate=True, labels='["release-deferred"]')
                self.passes({**CODE, "CHANGELOG.md": CUT}, files=files, gate=True)

    def test_a_test_merge_is_judged_against_its_own_base(self):
        # Neither what merged before it nor what merged after is this change's.
        self.commit({"CHANGELOG.md": BASE, "app.py": "x = 1\n"})
        self.git("switch", "-qc", "pr")
        self.commit(CODE)
        self.git("switch", "-q", "main")
        self.commit({OWN: ENTRY})
        tip = cl.git("rev-parse", "HEAD").decode().strip()
        self.commit({"changes/later.md": OTHER})
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("reset", "-q", "--hard", tip)
        self.git("merge", "-q", "--no-ff", "-m", "m", "pr")
        self.assertEqual(cl.base_of("main"), tip)
        with self.assertRaisesRegex(cl.Bad, "Every PR needs"):
            cl.check(tip, True, False, [], "a")

    def test_a_branch_that_took_in_main_is_judged_against_main(self):
        self.commit({"CHANGELOG.md": BASE, "app.py": "x = 1\n"})
        self.git("switch", "-qc", "pr")
        self.commit({**CODE, OWN: ENTRY})
        self.git("switch", "-q", "main")
        self.commit({"CHANGELOG.md": OLD_FORM})
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("switch", "-q", "pr")
        self.git("merge", "-q", "--no-ff", "-m", "m", "main")
        self.assertEqual(cl.check(cl.base_of("main"), True, False, [], "a"), f"Changelog: {OWN}.")

    def test_an_entry_an_earlier_pull_request_of_the_branch_left(self):
        self.fails("Every PR needs", CODE, base={OWN: ENTRY})
        self.passes({**CODE, OWN: ENTRY + "- more\n"}, base={OWN: ENTRY})
        self.fails("released without its note", {**CODE, OWN: OTHER}, base={OWN: ENTRY})

    def test_an_executable_is_no_entry(self):
        self.commit({"CHANGELOG.md": BASE, OWN: ENTRY})
        self.git("update-index", "--chmod=+x", OWN)
        self.git("commit", "-qm", "x")
        with self.assertRaisesRegex(cl.Bad, "must be a plain file"):
            cl.read_entries("HEAD")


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
                self.commit({"CHANGELOG.md": OLD_FORM.replace("## [Unr", f"##{blanks}[Unr"), OWN: "### Fixed\n\n- a\n"})
                self.assertEqual(self.promote(), (0, ""))
                self.assertEqual(Path("CHANGELOG.md").read_text(),
                                 CUT.replace("- second\n", "- second\n\n### Fixed\n\n- a\n"))
                self.assertFalse(Path("changes").exists())

    def test_a_version_already_there(self):
        self.commit({"CHANGELOG.md": CUT, OWN: ENTRY})
        rc, out = self.promote()
        self.assertEqual(rc, 1)
        self.assertIn("already has a section for 0.2.0", out)
        self.assertTrue(Path(OWN).exists())

    def test_an_edit_not_committed_is_not_lost(self):
        for path in ("CHANGELOG.md", OWN, "changes/new.md"):
            with self.subTest(path=path):
                self.fresh()
                self.commit({"CHANGELOG.md": BASE, OWN: ENTRY})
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
