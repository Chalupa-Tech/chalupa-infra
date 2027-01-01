"""The Sharadar files to their smaller volume (data-estate phase 15), once.

    copy_files.py FROM TO PULL...   copy everything in FROM to TO but the pulls named and the working
                                    folders, then read both sides and compare every file's hash

The pulls named are the first ones, which stay on the NAS, encrypted (README, "backup"). Nothing in FROM
is changed or deleted. TO may hold what a stopped run of this left, and nothing else. Started through the
image's lock.py, so no update or check runs beside it. Prints counts and sizes, never a row.
"""

import hashlib
import os
import shutil
import sys
from pathlib import Path

WORKING = {"trash", "incoming", "work", "lost+found"}  # empty between two updates, or the disk's own
LOCK = Path(".lock")
# What the nightly update needs beside the files kept: tonight's pulls, about 3.6 GB, and its margin of 2.
ROOM = int(os.environ.get("ROOM_BYTES", 6 * 10**9))


class Stop(Exception):
    pass


def files(root: Path, leave: set[Path]) -> dict[Path, int]:
    """Every file under `root` but those in `leave`, and its size."""
    found = {}

    def unreadable(error):
        raise Stop(f"{Path(error.filename).relative_to(root)} cannot be read")

    for folder, folders, names in os.walk(root, onerror=unreadable):
        here = Path(folder).relative_to(root)
        folders[:] = [f for f in folders if here / f not in leave]
        for name in [*folders, *names]:
            path = root / here / name
            if path.is_symlink() or not (path.is_dir() or path.is_file()):
                raise Stop(f"{here / name} is neither a file nor a folder")
        found |= {here / n: (root / here / n).stat().st_size for n in names if here / n != LOCK}
    return found


def sha256(path: Path) -> str:
    with open(path, "rb") as fh:
        return hashlib.file_digest(fh, "sha256").hexdigest()


def copy(source: Path, target: Path) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, target)
    fd = os.open(target, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def main(old: Path, new: Path, pulls: list[str]) -> None:
    for pull in pulls:
        if not (old / "pulls" / pull).is_dir():
            raise Stop(f"pulls/{pull} is not on the old volume: is its name right?")
    want = files(old, {Path(w) for w in WORKING} | {Path("pulls") / p for p in pulls})
    if not want:
        raise Stop("the old volume has nothing to copy")
    size, total = sum(want.values()), shutil.disk_usage(new).total
    print(f"to copy: {len(want)} files, {size / 1e9:.1f} GB, to a volume of {total / 1e9:.1f} GB", flush=True)
    if size + ROOM > total:
        raise Stop("too little room would be left for the nightly update: has it pruned to one pull of each kind?")
    if extra := files(new, {Path("lost+found")}).keys() - want.keys():
        raise Stop(f"the new volume holds {len(extra)} files that are not among them")
    for path in sorted(want):
        copy(old / path, new / path)
    # Both sides listed and read again, after the last copy.
    if files(new, {Path("lost+found")}) != want:
        raise Stop("the new volume does not hold the same files")
    if differ := [p for p in sorted(want) if sha256(old / p) != sha256(new / p)]:
        raise Stop(f"{len(differ)} files differ from the ones they were copied from, {differ[0]} the first")
    print(f"COPIED: {len(want)} files, each equal to the one it was copied from")


if __name__ == "__main__":
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    try:
        main(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:])
    except Stop as e:
        sys.exit(f"FAIL: {e}")
