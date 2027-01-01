"""The Sharadar files to their smaller volume (data-estate phase 15), once.

    copy_files.py FROM TO PULL...   check FROM against the hashes recorded when its files were made, copy
                                    everything but the pulls named and the working folders to TO, then
                                    read both sides and compare every file's hash

The pulls named are the first ones, which stay on the NAS, encrypted (README, "backup"). Nothing in FROM
is changed or deleted. TO may hold what an earlier run of this left: a nightly or weekly pull there that an
update has since deleted from FROM is removed, and any other file FROM lacks stops the run, such as a pull
newer than FROM's, which would mean that the Jobs already use TO. Started through the image's lock.py, so no
update or check runs beside it. Prints counts and sizes, never a row.
"""

import hashlib
import os
import re
import shutil
import sys
from pathlib import Path

WORKING = {"trash", "incoming", "work", "lost+found"}  # empty between two updates, or the disk's own
LOCK = Path(".lock")
SCHEDULED = re.compile(r"[dw][0-9]{8}")
# What the nightly update needs beside the files kept: tonight's pulls, about 3.6 GB, and its margin of 2.
ROOM = int(os.environ.get("ROOM_BYTES", 6 * 10**9))


class Stop(Exception):
    pass


def half(path: Path) -> bool:
    """A diff a stopped load left half written: nothing names it, and the backup passes over it too."""
    return path.parts[0] == "diffs" and path.name.endswith((".tmp", ".part", ".writing", ".pending"))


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
        found |= {here / n: (root / here / n).stat().st_size for n in names if here / n != LOCK and not half(here / n)}
    return found


def damage(old: Path, leave: list[str]) -> list[str]:
    """What is wrong in FROM by the backup's own rules (check_files.py): a table that is not the one its pull's
    manifest records, a diff that is not the one its name says, an index that names a diff that is gone."""
    os.environ["SHARADAR_DATA_DIR"] = str(old)
    import check_files

    bad = []
    for pull in sorted(p.name for p in (old / "pulls").iterdir() if p.name not in leave):
        if problem := check_files.pull_problem(pull, True):
            bad.append(f"pulls/{pull}: {problem}")
    for path in sorted(p for p in (old / "diffs").rglob("*") if p.is_file() and not half(p.relative_to(old))):
        if index := check_files.INDEX.fullmatch(path.name):
            problem = check_files.index_problem(path, index[1])
        elif diff := check_files.DIFF.fullmatch(path.name):
            problem = None if diff[2] == sha256(path) else "does not match its name"
        else:
            problem = "is neither a diff nor an index"
        if problem:
            bad.append(f"{path.relative_to(old)}: {problem}")
    return bad


def pruned(extra: set[Path], old: Path) -> set[Path]:
    """The pulls among `extra` that FROM held once and an update deleted: older than its newest of that kind."""
    gone = {Path(*p.parts[:2]) for p in extra}
    newest = {k: max((p.name for p in (old / "pulls").glob(f"{k}????????")), default="") for k in "dw"}
    for pull in gone:
        ours = pull.parts[0] == "pulls" and SCHEDULED.fullmatch(pull.name) and not (old / pull).exists()
        # An update keeps the nightly pull of a weekly one that stays, but for one rejected by its own file.
        weekly = old / "pulls" / f"w{pull.name[1:]}"
        kept = pull.name[0] == "d" and weekly.exists() and not (weekly / "rejected.json").exists()
        if not ours or kept or pull.name > newest[pull.name[0]]:
            raise Stop(f"the new volume holds {pull}, which the old one lacks and no update deleted: is it in use already?")
    return gone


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
    held = files(new, {Path("lost+found")})
    stale = pruned(held.keys() - want.keys(), old)
    size, free = sum(want.values()), shutil.disk_usage(new).free + sum(held.values())
    print(f"to copy: {len(want)} files, {size / 1e9:.1f} GB, to a volume with room for {free / 1e9:.1f} GB", flush=True)
    if size + ROOM > free:
        raise Stop("too little room would be left for the nightly update: has it pruned to one pull of each kind?")
    if bad := damage(old, pulls):
        raise Stop("the old volume's files are not as they were recorded:\n" + "\n".join(bad))
    for pull in sorted(stale):
        print(f"{pull}: deleted from the old volume since an earlier copy, so removed from the new one")
        shutil.rmtree(new / pull)
    for path in sorted(want):
        copy(old / path, new / path)
    # Both sides listed and read again, after the last copy.
    if files(new, {Path("lost+found")}) != want:
        raise Stop("the new volume does not hold the same files")
    if differ := [p for p in sorted(want) if sha256(old / p) != sha256(new / p)]:
        raise Stop(f"{len(differ)} files differ from the ones they were copied from, {differ[0]} the first")
    if (left := shutil.disk_usage(new).free) < ROOM:
        raise Stop(f"{left / 1e9:.1f} GB are left on the new volume, too few for the nightly update")
    print(f"COPIED: {len(want)} files, each equal to the one it was copied from; {left / 1e9:.1f} GB left")


if __name__ == "__main__":
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    try:
        main(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:])
    except Stop as e:
        sys.exit(f"FAIL: {e}")
