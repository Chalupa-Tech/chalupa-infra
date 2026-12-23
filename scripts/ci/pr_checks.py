#!/usr/bin/env python3
"""Check a pull request's title and its changelog entry.

A step of the "Change Scope" job of go-ci-reusable.yml and
python-ci-reusable.yml, in the caller's checkout. The two were jobs of their
own: seconds of work each, billed a minute each on every run (platform
phase 130). A repository's branch protection requires their names, so
"Conventional PR Title" and "Enforce Changelog" are still jobs, which run, and
fail with the reason found here, only when the answer is not `ok`. Otherwise
they are skipped, which costs nothing and which a required check accepts.

It exits 0 whatever it finds, so that a bad title fails its own check and not
Change Scope, whose failure would run every heavy job again.

Writes to $GITHUB_OUTPUT, for `title` and `changelog`:
  <check>=ok|bad
  <check>_why=<the reason, on one line, escaped for a workflow command, and
               cut to MAX_WHY characters: it becomes an environment variable
               of the job that fails, and Linux starts no process with one over
               128 KiB. The whole reason is in this step's log.>

Environment: TITLE, and what changelog.py check reads.
"""
import os
import re
import sys
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # python3 -I leaves it out
import changelog

# release-reusable.yml reads the squash-merge subject (the PR title by default)
# for its conventional-commits prefix when it derives the next version: an
# untyped subject skips the release silently.
TYPES = ("feat", "fix", "chore", "docs", "ci", "test", "refactor", "perf", "build", "style", "revert")
SPACE = r"[ \t\r\n\f\v]"
TITLE_RE = re.compile(rf"(?:{'|'.join(TYPES)})(?:\([^)]+\))?!?:{SPACE}.+", re.S)
# The subject release-reusable.yml tells people to use for a manual release, as
# it reads it: a numeric version, optionally followed by a description.
RELEASE_RE = re.compile(rf"release:{SPACE}v[0-9]+\.[0-9]+\.[0-9]+(?:{SPACE}.*)?", re.S)


MAX_WHY = 4000


def title(env):
    got = env["TITLE"]
    if not (TITLE_RE.fullmatch(got) or RELEASE_RE.fullmatch(got)):
        raise changelog.Bad("PR title must follow Conventional Commits: <type>[(scope)][!]: <subject>\n"
                            f"Accepted types: {', '.join(TYPES)}\n"
                            "or, for a manual release: release: vX.Y.Z\n"
                            f"Got: {got}")
    return f"PR title OK: {got}"


def escape(text):
    """One line, as a workflow command's message is written."""
    # The runner also obeys `##[command]`, anywhere in a line.
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A").replace("##[", "# #[")


def main():
    for name, check in (("title", title), ("changelog", changelog.check_env)):
        lines = []
        try:
            print(escape(check(os.environ)))
            lines.append(f"{name}=ok")
        except Exception as e:  # noqa: BLE001 - one check's fault must not hide the other's answer
            if isinstance(e, changelog.Bad):
                why = str(e)
            else:
                traceback.print_exc()
                why = f"The check itself failed ({type(e).__name__}: {e}); see the Change Scope job."
            print(f"{name}: {escape(why)}")
            if len(why) > MAX_WHY:
                why = why[:MAX_WHY] + " ... (the rest is in the Change Scope job's log)"
            lines += [f"{name}=bad", f"{name}_why={escape(why)}"]
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8", errors="backslashreplace") as f:
            f.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
