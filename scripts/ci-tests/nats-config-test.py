#!/usr/bin/env python3
"""Checks the rendered NATS config (data-boundaries phase 3a).

Usage: scripts/ci-tests/nats-config-test.py [<dir with the chart's dependencies>]
Needs helm and python3 with PyYAML. Without the argument it downloads the
upstream chart (nats-io.github.io).

  - No `accounts` block, in the config or in the files it includes. A named
    account beside $G starts the server without JetStream in $G at its next
    restart, and every stream is in $G. A copy with such a block must fail.
  - The routes come only from the included file, so their password is never in
    the ConfigMap, and the Secret is mounted as a directory the reloader watches.
  - Nothing from OpenBao reaches a file unchecked, and the SecretStore uses the
    role Ansible writes.
  - The chart's list of logins, Ansible's (which creates and grants them) and
    the names Vector may use as a tag are the same.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CHART = os.path.join(ROOT, "k8s/platform/nats")
ANSIBLE = os.path.join(ROOT, "ansible/roles/openbao_setup/tasks/nats_logins_setup.yml")
CONFIG = "nats-config-logins"
VECTOR = os.path.join(ROOT, "k8s/platform/vector/values.yaml")
# `accounts` as a key at any depth, quoted or not, with or without a separator.
ACCOUNTS = re.compile(r"""(?mi)(?:^|[\s{,;])["']?accounts["']?\s*[:={]""")


def render(chart, *extra):
    out = subprocess.run(["helm", "template", "nats", chart, "-n", "nats", *extra],
                         check=True, capture_output=True, text=True).stdout
    return [d for d in yaml.safe_load_all(out) if d]


def one(docs, kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    assert len(found) == 1, f"{kind} {name}: found {len(found)}"
    return found[0]


def config_files(docs):
    """The server's config: nats.conf and the two files it includes."""
    files = {"nats.conf": one(docs, "ConfigMap", CONFIG)["data"]["nats.conf"]}
    files.update(one(docs, "ExternalSecret", "nats-auth")["spec"]["target"]["template"]["data"])
    return files


GOOD = "0123456789abcdef" * 4


def secret(tmp, template, values):
    """template as External Secrets renders it (Go templates with sprig, as Helm's
    tpl), or None when it refuses."""
    chart = os.path.join(tmp, "secret")
    os.makedirs(os.path.join(chart, "templates"), exist_ok=True)
    with open(os.path.join(chart, "Chart.yaml"), "w") as f:
        f.write("apiVersion: v2\nname: secret\nversion: 0.0.0\n")
    with open(os.path.join(chart, "templates", "t.yaml"), "w") as f:
        f.write('out: {{ tpl .Values.t (merge (dict "Template" .Template) .Values.v) | toJson }}\n')
    with open(os.path.join(chart, "values.yaml"), "w") as f:
        yaml.safe_dump({"t": template, "v": values}, f)
    run = subprocess.run(["helm", "template", "s", chart], capture_output=True, text=True)
    if run.returncode:
        assert "execution error" in run.stderr, run.stderr  # what `fail` prints
        return None
    return yaml.safe_load(run.stdout)["out"]


def secret_problems(tmp, docs):
    """Renders each file with the values its ExternalSecret reads. A bad value
    must change nothing in a file, or be refused."""
    out = []
    spec = one(docs, "ExternalSecret", "nats-auth")["spec"]
    values = {d["secretKey"]: GOOD if d["remoteRef"]["property"] == "password" else d["remoteRef"]["key"].split("/")[-1]
              for d in spec["data"]}
    for name, template in spec["target"]["template"]["data"].items():
        base = secret(tmp, template, values)
        if base is None:
            out.append(f"{name} refuses good logins")
            continue
        if name == "cluster.conf" and base.count(f"nats://cluster-route:{GOOD}@nats-") != 3:
            out.append("cluster.conf does not hold three routes with the login")
        bad = {"a line break": lambda v: v + "\n}", "a quote": lambda v: v[1:] + '"', "nothing": lambda v: ""}
        for what, spoil in bad.items():
            for key in [k for k in values if k in template]:
                got = secret(tmp, template, dict(values, **{key: spoil(values[key])}))
                if got not in (None, base):
                    out.append(f"{name} takes {key} with {what} in it")
            unnamed = {k: spoil(v) for k, v in values.items() if k not in template}
            if secret(tmp, template, dict(values, **unnamed)) != base:
                out.append(f"{name} takes a login it does not name, with {what} in it")
    for d in spec["data"]:
        if d["remoteRef"]["key"].endswith("/cluster-route") and d["remoteRef"].get("version") != "1":
            out.append(f"{d['secretKey']} is not pinned to version 1: a new one would reach the members by reload, which logs the old password")
    return out


def role_problems(docs):
    """The OpenBao role Ansible writes is the one the SecretStore logs in with."""
    with open(ANSIBLE) as f:
        role = [t["ansible.builtin.uri"] for t in yaml.safe_load(f) if t["name"] == "Write nats-auth-reader K8s auth role"][0]
    auth = one(docs, "SecretStore", "nats-auth")
    kube = auth["spec"]["provider"]["vault"]["auth"]["kubernetes"]
    account = one(docs, "ServiceAccount", kube["serviceAccountRef"]["name"])["metadata"]
    want = (kube["role"], [account["name"]], [account["namespace"]])
    have = (role["url"].split("/")[-1], role["body"]["bound_service_account_names"], role["body"]["bound_service_account_namespaces"])
    return [] if want == have else [f"the SecretStore logs in as {want}, and Ansible's role is {have}"]


def uncommented(text):
    return "\n".join(line for line in text.splitlines() if not re.match(r"\s*(#|//)", line))


def problems(docs):
    out = []
    files = config_files(docs)
    if sorted(files) != ["auth.conf", "cluster.conf", "nats.conf"]:
        out.append(f"config files are {sorted(files)}")
    for name, text in files.items():
        if ACCOUNTS.search(uncommented(text)):
            out.append(f"{name} has an accounts block: the next restart would take JetStream from $G, which holds every stream")
    main = files["nats.conf"]
    for inc in ("auth.conf", "cluster.conf"):
        if main.count(f"include ../nats-auth/{inc};") != 1:
            out.append(f"nats.conf does not include {inc} once")
    if re.search(r"routes|nats://", main):
        out.append("nats.conf lists routes itself: their login belongs in the Secret")
    pod = one(docs, "StatefulSet", "nats")["spec"]["template"]["spec"]
    if {"name": "nats-auth", "secret": {"secretName": "nats-auth"}} not in pod["volumes"]:
        out.append("the pod has no volume from the Secret nats-auth")
    if {"name": "config", "configMap": {"name": CONFIG}} not in pod["volumes"]:
        out.append(f"the pod does not read the ConfigMap {CONFIG}")
    # Members that have not restarted yet still use this one, without the mount.
    before = [d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"] == "nats-config"]
    if any(ACCOUNTS.search(uncommented(d["data"]["nats.conf"])) for d in before):
        out.append("nats-config has an accounts block")
    if any("nats-auth" in d["data"]["nats.conf"] for d in before):
        out.append("nats-config includes the login files, which pods that use it do not mount")
    if not before and (one(docs, "StatefulSet", "nats")["spec"]["updateStrategy"].get("rollingUpdate") or {"partition": 1})["partition"] > 0:
        out.append("nats-config is gone while a member may still use it (partition above 0, or OnDelete)")
    containers = {c["name"]: c for c in pod["containers"]}
    for name in ("nats", "reloader"):
        mounts = [m for m in containers[name]["volumeMounts"] if m["name"] == "nats-auth"]
        if [m["mountPath"] for m in mounts] != ["/etc/nats-auth"] or "subPath" in mounts[0]:
            out.append(f"{name} does not mount nats-auth whole at /etc/nats-auth")
    for inc in ("auth.conf", "cluster.conf"):
        if f"/etc/nats-auth/{inc}" not in containers["reloader"]["args"]:
            out.append(f"the reloader does not watch {inc}")
    # A new server may word its refusals differently: take the lines in
    # nats-refusal-lines-test.sh again from go-platform's natsconn tests.
    image = containers["nats"]["image"]
    if not re.search(r":(2\.12\.15|2\.14\.11)(-|$)", image):
        out.append(f"the server is {image}: nats-refusal-lines-test.sh holds the lines of 2.12.15 and 2.14.11")
    # Without it NatsServerUnhealthy has no series.
    if "-healthz" not in containers["prom-exporter"]["args"]:
        out.append("the exporter does not read /healthz")
    return out


def main():
    with tempfile.TemporaryDirectory() as tmp:
        chart = os.path.join(tmp, "nats")
        shutil.copytree(CHART, chart, ignore=shutil.ignore_patterns("charts", "Chart.lock"))
        if len(sys.argv) > 1:
            shutil.copytree(sys.argv[1], os.path.join(chart, "charts"))
        else:
            env = dict(os.environ, **{f"HELM_{k}_HOME": os.path.join(tmp, k) for k in ("CACHE", "CONFIG", "DATA")})
            subprocess.run(["helm", "dependency", "update", chart], check=True, env=env, stdout=subprocess.DEVNULL)

        docs = render(chart)
        failed = problems(docs) + secret_problems(tmp, docs) + role_problems(docs)
        for p in failed:
            print("FAIL", p)

        # The check itself: each of these must be refused.
        for what, flag in {
            "an accounts block in the values": ["--set-json", 'nats.config.merge.accounts={"OTHER":{"jetstream":"enabled"}}'],
            "the chart's own route list": ["--set-json", "nats.config.cluster.patch=[]"],
            "another server": ["--set-json", 'nats.container.image={"tag":"2.15.0-alpine"}'],
            "an exporter without -healthz": ["--set-json", "nats.promExporter.patch=[]"],
        }.items():
            if problems(render(chart, *flag)):
                print("ok   refuses", what)
            else:
                failed.append(what)
                print("FAIL accepts", what)
        # docs/runbooks/nats-version-moves.md: both must pass this check in a hurry.
        with open(os.path.join(ROOT, "docs/runbooks/nats-version-moves.md")) as f:
            recovery = re.search(r"(?s)```yaml\n(.*?)```", f.read()).group(1)
        with open(os.path.join(tmp, "recovery.yaml"), "w") as f:
            f.write(recovery)
        tags = {part["image"]["tag"] for part in yaml.safe_load(recovery)["nats"].values() if "image" in part}
        for what, flags, strategy in [
            ("the way back", ["--set-json", 'nats.container.image={"tag":"2.12.15-alpine"}'], "RollingUpdate"),
            ("the runbook's recovery of one member", ["-f", os.path.join(tmp, "recovery.yaml")], "OnDelete"),
        ]:
            changed = render(chart, *flags)
            have = one(changed, "StatefulSet", "nats")["spec"]["updateStrategy"]
            wrong = problems(changed)
            if have.get("type", "RollingUpdate") != strategy or bool(have.get("rollingUpdate")) != (strategy == "RollingUpdate"):
                wrong.append(f"the strategy is {have}")
            pod = one(changed, "StatefulSet", "nats")["spec"]["template"]["spec"]
            if strategy == "OnDelete" and {c["image"].split(":")[1] for c in pod["containers"]} != tags:
                wrong.append(f"it does not set every image: {[c['image'] for c in pod['containers']]}")
            failed += wrong
            print(f"FAIL {what}:" if wrong else f"ok   accepts {what}", *wrong)
        # What the Secret check itself must see, put into the rendered template.
        guard = re.compile(r"{{- if not \(regexMatch.*?{{ end }}")
        for what, edit in {
            "a password that is not checked": lambda t: dict(t, **{"cluster.conf": guard.sub("", t["cluster.conf"])}),
            "a username from OpenBao": lambda t: dict(t, **{"auth.conf": t["auth.conf"] + "# {{- .go_notify_username | upper }}"}),
        }.items():
            docs = render(chart)
            template = one(docs, "ExternalSecret", "nats-auth")["spec"]["target"]["template"]
            template["data"] = edit(template["data"])
            if secret_problems(tmp, docs):
                print("ok   refuses", what)
            else:
                failed.append(what)
                print("FAIL accepts", what)
        for text in ("accounts {", "accounts: { A: {} }", ' "accounts" = {', "port: 1, accounts {"):
            if not ACCOUNTS.search(text):
                failed.append(text)
                print("FAIL does not see", text)

        with open(os.path.join(CHART, "values.yaml")) as f:
            ours = yaml.safe_load(f)["auth"]["logins"]
        with open(ANSIBLE) as f:
            theirs = [t for t in yaml.safe_load(f) if "ansible.builtin.set_fact" in t][0]
        theirs = theirs["ansible.builtin.set_fact"]["openbao_setup_nats_logins"]
        if ours != theirs:
            failed.append("logins")
            print("FAIL the chart's logins and Ansible's differ:\n ", ours, "\n ", theirs)
        with open(VECTOR) as f:
            source = yaml.safe_load(f)["vector"]["customConfig"]["transforms"]["nats_refusal_kind"]["source"]
        tags = json.loads(re.search(r"logins = (\[[^\]]*\])", source)[1])
        if tags != [login["name"] for login in ours]:
            failed.append("vector logins")
            print("FAIL Vector's list of logins differs from the chart's:\n ", tags)
    if failed:
        sys.exit(1)
    print("PASS: NATS config")


if __name__ == "__main__":
    main()
