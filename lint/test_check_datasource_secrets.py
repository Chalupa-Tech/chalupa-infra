"""Tests for lint/check_datasource_secrets.py: a failing and a passing fixture."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import check_datasource_secrets as check  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "lint/fixtures/datasource-secrets"


class Fixtures(unittest.TestCase):
    def test_every_failing_fixture_reports_a_literal(self):
        files = sorted((FIXTURES / "fail").iterdir())
        self.assertGreaterEqual(len(files), 4)
        for f in files:
            with self.subTest(f.name):
                self.assertTrue(check.find_literals(f.read_text()), "no literal reported")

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


class Repository(unittest.TestCase):
    def test_no_datasource_under_k8s_holds_a_literal(self):
        self.assertEqual(check.problems(ROOT), [])


if __name__ == "__main__":
    unittest.main()
