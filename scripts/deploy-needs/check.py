#!/usr/bin/env python3
"""Is everything each deployed version needs also in this tree?

A service says what must be in place before a version runs in
deploy/needs.yaml in its own repository. The release run copies that file
beside the chart's values.yaml, in the commit that changes the version, so
this repository holds the version and its needs together. This script reads
every such file under k8s/ and checks that each migration it names exists.
How it is used: docs/deploy-needs.md.

    # What must be in place before this version runs.
    migrations:
      - "041_fund_and_bdc_types"

Usage: check.py [ROOT [BASE]]
ROOT is a chalupa-infra tree, default ".". BASE is the tree a change starts
from: a problem that is there already, in a chart whose version and needs the
change leaves alone, is not the change's and is not counted. Without it, one
chart's problem on main would hold every other service's deploy.

Exit status:
  0   every need is met, or nothing names one
  10  a need is not met, and every file could be read
  any other   the question could not be answered, which is never a pass
Unmet has a code of its own because an unhandled Python error exits 1.

Only the standard library: this runs on hosted runners and on ours, and ours
does not install PyYAML. So the file is read by the rules in `read_needs`, a
small part of YAML in which every accepted file means the same to Helm, whose
templates read it too. Anything else is refused, not guessed at.
"""

import os
import re
import sys

UNMET = 10
UNREADABLE = 2
MIGRATIONS = "k8s/apps/schwab/timescaledb/migrations"
FILE = "needs.yaml"
# Names a person could write meaning FILE. Nothing would read them.
NEAR_MISS = re.compile(r"needs?\.ya?ml", re.I)
KEY = re.compile(r"([A-Za-z_][\w-]*):(?: +#.*| *)")
ITEM = re.compile(r'( *)- +"([^"\\]*)"(?: +#.*| *)')
MIGRATION = re.compile(r"[0-9]{3}_[a-z0-9_]+")
# YAML ends a line at some of these and refuses the others; none belongs here.
ODD = re.compile("[\x00-\x09\x0b-\x1f\x7f-\x9f\u2028\u2029\ufeff]")


class Unreadable(Exception):
    pass


def read_needs(text):
    """The migrations a needs file names. Raises Unreadable."""
    names, indent, seen_key, seen_start = [], None, False, False
    if odd := ODD.search(text):
        raise Unreadable(f"it holds the character {odd[0]!r}, a tab, carriage return or control character")
    for n, line in enumerate(text.split("\n"), 1):
        if not line.strip(" ") or line.lstrip(" ").startswith("#"):
            continue
        if line == "---" and not seen_start and not seen_key:
            seen_start = True
            continue
        key, item = KEY.fullmatch(line), ITEM.fullmatch(line)
        if key:
            if key[1] != "migrations":
                raise Unreadable(f"line {n}: unknown key '{key[1]}' (the only key is 'migrations')")
            if seen_key:
                raise Unreadable(f"line {n}: 'migrations' is given twice")
            seen_key = True
        elif item and seen_key:
            if indent not in (None, item[1]):
                raise Unreadable(f"line {n}: indented differently from the entry above it")
            indent, name = item[1], item[2]
            if not MIGRATION.fullmatch(name):
                raise Unreadable(f"line {n}: '{name}' is not a migration's name (NNN_snake_case, without .sql)")
            if name in names:
                raise Unreadable(f"line {n}: '{name}' is listed twice")
            names.append(name)
        else:
            raise Unreadable(f"line {n} is not 'migrations:' or an entry like '  - \"041_name\"': {line!r}")
    if not seen_key:
        raise Unreadable("it is empty (a version that needs nothing has no file)")
    if not names:
        raise Unreadable("'migrations' lists nothing (a version that needs nothing has no file)")
    return names


def find(root):
    """Every needs file under root/k8s, and every name that looks like one."""

    def stop(error):
        raise error

    for folder, dirs, files in os.walk(os.path.join(root, "k8s"), onerror=stop):
        dirs.sort()
        for name in sorted(files + dirs):
            if NEAR_MISS.fullmatch(name):
                yield os.path.join(folder, name)


def waits(chart):
    """Whether a template of the chart reads the needs file."""
    templates = os.path.join(chart, "templates")
    for name in sorted(os.listdir(templates)):
        path = os.path.join(templates, name)
        if os.path.isfile(path):
            with open(path, encoding="utf-8") as f:
                if f'"{FILE}"' in f.read():
                    return True
    return False


def check(root):
    """(what is not met, what could not be read, how many needs are met).

    The first two are lists of (chart, what to say)."""
    unmet, unreadable, met = [], [], 0
    for path in find(root):
        shown, chart = os.path.relpath(path, root), os.path.dirname(path)
        name_of_chart = os.path.relpath(chart, root)
        try:
            if os.path.basename(path) != FILE:
                raise Unreadable(f"the file must be named {FILE}")
            with open(path, encoding="utf-8", newline="") as f:
                names = read_needs(f.read())
            if not os.path.isfile(os.path.join(chart, "Chart.yaml")):
                raise Unreadable("it is not beside a Chart.yaml, so no chart reads it")
            if not waits(chart):
                raise Unreadable(f"no template of this chart reads {FILE}, so the update would not wait for them")
            if not os.path.isdir(os.path.join(root, MIGRATIONS)):
                raise Unreadable(f"{MIGRATIONS} does not exist, so no migration can be looked up")
        except (Unreadable, OSError, UnicodeDecodeError) as e:
            unreadable.append((name_of_chart, f"cannot read {shown}: {str(e).replace(root, '.')}"))
            continue
        for name in names:
            if os.path.isfile(os.path.join(root, MIGRATIONS, name + ".sql")):
                met += 1
            else:
                unmet.append((name_of_chart, f"{name_of_chart} needs migration {name}, which is not in {MIGRATIONS}"))
    return unmet, unreadable, met


def content(path):
    """The file's bytes, or None when there is no file to read."""
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return None


def brought(problems, root, base):
    """The problems the change from base to root answers for."""
    before = {p for found in check(base)[:2] for p in found}

    def untouched(chart):
        return all(
            content(os.path.join(root, chart, f)) == content(os.path.join(base, chart, f))
            for f in ("values.yaml", FILE)
        )

    return [p for p in problems if p not in before or not untouched(p[0])]


def main(argv):
    if len(argv) > 3:
        print("usage: check.py [ROOT [BASE]]", file=sys.stderr)
        return UNREADABLE
    root = argv[1] if len(argv) > 1 else "."
    try:
        unmet, unreadable, met = check(root)
        if len(argv) == 3:
            unmet, unreadable = (brought(found, root, argv[2]) for found in (unmet, unreadable))
    except OSError as e:
        print(f"cannot read the tree: {e}")
        return UNREADABLE
    for _, line in unreadable + unmet:
        print(line)
    if unreadable:
        return UNREADABLE
    if unmet:
        return UNMET
    print(f"deploy needs: met ({met} named and here)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
