#!/usr/bin/env python3
"""Print the roles a playbook applies, joined by '|', for deploy-infra's trigger.

Exits non-zero on anything it cannot resolve to exact role names, so a
playbook rewritten into a form this does not read fails the deploy job
instead of silently dropping a role from the trigger.
"""
import re
import sys

import yaml

NAME = re.compile(r"^[a-z0-9_]+$")
# Play keys that can apply roles or tasks this reader would not see.
UNREAD = ("tasks", "pre_tasks", "post_tasks", "handlers", "import_playbook", "include_playbook")


def roles_of(path):
    with open(path) as f:
        plays = yaml.safe_load(f)
    if not isinstance(plays, list) or not plays:
        raise ValueError("not a list of plays")
    roles = []
    for play in plays:
        if not isinstance(play, dict):
            raise ValueError(f"play is not a mapping: {play!r}")
        for key in UNREAD:
            if key in play:
                raise ValueError(f"play uses {key}:, which this reader does not resolve")
        entries = play.get("roles")
        if not isinstance(entries, list) or not entries:
            raise ValueError("play has no roles list")
        for entry in entries:
            if isinstance(entry, str):
                name = entry
            elif isinstance(entry, dict):
                name = entry.get("role", entry.get("name"))
            else:
                name = None
            if not isinstance(name, str) or not NAME.match(name):
                raise ValueError(f"role entry not resolvable to a plain role name: {entry!r}")
            roles.append(name)
    return roles


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: playbook-roles.py <playbook>")
    try:
        roles = roles_of(sys.argv[1])
    except (OSError, yaml.YAMLError, ValueError) as e:
        sys.exit(f"playbook-roles: {sys.argv[1]}: {e}")
    print("|".join(dict.fromkeys(roles)))


if __name__ == "__main__":
    main()
