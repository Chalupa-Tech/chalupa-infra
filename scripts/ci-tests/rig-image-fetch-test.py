#!/usr/bin/env python3
"""The rig's image is fetched where and when the monthly ranking needs it (platform phase 199).

Renders k8s/apps/ranking-rig and checks that there is one rig-image-fetch
CronJob for each node rig-monthly may use, that it pulls the image rig-monthly
runs and asks the registry each time, and that it runs on the day before the ranking's first day in
every month of ten years.

Needs helm and python3 with PyYAML. No cluster, no network.
"""

import datetime
import pathlib
import subprocess

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
out = subprocess.run(
    ["helm", "template", "rig", str(ROOT / "k8s/apps/ranking-rig")], stdout=subprocess.PIPE, text=True, check=True
).stdout
jobs = {d["metadata"]["name"]: d["spec"] for d in yaml.safe_load_all(out) if d and d["kind"] == "CronJob"}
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
