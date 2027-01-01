"""python3 -m unittest lint/test_run.py   (the tools of lint/requirements.txt on PATH)

For each linter lint/run.py runs: a clean repository passes, a fault planted in
each kind of file it is trusted for fails, and so does having nothing to read.
Nothing is skipped when a tool is missing: that is an error.
"""
import os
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

    def lint(self, *args):
        subprocess.run(["git", "add", "-A"], cwd=self.root, check=True)
        r = subprocess.run([sys.executable, str(LINT / "run.py"), *args], cwd=self.root, capture_output=True, text=True,
                           env={**os.environ, "LINT_OFFLINE": "1"})
        return r.returncode, r.stdout + r.stderr

    def passes(self, *args):
        code, out = self.lint(*args)
        self.assertEqual(code, 0, out)
        return out

    def fails(self, says, *args):
        code, out = self.lint(*args)
        self.assertEqual(code, 1, out)
        self.assertIn(says, out)
        return out

    def each_fails(self, check, clean, bad, paths, says):
        """Every path clean passes; then each one alone with the fault fails."""
        for p in paths:
            self.write(p, clean)
        self.passes(check)
        for p in paths:
            with self.subTest(p):
                self.write(p, bad)
                self.assertIn(p, self.fails(says, check))
                self.write(p, clean)


class Yaml(Repo):
    def test_a_key_written_twice_fails_in_each_kind_of_file(self):
        self.each_fails("yaml", "a: 1\n", "a: 1\na: 2\n",
                        ["x.yaml", "x.yml", ".hidden.yml", "k8s/apps/x/values.yaml", ".github/workflows/w.yml", "ansible/roles/r/vars/main.yml"],
                        "key-duplicates")

    def test_what_is_not_read_is_counted(self):
        self.write("x.yaml", "a: 1\n")
        self.write("k8s/apps/x/templates/t.yaml", "a: {{ .Values.a }}\n")
        out = self.passes("yaml")
        self.assertIn("read 2 of 3 files", out)  # .yamllint is one
        self.assertIn("skipped 1: Helm templates", out)

    def test_a_folder_ignored_without_a_reason_fails(self):
        self.write("x.yaml", "a: 1\n")
        self.write("docs/y.yaml", "a: 1\na: 2\n")
        with open(self.root / ".yamllint", "a") as f:
            f.write("\n")
        text = (self.root / ".yamllint").read_text().replace("  k8s/**/templates/\n", "  k8s/**/templates/\n  docs/\n")
        self.write(".yamllint", text)
        self.assertIn("docs/y.yaml", self.fails("gives no reason", "yaml"))

    def test_templates_alone_are_nothing_to_read(self):
        self.write(".git/info/exclude", ".yamllint\n")  # in force, and not a file to read
        self.write("k8s/apps/x/templates/t.yaml", "a: 1\na: 2\n")
        self.fails("read no file", "yaml")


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

    def test_nothing_rendered_fails(self):
        self.write("out/a.yaml", "")
        self.fails("read no file", "rendered", "out")


class Shell(Repo):
    def test_a_fault_fails_in_each_kind_of_file(self):
        self.each_fails("shell", "#!/bin/bash\necho a\n", "#!/bin/bash\nif [ 1 ]; then\n", ["a.sh", "k8s/files/b.sh", "roles/files/no-extension"], "error")

    def test_nothing_to_read_fails(self):
        self.write("a.txt", "x\n")
        self.fails("read no file", "shell")


class Python(Repo):
    BAD = "try:\n    a = 1\nexcept:\n    a = 2\n"

    def test_a_bare_except_fails_in_each_kind_of_file(self):
        self.each_fails("python", "#!/usr/bin/env python3\na = 1\n", "#!/usr/bin/env python3\n" + self.BAD,
                        ["a.py", "scripts/ci-tests/b_test.py", "scripts/no-extension", "build/c.py"], "E722")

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
        for p in self.CLEAN:
            with self.subTest(p):
                self.assertRegex(out, rf"(?m)^{p.removeprefix('ansible/')}:\d+")

    def test_a_file_ansible_lint_leaves_out_fails(self):
        self.write("ansible/look.yml", PLAY)
        self.write("ansible/playbooks/look.yml", PLAY.replace("      changed_when: false\n", ""))
        self.write("ansible/.ansible-lint", "---\nexclude_paths:\n  - playbooks/\n")
        self.assertIn("ansible/playbooks/look.yml", self.fails("gives no reason", "ansible"))

    def test_nothing_to_read_fails(self):
        self.write("ansible/README.md", "x\n")
        self.fails("read no file", "ansible")


if __name__ == "__main__":
    unittest.main()
