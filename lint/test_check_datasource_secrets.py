"""Tests for lint/check_datasource_secrets.py: a failing and a passing fixture."""

import pathlib
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import check_datasource_secrets as check

ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "lint/fixtures/datasource-secrets"


class Fixtures(unittest.TestCase):
    def test_every_failing_fixture_reports_a_literal(self):
        files = sorted((FIXTURES / "fail").iterdir())
        self.assertGreaterEqual(len(files), 4)
        for f in files:
            with self.subTest(f.name):
                self.assertTrue(
                    check.find_literals(f.read_text()), "no literal reported"
                )

    def test_every_passing_fixture_reports_nothing(self):
        files = sorted((FIXTURES / "pass").iterdir())
        self.assertGreaterEqual(len(files), 3)
        for f in files:
            with self.subTest(f.name):
                self.assertEqual(check.find_literals(f.read_text()), [])


class Cases(unittest.TestCase):
    def keys(self, text):
        return [key for _, key in check.find_literals(text)]

    def test_only_the_literal_key_is_reported(self):
        text = (FIXTURES / "fail/block-unquoted-two-keys.yaml").read_text()
        self.assertEqual(self.keys(text), ["basicAuthPassword"])

    def test_reports_the_line_of_the_value(self):
        text = (FIXTURES / "fail/block-literal.yaml").read_text()
        self.assertEqual(check.find_literals(text), [(14, "password")])

    def test_a_key_after_the_block_is_not_read_as_inside_it(self):
        text = "a:\n  secureJsonData:\n    password: ${X}\n  version: 1\n  other: literal\n"
        self.assertEqual(self.keys(text), [])

    def test_a_comment_line_is_not_a_header(self):
        self.assertEqual(self.keys("# secureJsonData:\n#   password: x\n"), [])

    def test_the_report_does_not_carry_the_value(self):
        text = (FIXTURES / "fail/block-literal.yaml").read_text()
        self.assertNotIn("not-a-real-password", repr(check.find_literals(text)))

    def test_flow_mapping_with_a_reference_passes(self):
        self.assertEqual(self.keys('x: {secureJsonData: {"password": "${P}"}}'), [])

    def test_a_literal_is_found_however_the_mapping_is_written(self):
        for text in (
            "secureJsonData: # why\n  password: hunter2\n",
            "secureJsonData: &a\n  password: hunter2\n",
            "secureJsonData: !!map &a # why\n  password: hunter2\n",
            "secureJsonData: {password: hunter2}\n",
            "secureJsonData: {'password': 'hunter2'}\n",
            'secureJsonData: &a {password: "hunter2"}\n',
            "x: {secureJsonData: {a: ${A}, password: hunter2}}\n",
        ):
            with self.subTest(text):
                self.assertEqual(self.keys(text), ["password"])
        self.assertEqual(
            self.keys("secureJsonData: *elsewhere\n"), ["(not a mapping this can read)"]
        )

    def test_a_reference_passes_however_the_mapping_is_written(self):
        for text in (
            "secureJsonData: # why\n  password: ${P}\n",
            "secureJsonData: &a\n  password: $P\n",
            "secureJsonData: {password: ${P}}\n",
            "secureJsonData: {'password': '${P}'}\n",
            'secureJsonData: &a {password: "${P}"}\n',
            "secureJsonData: {}\n",
            "secureJsonData: {{ toYaml .Values.x }}\n",
            "secureJsonData:\n",
        ):
            with self.subTest(text):
                self.assertEqual(self.keys(text), [])


class Command(unittest.TestCase):
    """What CI runs: the exit code, in a folder with one file of each kind."""

    def run_in(self, files):
        with tempfile.TemporaryDirectory() as d:
            for name, text in files.items():
                p = pathlib.Path(d, name)
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(text)
            r = subprocess.run(
                [sys.executable, str(pathlib.Path(check.__file__).resolve())],
                cwd=d,
                capture_output=True,
                text=True,
            )
        return r.returncode, r.stdout

    def test_a_literal_fails_in_each_kind_of_file(self):
        for suffix in sorted(check.SUFFIXES):
            bad = (
                '{"secureJsonData": {"password": "hunter2"}}'
                if suffix == ".json"
                else "secureJsonData:\n  password: hunter2\n"
            )
            with self.subTest(suffix):
                self.assertEqual(
                    self.run_in({f"k8s/x{suffix}": bad.replace("hunter2", "${P}")})[0],
                    0,
                )
                code, out = self.run_in({f"k8s/x{suffix}": bad})
                self.assertEqual(code, 1)
                self.assertIn(f"file=k8s/x{suffix}", out)
                self.assertNotIn("hunter2", out)

    def test_nothing_to_read_fails(self):
        code, out = self.run_in({"k8s/x.txt": ""})
        self.assertEqual(code, 1)
        self.assertIn("no file was read", out)


class Repository(unittest.TestCase):
    def test_no_datasource_under_k8s_holds_a_literal(self):
        self.assertEqual(check.problems(ROOT), [])


if __name__ == "__main__":
    unittest.main()
