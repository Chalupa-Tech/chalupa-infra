#!/usr/bin/env python3
"""Tests of scripts/ci/changelog.py: what Enforce Changelog accepts, and that
both shared CI workflows run it, through pr_checks.py, with the title check. What the release makes of the entries is
release-detect-version-test.sh; a promotion's class is change_scope_test.py."""

import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.dont_write_bytecode = True
import changelog as cl
import pr_checks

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
        subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
            check=True,
            capture_output=True,
        )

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
        env = {
            "BASE_REF": "main",
            "CHANGELOG_FILES": str(files).lower(),
            "RELEASE_GATE": str(gate).lower(),
            "PR_LABELS": labels,
            "GITHUB_HEAD_REF": branch,
        }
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
        for path in (OWN, "changes/a/b.md", "changes"):
            with self.subTest(path=path):
                self.fails("go under", {**CODE, "CHANGELOG.md": OLD_FORM, path: ENTRY}, files=False)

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
        self.fails(
            "Every PR needs",
            {**CODE, "changes/other.md": None},
            base={"changes/other.md": ENTRY},
            labels='["changelog-entry-withdrawn"]',
        )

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
        self.passes(
            {"CHANGELOG.md": moved, "changes/other.md": None}, base={"CHANGELOG.md": CUT, "changes/other.md": OTHER}
        )
        self.fails(
            "released without its note",
            {"changes/other.md": None},
            base={"CHANGELOG.md": CUT, "changes/other.md": OTHER},
        )
        # Under the version before, or one already tagged, no release names it.
        older = CUT.replace("- first\n", "- first\n\n" + OTHER)
        self.fails(
            "released without its note",
            {"CHANGELOG.md": older, "changes/other.md": None},
            base={"CHANGELOG.md": CUT, "changes/other.md": OTHER},
        )
        self.fails(
            "released without its note",
            {"CHANGELOG.md": moved, "changes/other.md": None},
            base={"CHANGELOG.md": CUT, "changes/other.md": OTHER},
            tag="v0.2.0",
        )

    def test_undoing_the_move(self):
        back = {".github/workflows/ci.yml": "on: push\n", "CHANGELOG.md": BASE + "\n", OWN: None}
        self.fails("released without its note", back, base={OWN: ENTRY}, files=False)
        self.passes(back, base={OWN: ENTRY}, files=False, labels='["changelog-entry-withdrawn"]')

    def test_another_entry_rewritten_beside_a_change_of_ones_own(self):
        self.fails(
            "released without its note",
            {**CODE, OWN: ENTRY, "changes/other.md": ENTRY},
            base={"changes/other.md": OTHER},
        )

    def test_the_same_text_as_another_entry(self):
        self.passes({**CODE, OWN: ENTRY}, base={"changes/other.md": ENTRY})

    def test_a_promotion(self):
        text = cl.join(BASE, {"changes/other.md": OTHER, OWN: ENTRY}, "0.2.0", "2026-02-01")
        self.passes(
            {"CHANGELOG.md": text, "changes/other.md": None, OWN: None},
            base={"changes/other.md": OTHER, OWN: ENTRY},
            branch="ci/promote-v0.2.0",
        )

    def test_a_version_cut_by_hand(self):
        self.passes({"CHANGELOG.md": CUT})
        self.fails("Every PR needs", {**CODE, "CHANGELOG.md": CUT})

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
                self.fails(
                    "released without its note",
                    {**CODE, "changes/other.md": None, OWN: text},
                    base={"changes/other.md": ENTRY},
                )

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
                self.passes({**({} if files else CODE), "CHANGELOG.md": CUT}, files=files, gate=True)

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
        self.fails("Every PR needs", {**CODE, OWN: ENTRY + "\n### Fixed\n"}, base={OWN: ENTRY})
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
                self.assertEqual(
                    Path("CHANGELOG.md").read_text(), CUT.replace("- second\n", "- second\n\n### Fixed\n\n- a\n")
                )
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


class PrChecks(Case):
    """The step of the Change Scope job, and the two jobs that read it."""

    def run_step(self, title="feat: x", change=None, env=None):
        self.fresh()
        self.commit({"CHANGELOG.md": BASE, "app.py": "x = 1\n"})
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.commit({**CODE, OWN: ENTRY} if change is None else change)
        env = {
            "TITLE": title,
            "BASE_REF": "main",
            "CHANGELOG_FILES": "true",
            "RELEASE_GATE": "false",
            "PR_LABELS": "[]",
            "GITHUB_HEAD_REF": "a",
            "GITHUB_OUTPUT": str(Path("out").resolve()),
            **(env or {}),
        }
        p = subprocess.run(
            [sys.executable, "-I", ROOT / "scripts/ci/pr_checks.py"],
            text=True,
            capture_output=True,
            env={"PATH": os.environ["PATH"], **env},
        )
        self.assertEqual(p.returncode, 0, p.stderr)
        self.log = p.stdout + p.stderr
        return dict(line.split("=", 1) for line in Path("out").read_text().splitlines())

    def test_both_pass(self):
        self.assertEqual(self.run_step(), {"title": "ok", "changelog": "ok"})

    def test_titles(self):
        for title in ("feat: x", "fix(ci)!: x", "revert: x", "release: v1.2.3", "release: v1.2.3 (y)"):
            with self.subTest(title=title):
                self.assertIn(title, pr_checks.title({"TITLE": title}))
        for title in (
            "",
            "x",
            "feat:x",
            "feat(): x",
            "Feat: x",
            "feature: x",
            "a feat: x",
            "release: v1.2",
            "release: v1.2.3x",
            "release: 1.2.3",
        ):
            with self.subTest(title=title), self.assertRaises(cl.Bad):
                pr_checks.title({"TITLE": title})

    def test_each_is_judged_whatever_the_other_says(self):
        got = self.run_step("x")
        self.assertEqual((got["title"], got["changelog"]), ("bad", "ok"))
        got = self.run_step(change=CODE)
        self.assertEqual((got["title"], got["changelog"]), ("ok", "bad"))
        self.assertIn(OWN, got["changelog_why"])
        got = self.run_step("x", change=CODE)
        self.assertEqual((got["title"], got["changelog"]), ("bad", "bad"))

    def test_a_check_that_breaks_is_a_failure_and_hides_nothing(self):
        got = self.run_step(env={"PR_LABELS": "{"})
        self.assertEqual((got["title"], got["changelog"]), ("ok", "bad"))
        self.assertIn("The check itself failed", got["changelog_why"])

    def test_a_title_cannot_write_an_output_or_a_command(self):
        got = self.run_step("x\ntitle=ok\r\n::error::mine %0A")
        self.assertEqual(got["title"], "bad")
        self.assertIn("x%0Atitle=ok%0D%0A::error::mine %250A", got["title_why"])
        self.assertFalse([line for line in self.log.splitlines() if line.startswith("::")])
        got = self.run_step("feat: x\ntitle=bad\n::error::mine ##[add-mask]ok")
        self.assertEqual(got, {"title": "ok", "changelog": "ok"})
        self.assertNotIn("##[", self.log)
        self.assertFalse([line for line in self.log.splitlines() if line.startswith("::")])

    def test_the_title_s_answer_is_out_before_the_changelog_is_read(self):
        def killed(env):
            raise SystemExit("killed")

        self.fresh()
        with (
            unittest.mock.patch.object(pr_checks.changelog, "check_env", killed),
            unittest.mock.patch.dict(os.environ, {"TITLE": "feat: x", "GITHUB_OUTPUT": "out"}),
            contextlib.redirect_stdout(io.StringIO()),
            self.assertRaises(SystemExit),
        ):
            pr_checks.main()
        self.assertEqual(Path("out").read_text(), "title=ok\n")

    def test_a_long_reason_still_fits_an_environment_variable(self):
        # Every character at its longest once escaped or encoded. 20000 of them:
        # the title is an environment variable itself, under the same limit.
        for char in ("%", "\U0001f600"):
            with self.subTest(char=char):
                got = self.run_step(char * 20000)
                self.assertEqual(got["title"], "bad")
                self.assertLess(len(got["title_why"].encode()), 128 * 1024 // 4)
                self.assertTrue(got["title_why"].endswith("Change Scope job's log)"))
                self.assertIn(pr_checks.escape(char) * 20000, self.log)


class Workflows(unittest.TestCase):
    def test_both_run_the_script_of_their_own_commit(self):
        steps = []
        for name in ("go", "python"):
            wf = yaml.safe_load((ROOT / f".github/workflows/{name}-ci-reusable.yml").read_text())
            self.assertIs(wf[True]["workflow_call"]["inputs"]["changelog_files"]["default"], False)
            scope = wf["jobs"]["scope"]
            self.assertEqual(scope["if"], "github.event_name == 'pull_request'")
            [step] = [s for s in scope["steps"] if s.get("id") == "pr"]
            # Right after the script's checkout, before the step that reads the API.
            i = scope["steps"].index(step)
            self.assertEqual(
                [s.get("id") or s["with"]["path"] for s in scope["steps"][i - 1 :]], [".ci-scope", "pr", "scope"]
            )
            steps.append(step)
            for jid, check, title in (
                ("pr-title", "title", "Conventional PR Title"),
                ("check-changelog", "changelog", "Enforce Changelog"),
            ):
                job = wf["jobs"][jid]
                self.assertEqual(job["name"], title)
                self.assertEqual(job["needs"], "scope")
                self.assertEqual(job["permissions"], {})
                self.assertEqual(
                    job["if"],
                    "${{ always() && github.event_name == 'pull_request' && "
                    f"needs.scope.outputs.{check} != 'ok' }}}}",
                )
                self.assertEqual(job["steps"][0]["env"], {"WHY": f"${{{{ needs.scope.outputs.{check}_why }}}}"})
                for out in (check, f"{check}_why"):
                    self.assertEqual(scope["outputs"][out], f"${{{{ steps.pr.outputs.{out} }}}}")
        self.assertEqual(*steps)
        # After a failed checkout there is no script to trust.
        self.assertNotIn("if", steps[0])
        self.assertEqual(
            steps[0]["env"],
            {
                "TITLE": "${{ github.event.pull_request.title }}",
                "BASE_REF": "${{ github.base_ref }}",
                "CHANGELOG_FILES": "${{ inputs.changelog_files }}",
                "RELEASE_GATE": "${{ inputs.changelog_release_gate }}",
                "PR_LABELS": "${{ toJSON(github.event.pull_request.labels.*.name) }}",
            },
        )
        self.assertEqual(steps[0]["run"], "python3 -I .ci-scope/scripts/ci/pr_checks.py")


if __name__ == "__main__":
    unittest.main()
