#!/usr/bin/env python3
"""The rig's image is fetched where and when the monthly ranking needs it (platform phase 199).

Renders k8s/apps/ranking-rig and checks that rig-image-fetch pulls the image
rig-monthly runs, asks the registry each time, puts one pod on each node
rig-monthly may use, and runs on the day before the ranking's first day in
every month of ten years.

Needs helm and python3 with PyYAML. No cluster, no network.
"""
import datetime
import pathlib
import subprocess

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
out = subprocess.run(["helm", "template", "rig", str(ROOT / "k8s/apps/ranking-rig")], stdout=subprocess.PIPE, text=True, check=True).stdout
jobs = {d["metadata"]["name"]: d["spec"] for d in yaml.safe_load_all(out) if d and d["kind"] == "CronJob"}
fetch, monthly = jobs["rig-image-fetch"], jobs["rig-monthly"]
job = fetch["jobTemplate"]["spec"]
pod, ranking = job["template"]["spec"], monthly["jobTemplate"]["spec"]["template"]["spec"]
(box,), (rig,) = pod["containers"], ranking["containers"]

assert not fetch.get("suspend"), "the fetch is suspended"
assert box["image"] == rig["image"], (box["image"], rig["image"])
assert box["imagePullPolicy"] == "Always", "a node that has the image would hide a registry that is down"
assert pod["nodeSelector"] == ranking["nodeSelector"], "the two may land on different nodes"
(apart,) = pod["affinity"]["podAntiAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]
labels = job["template"]["metadata"]["labels"]
assert apart["topologyKey"] == "kubernetes.io/hostname" and apart["labelSelector"]["matchLabels"].items() <= labels.items()
assert "app.kubernetes.io/part-of" not in labels, "rig pods would follow the fetch pods"
assert job["completions"] == job["parallelism"] == 3, "site-dpi has three pi5 nodes, dpi1 to dpi3"
assert job["activeDeadlineSeconds"] and job["backoffLimit"] == 0, "a pull that fails has to end as a failed Job"
assert fetch["timeZone"] == monthly["timeZone"]


def days(field):
    low, _, high = field.partition("-")
    return set(range(int(low), int(high or low) + 1))


minute, hour, day, month, weekday = fetch["schedule"].split()
assert (month, weekday) == ("*", "*") and minute.isdigit() and hour.isdigit(), fetch["schedule"]
first = min(days(monthly["schedule"].split()[2]))
for n in range(120):
    need = datetime.date(2027 + n // 12, n % 12 + 1, first)
    assert (need - datetime.timedelta(days=1)).day in days(day), ("no fetch the day before", need)
print("PASS: rig-image-fetch pulls rig-monthly's image on its three nodes the day before, in 120 months")
