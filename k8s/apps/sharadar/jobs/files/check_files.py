"""Every finished pull and every diff against the hash recorded when it was made (platform phase 98b).

    check_files.py p1 x1 p2

Runs in the py-ranking-rig image, over the volume before each backup and over a restored copy. The
pulls named must be there and finished. Every finished pull is checked by the loader's own rule
(common.complete_problem: each table on disk with its manifest's hash), each diff against the hash in
its name, and each index (load.py publish_indexes) by the diffs it names. What backup.sh leaves out
is left out here: unfinished pulls, and files still being written. Prints names and counts, never a row.
"""
import hashlib
import json
import os
import re
import sys

sys.path.insert(0, os.environ.get("SHARADAR_CHECKS", "/app/scripts/sharadar_checks"))
import common

DIFF = re.compile(r"([a-z0-9_]+)\.([0-9a-f]{64})\.gz")
INDEX = re.compile(r"index\.[0-9a-f]{64}\.json")
WRITING = (".tmp", ".part", ".writing", ".pending")   # backup.sh's --exclude list


def pull_problem(name: str, expected: bool) -> str | None:
    """Why a pull fails the check, "" for one that is only unfinished, None for a good one."""
    if not (common.data_dir() / "pulls" / name / "manifest.json").exists():
        return "not there" if expected else ""
    try:
        manifest = common.read_manifest(name)
        if manifest and manifest.get("complete") is not True:
            return "not finished" if expected else ""
        return common.complete_problem(name)
    except ValueError as e:
        return str(e)


def diff_problem(path) -> str | None:
    if INDEX.fullmatch(path.name):
        try:
            tables = json.loads(path.read_text())["tables"]
            gone = [t for t, v in tables.items() if v["diff_sha256"] and not (path.parent / f"{t}.{v['diff_sha256']}.gz").is_file()]
        except (ValueError, KeyError, TypeError, AttributeError):
            return "is not a readable index"
        return f"names {len(gone)} diffs that are not there" if gone else None
    name = DIFF.fullmatch(path.name)
    if not name:
        return "is neither a diff nor an index"
    with open(path, "rb") as fh:
        return None if hashlib.file_digest(fh, "sha256").hexdigest() == name[2] else "does not match its name"


def main(expected: list[str]) -> int:
    root, bad = common.data_dir(), 0
    found = {p.name for p in (root / "pulls").iterdir()} if (root / "pulls").is_dir() else set()
    for pull in sorted(found | set(expected)):
        problem = pull_problem(pull, pull in expected)
        good = f"{len(common.recorded_tables(pull))} tables match the manifest" if problem is None else "not finished, so not backed up"
        print(f"pull {pull}: {problem or good}")
        bad += bool(problem)
    files = [p for p in (root / "diffs").rglob("*") if p.is_file() and not p.name.endswith(WRITING)]
    for path in files:
        if problem := diff_problem(path):
            print(f"diffs/{path.parent.name}/{path.name}: {problem}")
            bad += 1
    print(f"diffs and indexes: {len(files)} read")
    ok = expected and not bad
    print("FILES OK" if ok else "FILES CHECK FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
