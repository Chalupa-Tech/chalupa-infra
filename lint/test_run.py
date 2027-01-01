"""python3 -m unittest lint/test_run.py   (the tools of lint/requirements.txt on PATH)

For each linter lint/run.py runs: a clean repository passes, a fault planted in
each kind of file it is trusted for fails, and so does having nothing to read.
Nothing is skipped when a tool is missing: that is an error.
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

LINT = Path(__file__).resolve().parent
TASK = "- name: Show the hosts file\n  ansible.builtin.command: cat /etc/hosts\n  changed_when: false\n"
PLAY = "---\n- name: Look\n  hosts: all\n  tasks:\n    - name: Show the hosts file\n      ansible.builtin.command: cat /etc/hosts\n      changed_when: false\n"


class Repo(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        subprocess.run(["git", "init", "-q", "."], cwd=self.root, check=True)
        shutil.copy(LINT.parent / ".yamllint", self.root)

    def write(self, path, text):
        p = self.root / path
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def stand_in(self, tool, script):
        """A `tool` that answers as `script` says, ahead of the real one."""
        self.write(f".git/bin/{tool}", "#!/bin/sh\n" + script)
        (self.root / ".git/bin" / tool).chmod(0o755)

    def altered(self, name, text):
        """A copy of lint/ with `text` added to its file `name`."""
        for p in LINT.glob("*.*"):
            if p.is_file():
                self.write(f".git/lint/{p.name}", p.read_text())
        with open(self.root / ".git/lint" / name, "a") as f:
            f.write(text)
        return self.root / ".git/lint"

    def lint(self, *args, add=True, lint=LINT):
        if add:
            subprocess.run(["git", "add", "-A"], cwd=self.root, check=True)
        r = subprocess.run(
            [sys.executable, str(lint / "run.py"), *args],
            cwd=self.root,
            capture_output=True,
            text=True,
            env={**os.environ, "LINT_OFFLINE": "1", "PATH": f"{self.root}/.git/bin:{os.environ['PATH']}"},
        )
        return r.returncode, re.sub(r"\x1b\[[0-9;]*m", "", r.stdout + r.stderr)  # squawk colours its output

    def passes(self, *args):
        code, out = self.lint(*args)
        self.assertEqual(code, 0, out)
        return out

    def fails(self, says, *args, **kw):
        code, out = self.lint(*args, **kw)
        self.assertEqual(code, 1, out)
        self.assertIn(says, out)
        return out

    def left_out(self, path, *args, **kw):
        """`path` is the only file the linter did not read and had no reason for."""
        out = self.fails("gives no reason", *args, **kw)
        self.assertEqual(re.findall(r"::error file=(\S+)::.*did not read", out), [path], out)
        return out

    def each_fails(self, check, clean, bad, paths, says):
        """Every path clean passes; then each one alone with the fault fails,
        with the linter's own word (`says`) on a line that names the path."""
        for p in paths:
            self.write(p, clean)
        self.passes(check)
        for p in paths:
            with self.subTest(p):
                self.write(p, bad)
                out = self.fails(says, check)
                self.assertRegex(
                    out, rf"(?m)^(.*[ /])?{re.escape(p)}:\d+.*" + ("" if check == "sql" else re.escape(says))
                )  # squawk names the rule on the line above
                self.assertNotIn("did not read", out)
                self.write(p, clean)


class Yaml(Repo):
    def test_a_key_written_twice_fails_in_each_kind_of_file(self):
        self.each_fails(
            "yaml",
            "a: 1\n",
            "a: 1\na: 2\n",
            [
                "x.yaml",
                "x.yml",
                ".hidden.yml",
                "k8s/apps/x/values.yaml",
                ".github/workflows/w.yml",
                "ansible/roles/r/vars/main.yml",
            ],
            "key-duplicates",
        )

    def test_what_is_not_read_is_counted(self):
        self.write("x.yaml", "a: 1\n")
        self.write("k8s/apps/x/Chart.yaml", "name: x\n")
        self.write("k8s/apps/x/templates/t.yaml", "a: {{ .Values.a }}\n")
        out = self.passes("yaml")
        self.assertIn("read 3 of 4 files", out)  # .yamllint is one
        self.assertIn("skipped 1: Helm templates", out)

    def test_a_folder_ignored_without_a_reason_fails(self):
        self.write("x.yaml", "a: 1\n")
        self.write("docs/y.yaml", "a: 1\na: 2\n")
        text = (self.root / ".yamllint").read_text().replace("  k8s/**/templates/\n", "  k8s/**/templates/\n  docs/\n")
        self.write(".yamllint", text)
        self.assertIn("read 2 of 3 files", self.left_out("docs/y.yaml", "yaml"))

    def test_a_jinja_template_outside_ansible_is_no_excuse(self):
        self.write("x.yaml", "a: 1\n")
        self.write("k8s/x.yaml.j2", "a: 1\n")
        self.left_out("k8s/x.yaml.j2", "yaml")

    def test_a_folder_named_templates_outside_a_chart_is_no_excuse(self):
        self.write("x.yaml", "a: 1\n")
        self.write("k8s/fixtures/templates/y.yaml", "a: 1\na: 2\n")
        self.left_out("k8s/fixtures/templates/y.yaml", "yaml")

    def test_templates_alone_are_nothing_to_read(self):
        self.write(".git/info/exclude", ".yamllint\n")  # in force, and git does not list it
        self.write("ansible/roles/r/templates/t.yaml.j2", "a: 1\na: 2\n")
        self.assertIn("read 0 of 1 files", self.fails("read no file", "yaml"))

    def test_a_chart_marker_git_does_not_track_is_no_excuse(self):
        self.write("x.yaml", "a: 1\n")
        self.write("k8s/apps/x/templates/t.yaml", "a: 1\na: 2\n")
        self.write("k8s/apps/x/Chart.yaml", "name: x\n")
        self.write(".git/info/exclude", "Chart.yaml\n")
        self.left_out("k8s/apps/x/templates/t.yaml", "yaml")


class Names(Repo):
    """A file no answer could be trusted about is refused, for every linter."""

    def test_a_name_a_tool_could_misread_fails(self):
        for check, name in [
            ("shell", "--version"),
            ("shell", "a b.sh"),
            ("yaml", "x\ry.yaml"),
            ("python", "-x.py"),
            ("sql", "k8s/apps/sharadar/db/migrations/99[1].sql"),
            ("ansible", "ansible/Examining victim.yml of type example.yml"),
        ]:
            with self.subTest(name):
                self.write(name, "#!/bin/bash\n" if check == "shell" else "")
                self.fails("rename it", check)
                (self.root / name).unlink()

    def test_a_tracked_file_that_is_gone_or_closed_fails(self):
        for check, name in [
            ("shell", "a.sh"),
            ("yaml", "a.yaml"),
            ("python", "a.py"),
            ("sql", "k8s/apps/sharadar/db/migrations/1.sql"),
            ("ansible", "ansible/a.yml"),
        ]:
            with self.subTest(name):
                self.write(name, "")
                subprocess.run(["git", "add", "-A"], cwd=self.root, check=True)
                (self.root / name).chmod(0)
                self.fails("cannot be read", check, add=False)
                (self.root / name).unlink()
                self.fails("cannot be read", check, add=False)

    def test_a_script_with_no_extension_that_is_gone_fails_beside_a_clean_one(self):
        for check in ("shell", "python"):
            for how in ("closed", "gone", "now a folder"):
                with self.subTest(f"{check}, {how}"):
                    self.write("clean.sh", "#!/bin/bash\n")
                    self.write("clean.py", "a = 1\n")
                    self.write("tool", "#!/bin/bash\n")
                    self.passes(check)
                    if how == "closed":
                        (self.root / "tool").chmod(0)
                    else:
                        (self.root / "tool").unlink()
                    if how == "now a folder":
                        self.write("tool/x", "")
                    self.assertIn("'tool'", self.fails("cannot be read", check, add=False))
                    shutil.rmtree(self.root / "tool") if how == "now a folder" else (self.root / "tool").unlink(
                        missing_ok=True
                    )

    def test_a_link_is_left_to_its_target(self):
        self.write("a.sh", "#!/bin/bash\n")
        (self.root / "b.sh").symlink_to("a.sh")
        (self.root / "gone.sh").symlink_to("nowhere")
        self.assertIn("read 1 of 1 files", self.passes("shell"))


class Rendered(Repo):
    POD = "apiVersion: v1\nkind: Pod\nspec:\n  containers:\n    - image: a:1\n"

    def test_a_key_written_twice_fails(self):
        self.write("out/a.yaml", self.POD)
        self.passes("rendered", "out")
        self.write("out/a.yaml", self.POD + "      image: b:1\n")
        self.fails("key-duplicates", "rendered", "out")

    def test_containers_in_a_kind_no_policy_checks_fail(self):
        self.write("out/a.yaml", self.POD)
        self.write(
            "out/b.yaml",
            "apiVersion: argoproj.io/v1alpha1\nkind: AnalysisTemplate\nspec:\n  metrics:\n    - provider:\n        job:\n          spec:\n            template:\n"
            "              spec:\n                containers:\n                  - image: a:latest\n",
        )
        self.fails("AnalysisTemplate runs containers", "rendered", "out")

    def test_a_file_yamllint_leaves_out_fails(self):
        self.write("out/a.yaml", self.POD)
        self.write("out/b.yml", self.POD)
        self.assertIn("read 2 of 2 files", self.passes("rendered", "out"))
        lint = self.altered("yamllint-rendered.yml", "ignore: ['*.yml']\n")
        self.assertIn("read 1 of 2 files", self.left_out("out/b.yml", "rendered", "out", lint=lint))

    def test_the_wait_for_migrations_is_excused_only_without_a_needs_file(self):
        self.write("k8s/apps/x/Chart.yaml", "name: chart-x\n")
        for n in ("on", "wait-for-migrations"):
            self.write(f"k8s/apps/x/templates/{n}.yaml", "{{ x }}\n")
        self.write("out/a.yaml", "---\n# Source: chart-x/templates/on.yaml\n" + self.POD)
        self.passes("rendered", "out")
        self.write("k8s/apps/x/needs.yaml", "a: 1\n")
        self.left_out("k8s/apps/x/templates/wait-for-migrations.yaml", "rendered", "out")

    def test_an_app_template_its_values_switch_off_is_named(self):
        self.write("k8s/apps/x/Chart.yaml", "name: chart-x\n")
        for t in ("on", "off"):
            self.write(f"k8s/apps/x/templates/{t}.yaml", "{{ x }}\n")
        self.write("out/a.yaml", "---\n# Source: chart-x/templates/on.yaml\n" + self.POD)
        self.left_out("k8s/apps/x/templates/off.yaml", "rendered", "out")
        self.write(
            "out/a.yaml",
            "---\n# Source: chart-x/templates/on.yaml\n"
            + self.POD
            + "---\n# Source: chart-x/templates/off.yaml\n"
            + self.POD,
        )
        self.passes("rendered", "out")

    def test_a_checked_kind_under_another_api_version_fails(self):
        job = (
            "apiVersion: batch/v1\nkind: Job\nspec:\n  template:\n    spec:\n      containers:\n        - image: a:1\n"
        )
        self.write("out/a.yaml", job)
        self.passes("rendered", "out")
        self.write("out/b.yaml", job.replace("batch/v1", "batch/v11"))
        self.fails("batch/v11 Job runs containers", "rendered", "out")

    def test_nothing_rendered_fails(self):
        self.write("out/a.yaml", "")
        self.fails("read no file", "rendered", "out")


class Policies(Repo):
    """What the runner makes of Kyverno's answer; CI also runs the real one on
    the faults of lint/kyverno/tests (shared-rules.yml, Chart Policies)."""

    def test_only_a_clean_answer_about_something_passes(self):
        self.write("out/a.yaml", "kind: Pod\n---\nkind: Pod\n")
        line = "echo 'Applying 2 policy rule(s) to 2 resource(s)...'; echo 'pass: {}, fail: {}, warn: 0, error: {}, skip: 0'; exit {}\n"
        for answer, code in [
            ((3, 0, 0, 0), 0),
            ((3, 1, 0, 1), 1),
            ((3, 1, 0, 0), 1),
            ((3, 0, 1, 0), 1),
            ((3, 0, 0, 1), 1),
            ((0, 0, 0, 0), 1),
        ]:
            with self.subTest(answer):
                self.stand_in("kyverno", line.format(*answer))
                self.assertEqual(self.lint("policies", "out")[0], code)
        self.stand_in("kyverno", line.format(3, 0, 0, 0).replace("to 2", "to 1"))
        self.fails("read 1 resources, and was given 2", "policies", "out")
        self.stand_in("kyverno", "exit 0\n")
        self.fails("read no resources", "policies", "out")

    def test_a_manifest_outside_a_chart_is_given_to_kyverno(self):
        self.write("k8s/apps/x/Chart.yaml", "name: x\n")
        self.write("k8s/apps/x/values.yaml", "kind: no manifest\n")
        self.write("k8s/apps/x/templates/a.yaml", "kind: {{ x }}\n")
        self.write("k8s/apps/x/jobs/once.yaml", "kind: Job\n")
        self.write("k8s/apps/y/job.yaml", "kind: Job\n")
        self.write("k8s/apps/y/list.yaml", "- a\n")
        self.write("out/a.yaml", "kind: Pod\n")
        self.stand_in(
            "kyverno", "echo \"$@\"; echo 'to 3 resource(s)'; echo 'pass: 1, fail: 0, warn: 0, error: 0, skip: 0'\n"
        )
        self.assertRegex(
            self.passes("policies", "out"),
            r"(?m)^apply \S+ --resource out/a.yaml --resource k8s/apps/x/jobs/once.yaml --resource k8s/apps/y/job.yaml$",
        )

    def test_a_case_its_policy_does_not_cover_fails(self):
        row = "echo 'Loading test ( Excluded/kyverno-test.yaml )'; echo '│ 1 │ p │ │ batch/v1/Job/default/x │ Pass │ {} │'; echo 'Test Summary: {} tests passed and {} tests failed'; exit {}\n"
        for answer, code in [
            (("Ok", 1, 0, 0), 0),
            (("Excluded", 1, 0, 0), 1),
            (("Ok", 1, 1, 1), 1),
            (("Ok", 1, 1, 0), 1),
            (("Ok", 0, 0, 0), 1),
        ]:
            with self.subTest(answer):
                self.stand_in("kyverno", row.format(*answer))
                self.assertEqual(self.lint("policy-tests", "x")[0], code)

    def test_each_checked_kind_has_a_workload_that_fails_each_policy(self):
        import yaml

        cases = [
            c
            for f in (LINT / "kyverno/tests").rglob("kyverno-test.yaml")
            for c in yaml.safe_load(f.read_text())["results"]
        ]
        failing = {(c["policy"], c["kind"].lower() + "s") for c in cases if c["result"] == "fail"}
        covered = {}
        for f in (LINT / "kyverno/policies").iterdir():
            policy = yaml.safe_load(f.read_text())
            rules = policy["spec"]["matchConstraints"]["resourceRules"]
            covered[policy["metadata"]["name"]] = {r for rule in rules for r in rule["resources"]}
        self.assertEqual({(p, r) for p, rs in covered.items() for r in rs} - failing, set())
        # What `rendered` takes for checked is what these two cover.
        sys.path.insert(0, str(LINT))
        import run

        for p in ("disallow-latest-tag", "require-requests-limits"):
            self.assertEqual(covered[p], {kind.lower() + "s" for _, kind in run.CHECKED})

    def test_no_workflow_step_hides_a_failure_before_a_pipe(self):
        text = (LINT.parent / ".github/workflows/shared-rules.yml").read_text()
        self.assertRegex(text, r"(?m)^defaults:\n  run:\n    shell: bash$")


class Runner(Repo):
    def test_an_unknown_check_is_an_error(self):
        for args in ([], ["yml"], ["yaml", "x"], ["rendered"]):
            self.assertEqual(self.lint(*args)[0], 2, args)

    def test_git_that_fails_is_an_error(self):
        self.write("a.sh", "#!/bin/bash\n")
        self.passes("shell")
        self.stand_in("git", "printf '100644 0 0\\ta.sh\\0'; exit 1\n")
        self.assertEqual(self.lint("shell", add=False)[0], 1)

    def test_a_submodule_is_not_a_file(self):
        self.write("a.sh", "#!/bin/bash\n")
        subprocess.run(["git", "add", "-A"], cwd=self.root, check=True)
        subprocess.run(
            ["git", "update-index", "--add", "--cacheinfo", "160000," + "1" * 40 + ",sub.sh"], cwd=self.root, check=True
        )
        code, out = self.lint("shell", add=False)
        self.assertEqual(code, 0, out)
        self.assertIn("read 1 of 1 files", out)


class Shell(Repo):
    def test_a_script_is_known_by_its_name_or_its_first_line(self):
        for name, first in [
            ("a.sh", ""),
            ("b.bash", ""),
            ("c", "#!/bin/sh\n"),
            ("d", "#!/bin/ash\n"),
            ("e", "#!/usr/bin/env bash\n"),
            ("f", "#!/bin/dash\n"),
        ]:
            with self.subTest(name):
                self.write(name, first + "# shellcheck shell=sh\nif [ 1 ]; then\n")
                self.assertRegex(self.fails("[SC", "shell"), rf"(?m)^{re.escape(name)}:\d+")
                (self.root / name).unlink()

    def test_a_file_shellcheck_could_not_read_fails(self):
        self.write("a.sh", "#!/bin/bash\n")
        self.write("b.sh", "#!/bin/bash\n")
        self.stand_in("shellcheck", 'case "$*" in *b.sh) exit 2;; esac\n')
        self.left_out("b.sh", "shell")

    def test_a_fault_fails_in_each_kind_of_file(self):
        self.each_fails(
            "shell",
            "#!/bin/bash\necho a\n",
            "#!/bin/bash\nif [ 1 ]; then\n",
            ["a.sh", "k8s/files/b.sh", "roles/files/no-extension", "deploy.prod"],
            "[SC",
        )

    def test_a_warning_fails_too(self):
        # With pipefail, grep -q can end first and make the pipeline fail at random.
        self.write("a.sh", "#!/bin/bash\nset -o pipefail\nseq 9 | grep -q 1\n")
        self.assertRegex(self.fails("[SC2337]", "shell"), r"(?m)^a\.sh:3:\d+: warning")

    def test_nothing_to_read_fails(self):
        self.write("a.txt", "x\n")
        self.fails("read no file", "shell")


class Layout(Repo):
    """Python, shell and Go, by the repository's own ruff.toml and .editorconfig."""

    KINDS = {
        "a.py": ("x = 1\n", "x  =  1\n"),
        "lint/b.py": (f"x = [{', '.join(['1'] * 30)}]\n", "x  =  1\n"),  # 97 characters: not by lint/ruff.toml
        "tool": ("#!/usr/bin/env python3\nx = 1\n", "#!/usr/bin/env python3\nx  =  1\n"),
        "a.sh": ("#!/bin/sh\nif :; then\n  echo a\nfi\n", "#!/bin/sh\nif :; then\n      echo a\nfi\n"),
        "hook": ("#!/bin/bash\nif :; then\n  echo a\nfi\n", "#!/bin/bash\nif :; then\n\techo a\nfi\n"),
        "a.go": ("package a\n", "package  a\n"),
    }

    def setUp(self):
        super().setUp()
        for name in ("ruff.toml", ".editorconfig", "lint/ruff.toml"):
            self.write(name, (LINT.parent / name).read_text())
        for name, (good, _) in self.KINDS.items():
            self.write(name, good)

    def others(self):
        """What the other linters need to pass, so that `fix` can."""
        for name, text in (("ansible/look.yml", PLAY), ("a.sql", "SELECT 1;\n")):
            self.write(name, text)

    def read(self, names):
        return {name: (self.root / name).read_text() for name in names}

    def test_a_fault_fails_in_each_kind_of_file_and_fix_mends_it(self):
        self.passes("layout")
        for name, (good, bad) in self.KINDS.items():
            with self.subTest(name):
                self.write(name, bad)
                self.assertRegex(self.fails("lint/run.py fix", "layout"), rf"(?m)^{re.escape(name)}(:|$)")
                self.assertEqual(self.read([name])[name], bad, "`layout` changes nothing")
                self.write(name, good)
        self.others()
        for name, (_, bad) in self.KINDS.items():
            self.write(name, bad)
        self.passes("fix")
        laid = self.read(self.KINDS)
        for name, (_, bad) in self.KINDS.items():
            self.assertNotEqual(laid[name], bad)
        self.passes("layout")
        self.passes("fix")
        self.assertEqual(self.read(self.KINDS), laid, "a second run changes nothing")

    def test_what_is_deployed_is_left_alone_and_counted(self):
        """By lint/run.py itself: the tools are not given these files."""
        text = {
            "a.py": "x  =  1  # noqa: E722 - none here\n",
            "a.sh": self.KINDS["a.sh"][1],
            "a.go": self.KINDS["a.go"][1],
        }
        names = [f"{d}/{n}" for d in ("k8s/apps/x/files", "ansible") for n in text]
        for name in names:
            self.write(name, text[Path(name).name])
        self.write("k8s/.editorconfig", "root = true\n[[shell]]\nindent_style = tab\n")
        before = self.read(names)
        out = self.passes("layout")
        self.assertIn("layout of python: read 3 of 5 files", out)
        self.assertIn("layout of shell: read 2 of 4 files", out)
        self.assertIn("layout of go: read 1 of 3 files", out)
        self.lint("fix")
        self.assertEqual(self.read(names), before)

    def test_settings_that_leave_out_a_file_do_not_hide_it(self):
        self.write("scripts/a.sh", self.KINDS["a.sh"][1])
        with open(self.root / ".editorconfig", "a") as f:
            f.write("\n[scripts/**]\nignore = true\n")
        self.assertRegex(self.fails("lint/run.py fix", "layout"), r"(?m)^scripts/a\.sh$")
        (self.root / "scripts/a.sh").unlink()
        for option in ('[format]\nexclude = ["*.md"', 'extend-exclude = ["k8s"'):
            with self.subTest(option):
                config = (LINT.parent / "ruff.toml").read_text()
                self.assertIn(option.split("\n")[-1], config)
                self.write("ruff.toml", config.replace(option.split("\n")[-1], option.split("\n")[-1] + ', "a.py"'))
                self.fails("ruff read 2 of the 3 files it was given", "layout")

    def test_it_does_the_same_from_a_folder_below(self):
        """git lists paths from where it is run, and SKIPPED has them from the root."""
        bad = self.KINDS["a.sh"][1]
        self.write("k8s/x/a.sh", bad)
        self.write("b.sh", bad)
        subprocess.run(["git", "add", "-A"], cwd=self.root, check=True)
        r = subprocess.run(
            [sys.executable, str(LINT / "run.py"), "layout"], cwd=self.root / "k8s/x", capture_output=True, text=True
        )
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"(?m)^b\.sh$")
        self.assertIn("layout of shell: read 3 of 4 files", r.stdout)
        subprocess.run([sys.executable, str(LINT / "run.py"), "fix"], cwd=self.root / "k8s/x", capture_output=True)
        self.assertEqual(self.read(["k8s/x/a.sh"])["k8s/x/a.sh"], bad)
        self.assertNotEqual(self.read(["b.sh"])["b.sh"], bad)

    def test_only_the_settings_at_the_root_count(self):
        self.write("scripts/a.sh", self.KINDS["a.sh"][0])
        self.passes("layout")
        self.write("scripts/.editorconfig", "[*]\nminify = true\n")
        self.fails("scripts/.editorconfig would be used", "fix", add=False)
        self.assertEqual(self.read(["scripts/a.sh"])["scripts/a.sh"], self.KINDS["a.sh"][0])

    def test_every_shell_is_laid_out(self):
        """ShellCheck reads no zsh, and shfmt by itself passes over `deploy.prod`."""
        bad = "if :; then\n      echo a\nfi\n"
        for name, first in (("a.zsh", ""), ("b", "#!/bin/zsh\n"), ("c.mksh", ""), ("deploy.prod", "#!/bin/bash\n")):
            with self.subTest(name):
                self.write(name, first + bad)
                self.assertRegex(self.fails("lint/run.py fix", "layout"), rf"(?m)^{re.escape(name)}$")
                (self.root / name).unlink()

    def test_a_file_that_does_not_parse_fails(self):
        for name, text in (("a.py", "def f(:\n"), ("a.sh", "#!/bin/sh\nif :; then\n"), ("a.go", "package a\nfunc {\n")):
            with self.subTest(name):
                self.write(name, text)
                self.assertRegex(self.lint("layout")[1], rf"(?m)^(error: .*|)\b{re.escape(name)}:\d+:\d+")
                self.assertEqual(self.lint("layout")[0], 1)
                self.write(name, self.KINDS[name][0])

    def test_a_file_behind_a_link_is_refused(self):
        """gofmt would write to what is behind it."""
        self.write(".git/b.go", self.KINDS["a.go"][1])
        self.lint("layout")  # a.go is tracked as a file
        (self.root / "a.go").unlink()
        (self.root / "a.go").symlink_to(self.root / ".git/b.go")
        self.assertIn("behind a link", self.lint("fix", add=False)[1])
        self.assertEqual((self.root / ".git/b.go").read_text(), self.KINDS["a.go"][1])

    def test_this_persons_own_shfmt_settings_do_not_count(self):
        home = self.root / ".git/home"
        for d in ("Library/Application Support", ".config"):
            self.write(f".git/home/{d}/shfmt/editorconfig", "[*]\nminify = true\n")
        with mock.patch.dict(os.environ, {"HOME": str(home)}):
            self.passes("layout")

    def test_fix_makes_only_the_fixes_ruff_calls_safe(self):
        """B905 is left: `strict=` is a decision. RUF100 is only a comment."""
        self.others()
        lint = self.altered("ruff.toml", "")
        (lint / "ruff.toml").write_text("unsafe-fixes = true\n" + (LINT / "ruff.toml").read_text())
        self.write("a.py", "a = list(zip([1], [2]))\nb = 1  # noqa: E722 - none here\n")
        out = self.fails("B905", "fix", lint=lint)
        self.assertEqual(re.findall(r"(?m)^(\S+?):\d+:\d+", out), ["a.py"], out)
        self.assertEqual((self.root / "a.py").read_text(), "a = list(zip([1], [2]))\nb = 1\n")
        self.write("a.py", "b = 1\n")
        self.passes("fix")


class Python(Repo):
    BAD = "try:\n    a = 1\nexcept:\n    a = 2\n"

    def test_a_bare_except_fails_in_each_kind_of_file(self):
        self.each_fails(
            "python",
            "#!/usr/bin/env python3\na = 1\n",
            "#!/usr/bin/env python3\n" + self.BAD,
            ["a.py", "scripts/ci-tests/b_test.py", "scripts/no-extension", "build/c.py", "deploy.prod", "stubs/d.pyi"],
            "E722",
        )

    def test_a_stub_is_known_by_its_name(self):
        self.write("a.pyi", self.BAD)
        self.assertRegex(self.fails("E722", "python"), r"(?m)^a\.pyi:\d+")

    def test_a_file_ruff_leaves_out_fails(self):
        self.write("a.py", "a = 1\n")
        self.write("ci-tests/b.py", self.BAD)
        config = (LINT / "ruff.toml").read_text()
        lint = self.altered("ruff.toml", "")
        (lint / "ruff.toml").write_text(
            config.replace('extend-exclude = ["tests"]', 'extend-exclude = ["tests", "ci-tests"]')
        )
        self.left_out("ci-tests/b.py", "python", lint=lint)

    def test_a_script_uv_runs_is_python(self):
        self.write("tool", "#!/usr/bin/env -S uv run --script\n" + self.BAD)
        self.assertRegex(self.fails("E722", "python"), r"(?m)^tool:\d+")

    def test_folders_named_tests_are_counted_as_skipped(self):
        self.write("a.py", "a = 1\n")
        self.write("x/tests/b.py", self.BAD)
        self.assertIn("skipped 1", self.passes("python"))

    def test_nothing_to_read_fails(self):
        self.write("x/tests/b.py", "a = 1\n")
        self.fails("read no file", "python")


class Sql(Repo):
    HOMES = ("k8s/apps/schwab/timescaledb/migrations", "k8s/apps/sharadar/db/migrations")

    def test_a_dropped_column_fails_in_each_directory(self):
        self.each_fails(
            "sql",
            "SELECT 1;\n",
            "ALTER TABLE t DROP COLUMN c;\n",
            [f"{d}/900_x.sql" for d in self.HOMES],
            "ban-drop-column",
        )

    def test_a_file_in_any_other_folder_is_read_too(self):
        self.write(f"{self.HOMES[0]}/old/1.sql", "SELECT 1;\n")
        self.write("db/new/1.sql", "ALTER TABLE t DROP COLUMN c;\n")
        self.assertIn("db/new/1.sql", self.fails("ban-drop-column", "sql"))

    def test_squawk_that_read_fewer_files_fails(self):
        for n in (1, 2):
            self.write(f"{self.HOMES[0]}/{n}.sql", "SELECT 1;\n")
        self.stand_in("squawk", "echo 'Found 0 issues in 1 file'\n")
        self.fails("checked 1 files, and there are 2", "sql")

    def test_an_excluded_name_excuses_only_the_file_reviewed(self):
        name = "007_compress_quotes.sql"
        real = (LINT.parent / self.HOMES[0] / name).read_text()
        self.write(f"{self.HOMES[0]}/001_a.sql", "SELECT 1;\n")
        self.write(f"{self.HOMES[0]}/{name}", real)
        self.assertIn("skipped 1", self.passes("sql"))
        self.write(f"{self.HOMES[0]}/{name}", real + "DROP TABLE t;\n")
        self.assertIn(name, self.fails("does not have this file as it is now", "sql"))
        self.write(f"{self.HOMES[0]}/{name}", real)
        self.write(f"{self.HOMES[1]}/{name}", real)
        self.assertIn(f"{self.HOMES[1]}/{name}", self.fails("does not have this file as it is now", "sql"))

    def test_nothing_to_read_fails(self):
        self.write("x.txt", "ALTER TABLE t DROP COLUMN c;\n")
        self.fails("read no file", "sql")


class Ansible(Repo):
    CLEAN = {
        "ansible/playbooks/look.yml": PLAY,
        "ansible/look.yml": PLAY,
        "ansible/roles/r/tasks/main.yml": "---\n" + TASK,
        "ansible/roles/r/tasks/more.yaml": "---\n" + TASK,
        "ansible/roles/r/handlers/main.yml": "---\n" + TASK,
        "ansible/roles/r/defaults/main.yml": "---\nr_a: 1\n",
        "ansible/inventory/group_vars/all.yml": "---\na: 1\n",
    }

    def test_a_fault_fails_in_each_kind_of_file(self):
        for p, text in self.CLEAN.items():
            self.write(p, text)
        self.assertIn(f"read {len(self.CLEAN)} of {len(self.CLEAN)} files", self.passes("ansible"))
        # One run for all of them: each must be reported by name.
        for p, text in self.CLEAN.items():
            self.write(
                p, text.replace("  changed_when: false\n", "") if "changed_when" in text else text + "b:   [1,2]\n"
            )
        out = self.fails("no-changed-when", "ansible")
        self.assertIn(f"read {len(self.CLEAN)} of {len(self.CLEAN)} files", out)
        for p, text in self.CLEAN.items():
            with self.subTest(p):
                rule = "no-changed-when" if "changed_when" in text else r"yaml\[commas\]"
                self.assertRegex(out, rf"(?m)^{re.escape(p.removeprefix('ansible/'))}:\d+.*{rule}")

    def test_a_file_ansible_lint_leaves_out_fails(self):
        self.write("ansible/look.yml", PLAY)
        self.write("ansible/playbooks/look.yml", PLAY.replace("      changed_when: false\n", ""))
        self.write("ansible/.ansible-lint", "---\nexclude_paths:\n  - playbooks/\n")
        self.assertIn("read 1 of 2 files", self.left_out("ansible/playbooks/look.yml", "ansible"))

    def test_nothing_to_read_fails(self):
        self.write("ansible/README.md", "x\n")
        self.fails("read no file", "ansible")


if __name__ == "__main__":
    unittest.main()
