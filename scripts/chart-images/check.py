#!/usr/bin/env python3
"""Fails when an app chart runs one of our images other than its release image.

release-reusable.yml moves one tag per chart, image.tag. A second image of
ours, or the release image on another tag, is not moved by a release and falls
behind. A service with more than one program builds them all into its one image
and picks one with the container's `command`.

The chart is rendered with its own values, and again with image.tag replaced
as a release would replace it, so that a tag written out by hand is caught even
while it equals today's. Every `image:` string in the second result is checked.
A template that the chart's values switch off is not seen.

Usage: check.py CHART_DIR...
"""
import os
import re
import subprocess
import sys

import yaml

OWN = re.compile(r"(^|/)chalupa-tech/")
NEXT_TAG = "v0.0.0-next-release"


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


def own_images(chart, *helm_args):
    run = subprocess.run(["helm", "template", "check", chart, *helm_args], capture_output=True, text=True)
    if run.returncode != 0:
        raise RuntimeError(f"helm template failed: {run.stderr.strip()}")
    return {ref for doc in yaml.safe_load_all(run.stdout) for ref in images(doc) if OWN.search(ref)}


def release_repository(chart):
    """registry/repository of the image a release moves, or None."""
    path = os.path.join(chart, "values.yaml")
    if not os.path.exists(path):
        return None
    with open(path) as f:
        values = yaml.safe_load(f)
    image = values.get("image") if isinstance(values, dict) else None
    if not isinstance(image, dict) or not all(image.get(k) for k in ("registry", "repository", "tag")):
        return None
    return f"{image['registry']}/{image['repository']}"


def problems(chart):
    try:
        own = own_images(chart)
        if not own:
            return []
        repository = release_repository(chart)
        if repository is None:
            return [f"runs {ref}, but values.yaml does not set image.registry, .repository and .tag" for ref in sorted(own)]
        expected = f"{repository}:{NEXT_TAG}"
        moved = own_images(chart, "--set-string", f"image.tag={NEXT_TAG}")
    except RuntimeError as err:
        return [str(err)]
    return [f"after a release of {NEXT_TAG} still runs {ref}, not {expected}" for ref in sorted(moved - {expected})]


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
