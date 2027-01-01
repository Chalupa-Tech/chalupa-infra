#!/usr/bin/env python3
"""The rig's image is fetched where and when the monthly ranking needs it (platform phase 199).

Renders k8s/apps/ranking-rig and checks that there is one rig-image-fetch
CronJob for each node rig-monthly may use, that it pulls the image rig-monthly
runs and asks the registry each time, and that it runs on the day before the ranking's first day in
every month of ten years.

And that a release of the rig leaves the live ranking alone (platform phase 208):
another image.tag changes every other Job's image and not rig-monthly's or the
fetches', monthly.version changes those and no other, and the chart asks for it.

Needs helm and python3 with PyYAML. No cluster, no network.
"""

import datetime
import json
import os
import pathlib
import re
import subprocess
import tempfile

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHART = ROOT / "k8s/apps/ranking-rig"


def render(*settings):
    args = [a for s in settings for a in ("--set", s)]
    return subprocess.run(["helm", "template", "rig", str(CHART), *args], capture_output=True, text=True)


def cronjobs(*settings):
    out = render(*settings)
    assert out.returncode == 0, out.stderr
    return {d["metadata"]["name"]: d["spec"] for d in yaml.safe_load_all(out.stdout) if d and d["kind"] == "CronJob"}


jobs = cronjobs()
monthly = jobs["rig-monthly"]
ranking = monthly["jobTemplate"]["spec"]["template"]["spec"]
(rig,) = ranking["containers"]

# The three nodes the selector matches on the cluster (2026-12-30); no file here holds their labels.
NODES = {"dpi1", "dpi2", "dpi3"}
assert ranking["nodeSelector"] == {"compute-class": "pi5", "topology.kubernetes.io/zone": "site-dpi"}, (
    "the ranking's nodes changed: fetch there too"
)
fetches = {n: j for n, j in jobs.items() if n.startswith("rig-image-fetch")}
assert set(fetches) == {f"rig-image-fetch-{n}" for n in NODES}, sorted(fetches)


def days(field):
    low, _, high = field.partition("-")
    return set(range(int(low), int(high or low) + 1))


for node in sorted(NODES):
    fetch = fetches[f"rig-image-fetch-{node}"]
    job = fetch["jobTemplate"]["spec"]
    pod = job["template"]["spec"]
    (box,) = pod["containers"]
    assert not fetch.get("suspend"), "the fetch is suspended"
    assert box["image"] == rig["image"], (box["image"], rig["image"])
    assert box["imagePullPolicy"] == "Always", "a node that has the image would hide a registry that is down"
    assert pod["nodeSelector"] == {"kubernetes.io/hostname": node} and "affinity" not in pod, pod
    assert "app.kubernetes.io/part-of" not in job["template"]["metadata"]["labels"], (
        "rig pods would follow the fetch pods"
    )
    assert job["activeDeadlineSeconds"] and job["backoffLimit"] == 0, "a pull that fails has to end as a failed Job"
    assert fetch["timeZone"] == monthly["timeZone"]
    minute, hour, day, month, weekday = fetch["schedule"].split()
    assert (month, weekday) == ("*", "*") and minute.isdigit() and hour.isdigit(), fetch["schedule"]
    first = min(days(monthly["schedule"].split()[2]))
    for n in range(120):
        need = datetime.date(2027 + n // 12, n % 12 + 1, first)
        assert (need - datetime.timedelta(days=1)).day in days(day), ("no fetch the day before", need)
print("PASS: rig-monthly's image is pulled on each of its three nodes the day before, in 120 months")


def without_image(spec):
    """The CronJob with its image taken out, and the image's version, with its digest when it has one."""
    spec = json.loads(json.dumps(spec))
    (box,) = spec["jobTemplate"]["spec"]["template"]["spec"]["containers"]
    image = box.pop("image")
    for env in box.get("env") or []:
        if env["name"] == "RIG_IMAGE":  # what the program compares with its plan: always the image that runs
            assert env.pop("value") == image, env
    return spec, image.partition(":")[2]


# With a plan approved the same holds of its rehearsal, and the digest stays through a change of either version.
DIGEST = "sha256:" + "ab" * 32
REHEARSAL = "rig-rehearse-" + "cd" * 6
PLANNED = ("monthly.version=v0.29.0", "monthly.plan=" + "cd" * 32, "monthly.digest=" + DIGEST)
values = yaml.safe_load((CHART / "values.yaml").read_text())
for settings, version, digest in (
    (("monthly.plan=", "monthly.digest="), values["monthly"]["version"], ""),
    (PLANNED, "v0.29.0", "@" + DIGEST),
):
    before = cronjobs(*settings)
    live = {"rig-monthly", *fetches} | ({REHEARSAL} if digest else set())
    assert live <= set(before) and any(n.startswith("rig-rehearse") for n in before) == bool(digest), sorted(before)
    for setting, moved in (("image.tag", set(before) - live), ("monthly.version", live)):
        after = cronjobs(*settings, f"{setting}=v99.0.0")
        assert set(after) == set(before), setting
        for name, spec in before.items():
            was, old = without_image(spec)
            now, new = without_image(after[name])
            assert now == was, (setting, name, "changed more than its image")
            assert old == (version + digest if name in live else values["image"]["tag"]), (name, old)
            assert new == ("v99.0.0" + (digest if name in live else "") if name in moved else old), (setting, name, new)
# Left out or no release's name, it is refused: image.tag would not stand in for it unseen.
for wrong in ("null", "", "latest", "0.25.0", "v0.25"):
    out = render(f"monthly.version={wrong}")
    assert out.returncode and "monthly.version is the release that records the month" in out.stderr, (wrong, out.stderr)
# What is run on the release's image takes it from a Job that has it (scripts/fw1/run.py).
image_of = re.search(r'^IMAGE_OF = "([a-z0-9-]+)"', (ROOT / "scripts/fw1/run.py").read_text(), re.M)[1]
assert image_of in set(jobs) - {"rig-monthly", *(n for n in jobs if n.startswith("rig-rehearse")), *fetches}, image_of
# The release's deploy step (release-reusable.yml) refuses a values file with two of these lines.
lines = [line for line in (CHART / "values.yaml").read_text().splitlines() if line.startswith("  tag:")]
assert len(lines) == 1, lines
print("PASS: a release moves every rig Job but the live ranking, which moves by monthly.version alone")


# The registry gate takes a digest only when it is the one the registry has for that version (data-estate phase 30).
gate = yaml.safe_load((ROOT / ".github/workflows/image-tag-existence-gate.yml").read_text())
(steps,) = [j["steps"] for j in gate["jobs"].values()]
(verify,) = [s["run"] for s in steps if s.get("name") == "Verify each tag exists in Gitea"]
STUB = """#!/usr/bin/env bash
printf '%s\\n' "$@" >"$SEEN"
while [ $# -gt 0 ]; do [ "$1" = -D ] && printf 'HTTP/2 200\\r\\nDocker-Content-Digest: %s\\r\\n' "$HAS" >"$2"; shift; done
printf %s "$STATUS"
"""
with tempfile.TemporaryDirectory() as folder:
    stub = pathlib.Path(folder, "curl")
    stub.write_text(STUB)
    stub.chmod(0o755)
    for has, asked, status, passes in (
        (DIGEST, DIGEST, "200", True),
        (DIGEST, "", "200", True),
        ("sha256:" + "cd" * 32, DIGEST, "200", False),
        ("", DIGEST, "200", False),
        (DIGEST, DIGEST, "404", False),
    ):
        pathlib.Path(folder, "tuples").write_text(f"f|gitea.tailbecff0.ts.net|o/rig|v1.0.0|{asked}\n")
        env = {**os.environ, "PATH": folder + ":" + os.environ["PATH"], "HAS": has, "STATUS": status, "TMPDIR": folder}
        env["SEEN"] = folder + "/seen"
        env |= {"GITEA_USER": "u", "GITEA_PASS": "p", "TUPLES_FILE": folder + "/tuples"}
        out = subprocess.run(["bash", "-c", verify], env=env, capture_output=True, text=True)
        assert (out.returncode == 0) == passes, (has, asked, status, out.stdout, out.stderr)
        # Asked by the version, for the digest of the whole image and not of one machine type's part.
        seen = pathlib.Path(folder, "seen").read_text().splitlines()
        assert seen[-1] == "https://gitea.tailbecff0.ts.net/v2/o/rig/manifests/v1.0.0", seen
        assert "Accept: application/vnd.oci.image.index.v1+json" in seen, seen
print("PASS: monthly.digest is the registry's for monthly.version, or the gate is red")

# And the step before it hands that one the digest, also when the digest alone has changed.
(collect,) = [s["run"] for s in steps if s.get("id") == "collect"]
collect = collect.replace("${{ github.base_ref }}", "main")
collect = collect.replace("$(mktemp)", '$(mktemp "$TMPDIR/tuples.XXXXXX")')  # macOS: a bare one ignores TMPDIR
assert "${{" not in collect, collect
FILE = "k8s/apps/ranking-rig/values.yaml"
with tempfile.TemporaryDirectory() as folder:
    repo = pathlib.Path(folder, "repo")
    (repo / FILE).parent.mkdir(parents=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env |= {"TMPDIR": folder, "GITHUB_OUTPUT": folder + "/output", "GIT_CONFIG_GLOBAL": "/dev/null"}

    def git(*args):
        who = ("-c", "user.name=t", "-c", "user.email=t@example.invalid")
        subprocess.run(["git", *who, *args], cwd=repo, env=env, check=True, capture_output=True)

    def commit(version, plan, digest):
        image = {"registry": "gitea.tailbecff0.ts.net", "repository": "o/rig", "tag": "v1.0.0"}
        text = yaml.safe_dump({"image": image, "monthly": {"version": version, "plan": plan, "digest": digest}})
        (repo / FILE).write_text(text)
        git("add", "-A")
        git("commit", "-q", "-m", "x")

    git("init", "-q", "-b", "work")
    commit("v1.0.0", "", "")
    for version, digest, asked in (
        ("v1.0.1", "", [f"{FILE}|gitea.tailbecff0.ts.net|o/rig|v1.0.1|"]),
        ("v1.1.0", DIGEST, [f"{FILE}|gitea.tailbecff0.ts.net|o/rig|v1.1.0|{DIGEST}"]),
        ("v1.1.0", "sha256:" + "cd" * 32, [f"{FILE}|gitea.tailbecff0.ts.net|o/rig|v1.1.0|sha256:{'cd' * 32}"]),
        ("v1.1.0", "sha256:cd", None),
    ):
        git("update-ref", "refs/remotes/origin/main", "HEAD")
        commit(version, "cd" * 32, digest)
        pathlib.Path(folder, "output").write_text("")
        out = subprocess.run(["bash", "-c", collect], cwd=repo, env=env, capture_output=True, text=True)
        assert (out.returncode == 0) == (asked is not None), (version, digest, out.stdout, out.stderr)
        if asked is not None:
            output = pathlib.Path(folder, "output").read_text()
            (path,) = re.findall(r"^tuples_file=(.+)$", output, re.M)
            assert re.findall(r"^tuple_count=(.+)$", output, re.M) == [str(len(asked))], output
            assert pathlib.Path(path).read_text().splitlines() == asked, (version, digest, out.stdout)
(step,) = [s for s in steps if s.get("name") == "Verify each tag exists in Gitea"]
some = "steps.collect.outputs.tuple_count != '0' && steps.collect.outputs.tuple_count != ''"
assert step["if"] == some and step["env"]["TUPLES_FILE"] == "${{ steps.collect.outputs.tuples_file }}", step
print("PASS: the gate asks for the digest whenever the version or the digest has changed")
