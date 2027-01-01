#!/usr/bin/env python3
"""Run oracle_firewall.yml's last task on copies of a saved firewall.

A run cut off after the live rules are gone must still clean the file the next
boot loads, so that task may depend on no other. Needs ansible-core and PyYAML;
no root, no iptables, no network.
"""
import os
import pathlib
import subprocess
import sys
import tempfile

import yaml

TASKS = pathlib.Path(__file__).resolve().parents[1] / "tasks/oracle_firewall.yml"
# As Oracle's Ubuntu image ships it, shortened.
IMAGE = """*filter
:INPUT ACCEPT [0:0]
:FORWARD ACCEPT [0:0]
:InstanceServices - [0:0]
-A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
-A INPUT -p tcp -m state --state NEW -m tcp --dport 22 -j ACCEPT
-A INPUT -j REJECT --reject-with icmp-host-prohibited
-A FORWARD -j REJECT --reject-with icmp-host-prohibited
-A InstanceServices -d 169.254.0.0/16 -p tcp -j REJECT --reject-with tcp-reset
COMMIT
"""
# The same as `iptables-save -c` writes it.
COUNTED = IMAGE.replace("-A ", "[12:3456] -A ")


def clean(text):
    return "".join(line for line in text.splitlines(True) if "icmp-host-prohibited" not in line)


def main():
    tasks = yaml.safe_load(TASKS.read_text())
    task = tasks[-1]
    module = task["ansible.builtin.lineinfile"]
    assert module["path"] == "/etc/iptables/rules.v4", module["path"]
    assert not {"when", "notify"} & set(task), "the saved file must be judged by itself"
    failed = False
    with tempfile.TemporaryDirectory() as work:
        env = dict(os.environ, ANSIBLE_LOCAL_TEMP=f"{work}/l", ANSIBLE_REMOTE_TEMP=f"{work}/r",
                   ANSIBLE_HOME=f"{work}/h", ANSIBLE_LOCALHOST_WARNING="false")
        for name, before, changed in (("the image's file", IMAGE, 1), ("one with counters", COUNTED, 1),
                                      ("a clean file", clean(IMAGE), 0)):
            saved = pathlib.Path(work, "rules.v4")
            saved.write_text(before)
            module["path"] = str(saved)
            play = pathlib.Path(work, "play.yml")
            play.write_text(yaml.safe_dump([{"hosts": "localhost", "gather_facts": False, "tasks": [task]}]))
            run = subprocess.run(["ansible-playbook", "-i", "localhost,", "-c", "local", str(play)],
                                 env=env, cwd=work, capture_output=True, text=True)
            good = run.returncode == 0 and saved.read_text() == clean(before) and f"changed={changed}" in run.stdout
            failed |= not good
            print(f"{'ok  ' if good else 'FAIL'} {name}" + ("" if good else f"\n{run.stdout}{run.stderr}{saved.read_text()}"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
