#!/usr/bin/env python3
"""Check that squawk's excluded migrations are exactly the files reviewed.

lint/squawk.toml's excluded_paths must be plain file names in one of the
migrations directories, each listed once, and lint/squawk-excluded.sha256 must name the
same files by their repository path, with the hash each file still has.
Run from the repository root by shared-rules.yml (Migration Lint).
"""

import hashlib
import pathlib
import sys
import tomllib

MIGRATIONS = "k8s/apps/schwab/timescaledb/migrations"
SHARADAR = "k8s/apps/sharadar/db/migrations"


def home(root, name):
    """The migrations directory that has `name`. squawk matches an exclusion by
    file name alone, so a name in both would exclude two files: refused below."""
    return (
        SHARADAR
        if (root / SHARADAR / name).is_file()
        and not (root / MIGRATIONS / name).is_file()
        else MIGRATIONS
    )


def problems(root):
    root = pathlib.Path(root)
    with open(root / "lint/squawk.toml", "rb") as f:
        excluded = tomllib.load(f).get("excluded_paths", [])
    found = []
    if len(set(excluded)) != len(excluded):
        found.append("excluded_paths lists a file twice")
    for name in excluded:
        if (
            not isinstance(name, str)
            or any(c in name for c in "*?[]{}/\\")
            or not name.endswith(".sql")
        ):
            found.append(
                f"excluded_paths entry {name!r} is not a plain migration file name"
            )
        elif all((root / d / name).is_file() for d in (MIGRATIONS, SHARADAR)):
            found.append(
                f"excluded_paths entry {name!r} names a file in both migrations directories"
            )
    rows = {}
    for line in (root / "lint/squawk-excluded.sha256").read_text().splitlines():
        digest, _, path = line.partition("  ")
        if path in rows:
            found.append(f"{path} is listed twice in lint/squawk-excluded.sha256")
        rows[path] = digest
    want = {f"{home(root, name)}/{name}" for name in excluded if isinstance(name, str)}
    for path in sorted(want - rows.keys()):
        found.append(
            f"{path} is excluded in lint/squawk.toml but has no hash in lint/squawk-excluded.sha256"
        )
    for path in sorted(rows.keys() - want):
        found.append(
            f"{path} has a hash in lint/squawk-excluded.sha256 but is not excluded in lint/squawk.toml"
        )
    for path, digest in sorted(rows.items()):
        p = root / path
        if not p.is_file():
            found.append(f"{path} does not exist")
        elif hashlib.sha256(p.read_bytes()).hexdigest() != digest:
            found.append(f"{path} changed since it was reviewed and excluded")
    return found


if __name__ == "__main__":
    found = problems(sys.argv[1] if len(sys.argv) > 1 else ".")
    for p in found:
        print(f"::error::{p}")
    sys.exit(1 if found else 0)
