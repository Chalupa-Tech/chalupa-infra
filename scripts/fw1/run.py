#!/usr/bin/env python3
"""Runs a long calculation on made-up data on the cluster machine fw1, not here.

    python3 <chalupa-infra>/scripts/fw1/run.py [--cores 8] [--minutes 60] [--memory 6Gi] -- python3 scripts/x.py --seed 7

Start it in the repository the command belongs to. It sends that checkout's
tracked files as they are now, an edit not committed yet too, runs the command
there and prints what it prints, and ends with its exit code. A file that git
does not track is never sent: it can be data. Only what the command prints
comes back, so have it print its result.

For made-up data only. The Job holds no credential, reads no database, and its
output is in the cluster's logs, which every session can read: no licensed row.
A run on licensed rows has its own runner in the repository that owns it.

The programs are those of the ranking rig's image, as its monthly run has it:
Python and the rig's libraries, on amd64 where the Mac is arm64, so a last
digit can differ. Keep runs that are compared with each other on one machine.
fw1 also holds the backups' storage and shares its host with the CI runners,
so a run takes 8 of its 12 cores unless told otherwise, and yields to the rest.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path

NAMESPACE = "ranking-rig"
IMAGE_OF = "rig-monthly"  # the CronJob whose image is used
MOST_CORES, MOST_MINUTES = 10, 720
#: Seconds until the pod runs (a new image is pulled first), and until the files are in it.
STARTS_IN, SENT_IN = 600, 300
#: The pod waits for its files, then runs the command as the arguments of this script.
INSIDE = f"""i=0
until [ -e /work/.sent ]; do i=$((i+1)); [ $i -gt {SENT_IN} ] && echo 'the files never came' >&2 && exit 97; sleep 1; done
cd /work/repo && exec timeout -k 30 "$RUN_SECONDS" "$@"
"""


class Stopped(Exception):
    """Why there is no result, in one line."""


def kubectl(*args: str, **kw) -> subprocess.CompletedProcess:
    return subprocess.run(["kubectl", "-n", NAMESPACE, *args], text=True, capture_output=True, timeout=kw.pop("timeout", 60), **kw)


def asked(*args: str) -> str:
    r = kubectl(*args)
    if r.returncode != 0:
        raise Stopped(f"kubectl {args[0]} {args[1]}: {(r.stderr or r.stdout).strip()[:300]}")
    return r.stdout


def job(name: str, image: str, command: list[str], cores: int, minutes: int, memory: str) -> dict:
    few = str(cores)  # what each library takes for the number of cores
    env = {"PYTHON_CPU_COUNT": few, "OMP_NUM_THREADS": few, "OPENBLAS_NUM_THREADS": few, "POLARS_MAX_THREADS": few,
           "PYTHONUNBUFFERED": "1", "HOME": "/work", "TMPDIR": "/work/tmp", "RUN_SECONDS": str(minutes * 60)}
    return {
        "apiVersion": "batch/v1", "kind": "Job",
        "metadata": {"name": name, "namespace": NAMESPACE, "labels": {"app.kubernetes.io/part-of": "session-run"}},
        "spec": {
            "backoffLimit": 0,
            "activeDeadlineSeconds": minutes * 60 + STARTS_IN + SENT_IN + 60,  # RUN_SECONDS ends it before this
            "ttlSecondsAfterFinished": 86400,
            "template": {
                "metadata": {"labels": {"app.kubernetes.io/part-of": "session-run"}},
                "spec": {
                    "restartPolicy": "Never",
                    "automountServiceAccountToken": False,
                    "enableServiceLinks": False,
                    "nodeSelector": {"compute-class": "framework"},
                    "tolerations": [{"key": "workload", "operator": "Equal", "value": "heavy", "effect": "NoSchedule"}],
                    "securityContext": {"runAsNonRoot": True, "runAsUser": 10001, "runAsGroup": 10001, "fsGroup": 10001,
                                        "seccompProfile": {"type": "RuntimeDefault"}},
                    "containers": [{
                        "name": "run", "image": image,
                        "command": ["sh", "-c", INSIDE, "run", *command],
                        "env": [{"name": k, "value": v} for k, v in env.items()],
                        "resources": {"requests": {"cpu": "1", "memory": "1Gi"}, "limits": {"cpu": few, "memory": memory}},
                        "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                                            "capabilities": {"drop": ["ALL"]}},
                        "volumeMounts": [{"name": "work", "mountPath": "/work"}],
                    }],
                    "volumes": [{"name": "work", "emptyDir": {"sizeLimit": "10Gi"}}],
                },
            },
        },
    }


def pack(repo: Path, to: Path) -> int:
    """The tracked files that are there now, as an archive; how many."""
    listed = subprocess.run(["git", "-C", str(repo), "ls-files", "-z"], capture_output=True, check=True).stdout
    names = [n for n in listed.split(b"\0") if n and os.path.lexists(os.path.join(os.fsencode(repo), n))]
    subprocess.run(["tar", "-c", "-z", "-f", str(to), "-C", str(repo), "--null", "-T", "-"], input=b"\0".join(names) + b"\0",
                   check=True, env={**os.environ, "COPYFILE_DISABLE": "1"})
    return len(names)


def pod_of(name: str) -> str:
    until = time.monotonic() + STARTS_IN
    why = "no pod"
    while time.monotonic() < until:
        for pod in json.loads(asked("get", "pods", "-l", f"job-name={name}", "-o", "json"))["items"]:
            state = (pod["status"].get("containerStatuses") or [{}])[0].get("state", {})
            if "running" in state:
                return pod["metadata"]["name"]
            if "terminated" in state:
                raise Stopped(f"it ended before the files were sent: {state['terminated'].get('reason')}")
            why = state.get("waiting", {}).get("reason") or pod["status"].get("phase", why)
        time.sleep(2)
    raise Stopped(f"it did not start in {STARTS_IN // 60} minutes ({why})")


def send(pod: str, archive: Path) -> None:
    with archive.open("rb") as f:
        r = subprocess.run(["kubectl", "-n", NAMESPACE, "exec", "-i", pod, "--", "sh", "-c",
                            "mkdir -p /work/repo /work/tmp && tar -xzf - -C /work/repo && touch /work/.sent"],
                           stdin=f, capture_output=True, timeout=SENT_IN)
    if r.returncode != 0:
        raise Stopped(f"the files could not be sent: {r.stderr.decode(errors='replace').strip()[:300]}")


def ended(pod: str) -> int | None:
    """The command's exit code, or None while it runs."""
    state = json.loads(asked("get", "pod", pod, "-o", "json"))["status"].get("containerStatuses", [{}])[0].get("state", {})
    done = state.get("terminated")
    if done and done.get("reason") == "OOMKilled":
        print("fw1: it took more memory than --memory allows", file=sys.stderr)
    return done["exitCode"] if done else None


def follow(pod: str, name: str) -> int:
    """Print what the command prints until it has ended. A log that breaks off is taken up again
    from a little before, so a line can come twice and none is left out."""
    since: list[str] = []
    for lost in range(20):
        subprocess.run(["kubectl", "-n", NAMESPACE, "logs", "-f", pod, *since])
        broke = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 2))
        for _ in range(10):
            if (code := ended(pod)) is not None:
                return code
            time.sleep(1)
        print(f"fw1: the log broke off; taking it up again ({lost + 1})", file=sys.stderr)
        since = [f"--since-time={broke}"]
    raise Stopped(f"the log broke off too often. It may still run: kubectl -n {NAMESPACE} logs -f job/{name}")


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--cores", type=int, default=8)
    p.add_argument("--minutes", type=int, default=60, help="it is stopped after this long")
    p.add_argument("--memory", default="6Gi")
    p.add_argument("command", nargs="+")
    a = p.parse_args(argv)
    if not (1 <= a.cores <= MOST_CORES and 1 <= a.minutes <= MOST_MINUTES and re.fullmatch(r"[1-9]\d?Gi", a.memory)):
        p.error(f"--cores is 1 to {MOST_CORES}, --minutes 1 to {MOST_MINUTES}, --memory like 6Gi")
    top = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    if top.returncode != 0:
        p.error("start it in a git checkout")
    repo = Path(top.stdout.strip())
    sid = os.environ.get("BRAIN_SESSION_ID", "")
    name = f"run-{sid if sid.isdigit() else 'x'}-{secrets.token_hex(4)}"
    made = False
    try:
        image = asked("get", "cronjob", IMAGE_OF, "-o", "jsonpath={.spec.jobTemplate.spec.template.spec.containers[0].image}")
        with tempfile.TemporaryDirectory() as td:
            archive = Path(td) / "files.tar.gz"
            count = pack(repo, archive)
            r = kubectl("create", "-f", "-", input=json.dumps(job(name, image, a.command, a.cores, a.minutes, a.memory)))
            if r.returncode != 0:
                raise Stopped(f"the Job was not made: {r.stderr.strip()[:300]}")
            made = True
            print(f"fw1: {name}, {count} files of {repo.name}, {a.cores} cores, at most {a.minutes} min: {shlex.join(a.command)}", file=sys.stderr)
            pod = pod_of(name)
            send(pod, archive)
        code = follow(pod, name)
        print(f"fw1: {name} " + (f"was stopped after {a.minutes} min" if code == 124 else f"ended with {code}"), file=sys.stderr)
        return code
    except (Stopped, subprocess.SubprocessError) as e:
        print(f"fw1: {e}", file=sys.stderr)
        if made:
            print(f"fw1: to stop it: kubectl -n {NAMESPACE} delete job {name}", file=sys.stderr)
        return 98
    except KeyboardInterrupt:
        kubectl("delete", "job", name, "--wait=false") if made else None
        print(f"fw1: stopped, and {name} with it", file=sys.stderr)
        return 130


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
