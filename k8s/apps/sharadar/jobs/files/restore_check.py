"""Every restored file against the hash recorded when it was made (platform phase 98b).

    restore_check.py p1 x1 p2

Runs in the py-ranking-rig image. The pulls named must be there; every pull there is checked by the
loader's own rule (common.complete_problem: each table on disk with its manifest's hash), and each
diff against the hash in its name. Prints names and counts, never a row.
"""
import hashlib
import os
import re
import sys

sys.path.insert(0, os.environ.get("SHARADAR_CHECKS", "/app/scripts/sharadar_checks"))
import common  # noqa: E402

DIFF = re.compile(r"[a-z0-9_]+\.([0-9a-f]{64})\.gz")


def main(expected: list[str]) -> int:
    root, bad = common.data_dir(), []
    found = {p.name for p in (root / "pulls").iterdir()} if (root / "pulls").is_dir() else set()
    for pull in sorted(found | set(expected)):
        problem = common.complete_problem(pull) if pull in found else "not in the backup"
        print(f"pull {pull}: {problem or f'{len(common.recorded_tables(pull))} tables match the manifest'}")
        if problem:
            bad.append(pull)
    diffs = [p for p in (root / "diffs").rglob("*") if p.is_file()] if (root / "diffs").is_dir() else []
    for path in diffs:
        name = DIFF.fullmatch(path.name)
        with open(path, "rb") as fh:
            if not name or hashlib.file_digest(fh, "sha256").hexdigest() != name[1]:
                print(f"diff {path.parent.name}/{path.name}: does not match its name")
                bad.append(path.name)
    print(f"diffs: {len(diffs)} read")
    print("RESTORE CHECK FAILED" if bad or not expected else "RESTORE CHECK OK")
    return 1 if bad or not expected else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
