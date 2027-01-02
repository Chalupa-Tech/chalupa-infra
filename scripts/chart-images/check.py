#!/usr/bin/env python3
"""Fails when an app chart runs one of our images other than its release image.

release-reusable.yml moves one tag per chart, image.tag. A second image of
ours, or the release image on another tag, is not moved by a release and falls
behind. A service with more than one program builds them all into its one image
and picks one with the container's `command`.

The chart is rendered with its own values, and again from a copy whose
values.yaml has been rewritten the way a release rewrites it, so that a tag
written out by hand is caught even while it equals today's. Every `image` and
`imageName` string in the second result is checked. A template that the chart's
values switch off is not seen.

One chart, LIVE_RANKING, holds some of its CronJobs on a version of their own,
monthly.version: the live monthly ranking moves after a rehearsal, not with a
release. rig-monthly, its nightly rehearsal and the fetch of its image on each of
imageFetch.nodes may run the release image on that version, by monthly.digest when
that is set. Nothing else may.

A base image (a directory of base-images/, such as cnpg-timescaledb, the
database's) is not a release image: no release moves it, and a chart pins it by
digest. It is allowed only so pinned.

Usage: check.py CHART_DIR...
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

OWN = re.compile(r"(^|/)chalupa-tech/")
# Later than any real version, so a template gated on the version stays on.
NEXT_TAG = "v9999.0.0"
# The sed in release-reusable.yml's "Update image tag" step.
RELEASE_LINE = re.compile(r"(?m)^  tag:.*")
ROOT = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
BASE_IMAGES = os.path.join(ROOT, "base-images")
# The chart whose monthly.version is allowed (platform phase 208), by its place: a name can be given twice.
LIVE_RANKING = os.path.join(ROOT, "k8s", "apps", "ranking-rig")
BASE_REF = re.compile(r"(?:^|/)chalupa-tech/([a-z0-9._-]+)(?::[A-Za-z0-9._-]+)?(@sha256:[0-9a-f]{64})?$")


def base_image(ref):
    """(is one of base-images/, is pinned by digest) for an image reference."""
    m = BASE_REF.search(ref)
    if not m or not os.path.isdir(os.path.join(BASE_IMAGES, m.group(1))):
        return False, False
    return True, bool(m.group(2))


def images(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key in ("image", "imageName") and isinstance(value, str):
                yield value
            else:
                yield from images(value)
    elif isinstance(node, list):
        for value in node:
            yield from images(value)


def live_ranking(chart):
    """(the CronJobs that may stay behind a release, the image they may run): none for any chart but LIVE_RANKING."""
    if os.path.realpath(chart) != LIVE_RANKING:
        return set(), None
    with open(os.path.join(chart, "values.yaml")) as f:
        values = yaml.safe_load(f)
    image = values["image"]
    plan = str(values["monthly"].get("plan") or "")[:12]
    names = {
        "rig-monthly",
        f"rig-rehearse-{plan}",
        *(f"rig-image-fetch-{node}" for node in values["imageFetch"]["nodes"]),
    }
    digest = values["monthly"].get("digest")
    held = f"{image['registry']}/{image['repository']}:{values['monthly']['version']}"
    return names, f"{held}@{digest}" if digest else held


def own_images(chart, held=(), held_image=None):
    """The chart's images of ours, but for held_image in the CronJobs named in held."""
    run = subprocess.run(["helm", "template", "check", chart], capture_output=True, text=True)
    if run.returncode != 0:
        raise RuntimeError(f"helm template failed: {run.stderr.strip()}")
    found = set()
    for doc in yaml.safe_load_all(run.stdout):
        of_held = bool(doc) and doc["kind"] == "CronJob" and doc["metadata"]["name"] in held
        found |= {ref for ref in images(doc) if OWN.search(ref) and not (of_held and ref == held_image)}
    return found


def image_values(chart):
    """The chart's image mapping if it names a release image, or None."""
    path = os.path.join(chart, "values.yaml")
    if not os.path.exists(path):
        return None
    with open(path) as f:
        values = yaml.safe_load(f)
    image = values.get("image") if isinstance(values, dict) else None
    if not isinstance(image, dict) or not all(image.get(k) for k in ("registry", "repository", "tag")):
        return None
    return image


def release(chart, into):
    """A copy of the chart as the release of NEXT_TAG would leave it."""
    copy = shutil.copytree(chart, os.path.join(into, "chart"))
    path = os.path.join(copy, "values.yaml")
    with open(path) as f:
        text = f.read()
    with open(path, "w") as f:
        f.write(RELEASE_LINE.sub(f"  tag: {NEXT_TAG}", text))
    return copy


def problems(chart):
    try:
        own = own_images(chart)
        base = {ref for ref in own if base_image(ref)[0]}
        unpinned = [
            f"runs the base image {ref}, which must be pinned by digest (@sha256:...)"
            for ref in sorted(base)
            if not base_image(ref)[1]
        ]
        if unpinned:
            return unpinned
        own -= base
        if not own:
            return []
        if image_values(chart) is None:
            return [
                f"runs {ref}, but values.yaml does not set image.registry, .repository and .tag" for ref in sorted(own)
            ]
        with tempfile.TemporaryDirectory() as tmp:
            released = release(chart, tmp)
            image = image_values(released)
            if image is None or image["tag"] != NEXT_TAG:
                return ["a release rewrites the `  tag:` lines of values.yaml, and that does not move image.tag"]
            expected = f"{image['registry']}/{image['repository']}:{NEXT_TAG}"
            held, held_image = live_ranking(chart)
            moved = {ref for ref in own_images(released, held, held_image) if not base_image(ref)[0]}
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
