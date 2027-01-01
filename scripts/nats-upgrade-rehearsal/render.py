#!/usr/bin/env python3
"""Writes what a NATS member mounts, from a copy of k8s/platform/nats, for the
upgrade rehearsal (run.sh). Needs helm and PyYAML, and downloads the chart.

Usage: render.py <chart dir> <out dir> [<the server's image tag, when not the chart's>]
Writes: image, env, memory, config/nats.conf, auth/auth.conf, auth/cluster.conf
"""
import importlib.util
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "nats_config_test", os.path.join(HERE, "..", "ci-tests", "nats-config-test.py"))
nats = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nats)


def main():
    chart, out, *tag = sys.argv[1:]
    subprocess.run(["helm", "dependency", "update", chart], check=True, stdout=subprocess.DEVNULL)
    docs = nats.render(chart, *(f"--set=nats.container.image.tag={t}" for t in tag))
    pod = nats.one(docs, "StatefulSet", "nats")["spec"]["template"]["spec"]
    server = next(c for c in pod["containers"] if c["name"] == "nats")
    files = {
        "image": server["image"],
        "memory": server["resources"]["limits"]["memory"].replace("Mi", "m"),
        "env": "".join(f"{e['name']}={e['value']}\n" for e in server["env"]
                       if "value" in e and e["name"] != "SERVER_NAME"),
    }
    secret = nats.one(docs, "ExternalSecret", "nats-auth")["spec"]
    values = {d["secretKey"]: nats.GOOD if d["remoteRef"]["property"] == "password" else "x"
              for d in secret["data"]}
    for name, text in nats.config_files(docs).items():
        if name == "nats.conf":
            files["config/nats.conf"] = text
        else:
            files[f"auth/{name}"] = nats.secret(out, text, values)
    for name, text in files.items():
        path = os.path.join(out, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
    print(os.path.basename(out), files["image"])


if __name__ == "__main__":
    main()
