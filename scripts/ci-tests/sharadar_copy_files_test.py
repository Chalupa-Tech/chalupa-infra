"""The one-time copy of the Sharadar files to their smaller volume (data-estate phase 15), on made-up files."""

import contextlib
import hashlib
import io
import json
import os
import shutil
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "k8s/apps/sharadar/jobs/files"))

# check_files.py calls the loader's rule in the image's `common`: a stand-in with the same names.
common = types.ModuleType("common")
common.data_dir = lambda: Path(os.environ["SHARADAR_DATA_DIR"])
common.read_manifest = lambda pull: json.loads((common.data_dir() / "pulls" / pull / "manifest.json").read_text())
common.complete_problem = lambda pull: next(
    (
        f"{name} is not the file recorded"
        for name, sha in common.read_manifest(pull)["tables"].items()
        if not (path := common.data_dir() / "pulls" / pull / name).is_file() or digest(path.read_bytes()) != sha
    ),
    None,
)
sys.modules["common"] = common

import copy_files


def digest(data):
    return hashlib.sha256(data).hexdigest()


DIFF = f"diffs/p2/stocks.{digest(b'a diff')}.gz"
KEPT = [
    "pulls/d20270101/stocks.zip",
    "pulls/d20261230/stocks.zip",
    "pulls/w20261230/holdings.zip",
    "results/run/x.json",
]
LEFT = ["pulls/p1/stocks.zip", "pulls/x1/funds.zip", "trash/old/a", "incoming/a", "work/a", ".lock"]


class Copy(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.old, self.new = Path(folder.name) / "old", Path(folder.name) / "new"
        self.new.mkdir()
        for name in KEPT + LEFT:
            self.write(self.old, name, name)
        self.write(self.old, DIFF, "a diff")
        for name in KEPT[:3]:
            self.record(name)
        for patch in (mock.patch.object(copy_files, "ROOM", 0), mock.patch.dict(os.environ)):
            patch.start()
            self.addCleanup(patch.stop)

    def write(self, root, name, text):
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)

    def record(self, name):
        """The manifest of a pull with one table."""
        folder, table = name.rsplit("/", 1)
        body = {"complete": True, "tables": {table: digest(name.encode())}}
        self.write(self.old, f"{folder}/manifest.json", json.dumps(body))

    def copy(self, *pulls):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            copy_files.main(self.old, self.new, list(pulls or ("p1", "x1")))
        return out.getvalue()

    def refuses(self, why, *pulls):
        before = self.held(self.new)
        with self.assertRaisesRegex(copy_files.Stop, why):
            self.copy(*pulls)
        self.assertEqual(self.held(self.new), before, "it stopped after it had changed something")

    def held(self, root):
        return sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file())

    def test_everything_but_the_first_pulls_and_the_working_folders_is_copied(self):
        before = self.held(self.old)
        self.assertIn("COPIED: 8 files", self.copy())
        self.assertEqual(self.held(self.new), sorted(set(before) - set(LEFT)))
        self.assertEqual(self.held(self.old), before)

    def test_a_stopped_copy_is_finished_by_the_next(self):
        self.write(self.new, KEPT[0], "half")
        self.copy()
        self.assertEqual((self.new / KEPT[0]).read_text(), KEPT[0])

    def test_a_second_copy_follows_what_the_update_deleted_and_added(self):
        self.copy()
        shutil.rmtree(self.old / "pulls/d20270101")
        self.write(self.old, "pulls/d20270102/stocks.zip", "pulls/d20270102/stocks.zip")
        self.record("pulls/d20270102/stocks.zip")
        self.assertIn("pulls/d20270101: deleted from the old volume", self.copy())
        self.assertEqual(self.held(self.new), sorted(set(self.held(self.old)) - set(LEFT)))

    def test_a_volume_already_in_use_is_left_alone(self):
        self.copy()
        for name in ("pulls/d20270102/stocks.zip", "diffs/d20270102/x.gz", "other"):
            with self.subTest(name):
                self.write(self.new, name, "x")
                self.refuses("in use already")
                (self.new / name).unlink()

    def test_the_nightly_pull_of_a_weekly_one_is_never_taken_for_pruned(self):
        self.copy()
        shutil.rmtree(self.old / "pulls/d20261230")
        self.refuses("no update deleted")
        self.write(self.old, "pulls/w20261230/rejected.json", "{}")
        self.assertIn("pulls/d20261230: deleted from the old volume", self.copy())

    def test_a_half_written_diff_is_passed_over(self):
        self.write(self.old, "diffs/p2/stocks.1.writing", "half")
        self.assertIn("COPIED: 8 files", self.copy())
        self.assertFalse((self.new / "diffs/p2/stocks.1.writing").exists())

    def test_it_stops_before_it_copies_anything(self):
        self.refuses("p9 is not on the old volume", "p1", "p9")
        with mock.patch.object(copy_files, "ROOM", 10**18):
            self.refuses("too little room")
        (self.old / "diffs/link").symlink_to("p2")
        self.refuses("neither a file")

    def test_a_damaged_source_is_not_copied(self):
        for name in (KEPT[0], DIFF):
            with self.subTest(name):
                good = (self.old / name).read_text()
                self.write(self.old, name, "damaged")
                self.refuses("not as they were recorded")
                self.write(self.old, name, good)
        (self.old / KEPT[2]).unlink()
        self.refuses("holdings.zip is not the file recorded")

    def test_a_copy_that_differs_or_is_missing_is_named(self):
        real = copy_files.copy

        def damaged(source, target):
            real(source, target)
            if target.name == "holdings.zip":
                target.write_text("x" * len(KEPT[2]))  # the same size

        with (
            mock.patch.object(copy_files, "copy", damaged),
            self.assertRaisesRegex(copy_files.Stop, "1 files differ.*holdings"),
        ):
            self.copy()

        def skipping(source, target):
            if target.name != "x.json":
                real(source, target)

        (self.new / "results/run/x.json").unlink()
        with mock.patch.object(copy_files, "copy", skipping), self.assertRaisesRegex(copy_files.Stop, "same files"):
            self.copy()


if __name__ == "__main__":
    unittest.main()
