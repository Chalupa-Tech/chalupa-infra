#!/usr/bin/env python3
"""Changelog entries as files: one Markdown file per change under changes/.

Two pull requests that each add lines under `## [Unreleased]` in CHANGELOG.md
conflict; two that each add a file do not (platform phase 174). An entry is
`changes/<name>.md`, named after its branch, and holds what would have been
written under `## [Unreleased]`: one or more `### ` sections. It belongs to one
pull request: a name main has or had is not used again (platform phase 212),
since a release deletes the file while a branch still writes in it. The release joins
the files under the new version's heading and deletes them, so CHANGELOG.md
reads as before. Lines under `[Unreleased]` still work beside them.

Everything is read from Git objects, never from the working tree: a symbolic
link, a directory or an executable has a mode of its own there. Anything in
changes/ that is not a plain entry is an error, and so stops the check that
found it and the release: an entry skipped quietly would be a change released
with no note.

  changelog.py check     the pull request has an entry (Enforce Changelog,
                         through pr_checks.py)
  changelog.py entries   print each entry waiting at HEAD, one per line
  changelog.py promote --version X.Y.Z --date YYYY-MM-DD
                         put what waits under a heading for that version, in
                         the working tree and the index, and delete the files

change_scope.py uses join() to know a promotion when it sees one.
How a repository moves to files: docs/changelog-entries.md.
"""

import argparse
import json
import os
import re
import subprocess
import sys

CHANGELOG = "CHANGELOG.md"
FOLDER = "changes"
WITHDRAWN = "changelog-entry-withdrawn"
NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*\.md")
# A version's heading as join() writes it.
CUT_RE = re.compile(r"^## \[([0-9]+\.[0-9]+\.[0-9]+)\] - (\S+)$", re.M)
# Headings, as the release workflow finds them: any blanks after the ##.
UNRELEASED_RE = re.compile(r"^##[ \t]+\[Unreleased\][^\n]*$", re.M)
SECTION_RE = re.compile(r"^##[ \t]+\[", re.M)
VERSION_RE = re.compile(r"^##[ \t]+\[([0-9]+\.[0-9]+\.[0-9]+)\]", re.M)


class Bad(Exception):
    """Something that is not a changelog, or not an entry."""


def git(*args):
    p = subprocess.run(["git", *args], capture_output=True)
    if p.returncode != 0:
        raise Bad(f"git {' '.join(args)}: {p.stderr.decode(errors='replace').strip()}")
    return p.stdout


def tree(rev, path=""):
    """{name: (mode, object id)} of one directory at a revision."""
    out = {}
    for item in filter(None, git("ls-tree", "-z", f"{rev}:{path}").split(b"\0")):
        meta, name = item.split(b"\t", 1)
        mode, _, oid = meta.decode().split()
        out[name.decode("utf-8", "surrogateescape")] = (mode, oid)
    return out


def text_of(oid, path):
    try:
        text = git("cat-file", "blob", oid).decode("utf-8")
    except UnicodeDecodeError:
        raise Bad(f"{path} is not UTF-8 text.") from None
    if "\0" in text:
        raise Bad(f"{path} holds a NUL byte, so it is not text.")
    return text


def text_at(rev, path):
    return text_of(f"{rev}:{path}", path)


def says_something(text):
    """Whether there is a line that is neither blank nor a heading."""
    return any(line.strip() and not line.startswith("#") for line in text.split("\n"))


def read_changelog(rev):
    mode, oid = tree(rev).get(CHANGELOG, (None, None))
    if mode not in ("100644", "100755"):
        raise Bad(f"{CHANGELOG} must be a regular file.")
    return text_of(oid, CHANGELOG)


def read_entries(rev):
    """{path: text} of every entry at a revision, by name. Raises on anything
    in changes/ that is not one."""
    mode, _ = tree(rev).get(FOLDER, (None, None))
    if mode is None:
        return {}
    if mode != "040000":
        raise Bad(f"{FOLDER} must be a directory of changelog entries.")
    out = {}
    for name, (mode, oid) in sorted(tree(rev, FOLDER).items()):
        path = f"{FOLDER}/{name}"
        if mode != "100644":
            raise Bad(f"{path!r} must be a plain file, not a directory, a link or an executable.")
        if not NAME_RE.fullmatch(name):
            raise Bad(f"{path!r} is not an entry's name: letters, digits, '.', '_' and '-', ending in .md.")
        text = text_of(oid, path)
        if "\r" in text:
            raise Bad(f"{path} has carriage returns: save it with LF line ends.")
        if not says_something(text):
            raise Bad(f"{path} is empty, or has headings alone.")
        # Joined entries follow each other: text above the first `### ` would
        # land in the section before it, and a `## ` would end the version's.
        if not re.match(r"### +\S", text.lstrip("\n")):
            raise Bad(f"{path} must start with a section, such as '### Added'.")
        if re.search(r"^##([ \t]|$)", text, re.M):
            raise Bad(f"{path} has a '##' heading, or a line in a code block that reads as one: use '###' or deeper.")
        out[path] = text
    return out


def join(changelog, entries, version, date):
    """CHANGELOG.md with a heading for `version` over what waits: first the
    lines under [Unreleased], then each entry in the order of its name."""
    if entries and version in VERSION_RE.findall(changelog):
        raise Bad(f"{CHANGELOG} already has a section for {version}.")
    heading = f"## [Unreleased]\n\n## [{version}] - {date}"
    m = UNRELEASED_RE.search(changelog)
    if m:
        head, rest = changelog[: m.start()], changelog[m.end() :]
    else:
        # A release cut by hand can leave no [Unreleased] heading behind.
        m = SECTION_RE.search(changelog)
        if not m or not entries:
            raise Bad(f"{CHANGELOG} has no '## [Unreleased]' heading.")
        head, rest = changelog[: m.start()], "\n\n" + changelog[m.start() :]
    if not entries:
        return head + heading + rest
    m = SECTION_RE.search(rest)
    waiting, older = (rest[: m.start()], rest[m.start() :]) if m else (rest, "")
    parts = [heading] + ([waiting.strip("\n")] if waiting.strip() else [])
    parts += [text.strip("\n") for text in entries.values()]
    return head + "\n\n".join(parts) + "\n" + (f"\n{older}" if older else "")


def unreleased(changelog):
    """The non-blank lines under [Unreleased]."""
    out, inside = [], False
    for line in changelog.split("\n"):
        if SECTION_RE.match(line):
            inside = bool(UNRELEASED_RE.match(line))
        elif inside and line.strip():
            out.append(line)
    return out


def newest(changelog):
    """(version, text) of the newest version's section, or (None, "")."""
    m = VERSION_RE.search(changelog)
    if not m:
        return None, ""
    end = SECTION_RE.search(changelog, m.end())
    return m[1], changelog[m.end() : end.start() if end else len(changelog)].partition("\n")[2]


def released(path, text, rev):
    """The versions whose release took this entry, with this text, up to `rev`.
    From the commits that deleted it, not from a search of CHANGELOG.md: another
    entry can say the same, and a note can be reworded there."""
    log = ("log", "--full-history", "--format=%H", "--no-renames", "--diff-filter=D", rev, "--", path)
    out = set()
    for commit in git(*log).decode().split():
        if text_at(f"{commit}^", path) == text:
            before, after = read_changelog(f"{commit}^"), read_changelog(commit)
            version, notes = newest(after)
            # Its release cut a version, or a PR moved it under the one that waits.
            if version and version != newest(before)[0] or text.strip("\n") in notes:
                out.add(version)
    return out


def is_promotion(before, entries, now):
    """Whether `now` is, to the letter, what the release makes of these."""
    cut = CUT_RE.search(now)
    try:
        return bool(cut) and now == join(before, entries, *cut.groups())
    except Bad:
        return False


# --- the pull request's check ----------------------------------------------


def paths(rev):
    """Every path at or under changes/ at a revision, as `git diff` names them."""
    out = git("ls-tree", "-r", "-z", "--name-only", rev, "--", FOLDER)
    return {p for p in out.decode("utf-8", "surrogateescape").split("\0") if p}


def in_history(rev, what):
    """Every path under changes/ that a commit up to `rev` added (A) or deleted (D)."""
    if git("rev-parse", "--is-shallow-repository").strip() == b"true":
        raise Bad(f"This checkout has part of the history alone, so what {FOLDER}/ had is not known: fetch all of it.")
    log = ("log", "--full-history", "--format=", "--name-only", "-z", "--no-renames", f"--diff-filter={what}")
    return {p for p in git(*log, rev, "--", FOLDER).decode("utf-8", "surrogateescape").split("\0") if p}


def own_entry(branch, used):
    """The entry's path for a pull request of this branch: the branch's name, or
    for a later pull request of it the name with the first free number. Git
    allows no '..' in a branch's name, so no branch is called that itself. (`a/b`
    and `a-b` give the same name: the second to merge is refused, or conflicts.)"""
    name = f"{FOLDER}/{re.sub(r'[^A-Za-z0-9._-]+', '-', branch).strip('-._') or 'entry'}"
    path, n = f"{name}.md", 1
    while path in used:
        n += 1
        path = f"{name}..{n}.md"
    return path


def carried(base):
    """Entries of main that the branch of a test merge has from elsewhere than
    main: an earlier pull request's, squashed there. They are in no diff while
    main has them, and once a release deletes them the merge adds them again."""
    parents = git("rev-list", "--parents", "-n", "1", "HEAD").decode().split()[1:]
    if len(parents) < 2 or parents[0] != base:
        return []
    fork = git("merge-base", base, parents[1]).decode().strip()
    return sorted((paths(parents[1]) & paths(base)) - paths(fork))


def base_of(base_ref):
    """What the pull request is judged against. The test merge commit's first
    parent is the base tip that commit was built on, so a rerun or a queued run
    judges the same tree whatever merged since. On a branch, whose own merges
    of the base have the branch as first parent, it is the merge base."""
    base = f"origin/{base_ref}"
    parents = git("rev-list", "--parents", "-n", "1", "HEAD").decode().split()[1:]
    if len(parents) > 1 and git("merge-base", parents[0], base).decode().strip() == parents[0]:
        return parents[0]
    return git("merge-base", base, "HEAD").decode().strip()


def check(base, files, release_gate, labels, branch):
    """What Enforce Changelog says of HEAD; raises Bad when it fails.

    `files`: the repository has moved, so an entry is a file of this pull
    request's own, named after the branch. Elsewhere one is refused: a
    repository whose release does not read changes/ would lose it."""
    # --no-renames lists both sides of a move, so a file moved into .github/
    # still counts as a change to its old path.
    changed = [
        p
        for p in git("diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", base, "HEAD")
        .decode("utf-8", "surrogateescape")
        .split("\0")
        if p
    ]
    old = carried(base) if files else []
    if old:
        raise Bad(
            f"This PR's branch has {', '.join(old)} from before main had it, so after a release the merge would "
            "add it again, and its note would stand in two versions. Merge main into the branch."
        )
    changed = [p for p in changed if not p.startswith(".github/") and p != ".gitignore"]
    if not changed:
        return "Only CI/config files changed, skipping changelog requirement."

    before_there, now_there = paths(base), paths("HEAD")
    if not files and any(p in now_there for p in changed):
        raise Bad(
            f"This repository's entries go under '## [Unreleased]' in {CHANGELOG}, not in {FOLDER}/ "
            "(its CI does not set changelog_files)."
        )
    if not files and CHANGELOG not in changed:
        raise Bad(f"{CHANGELOG} must be modified in every PR.")

    now = read_changelog("HEAD")
    try:
        before = read_changelog(base)
    except Bad:
        before = ""
    added = [line for line in unreleased(now) if line not in unreleased(before)]
    others = [p for p in changed if p != CHANGELOG and not p.startswith(f"{FOLDER}/")]
    # The version the release tags next: the newest one, while it has no tag.
    version, notes = newest(now)
    if version and git("tag", "-l", f"v{version}"):
        version, notes = None, ""

    # A waiting entry leaves only for that version's notes.
    # Each needs a place of its own there, the longest first: one can say all of another.
    # With the label none is read: it is also how a file that is no text leaves main.
    gone = [] if WITHDRAWN in labels else [p for p in changed if p in before_there - now_there]
    if gone and files and is_promotion(before, read_entries(base), now):
        gone = []
    lost = []
    for p in sorted(gone, key=lambda p: -len(text_at(base, p))):
        if (text := text_at(base, p).strip("\n")) in notes:
            notes = notes.replace(text, "", 1)
        else:
            lost.append(p)
    if lost:
        raise Bad(
            f"This PR deletes {', '.join(lost)}, and the text is not under a version of {CHANGELOG} "
            "that waits for its tag: the change would be released without its note. Put the text back, or, to "
            f"withdraw it on purpose, label the PR '{WITHDRAWN}'."
        )

    mine = False
    if files:
        entries = read_entries("HEAD")
        used = before_there | in_history(base, "A")
        own = own_entry(branch, used)
        mine = own in entries
        # Undoing a release puts its entries back, and takes its version out.
        undone = set(VERSION_RE.findall(before)) - set(VERSION_RE.findall(now))
        back = {p for p in entries if undone and p not in before_there and released(p, entries[p], base) & undone}
        taken = [p for p in changed if p in used and p in entries and p not in back]
        if taken:
            raise Bad(
                f"This PR writes in {', '.join(taken)}, which main has or had: an entry belongs to one PR, and a "
                f"release deletes it. Put this PR's own note, a correction too, in {own}. Leave the other as main "
                "has it now: unchanged, or deleted if main no longer has it."
            )
        # Another PR's entry, from a branch this one was cut from: once that PR
        # is merged and released, this one would add the file again.
        extra = [p for p in changed if p in entries and p not in used and p != own]
        if extra:
            raise Bad(
                f"This PR adds {', '.join(extra)}: its one entry is {own}. Move this PR's own note there, and delete "
                "the file of another PR from this branch."
            )
        # A merge would see the old file renamed, and conflict with a release that deletes it.
        moves = git("diff", "--name-status", "-z", "-M", "--diff-filter=R", "--no-ext-diff", base, "HEAD").split(b"\0")
        renamed = [
            new.decode(errors="replace")
            for old, new in zip(moves[1::3], moves[2::3], strict=True)
            if old.startswith(b"changes/")
        ]
        if renamed:
            raise Bad(
                f"This PR withdraws an entry and adds a file much like it, {', '.join(renamed)}: Git takes that for "
                "a rename, which conflicts with a release. Withdraw the one in a PR of its own."
            )
        if added:
            raise Bad(
                f"This PR adds lines under '## [Unreleased]' in {CHANGELOG}, which conflict with every other "
                f"PR that does. Move them to a file of their own in {FOLDER}/."
            )
        if version and version not in VERSION_RE.findall(before) and entries:
            raise Bad(
                f"This PR adds version {version} to {CHANGELOG} and leaves {len(entries)} waiting in {FOLDER}/ "
                f"({', '.join(entries)}): the release would not name them. Move them under the version."
            )
        # A version is cut in a PR that changes nothing else, so there is no
        # other way for a change to be noted.
        if others and not mine:
            raise Bad(
                f"Every PR needs a changelog entry of its own: add {own}, starting with a section such as '### Added'."
            )
    if release_gate and (added or mine) and "release-deferred" not in labels:
        here = "" if files else "Put it under a numbered '## [X.Y.Z] - YYYY-MM-DD' heading in this PR. "
        raise Bad(
            f"This PR adds a changelog entry that waits for a release, and does not cut one. {here}"
            "Label the PR 'release-deferred' if the entry is to wait on purpose."
        )
    return f"Changelog: {own if mine else CHANGELOG}."


def check_env(env):
    """check() with what the workflow's step sets."""
    return check(
        base_of(env["BASE_REF"]),
        env["CHANGELOG_FILES"] == "true",
        env["RELEASE_GATE"] == "true",
        json.loads(env["PR_LABELS"]) or [],
        env.get("GITHUB_HEAD_REF", ""),
    )


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="command", required=True)
    sub.add_parser("check")
    sub.add_parser("entries")
    p = sub.add_parser("promote")
    p.add_argument("--version", required=True)
    p.add_argument("--date", required=True)
    args = ap.parse_args(argv)
    try:
        if args.command == "check":
            print(check_env(os.environ))
        elif args.command == "entries":
            print("".join(f"{path}\n" for path in read_entries("HEAD")), end="")
        else:
            # It writes what HEAD holds, so an edit not committed would be lost.
            if git("status", "--porcelain", "--", CHANGELOG, FOLDER):
                raise Bad(f"{CHANGELOG} or {FOLDER}/ has changes that are not committed.")
            entries = read_entries("HEAD")
            changelog = read_changelog("HEAD")
            # The check keeps these out; a PR merged without its check can bring one.
            gone, versions = in_history("HEAD", "D"), set(VERSION_RE.findall(changelog))
            twice = [p for p in entries if p in gone and released(p, entries[p], "HEAD") & versions]
            if twice:
                raise Bad(
                    f"{', '.join(twice)} came back after a release took it, and {CHANGELOG} has its text: the notes "
                    f"would name it twice. Delete it in a PR labelled '{WITHDRAWN}'."
                )
            text = join(changelog, entries, args.version, args.date)
            with open(CHANGELOG, "w", encoding="utf-8", newline="") as f:
                f.write(text)
            git("add", "--", CHANGELOG)
            if entries:
                git("rm", "-q", "--", *entries)
    except Bad as e:
        print(f"::error::{e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
