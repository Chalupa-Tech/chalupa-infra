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

    def lint(self, *args, add=True, lint=LINT):
        if add:
            subprocess.run(["git", "add", "-A"], cwd=self.root, check=True)
        r = subprocess.run([sys.executable, str(lint / "run.py"), *args], cwd=self.root, capture_output=True, text=True,
                           env={**os.environ, "LINT_OFFLINE": "1"})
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
                self.assertRegex(out, rf"(?m)^(.*[ /])?{re.escape(p)}:\d+.*" + ("" if check == "sql" else re.escape(says)))  # squawk names the rule on the line above
                self.assertNotIn("did not read", out)
                self.write(p, clean)


class Yaml(Repo):
    def test_a_key_written_twice_fails_in_each_kind_of_file(self):
        self.each_fails("yaml", "a: 1\n", "a: 1\na: 2\n",
                        ["x.yaml", "x.yml", ".hidden.yml", "k8s/apps/x/values.yaml", ".github/workflows/w.yml", "ansible/roles/r/vars/main.yml"],
                        "key-duplicates")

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
        for check, name in [("shell", "--version"), ("shell", "a b.sh"), ("yaml", "x\ry.yaml"), ("python", "-x.py"),
                            ("sql", "k8s/apps/sharadar/db/migrations/99[1].sql"), ("ansible", "ansible/Examining victim.yml of type example.yml")]:
            with self.subTest(name):
                self.write(name, "#!/bin/bash\n" if check == "shell" else "")
                self.fails("rename it", check)
                (self.root / name).unlink()

    def test_a_tracked_file_that_is_gone_or_closed_fails(self):
        for check, name in [("shell", "a.sh"), ("yaml", "a.yaml"), ("python", "a.py"), ("sql", "k8s/apps/sharadar/db/migrations/1.sql"), ("ansible", "ansible/a.yml")]:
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
                    shutil.rmtree(self.root / "tool") if how == "now a folder" else (self.root / "tool").unlink(missing_ok=True)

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
        self.write("out/b.yaml", "kind: AnalysisTemplate\nspec:\n  metrics:\n    - provider:\n        job:\n          spec:\n            template:\n"
                                 "              spec:\n                containers:\n                  - image: a:latest\n")
        self.fails("AnalysisTemplate runs containers", "rendered", "out")

    def test_a_file_yamllint_leaves_out_fails(self):
        self.write("out/a.yaml", self.POD)
        self.write("out/b.yml", self.POD)
        self.assertIn("read 2 of 2 files", self.passes("rendered", "out"))
        for p in ("run.py", "yamllint-rendered.yml"):
            self.write(f"lint/{p}", (LINT / p).read_text())
        with open(self.root / "lint/yamllint-rendered.yml", "a") as f:
            f.write("ignore: ['*.yml']\n")
        self.assertIn("read 1 of 2 files", self.left_out("out/b.yml", "rendered", "out", lint=self.root / "lint"))

    def test_nothing_rendered_fails(self):
        self.write("out/a.yaml", "")
        self.fails("read no file", "rendered", "out")


class Shell(Repo):
    def test_a_fault_fails_in_each_kind_of_file(self):
        self.each_fails("shell", "#!/bin/bash\necho a\n", "#!/bin/bash\nif [ 1 ]; then\n", ["a.sh", "k8s/files/b.sh", "roles/files/no-extension", "deploy.prod"], "[SC")

    def test_nothing_to_read_fails(self):
        self.write("a.txt", "x\n")
        self.fails("read no file", "shell")


class Python(Repo):
    BAD = "try:\n    a = 1\nexcept:\n    a = 2\n"

    def test_a_bare_except_fails_in_each_kind_of_file(self):
        self.each_fails("python", "#!/usr/bin/env python3\na = 1\n", "#!/usr/bin/env python3\n" + self.BAD,
                        ["a.py", "scripts/ci-tests/b_test.py", "scripts/no-extension", "build/c.py", "deploy.prod", "stubs/d.pyi"], "E722")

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
        self.each_fails("sql", "SELECT 1;\n", "ALTER TABLE t DROP COLUMN c;\n", [f"{d}/900_x.sql" for d in self.HOMES], "ban-drop-column")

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
        self.write("x.sql", "ALTER TABLE t DROP COLUMN c;\n")
        self.fails("read no file", "sql")


class Ansible(Repo):
    CLEAN = {"ansible/playbooks/look.yml": PLAY, "ansible/look.yml": PLAY, "ansible/roles/r/tasks/main.yml": "---\n" + TASK,
             "ansible/roles/r/tasks/more.yaml": "---\n" + TASK, "ansible/roles/r/handlers/main.yml": "---\n" + TASK,
             "ansible/roles/r/defaults/main.yml": "---\nr_a: 1\n", "ansible/inventory/group_vars/all.yml": "---\na: 1\n"}

    def test_a_fault_fails_in_each_kind_of_file(self):
        for p, text in self.CLEAN.items():
            self.write(p, text)
        self.assertIn(f"read {len(self.CLEAN)} of {len(self.CLEAN)} files", self.passes("ansible"))
        # One run for all of them: each must be reported by name.
        for p, text in self.CLEAN.items():
            self.write(p, text.replace("  changed_when: false\n", "") if "changed_when" in text else text + "b:   [1,2]\n")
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
