#!/usr/bin/env python3
"""Fail on a literal value under a Grafana datasource's secureJsonData.

Every key under secureJsonData is a secret (a password, a token, a key), so
its value must be a reference, never the secret itself: a Grafana environment
reference (`${VAR}`, `$VAR`, `$__env{VAR}`, `$__file{PATH}`), or a Helm template
action (`{{ ... }}`). An empty value is allowed. Anything else is a literal,
and a literal in git is readable by everyone who can read the repository.

The datasource is usually a ConfigMap whose data holds YAML as a string, so
this reads text, not parsed YAML; it handles the block form and the one-line
and multi-line `{ "key": "value" }` form. Run from the repository root by
shared-rules.yml (Datasource Secrets); lint/test_check_datasource_secrets.py
holds the passing and failing fixtures.

Not covered: a `{{ .Values.x }}` whose value is a literal in a values file.
"""

import pathlib
import re
import sys

SCAN_ROOT = "k8s"
SUFFIXES = {".yaml", ".yml", ".tpl", ".json"}

HEADER = re.compile(
    r'^(?P<indent>\s*)(?:-\s+)?["\']?secureJsonData["\']?\s*:(?P<rest>.*)$'
)
PAIR = re.compile(r'^\s*(?P<key>"[^"]+"|\'[^\']+\'|[A-Za-z0-9_.\-]+)\s*:(?P<value>.*)$')
JSON_PAIR = re.compile(
    r'(?:"(?P<key>[^"]+)"|\'(?P<single>[^\']+)\'|(?P<bare>[A-Za-z_][\w.\-]*)(?=\s*:\s))\s*:\s*(?P<value>"(?:[^"\\]|\\.)*"|\'[^\']*\'|\$(?:__\w+)?\{[^}]*\}|\{\{.*?\}\}|[^,}\s][^,}]*)'
)
REFERENCE = re.compile(
    r"""^(
        \$\{[A-Za-z_][A-Za-z0-9_]*\}
      | \$[A-Za-z_][A-Za-z0-9_]*
      | \$__(?:env|file)\{[^}]+\}
      | \{\{.*\}\}
    )$""",
    re.VERBOSE,
)


def _unquote(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        return value[1:-1].strip(), True
    return value, False


def _is_literal(raw):
    """True when `raw` (the text after `key:`) is a value that is not a reference."""
    value, quoted = _unquote(raw)
    if not quoted:
        value = re.sub(r"\s+#.*$", "", value).strip()
    if value in ("", "null", "~"):
        return False
    if not quoted and value[0] in "|>":
        return True
    return REFERENCE.match(value) is None


def _indent(line):
    return len(line) - len(line.lstrip(" "))


INLINE_FLOW = re.compile(r'["\']?secureJsonData["\']?\s*:\s*(?:[&!]\S+\s+)*(?=\{)')


def _flow_literals(lines, i, column):
    """Literals in the `{...}` that starts at lines[i][column:]; returns them and the last line read."""
    depth, j, found = 0, i, []
    while j < len(lines):
        segment = lines[j][column:] if j == i else lines[j]
        for pair in JSON_PAIR.finditer(segment):
            if _is_literal(pair.group("value").rstrip(",")):
                found.append(
                    (
                        j + 1,
                        pair.group("key") or pair.group("single") or pair.group("bare"),
                    )
                )
        depth += segment.count("{") - segment.count("}")
        if depth <= 0:
            break
        j += 1
    return found, j


def find_literals(text):
    """Return (line number, key) for each literal value under a secureJsonData."""
    found = []
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        if line.lstrip().startswith("#"):
            i += 1
            continue
        inline = INLINE_FLOW.search(line)
        if inline:
            # A flow mapping or JSON object: read until its braces balance.
            more, last = _flow_literals(lines, i, inline.end())
            found += more
            i = last + 1
            continue
        m = HEADER.match(line)
        if not m:
            i += 1
            continue
        # A comment, an anchor or a tag after the colon, and the block below it.
        rest = re.sub(r"(^|\s)#.*$", "", m.group("rest"))
        rest = re.sub(r"^(\s*[&!]\S+)+", "", rest).strip()
        if rest:
            # An alias, a template's output: nothing here says what it holds.
            if _is_literal(rest):
                found.append((i + 1, "(not a mapping this can read)"))
            i += 1
            continue
        base = len(m.group("indent")) + (2 if line.lstrip().startswith("- ") else 0)
        j = i + 1
        while j < len(lines):
            nxt = lines[j]
            if nxt.strip() and not nxt.lstrip().startswith("#"):
                if _indent(nxt) <= base:
                    break
                pair = PAIR.match(nxt)
                if pair and _is_literal(pair.group("value")):
                    found.append((j + 1, pair.group("key").strip("\"'")))
            j += 1
        i = j
    return found


def scanned(root):
    """The files this reads."""
    return [
        p
        for p in sorted((pathlib.Path(root) / SCAN_ROOT).rglob("*"))
        if p.suffix in SUFFIXES and p.is_file()
    ]


def problems(root):
    root = pathlib.Path(root)
    found = []
    for path in scanned(root):
        text = path.read_text(errors="replace")
        if "secureJsonData" not in text:
            continue
        for number, key in find_literals(text):
            found.append((str(path.relative_to(root)), number, key))
    return found


def main():
    count = len(scanned("."))
    print(f"datasource secrets: read {count} files")
    if not count:
        print("::error::datasource secrets: no file was read")
        return 1
    found = problems(".")
    for path, number, key in found:
        # The value is never printed: the report itself must not leak it.
        print(
            f"::error file={path},line={number}::secureJsonData.{key} is a literal; "
            "read it from a Secret through an environment variable "
            "(docs/runbooks/grafana-database-password.md)"
        )
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
