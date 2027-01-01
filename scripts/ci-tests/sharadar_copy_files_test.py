"""The one-time copy of the Sharadar files to their smaller volume (data-estate phase 15), on made-up files."""

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "k8s/apps/sharadar/jobs/files"))

import copy_files

KEPT = ["pulls/d20270101/stocks.zip", "pulls/w20261230/holdings.zip", "diffs/p2/stocks.aa.gz", "results/run/x.json"]
LEFT = ["pulls/p1/stocks.zip", "pulls/x1/funds.zip", "trash/old/a", "incoming/a", "work/a", ".lock"]


class Copy(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.old, self.new = Path(folder.name) / "old", Path(folder.name) / "new"
        self.new.mkdir()
        for name in KEPT + LEFT:
            self.write(self.old, name, name)
        room = mock.patch.object(copy_files, "ROOM", 0)
        room.start()
        self.addCleanup(room.stop)

    def write(self, root, name, text):
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)

    def copy(self, *pulls):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            copy_files.main(self.old, self.new, list(pulls or ("p1", "x1")))
        return out.getvalue()

    def held(self, root):
        return sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file())

    def test_everything_but_the_first_pulls_and_the_working_folders_is_copied(self):
        self.assertIn("COPIED: 4 files", self.copy())
        self.assertEqual(self.held(self.new), sorted(KEPT))
        self.assertEqual(self.held(self.old), sorted(KEPT + LEFT))

    def test_a_stopped_copy_is_finished_by_the_next(self):
        self.write(self.new, KEPT[0], "half")
        self.copy()
        self.assertEqual((self.new / KEPT[0]).read_text(), KEPT[0])

    def test_it_stops_before_it_copies_anything(self):
        for why, change in (
            ("not among them", lambda: self.write(self.new, "other", "x")),
            ("too little room", lambda: mock.patch.object(copy_files, "ROOM", 10**18).start()),
            ("neither a file", lambda: (self.old / "diffs/link").symlink_to("p2")),
        ):
            with self.subTest(why):
                change()
                with self.assertRaisesRegex(copy_files.Stop, why):
                    self.copy()
                self.assertFalse((self.new / "pulls").exists())
                (self.new / "other").unlink(missing_ok=True)
                mock.patch.stopall()
                copy_files.ROOM = 0
        with self.assertRaisesRegex(copy_files.Stop, "p9 is not on the old volume"):
            self.copy("p1", "p9")

    def test_a_copy_that_differs_or_is_missing_is_named(self):
        real = copy_files.copy

        def damaged(source, target):
            real(source, target)
            if target.name == "holdings.zip":
                target.write_text("x" * len(KEPT[1]))  # the same size

        with (
            mock.patch.object(copy_files, "copy", damaged),
            self.assertRaisesRegex(copy_files.Stop, "1 files differ.*holdings"),
        ):
            self.copy()
        skip = lambda s, t: None if t.name == "x.json" else real(s, t)
        (self.new / "results/run/x.json").unlink()
        with mock.patch.object(copy_files, "copy", skip), self.assertRaisesRegex(copy_files.Stop, "same files"):
            self.copy()


if __name__ == "__main__":
    unittest.main()
