#!/usr/bin/env python3
"""Check offline that a gateway change is never applied by halves, that the
check after it sees a wrong peer, that a push starts no stopped tunnel, and that
only a change `wg syncconf` can make is applied by a reload.

Runs the "change together" and "pull off their address" tasks of tasks/preflight.yml, the "Compare the
running tunnel" task of playbooks/wireguard.yml and the "Stop on a gateway config
change" and reload-or-restart tasks of tasks/gateway.yml on localhost, one fake host per
gateway, with the repo's host_vars and a stub `wg` that prints a sample state.
Runs the "took its config" check of tasks/gateway.yml, and the commands of the
handlers around the reload, on files in a temporary folder.

Run from anywhere: python3 ansible/roles/wireguard_tunnel/tests/test_apply_guard.py
Needs ansible-playbook and PyYAML. Exits 1 on any mismatch.
"""
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time

import yaml

ROLE = pathlib.Path(__file__).resolve().parent.parent
ANSIBLE = ROLE.parent.parent
GATEWAYS = {
    d.name: yaml.safe_load((d / "wireguard.yml").read_text())
    for d in sorted((ANSIBLE / "inventory/host_vars").iterdir())
    if (d / "wireguard.yml").exists()
}
KEY = {name: facts["wg_public_key"] for name, facts in GATEWAYS.items()}
REPO = {name: {p["name"]: p["allowed_ips"] for p in facts["wg_peers"]} for name, facts in GATEWAYS.items()}

# Before dpi3 had a tunnel: dpi2 was the hub.
HUB = {
    "dpi2": REPO["dpi2"],
    "oracle1": {"dpi2": ["10.100.0.1/32", "192.168.2.0/24", "10.100.0.2/32", "192.168.1.0/24"]},
    "tpi1": {"dpi2": ["10.100.0.1/32", "192.168.2.0/24", "10.100.0.3/32", "10.0.0.0/24"]},
}


def wg(peers):
    return "".join(f"{KEY[p]}\t{' '.join(nets)}\n" for p, nets in peers.items())


def with_peer(host, peer, nets):
    return {**REPO, host: {**REPO[host], peer: nets}}


# dpi3 on another port than the repo's, as before its move: what tpi1, which is
# behind a NAT, dials it on.
OLD_PORT = {"dpi3": 51821}
# name: (live state, running key by host if not the repo's, batch, who refuses)
GUARD = {
    "the three changed gateways together": (HUB, {}, ["dpi3", "oracle1", "tpi1"], []),
    "CI's reach, without tpi1": (HUB, {}, ["dpi2", "dpi3", "oracle1"], ["dpi3", "oracle1"]),
    "the new gateway alone": (HUB, {}, ["dpi3"], ["dpi3"]),
    "an old gateway alone": (HUB, {}, ["tpi1"], ["tpi1"]),
    "nothing moved, one gateway": (REPO, {}, ["oracle1"], []),
    "a new key on one gateway alone": (REPO, {"dpi2": "old"}, ["dpi2"], ["dpi2"]),
}
# The same with dpi3 still on its old port and dialled there.
MOVE = {
    "dpi3 alone": (["dpi3"], ["dpi3"]),
    "tpi1 alone": (["tpi1"], ["tpi1"]),
    "dpi3 and tpi1": (["dpi3", "tpi1"], []),
    "CI's reach, without tpi1": (["dpi2", "dpi3", "oracle1"], ["dpi3"]),
    "oracle1 alone, which has a public address": (["oracle1"], []),
    "dpi2, which has no part in it": (["dpi2"], []),
}
# What oracle1 sees of its peers: (their endpoints where not the repo's, handshake
# age, whether to reset them anyway, who refuses).
HOME = {"dpi2": "172.58.56.227:51821", "dpi3": "172.58.56.227:51823"}
LEARNED = {
    "home is on its backup line": (HOME, 60, False, ["oracle1"]),
    "the same, and the operator says so": (HOME, 60, True, []),
    "a dead tunnel at a wrong address": (HOME, 400, False, []),
    "the old file's address": ({"dpi3": "73.95.229.48:51822"}, 60, False, []),
}
# name: (live state, who fails)
VERIFY = {
    "as in the repo": (REPO, []),
    "a prefix still on the hub": (with_peer("oracle1", "dpi3", ["10.100.0.4/32"]), ["oracle1"]),
    "a longer prefix nobody asked for": (
        with_peer("oracle1", "dpi3", REPO["oracle1"]["dpi3"] + ["192.168.2.6/32"]), ["oracle1"]),
    "no tunnel": ({**REPO, "dpi3": {}}, ["dpi3"]),
}


# A push (wg_gateway_apply=false) by what the live check says of wg0: who fails.
PUSH = {"current": [], "stale": ["dpi3"], "inactive": ["dpi3"]}

# name: (what the live check says, the change of wg0.conf as (old, new), how it is applied)
HOW = {
    "a new port and endpoint": ("current", [
        ("ListenPort = 51823", "ListenPort = 51821"),
        ("Endpoint = 161.153.114.165:51821", "Endpoint = 161.153.114.165:51999")], "reloaded"),
    "an endpoint where there was none": ("current", [("Endpoint = 161.153.114.165:51821\n", "")], "restarted"),
    "a new prefix": ("current", [("AllowedIPs = 10.100.0.3/32", "AllowedIPs = 10.100.0.9/32")], "restarted"),
    "a new MTU": ("current", [("MTU = 1420", "MTU = 1400")], "restarted"),
    "a new port, on a file never applied": ("stale", [("ListenPort = 51823", "ListenPort = 51821")], "restarted"),
    "wg0 is down": ("inactive", [], "restarted"),
}


def how(live, changes):
    """How gateway.yml applies dpi3's config over one that differs by the changes."""
    first, write, second, choose = named(
        yaml.safe_load((ROLE / "tasks/gateway.yml").read_text()),
        "Read the settings only a restart applies, before the change", "Template WireGuard configuration",
        "Read the settings only a restart applies, after the change", "Choose between a reload and a restart")
    with tempfile.TemporaryDirectory() as tmp:
        conf = pathlib.Path(tmp) / "wg0.conf"
        write = {"name": write["name"], "ansible.builtin.template": {"src": str(ROLE / "templates/wg0.conf.j2"), "dest": str(conf)}}
        tasks = yaml.safe_load(yaml.safe_dump([write, first, write, second, choose]).replace(
            "/etc/wireguard/{{ wg_interface }}.conf", str(conf)))
        old = [{"name": "The old file", "ansible.builtin.replace": {"path": str(conf), "regexp": a.replace(".", "[.]"), "replace": b}}
               for a, b in changes]
        tell = {"name": "tell", "ansible.builtin.debug": {"msg": "HOW={{ wireguard_tunnel_wg_how }}"}}
        failed, out = run([tasks[0], *old, *tasks[1:], tell], REPO, {}, ["dpi3"], wg_private_key="k",
                          wireguard_tunnel_wg_live={"stdout": live})
        assert not failed and out.count("changed: [dpi3]") >= 1 + 2 * bool(changes), out
        return re.search(r"HOW=(\w+)", out)[1], out


def took():
    """What gateway.yml says of wg0 for each order of start, write and reload: (name, got, want)."""
    [task] = named(yaml.safe_load((ROLE / "tasks/gateway.yml").read_text()), "Check wg0 took its config after it was last written")
    before, apply, after = [h for h in yaml.safe_load((ROLE / "handlers/main.yml").read_text())
                            if h.get("listen") == "Apply the wg0 config"]
    assert apply["ansible.builtin.systemd"]["state"] == "{{ wireguard_tunnel_wg_how }}", apply
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)

        def here(text):
            return (text.replace("{{ wg_interface }}", "wg0").replace("/etc/wireguard", str(tmp)).replace("/run", str(tmp)))

        # GNU stat and date, and a wg0 that started at $STARTED.
        for name, body in {
            "stat": f'{sys.executable} -c "import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))" "$3" 2>/dev/null',
            "date": '[ "$1 $3" = "-d +%s" ] && echo "${2#@}"',
            "systemctl": 'case "$*" in "is-active --quiet wg-quick@wg0") [ -n "$STARTED" ] ;;'
                         ' "show -p ActiveEnterTimestamp --value wg-quick@wg0") echo "@$STARTED" ;; *) exit 2 ;; esac',
        }.items():
            (tmp / name).write_text(f"#!/bin/bash\n{body}\n")
            (tmp / name).chmod(0o755)
        conf = tmp / "wg0.conf"

        def write(when):
            conf.touch()
            os.utime(conf, (when, when))

        def says(started):
            return subprocess.run(["bash", "-c", here(task["ansible.builtin.shell"])], capture_output=True, text=True, check=True,
                                  env={**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "STARTED": started}).stdout.strip()

        def handler(task):
            subprocess.run(here(task["ansible.builtin.command"]).split(), check=True)

        yield "no config yet", says("1000"), "absent"
        write(900)
        yield "a config from before the start", says("1000"), "current"
        yield "wg0 is down", says(""), "inactive"
        write(1100)
        yield "a config written since the start", says("1000"), "stale"
        handler(before)
        yield "a reload that did not finish", says("1000"), "stale"
        handler(after)
        yield "a reload", says("1000"), "current"
        write(1200)
        handler(before)
        write(1300)
        handler(after)
        yield "a config written during the reload", says("1000"), "stale"
        yield "a start after all of it", says("1400"), "current"


def named(tasks, *names):
    found = [t for t in tasks if t["name"] in names]
    assert len(found) == len(names), f"{names} not all found"
    return found


def run(tasks, live, keys, batch, ports=None, learned=None, age=60, **extra):
    """Run the tasks on the batch; return the hosts that failed and the output.

    ports: the port a gateway listens on, and is dialled on, where not the repo's.
    learned: the endpoint a peer is seen at, where not the one it is dialled on.
    """
    ports = ports or {}
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        hosts = {}
        for host, facts in GATEWAYS.items():
            (tmp / host).mkdir()
            (tmp / host / "allowed-ips").write_text(wg(live.get(host, {})))
            (tmp / host / "public-key").write_text(keys.get(host, KEY[host]) + "\n" if host in live else "")
            (tmp / host / "listen-port").write_text(f"{ports.get(host, facts['wg_listen_port'])}\n")
            dialled = {p["name"]: f"{p['endpoint'].split(':')[0]}:{ports.get(p['name'], p['endpoint'].split(':')[1])}"
                       for p in facts["wg_peers"] if p.get("endpoint")}
            (tmp / host / "wg0.conf").write_text("".join(f"Endpoint = {e}\n" for e in dialled.values()))
            (tmp / host / "endpoints").write_text("".join(
                f"{KEY[p]}\t{(learned or {}).get(p, dialled.get(p, '71.211.153.88:51821'))}\n" for p in live.get(host, {})))
            (tmp / host / "latest-handshakes").write_text("".join(
                f"{KEY[p]}\t{int(time.time()) - age}\n" for p in live.get(host, {})))
            hosts[host] = {**facts, "wg_interface": "wg0", "wg_gateway_apply": True, **extra}
        (tmp / "wg").write_text(f'#!/bin/bash\n[ "$1 $2" = "show wg0" ] && cat "{tmp}/$WG_HOST/$3"\n')
        (tmp / "wg").chmod(0o755)
        (tmp / "hosts.yml").write_text(yaml.safe_dump({"all": {
            "hosts": hosts,
            "vars": {"ansible_connection": "local", "ansible_remote_tmp": str(tmp / "r"),
                     "wg_reset_endpoints": False, "ansible_python_interpreter": sys.executable}}}))
        tasks = yaml.safe_load(yaml.safe_dump(tasks, width=10**6).replace(
            "/etc/wireguard/{{ wg_interface }}.conf", f"{tmp}/$WG_HOST/wg0.conf"))
        (tmp / "play.yml").write_text(yaml.safe_dump([{
            "hosts": "all", "gather_facts": False, "tasks": tasks,
            "environment": {"WG_HOST": "{{ inventory_hostname }}", "PATH": f"{tmp}:{os.environ['PATH']}"}}]))
        done = subprocess.run(
            ["ansible-playbook", "-i", tmp / "hosts.yml", "--limit", ",".join(batch), tmp / "play.yml"],
            capture_output=True, text=True, cwd=tmp, env={**os.environ, "ANSIBLE_NOCOLOR": "1",
                                                        "ANSIBLE_LOCAL_TEMP": str(tmp / "l")})
        out = done.stdout + done.stderr
        recap = [line for line in out.splitlines() if "failed=" in line]
        if len(recap) != len(batch) or any("unreachable=0" not in line for line in recap):
            sys.exit(f"ansible-playbook did not run on {batch}:\n{out}")
        return sorted(line.split()[0] for line in recap if "failed=0" not in line), out


def main():
    preflight = named(
        yaml.safe_load((ROLE / "tasks/preflight.yml").read_text()),
        "Find the peers that must change together with this gateway", "Stop if one of them is not in this batch")
    plays = yaml.safe_load((ANSIBLE / "playbooks/wireguard.yml").read_text())
    verify = named([t for play in plays for t in play.get("tasks", [])],
                   "Compare the running tunnel's peers and prefixes with the repo")
    stop = named(yaml.safe_load((ROLE / "tasks/gateway.yml").read_text()),
                 "Stop on a gateway config change that was not asked for")
    bad = 0
    for state, want in PUSH.items():
        got, out = run(stop, REPO, {}, ["dpi3"], wg_gateway_apply=False,
                       wireguard_tunnel_wg_conf={"changed": False}, wireguard_tunnel_wg_live={"stdout": state})
        print(f"{'ok  ' if got == want else 'FAIL'} push: wg0 is {state}" + ("" if got == want else f"\n{out}"))
        bad += got != want
    for name, got, want in took():
        print(f"{'ok  ' if got == want else 'FAIL'} took: {name}: {want}" + ("" if got == want else f", got {got}"))
        bad += got != want
    for name, (live, changes, want) in HOW.items():
        got, out = how(live, changes)
        print(f"{'ok  ' if got == want else 'FAIL'} how: {name}: {want}" + ("" if got == want else f", got {got}\n{out}"))
        bad += got != want
    for name, (batch, want) in MOVE.items():
        got, out = run(preflight, REPO, {}, batch, ports=OLD_PORT)
        print(f"{'ok  ' if got == want else 'FAIL'} move: {name}" + ("" if got == want else f": refused by {got}, want {want}\n{out}"))
        bad += got != want
    learned_tasks = named(yaml.safe_load((ROLE / "tasks/preflight.yml").read_text()),
                          "Find the working tunnels this change would pull off their address", "Stop if there is one")
    for name, (seen, age, anyway, want) in LEARNED.items():
        # The file on the host still has dpi3's old port.
        got, out = run(learned_tasks, REPO, {}, ["oracle1"], ports={"dpi3": 51822}, learned=seen, age=age,
                       wg_reset_endpoints=anyway)
        print(f"{'ok  ' if got == want else 'FAIL'} learned: {name}" + ("" if got == want else f": refused by {got}, want {want}\n{out}"))
        bad += got != want
    cases = [(f"apply: {n}", preflight, *c) for n, c in GUARD.items()]
    cases += [(f"verify: {n}", verify, live, {}, sorted(GATEWAYS), want) for n, (live, want) in VERIFY.items()]
    for name, tasks, live, keys, batch, want in cases:
        got, out = run(tasks, live, keys, batch)
        print(f"{'ok  ' if got == want else 'FAIL'} {name}" + ("" if got == want else f": failed on {got}, want {want}\n{out}"))
        bad += got != want
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
