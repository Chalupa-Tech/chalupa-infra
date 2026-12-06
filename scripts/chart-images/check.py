#!/usr/bin/env python3
"""Fails when an app chart runs one of our images other than its release image.

release-reusable.yml moves one tag per chart, image.tag. A second image of
ours, or the release image on another tag, is not moved by a release and falls
behind. A service with more than one program builds them all into its one image
and picks one with the container's `command`.

The chart is rendered with its own values, and every `image:` string in the
result is checked. A template that those values switch off is not seen.

Usage: check.py CHART_DIR...
"""
import os
import re
import subprocess
import sys

import yaml

OWN = re.compile(r"(^|/)chalupa-tech/")


def images(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "image" and isinstance(value, str):
                yield value
            else:
                yield from images(value)
    elif isinstance(node, list):
        for value in node:
            yield from images(value)


def release_image(chart):
    with open(os.path.join(chart, "values.yaml")) as f:
        image = (yaml.safe_load(f) or {}).get("image") or {}
    parts = [image.get(k) for k in ("registry", "repository", "tag")]
    return "{}/{}:{}".format(*parts) if all(parts) else None


def problems(chart):
    run = subprocess.run(["helm", "template", "check", chart], capture_output=True, text=True)
    if run.returncode != 0:
        return [f"helm template failed: {run.stderr.strip()}"]
    release = release_image(chart)
    own = {ref for doc in yaml.safe_load_all(run.stdout) for ref in images(doc) if OWN.search(ref)}
    expected = f"the release image {release}" if release else "set by image.registry, .repository and .tag"
    return [f"runs {ref}, which is not {expected}" for ref in sorted(own - {release})]


def main(charts):
    if not charts:
        print("usage: check.py CHART_DIR...", file=sys.stderr)
        return 2
    failed = False
    for chart in charts:
        found = problems(chart)
        for problem in found:
            print(f"::error::{chart}: {problem}")
        if not found:
            print(f"ok {chart}")
        failed = failed or bool(found)
    if failed:
        print("Build the program into the service's one image and select it with `command`.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
