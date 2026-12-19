#!/usr/bin/env python3
"""Check client.yml's route-owner detection and route comparison offline.

Takes the "Decide who owns the uplink's routes", "Find wanted routes the kernel
does not hold" and "Compare the connection's routes with wg_remote_subnets"
tasks from tasks/client.yml, feeds them sample nmcli, networkctl and `ip route`
output on localhost, and checks the facts they set.

Then runs "Read the routes the link manager saved to disk", "Normalize the
saved routes" and "Stop if the saved routes differ from wg_remote_subnets" on
sample NetworkManager keyfiles (with a stub nmcli on PATH) and networkd
drop-ins, and checks which files the role accepts.

Run from anywhere: python3 ansible/roles/wireguard_tunnel/tests/test_client_routes.py
Needs ansible-playbook and PyYAML. Exits 1 on any mismatch.
"""
import json
import os
import pathlib
import re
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


UUID = "9988e9a6-aaa4-3980-aac4-e9b6a678c51f"
LIVE_ALL = "".join(f"{s} via {GW} metric 100 \n" for s in SUBNETS)


def nm(state, conn, routes="", uuid=UUID, live=""):
    return {
        "wireguard_tunnel_nm_device": {
            "rc": 0,
            "stdout": f"{state}\n{uuid}\n{conn}",
            "stdout_lines": [state, uuid, conn],
        },
        "wireguard_tunnel_live_routes": {"stdout": live},
        "wireguard_tunnel_networkd_link": {"skipped": True},
        "wireguard_tunnel_nm_routes": {"stdout": routes},
    }


NO_NM = {"rc": 2, "msg": "[Errno 2] No such file or directory", "stdout": "", "stdout_lines": []}

# name: (registered results, expected facts)
CASES = {
    "nm, no routes yet": (
        nm("100 (connected)", "Wired connection 1"),
        dict(owner="networkmanager", uuid=UUID, conn="Wired connection 1", file="", current=[], foreign=[],
             equal=False, missing=WANTED),
    ),
    "nm, saved and live": (
        nm("100 (connected)", "Wired connection 1", ", ".join(WANTED), live=LIVE_ALL),
        dict(owner="networkmanager", current=WANTED, equal=True, missing=[]),
    ),
    "nm, saved but not applied (one live route missing)": (
        nm("100 (connected)", "Wired connection 1", ", ".join(WANTED),
           live=f"10.0.0.0/24 via {GW} metric 100 \n10.100.0.0/24 via {GW} metric 100 \n"),
        dict(owner="networkmanager", equal=True, missing=[f"192.168.1.0/24 {GW}"]),
    ),
    "nm, live route via the wrong gateway": (
        nm("100 (connected)", "Wired connection 1", ", ".join(WANTED),
           live=LIVE_ALL.replace(f"192.168.1.0/24 via {GW}", "192.168.1.0/24 via 192.168.2.1")),
        dict(owner="networkmanager", missing=[f"192.168.1.0/24 {GW}"]),
    ),
    "nm, connection name with a space but no uuid": (
        nm("100 (connected)", "Wired connection 1", uuid=""),
        dict(owner="unknown"),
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
    "nm, a subnet dropped from wg_remote_subnets but via the site gateway is ours": (
        nm("100 (connected)", "Wired connection 1", f"172.20.0.0/24 {GW}, 192.168.1.0/24 {GW}"),
        dict(owner="networkmanager", foreign=[], equal=False),
    ),
    "nm, a wg subnet via the wrong gateway": (
        nm("100 (connected)", "x", "192.168.1.0/24 192.168.2.1"),
        dict(owner="networkmanager", conn="x", file="",
             current=["192.168.1.0/24 192.168.2.1"], foreign=[], equal=False),
    ),
    "networkd, no nmcli": (
        {"wireguard_tunnel_nm_device": NO_NM,
         "wireguard_tunnel_networkd_link": {"rc": 0, "stdout": NETWORKCTL},
         "wireguard_tunnel_live_routes": {"stdout": f"192.168.1.0/24 via {GW} \n"},
         "wireguard_tunnel_nm_routes": {"stdout": ""}},
        dict(owner="networkd", conn="", file="/run/systemd/network/10-netplan-eth0.network",
             missing=[f"10.0.0.0/24 {GW}", f"10.100.0.0/24 {GW}"]),
    ),
    "networkd, nm installed but not managing the uplink": (
        {"wireguard_tunnel_nm_device": {"rc": 0, "stdout": "10 (unmanaged)\n\n", "stdout_lines": ["10 (unmanaged)", "", ""]},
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
    "uuid": "wireguard_tunnel_nm_uuid",
    "missing": "wireguard_tunnel_live_missing",
    "conn": "wireguard_tunnel_nm_connection",
    "file": "wireguard_tunnel_network_file",
    "current": "wireguard_tunnel_nm_current",
    "foreign": "wireguard_tunnel_nm_foreign",
}


CONDITIONAL_KEYS = ("when", "failed_when", "changed_when", "until", "that")


def conditionals(node):
    """Yield every conditional expression in a task list, nested blocks included."""
    if isinstance(node, list):
        for item in node:
            yield from conditionals(item)
    elif isinstance(node, dict):
        for key, value in node.items():
            if key in CONDITIONAL_KEYS:
                yield from (value if isinstance(value, list) else [value])
            else:
                yield from conditionals(value)


def backreferences_in_conditionals():
    """A bare conditional reads '\\1' as an octal escape: a regex_replace
    backreference there never matches, so the condition is always true.
    Normalize in a set_fact (a template) instead."""
    found = []
    for path in sorted((ROLE / "tasks").glob("*.yml")):
        for expr in conditionals(yaml.safe_load(path.read_text())):
            if isinstance(expr, str) and re.search(r"\\[0-9g]", expr):
                found.append(f"{path.name}: {expr.strip()[:100]}")
    return found


KEYFILE = """\
[connection]
id=Wired connection 1
uuid=%s
type=ethernet

[ipv4]
method=auto
route-metric=100
route1=192.168.1.0/24,192.168.2.24
route2=10.0.0.0/24,192.168.2.24
%s
[ipv6]
method=auto
route1=fd00::/64,fd00::1,not-checked
""" % (UUID, "%s")
KEY3 = "route3=10.100.0.0/24,192.168.2.24"

DROPIN = "".join(f"\n[Route]\nDestination={s}\nGateway={GW}\n" for s in SUBNETS)

# name: (file content, accepted). A refused file must also be reported as
# "unrecognized:", unless the case name ends in "(differs)".
# Must never reach the play's output: a profile can hold credentials.
SECRET = "hunter2-not-a-real-password"

KEYFILE_CASES = {
    "keyfile, as written": (KEYFILE % KEY3, True),
    "keyfile, with a metric": (KEYFILE % (KEY3 + ",100"), True),
    "keyfile, invalid metric": (KEYFILE % (KEY3 + ",abc"), False),
    "keyfile, negative metric": (KEYFILE % (KEY3 + ",-5"), False),
    "keyfile, metric over 32 bits": (KEYFILE % (KEY3 + ",4294967296"), False),
    "keyfile, empty metric": (KEYFILE % (KEY3 + ","), False),
    "keyfile, a fourth field": (KEYFILE % (KEY3 + ",100,onlink"), False),
    "keyfile, route options": (KEYFILE % (KEY3 + "\nroute3_options=onlink=true"), False),
    "keyfile, no gateway": (KEYFILE % "route3=10.100.0.0/24", False),
    "keyfile, legacy routes key": (KEYFILE % (KEY3 + "\nroutes=172.16.0.0/12,192.168.2.1;"), False),
    "keyfile, extra route with spaces around = (differs)": (
        KEYFILE % (KEY3 + "\nroute4 = 172.16.0.0/12,192.168.2.24"), False),
    "keyfile, a route missing (differs)": (KEYFILE % "", False),
    "keyfile, zero-padded route key": (KEYFILE % KEY3.replace("route3", "route03"), False),
    "keyfile, route0": (KEYFILE % KEY3.replace("route3", "route0"), False),
    "keyfile, a route key given twice": (KEYFILE % KEY3.replace("route3", "route2"), False),
    "keyfile, a key repeated in a second [ipv4]": (KEYFILE % KEY3 + "[ipv4]\n" + KEY3 + "\n", False),
    "keyfile, leading-zero metric": (KEYFILE % (KEY3 + ",08"), False),
    "keyfile, trailing space on a route": (KEYFILE % (KEY3 + " "), False),
    "keyfile, a line GLib rejects": (KEYFILE % (KEY3 + "\n; maintenance"), False),
    "keyfile, a broken group header": (KEYFILE % KEY3 + "[proxy] x\n", False),
    "keyfile, a key before any group": ("stray=1\n" + KEYFILE % KEY3, False),
    "keyfile, highest route index": (KEYFILE % KEY3.replace("route3", "route2147483647"), True),
    "keyfile, route index over 32 bits": (KEYFILE % KEY3.replace("route3", "route2147483648"), False),
    "keyfile, CRLF with a saved password": (
        (KEYFILE % KEY3 + "[802-1x]\npassword=%s\n" % SECRET).replace("\n", "\r\n"), False),
    "keyfile, a password on a rejected line": (KEYFILE % KEY3 + "[802-1x]\n; password %s\n" % SECRET, False),
    "keyfile, an encoding key": (KEYFILE % KEY3 + "[user]\nEncoding=latin1\n", False),
    "keyfile, a tab in a group name": (KEYFILE % KEY3 + "[pro\txy]\n", False),
    "keyfile, a route behind a form feed": (
        KEYFILE % (KEY3 + "\n\froute3=172.16.0.0/12,192.168.2.24"), False),
    "keyfile, a route behind a carriage return": (
        KEYFILE % (KEY3 + "\n\rroute3=172.16.0.0/12,192.168.2.24"), False),
}

DROPIN_CASES = {
    "drop-in, the role's template": (None, True),
    "drop-in, metric and spaces": (DROPIN.replace("Gateway=", "Gateway = ") + "Metric=100\n", True),
    "drop-in, invalid metric": (DROPIN + "Metric=abc\n", False),
    "drop-in, another key": (DROPIN + "Table=50\n", False),
    "drop-in, a gateway-only route": (DROPIN + f"\n[Route]\nGateway={GW}\n", False),
    "drop-in, another section": (DROPIN + f"\n[Network]\nGateway={GW}\n", False),
    "drop-in, a key given twice": (DROPIN + "Destination=10.100.0.0/24\n", False),
    "drop-in, a continued line": (DROPIN + "Metric=100\\\n", False),
    "drop-in, invalid destination": (DROPIN.replace("10.100.0.0/24", "10.100.0.0"), False),
    "drop-in, leading-zero metric": (DROPIN + "Metric=08\n", False),
    "drop-in, a gateway behind a carriage return in a comment": (
        DROPIN + "# note\rGateway=192.168.2.1\n", False),
    "drop-in, empty (differs)": ("", False),
}
# A NUL byte refuses the file outright, whichever owns it.
NUL_CASES = [("networkmanager", "keyfile, a NUL byte is refused", KEYFILE % KEY3 + "#\0\n"),
             ("networkd", "drop-in, a NUL byte is refused", DROPIN + "# x\0Gateway=192.168.2.1\n")]

NMCLI_STUB = """\
#!/bin/sh
[ "$*" = "-g UUID,FILENAME connection show" ] || { echo "unexpected nmcli $*" >&2; exit 2; }
echo "$STUB_PROFILE"
"""


def saved_route_cases(tasks, tmp, env):
    """Run the on-disk check on every sample file in one playbook; return failures."""
    tmp = pathlib.Path(tmp)
    stub = tmp / "bin" / "nmcli"
    stub.parent.mkdir()
    stub.write_text(NMCLI_STUB)
    stub.chmod(0o755)

    read = tasks["Read the routes the link manager saved to disk"]
    normalize = tasks["Normalize the saved routes"]
    stop = tasks["Stop if the saved routes differ from wg_remote_subnets"]
    script = read["ansible.builtin.shell"]
    assert script.count("/etc/*)") == 1, "the keyfile path guard moved"
    assert script.count("-user 0 ") == 1, "the keyfile owner guard moved"
    # The samples belong to whoever runs the test, not to root.
    owned = script.replace("-user 0 ", f"-user {os.getuid()} ")

    cases = [("networkmanager", n, c, ok) for n, (c, ok) in KEYFILE_CASES.items()]
    cases += [("networkd", n, c, ok) for n, (c, ok) in DROPIN_CASES.items()]
    # The real script refuses a profile outside /etc; the samples need it to
    # accept the temporary directory instead.
    cases.append(("networkmanager", "keyfile outside /etc is refused", KEYFILE % KEY3, None))
    # NetworkManager's rule, one permission bit at a time, and no symlinks.
    for mode in (0o640, 0o620, 0o610, 0o604, 0o602, 0o601, "symlink"):
        name = mode if mode == "symlink" else f"mode {mode:o}"
        cases.append(("networkmanager", f"keyfile, {name} is refused", KEYFILE % KEY3, mode))

    cases += [(owner, name, content, "nul") for owner, name, content in NUL_CASES]

    # The real tasks must be able to fail the play.
    for task in (read, stop):
        assert not {"ignore_errors", "failed_when"} & set(task), f"{task['name']} cannot fail the play"
    etc = "/etc/systemd/network/"
    assert read["environment"]["DROPIN"].startswith(etc), "the drop-in path moved"

    play_tasks = []
    for i, (owner, name, content, accepted) in enumerate(cases):
        network_file = f"/run/systemd/network/case{i}.network"
        if owner == "networkd":
            path = tmp / "net" / f"case{i}.network.d" / "60-wg-routes.conf"
            path.parent.mkdir(parents=True)
        else:
            path = tmp / f"saved{i}"
        if content is None:
            play_tasks.append({"name": f"render {i}", "ansible.builtin.template": {
                "src": str(ROLE / "templates" / "wg-routes.network.conf.j2"), "dest": str(path)}})
        elif accepted == "symlink":
            target = tmp / f"target{i}"
            target.write_text(content)
            target.chmod(0o600)
            path.symlink_to(target)
        else:
            path.write_text(content)
            path.chmod(accepted if type(accepted) is int else 0o600)
        play_tasks.append({"name": f"facts {i}", "ansible.builtin.set_fact": {
            "wireguard_tunnel_route_owner": owner, "wireguard_tunnel_nm_uuid": UUID,
            "wireguard_tunnel_network_file": network_file}})
        run = dict(read, name=f"read {i}", ignore_errors=True)
        if accepted is not None:
            run["ansible.builtin.shell"] = owned.replace("/etc/*)", f"{tmp}/*)")
        run["environment"] = dict(
            read["environment"],
            DROPIN=read["environment"]["DROPIN"].replace(etc, f"{tmp}/net/"),
            STUB_PROFILE=f"{UUID}:{path}", PATH=f"{stub.parent}:{os.environ['PATH']}")
        clear = {"name": f"clear {i}", "ansible.builtin.set_fact": {"wireguard_tunnel_saved_routes": []}}
        norm = dict(normalize, name=f"normalize {i}",
                    when=[normalize["when"], "wireguard_tunnel_saved is succeeded"])
        check = dict(stop, name=f"stop {i}", register="stopped", ignore_errors=True)
        report = {"name": f"report {i}", "ansible.builtin.debug": {
            "msg": "RESULT{{ {'i': %d, 'read': wireguard_tunnel_saved is succeeded, "
                   "'stopped': stopped is failed, 'saved': wireguard_tunnel_saved_routes} | to_json }}" % i}}
        play_tasks += [run, clear, norm, check, report]

    play = [{
        "hosts": "localhost", "gather_facts": False, "connection": "local",
        "vars": {"wireguard_tunnel_wanted_routes": WANTED,
                 "wg_local_gateway": GW, "wg_remote_subnets": SUBNETS},
        "tasks": play_tasks,
    }]
    path = tmp / "saved.yml"
    path.write_text(yaml.safe_dump(play, sort_keys=False, width=10000))
    out = subprocess.run(["ansible-playbook", "-i", "localhost,", str(path)],
                         capture_output=True, text=True, env=env)
    results = {}
    for line in out.stdout.splitlines():
        if '"msg": "RESULT' in line:
            got = json.loads(json.loads(line.split('"msg": ', 1)[1])[len("RESULT"):])
            results[got["i"]] = got
    if out.returncode != 0 or len(results) != len(cases):
        print(f"FAIL saved routes: exit {out.returncode}, {len(results)}/{len(cases)} results\n"
              f"{out.stdout[-3000:]}{out.stderr[-2000:]}")
        return len(cases), len(cases)

    failures = 0
    if SECRET in out.stdout + out.stderr:
        print("FAIL a saved password reached the play's output")
        failures += 1
    else:
        print("ok   no saved password in the play's output")
    for i, (_, name, _, accepted) in enumerate(cases):
        got = results[i]
        marked = any(r.startswith("unrecognized:") for r in got["saved"])
        if accepted is None or type(accepted) is int or accepted in ("symlink", "nul"):
            ok = not got["read"]
        elif accepted:
            ok = got["read"] and not got["stopped"] and sorted(got["saved"]) == WANTED
        else:
            ok = got["read"] and got["stopped"] and (marked or name.endswith("(differs)"))
        failures += not ok
        print(f"ok   {name}" if ok else f"FAIL {name}: {got}")
    return failures, len(cases)


def routes_only_leaks():
    """Includes in tasks/main.yml that the nightly run would not skip."""
    leaks = []
    for task in yaml.safe_load((ROLE / "tasks" / "main.yml").read_text()):
        if task.get("ansible.builtin.include_tasks") == "client.yml" or "ansible.builtin.meta" in task:
            continue
        when = task.get("when", [])
        if "not (wg_routes_only | bool)" not in (when if isinstance(when, list) else [when]):
            leaks.append(task["name"])
    return leaks


def main():
    bad = backreferences_in_conditionals()
    for b in bad:
        print(f"FAIL regex backreference in a conditional: {b}")
    if bad:
        return 1
    print("ok   no regex backreference in a conditional")
    leaks = routes_only_leaks()
    if leaks:
        print(f"FAIL wg_routes_only does not skip: {', '.join(leaks)}")
        return 1
    print("ok   wg_routes_only leaves only the client routes")
    tasks = {t["name"]: t for t in yaml.safe_load((ROLE / "tasks" / "client.yml").read_text())}
    decide = tasks["Decide who owns the uplink's routes"]
    live = tasks["Find wanted routes the kernel does not hold"]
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
                "vars": dict({"wireguard_tunnel_live_routes": {"stdout": ""}}, **registered,
                             ansible_default_ipv4={"interface": "eth0"},
                             wg_local_gateway=GW, wg_remote_subnets=SUBNETS),
                "tasks": [decide, live, compare, report_task],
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
        saved_failures, saved_total = saved_route_cases(tasks, tmp, env)
    failures += saved_failures
    total = len(CASES) + saved_total
    print(f"{total - failures}/{total} passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
