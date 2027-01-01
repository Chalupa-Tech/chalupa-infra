"""python3 -m unittest lint/test_check_squawk_exclusions.py"""

import hashlib
import pathlib
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import check_squawk_exclusions as check

M = check.MIGRATIONS


class Exclusions(unittest.TestCase):
    def setUp(self):
        self.root = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / M).mkdir(parents=True)
        (self.root / "lint").mkdir()
        self.write(f"{M}/001_a.sql", "SELECT 1;\n")
        self.write(f"{M}/002_b.sql", "SELECT 2;\n")
        self.config(['"001_a.sql"'])
        self.hashes([f"{M}/001_a.sql"])

    def write(self, path, text):
        (self.root / path).write_text(text)

    def config(self, entries):
        self.write(
            "lint/squawk.toml", "excluded_paths = [" + ", ".join(entries) + "]\n"
        )

    def hashes(self, paths):
        self.write(
            "lint/squawk-excluded.sha256",
            "".join(
                hashlib.sha256((self.root / p).read_bytes()).hexdigest()
                + "  "
                + p
                + "\n"
                for p in paths
            ),
        )

    def test_matching_lists_and_hashes_pass(self):
        self.assertEqual(check.problems(self.root), [])

    def test_an_excluded_file_in_the_sharadar_directory_is_found_and_hashed(self):
        (self.root / check.SHARADAR).mkdir(parents=True)
        self.write(f"{check.SHARADAR}/003_c.sql", "SELECT 3;\n")
        self.config(['"001_a.sql"', '"003_c.sql"'])
        self.hashes([f"{M}/001_a.sql", f"{check.SHARADAR}/003_c.sql"])
        self.assertEqual(check.problems(self.root), [])
        self.write(f"{check.SHARADAR}/003_c.sql", "DROP TABLE t;\n")
        self.assertTrue(check.problems(self.root))

    def test_a_name_in_both_directories_is_refused(self):
        (self.root / check.SHARADAR).mkdir(parents=True)
        self.write(f"{check.SHARADAR}/001_a.sql", "SELECT 3;\n")
        self.assertTrue(any("both" in p for p in check.problems(self.root)))

    def test_an_edited_excluded_file_fails(self):
        self.write(f"{M}/001_a.sql", "DROP TABLE t;\n")
        self.assertTrue(check.problems(self.root))

    def test_a_single_quoted_entry_is_read(self):
        self.config(['"001_a.sql"', "'002_b.sql'"])
        self.assertTrue(any("002_b.sql" in p for p in check.problems(self.root)))

    def test_a_glob_or_path_is_refused(self):
        for entry in ['"00*.sql"', '"../x/001_a.sql"']:
            self.config([entry])
            self.assertTrue(
                any("not a plain" in p for p in check.problems(self.root)), entry
            )

    def test_a_hash_of_a_copy_elsewhere_does_not_count(self):
        (self.root / "copy").mkdir()
        self.write("copy/001_a.sql", "SELECT 1;\n")
        self.hashes(["copy/001_a.sql"])
        self.assertTrue(check.problems(self.root))


if __name__ == "__main__":
    unittest.main()
