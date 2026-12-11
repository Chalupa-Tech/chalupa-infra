#!/usr/bin/env python3
"""Check client.yml's route-owner detection and route comparison offline.

Takes the "Decide who owns the uplink's routes" and "Compare the connection's
routes with wg_remote_subnets" tasks from tasks/client.yml, feeds them sample
nmcli and networkctl output on localhost, and checks the facts they set.

Run from anywhere: python3 ansible/roles/wireguard_tunnel/tests/test_client_routes.py
Needs ansible-playbook and PyYAML. Exits 1 on any mismatch.
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile

import yaml

ROLE = pathlib.Path(__file__).resolve().parent.parent
GW = "192.168.2.24"
SUBNETS = ["192.168.1.0/24", "10.0.0.0/24", "10.100.0.0/24"]
WANTED = sorted(f"{s} {GW}" for s in SUBNETS)

NETWORKCTL = """\
* 2: eth0
                   Link File: /run/systemd/network/10-netplan-eth0.link
                Network File: /run/systemd/network/10-netplan-eth0.network
                       State: routable (configured)
"""


def nm(state, conn, routes=""):
    return {
        "wireguard_tunnel_nm_device": {
            "rc": 0,
            "stdout": f"{state}\n{conn}",
            "stdout_lines": [state, conn],
        },
        "wireguard_tunnel_networkd_link": {"skipped": True},
        "wireguard_tunnel_nm_routes": {"stdout": routes},
    }


NO_NM = {"rc": 2, "msg": "[Errno 2] No such file or directory", "stdout": "", "stdout_lines": []}

# name: (registered results, expected facts)
CASES = {
    "nm, no routes yet": (
        nm("100 (connected)", "Wired connection 1"),
        dict(owner="networkmanager", conn="Wired connection 1", file="", current=[], foreign=[], equal=False),
    ),
    "nm, routes present with attributes and odd spacing": (
        nm("100 (connected)", "Wired connection 1",
           f"192.168.1.0/24 {GW} 100, 10.0.0.0/24 {GW},10.100.0.0/24 {GW}"),
        dict(owner="networkmanager", conn="Wired connection 1", file="", current=WANTED, foreign=[], equal=True),
    ),
    "nm, a route the role does not own": (
        nm("100 (connected)", "x", f"172.16.0.0/12 192.168.2.1, 192.168.1.0/24 {GW}"),
        dict(owner="networkmanager", conn="x", file="",
             current=["172.16.0.0/12 192.168.2.1", f"192.168.1.0/24 {GW}"], foreign=["172.16.0.0/12"], equal=False),
    ),
    "nm, a wg subnet via the wrong gateway": (
        nm("100 (connected)", "x", "192.168.1.0/24 192.168.2.1"),
        dict(owner="networkmanager", conn="x", file="",
             current=["192.168.1.0/24 192.168.2.1"], foreign=[], equal=False),
    ),
    "networkd, no nmcli": (
        {"wireguard_tunnel_nm_device": NO_NM,
         "wireguard_tunnel_networkd_link": {"rc": 0, "stdout": NETWORKCTL},
         "wireguard_tunnel_nm_routes": {"stdout": ""}},
        dict(owner="networkd", conn="", file="/run/systemd/network/10-netplan-eth0.network"),
    ),
    "networkd, nm installed but not managing the uplink": (
        {"wireguard_tunnel_nm_device": {"rc": 0, "stdout": "10 (unmanaged)\n", "stdout_lines": ["10 (unmanaged)", ""]},
         "wireguard_tunnel_networkd_link": {"rc": 0, "stdout": NETWORKCTL},
         "wireguard_tunnel_nm_routes": {"stdout": ""}},
        dict(owner="networkd", file="/run/systemd/network/10-netplan-eth0.network"),
    ),
    "networkd link not configured": (
        {"wireguard_tunnel_nm_device": NO_NM,
         "wireguard_tunnel_networkd_link": {"rc": 0, "stdout": NETWORKCTL.replace("routable (configured)", "routable (unmanaged)")},
         "wireguard_tunnel_nm_routes": {"stdout": ""}},
        dict(owner="unknown"),
    ),
    "neither": (
        {"wireguard_tunnel_nm_device": {"rc": 8, "stdout": "", "stdout_lines": []},
         "wireguard_tunnel_networkd_link": {"rc": 1, "stdout": ""},
         "wireguard_tunnel_nm_routes": {"stdout": ""}},
        dict(owner="unknown", conn="", file=""),
    ),
}

FACTS = {
    "owner": "wireguard_tunnel_route_owner",
    "conn": "wireguard_tunnel_nm_connection",
    "file": "wireguard_tunnel_network_file",
    "current": "wireguard_tunnel_nm_current",
    "foreign": "wireguard_tunnel_nm_foreign",
}


def main():
    tasks = {t["name"]: t for t in yaml.safe_load((ROLE / "tasks" / "client.yml").read_text())}
    decide = tasks["Decide who owns the uplink's routes"]
    compare = dict(tasks["Compare the connection's routes with wg_remote_subnets"])
    compare.pop("when", None)
    report = {k: "{{ %s }}" % v for k, v in FACTS.items()}
    report["wanted"] = "{{ wireguard_tunnel_wanted_routes }}"
    report["equal"] = "{{ wireguard_tunnel_nm_current == wireguard_tunnel_wanted_routes }}"
    report_task = {"name": "report", "vars": {"report": report},
                   "ansible.builtin.debug": {"msg": "RESULT{{ report | to_json }}"}}

    failures = 0
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, ANSIBLE_HOME=f"{tmp}/home", ANSIBLE_LOCAL_TMP=f"{tmp}/ltmp",
                   ANSIBLE_REMOTE_TMP=f"{tmp}/rtmp", ANSIBLE_NOCOLOR="1")
        for name, (registered, want) in CASES.items():
            play = [{
                "hosts": "localhost", "gather_facts": False, "connection": "local",
                "vars": dict(registered, ansible_default_ipv4={"interface": "eth0"},
                             wg_local_gateway=GW, wg_remote_subnets=SUBNETS),
                "tasks": [decide, compare, report_task],
            }]
            path = pathlib.Path(tmp, "play.yml")
            path.write_text(yaml.safe_dump(play, sort_keys=False))
            out = subprocess.run(["ansible-playbook", "-i", "localhost,", str(path)],
                                 capture_output=True, text=True, env=env)
            if out.returncode != 0:
                print(f"FAIL {name}: ansible-playbook exit {out.returncode}\n{out.stdout[-2000:]}{out.stderr[-2000:]}")
                failures += 1
                continue
            line = next(x for x in out.stdout.splitlines() if '"msg": "RESULT' in x)
            got = json.loads(json.loads(line.split('"msg": ', 1)[1])[len("RESULT"):])
            if isinstance(got.get("equal"), str):
                got["equal"] = got["equal"] == "True"
            want = dict(want, wanted=WANTED)
            bad = {k: (got.get(k), v) for k, v in want.items()
                   if (sorted(got.get(k)) if isinstance(v, list) and isinstance(got.get(k), list) else got.get(k))
                   != (sorted(v) if isinstance(v, list) else v)}
            if bad:
                failures += 1
                print(f"FAIL {name}: " + "; ".join(f"{k} got {g!r} want {w!r}" for k, (g, w) in bad.items()))
            else:
                print(f"ok   {name}")
    print(f"{len(CASES) - failures}/{len(CASES)} passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
