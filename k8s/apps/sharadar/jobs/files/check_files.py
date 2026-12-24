"""Every finished pull and every diff against the hash recorded when it was made (platform phase 98b).

    check_files.py list FILE p1 x1 p2     over the volume, before each backup: writes FILE, one
                                          "<sha256>  <path>" for each file the backup must hold
    check_files.py restored p1 x1 p2      over a restored copy: also against the lists stored with it

Runs in the py-ranking-rig image. The pulls named must be there and finished. Every finished pull is
checked by the loader's own rule (common.complete_problem: each table on disk with its manifest's
hash), each diff against the hash in its name, and each index as the loader reads it (load.py
find_index). FILE is the only answer to what a backup holds: backup.sh copies, compares and stores
it. It leaves out unfinished pulls and files still being written. Prints names and counts, never a row.

The nightly and weekly pulls (`d...` and `w...`, data-estate phase 3fb) are neither checked nor
listed: the update deletes them after a week, and nothing may leave the volume once a list names it.
The pulls named and every diff rebuild the database.
"""
import hashlib
import json
import os
import re
import sys

sys.path.insert(0, os.environ.get("SHARADAR_CHECKS", "/app/scripts/sharadar_checks"))
import common

DIFF = re.compile(r"([a-z0-9_]+)\.([0-9a-f]{64})\.gz")
INDEX = re.compile(r"index\.([0-9a-f]{64})\.json")
WRITING = (".tmp", ".part", ".writing", ".pending")
NIGHTLY = re.compile(r"[dw][0-9]{8}")


def sha256(path) -> str:
    with open(path, "rb") as fh:
        return hashlib.file_digest(fh, "sha256").hexdigest()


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


def index_problem(path, sha: str) -> str | None:
    try:
        index = json.loads(path.read_text())
        rec = {k: v for k, v in index.items() if k not in ("format", "tables", "earlier")}
        history = json.dumps([*index["earlier"], rec], sort_keys=True).encode()
        if index["format"] != 1 or index["pull"] != path.parent.name or hashlib.sha256(history).hexdigest() != sha:
            return "is not the index its name says"
        gone = [t for t, v in index["tables"].items()
                if v["diff_sha256"] and not (path.parent / f"{t}.{v['diff_sha256']}.gz").is_file()]
    except (ValueError, KeyError, TypeError, AttributeError):
        return "is not a readable index"
    return f"names {len(gone)} diffs that are not there" if gone else None


def stored_lists(root) -> tuple[dict[str, str], int]:
    """What the backups said they hold. Nothing leaves the backup, so every list still counts."""
    want, bad = {}, 0
    lists = sorted((root / "lists").glob("*")) if (root / "lists").is_dir() else []
    for path in lists:
        if path.name != f"{sha256(path)}.sha256":
            print(f"lists/{path.name}: does not match its name")
            bad += 1
            continue
        for line in path.read_text().splitlines():
            sha, name = line.split("  ", 1)
            if want.setdefault(name, sha) != sha:
                print(f"{name}: is on two lists with different hashes")
                bad += 1
    print(f"lists: {len(lists)} read, naming {len(want)} files")
    return want, bad + (not want)


def main(mode: str, *args: str) -> int:
    root, bad, files = common.data_dir(), 0, {}
    out, expected = (args[0], args[1:]) if mode == "list" else (None, args)
    found = {p.name for p in (root / "pulls").iterdir() if not NIGHTLY.fullmatch(p.name)} if (root / "pulls").is_dir() else set()

    def add(path) -> str:
        sha = files[path.relative_to(root).as_posix()] = sha256(path)
        return sha

    for pull in sorted(found | set(expected)):
        problem = pull_problem(pull, pull in expected)
        good = f"{len(common.recorded_tables(pull))} tables match the manifest" if problem is None else "not finished, so not backed up"
        print(f"pull {pull}: {problem or good}")
        bad += bool(problem)
        if problem is None:
            # As verify_pulls.py: nothing the manifest does not record goes in with the pull.
            # A table is listed by its manifest's hash, not by a second reading of the file.
            tables = common.read_manifest(pull)["tables"]
            known = {common.table_file(pull, t): v["sha256"] for t, v in tables.items()} | {root / "pulls" / pull / "manifest.json": None}
            for path in sorted((root / "pulls" / pull).rglob("*")):
                if path in known:
                    files[path.relative_to(root).as_posix()] = known[path] or sha256(path)
                elif not path.is_dir() and not path.name.endswith(WRITING):
                    print(f"pull {pull}: {path.name} is not in its manifest")
                    bad += 1
    diffs = [p for p in (root / "diffs").rglob("*") if p.is_file() and not p.name.endswith(WRITING)] if (root / "diffs").is_dir() else []
    for path in sorted(diffs):
        sha = add(path)
        if name := INDEX.fullmatch(path.name):
            problem = index_problem(path, name[1])
        elif name := DIFF.fullmatch(path.name):
            problem = None if name[2] == sha else "does not match its name"
        else:
            problem = "is neither a diff nor an index"
        if problem:
            print(f"diffs/{path.parent.name}/{path.name}: {problem}")
            bad += 1
    print(f"diffs and indexes: {len(diffs)} read")

    if mode == "restored":
        want, wrong = stored_lists(root)
        bad += wrong
        for name, sha in sorted(want.items()):
            if files.get(name) != sha:
                print(f"{name}: {'not the file that was backed up' if name in files else 'was backed up and is not here'}")
                bad += 1
    ok = expected and not bad
    if ok and out:
        with open(out, "w") as fh:
            fh.writelines(f"{sha}  {name}\n" for name, sha in sorted(files.items()))
    print("FILES OK" if ok else "FILES CHECK FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    if sys.argv[1:2] not in (["list"], ["restored"]) or len(sys.argv) < 3:
        sys.exit(__doc__)
    sys.exit(main(*sys.argv[1:]))
