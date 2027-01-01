#!/usr/bin/env python3
"""Print every role a playbook applies, joined by '|', for deploy-infra's trigger.

Follows each role's meta/main.yml dependencies and the include_role or
import_role calls in its tasks, recursively. Exits non-zero on anything it
cannot resolve to exact role names, so a playbook or role rewritten into a
form this does not read fails the deploy job instead of silently dropping a
role from the trigger.
"""

import os
import re
import sys

import yaml

NAME = re.compile(r"^[a-z0-9_]+$")
# Play keys that can apply roles or tasks this reader would not see.
UNREAD = ("tasks", "pre_tasks", "post_tasks", "handlers", "import_playbook", "include_playbook")
ROLE_CALLS = ("include_role", "import_role", "ansible.builtin.include_role", "ansible.builtin.import_role")
# Keys whose value is a list of nested tasks.
NESTED = ("block", "rescue", "always")


def role_name(entry):
    """The plain name of a role entry (string, role:, or name:), or raise."""
    if isinstance(entry, str):
        name = entry
    elif isinstance(entry, dict):
        name = entry.get("role", entry.get("name"))
    else:
        name = None
    if not isinstance(name, str) or not NAME.match(name):
        raise ValueError(f"role entry not resolvable to a plain role name: {entry!r}")
    return name


def load(path):
    with open(path) as f:
        return yaml.safe_load(f)


def roles_called_in(tasks, where):
    """Role names from include_role/import_role in a task list, recursing into blocks."""
    found = []
    if tasks is None:
        return found
    if not isinstance(tasks, list):
        raise ValueError(f"{where}: not a task list")
    for task in tasks:
        if not isinstance(task, dict):
            raise ValueError(f"{where}: task is not a mapping: {task!r}")
        for key in ROLE_CALLS:
            if key in task:
                found.append(role_name(task[key]))
        for key in NESTED:
            if key in task:
                found.extend(roles_called_in(task[key], where))
    return found


def direct_deps(roles_dir, name):
    """Roles a role pulls in: meta dependencies and role calls in any task file."""
    root = os.path.join(roles_dir, name)
    if not os.path.isdir(root):
        raise ValueError(f"role {name} not found under {roles_dir}")
    deps = []
    for meta in ("main.yml", "main.yaml"):
        path = os.path.join(root, "meta", meta)
        if os.path.exists(path):
            data = load(path) or {}
            for entry in data.get("dependencies") or []:
                deps.append(role_name(entry))
    for sub in ("tasks", "handlers"):
        d = os.path.join(root, sub)
        if not os.path.isdir(d):
            continue
        for dirpath, _, files in os.walk(d):
            for f in sorted(files):
                if f.endswith((".yml", ".yaml")):
                    path = os.path.join(dirpath, f)
                    deps.extend(roles_called_in(load(path), path))
    return deps


def roles_of(path):
    plays = load(path)
    if not isinstance(plays, list) or not plays:
        raise ValueError("not a list of plays")
    roles_dir = os.path.join(os.path.dirname(os.path.abspath(path)), "..", "roles")
    order = []
    for play in plays:
        if not isinstance(play, dict):
            raise ValueError(f"play is not a mapping: {play!r}")
        for key in UNREAD:
            if key in play:
                raise ValueError(f"play uses {key}:, which this reader does not resolve")
        entries = play.get("roles")
        if not isinstance(entries, list) or not entries:
            raise ValueError("play has no roles list")
        order.extend(role_name(e) for e in entries)
    seen = []
    todo = list(order)
    while todo:
        name = todo.pop(0)
        if name in seen:
            continue
        seen.append(name)
        todo.extend(direct_deps(roles_dir, name))
    return seen


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: playbook-roles.py <playbook>")
    try:
        roles = roles_of(sys.argv[1])
    except (OSError, yaml.YAMLError, ValueError, AttributeError) as e:
        sys.exit(f"playbook-roles: {sys.argv[1]}: {e}")
    print("|".join(roles))


if __name__ == "__main__":
    main()
