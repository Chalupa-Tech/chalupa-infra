#!/usr/bin/env python3
"""Runs a long calculation on made-up data on the cluster machine fw1, not here.

    python3 <chalupa-infra>/scripts/fw1/run.py [--cores 8] [--minutes 60] [--memory 6Gi] -- python3 scripts/x.py --seed 7

Start it in the repository the command belongs to. It sends that checkout's
tracked files as they are now, an edit not committed yet too, runs the command
there and prints what it prints, and ends with its exit code. A file that git
does not track is never sent: it can be data. Only what the command prints
comes back, so have it print its result, at most a few megabytes: the machine
keeps no more of a log. When the output did not come back whole, it says so and
ends with 98.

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
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

NAMESPACE = "ranking-rig"
IMAGE_OF = "rig-monthly"  # the CronJob whose image is used
MOST_CORES, MOST_MINUTES = 10, 720
#: Seconds until the pod runs (a new image is pulled first), and until the files are in it.
STARTS_IN, SENT_IN = 600, 300
END = "fw1-run-ended"
#: The pod waits for its files, then runs the command: the arguments of this script. Its last line
#: says that the output is whole, the exit code and the seconds it took.
INSIDE = f"""i=0
until [ -e /work/.sent ]; do i=$((i+1)); [ $i -gt {SENT_IN} ] && echo 'the files never came' >&2 && exit 97; sleep 1; done
cd /work/repo; began=$(date +%s)
timeout -k 30 "$RUN_SECONDS" "$@" 2>&1; code=$?
printf '\\n{END} %s %s\\n' "$code" "$(($(date +%s) - began))"; exit "$code"
"""


class Stopped(Exception):
    """Why there is no result, in one line."""


def kubectl(*args: str, **kw) -> subprocess.CompletedProcess:
    return subprocess.run(["kubectl", "-n", NAMESPACE, *args], text=True, capture_output=True, timeout=kw.pop("timeout", 60), **kw)


def asked(*args: str, **kw) -> str:
    r = kubectl(*args, **kw)
    if r.returncode != 0:
        raise Stopped(f"kubectl {args[0]} {args[1]}: {(r.stderr or r.stdout).strip()[:300]}")
    return r.stdout


def literal(word: str) -> str:
    """`word` as Kubernetes must be given it: it puts variables into `$(NAME)`, and `$$` is one `$`."""
    return word.replace("$", "$$")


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
                    "terminationGracePeriodSeconds": 5,
                    "automountServiceAccountToken": False,
                    "enableServiceLinks": False,
                    "nodeSelector": {"compute-class": "framework"},
                    "tolerations": [{"key": "workload", "operator": "Equal", "value": "heavy", "effect": "NoSchedule"}],
                    "securityContext": {"runAsNonRoot": True, "runAsUser": 10001, "runAsGroup": 10001, "fsGroup": 10001,
                                        "seccompProfile": {"type": "RuntimeDefault"}},
                    "containers": [{
                        "name": "run", "image": image,
                        "command": [literal(w) for w in ("sh", "-c", INSIDE, "run", *command)],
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
    """An archive of the tracked files that are there now; how many. Each is a
    file or a link where git has one: what stands in a folder in its place, in a
    submodule or behind a linked folder is not tracked here."""
    listed = subprocess.run(["git", "-C", str(repo), "ls-files", "-s", "-z"], capture_output=True, check=True).stdout
    count = 0
    real = {Path()}
    with tarfile.open(to, "w:gz") as tar:
        for entry in filter(None, listed.split(b"\0")):
            about, _, raw = entry.partition(b"\t")
            name = Path(os.fsdecode(raw))
            if about.startswith(b"160000 ") or not os.path.lexists(repo / name):
                continue
            for folder in name.parents:
                if folder not in real and not stat.S_ISDIR(os.lstat(repo / folder).st_mode):
                    raise Stopped(f"{folder} is not a folder of this checkout but a link, so {name} is not what git tracks; nothing was sent")
                real.add(folder)
            mode = os.lstat(repo / name).st_mode
            if not (stat.S_ISREG(mode) or stat.S_ISLNK(mode)):
                raise Stopped(f"{name} is a file in git and something else here; nothing was sent")
            tar.add(repo / name, arcname=str(name), recursive=False)
            count += 1
    return count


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


def state_of(pod: str) -> dict | None:
    """How the pod's container ended, or None while it runs."""
    statuses = json.loads(asked("get", "pod", pod, "-o", "json"))["status"].get("containerStatuses") or [{}]
    return statuses[0].get("state", {}).get("terminated")


def show(stream, seen: int) -> tuple[int, tuple[int, int] | None]:
    """Pass a log on, but for its first `seen` bytes, which were passed on before. Gives how much
    has been now, and (exit code, seconds) from its last line, or None when that has not come."""
    at, held = 0, b""  # `held`: a line's end, passed on only when more follows, since the last line brings one of its own
    for line in stream:
        if not line.endswith(b"\n"):
            break  # broken off within a line, maybe the last one
        if m := re.fullmatch(rb"%s (\d+) (\d+)\n" % END.encode(), line):
            return seen, (int(m[1]), int(m[2]))
        new, held = held + line[:-1], b"\n"
        if at + len(new) > seen:
            sys.stdout.buffer.write(new[max(seen - at, 0):])
            sys.stdout.buffer.flush()
            seen = at + len(new)
        at += len(new)
    return seen, None


def follow(pod: str, name: str) -> tuple[int, int]:
    """Pass on what the command prints until its last line: (exit code, seconds). A log that breaks
    off is read again from its start, and what was passed on is left out."""
    seen = 0
    for again in range(20):
        time.sleep(min(again, 5))
        done = state_of(pod)  # before the log is read: what an ended pod says is all there is
        log = subprocess.Popen(["kubectl", "-n", NAMESPACE, "logs", "-f", pod], stdout=subprocess.PIPE)
        try:
            seen, last = show(log.stdout, seen)
        finally:
            log.kill()  # it follows for as long as the pod runs
            log.wait()
        if last is not None:
            return last
        if done:
            why = "it took more memory than --memory allows" if done.get("reason") == "OOMKilled" else f"{done.get('reason')}, exit code {done.get('exitCode')}"
            raise Stopped(f"{name} was cut short ({why}); what is above is not all of it")
    raise Stopped(f"the log broke off too often, so what is above is not all of it. {name} may still run")


def stop(name: str) -> str:
    """Delete the Job, and say what is known of it."""
    try:
        r = kubectl("delete", "job", name, "--ignore-not-found", "--cascade=foreground", "--timeout=60s", timeout=90)
        why = "" if r.returncode == 0 else r.stderr.strip()[:300]
    except subprocess.SubprocessError as e:
        why = str(e)
    return f"{name} is stopped and gone" if not why else f"{name} could NOT be stopped and may still run ({why})"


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
    tell = f"to look: kubectl -n {NAMESPACE} logs job/{name}; to stop it: kubectl -n {NAMESPACE} delete job {name}"
    asked_for = False
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        image = asked("get", "cronjob", IMAGE_OF, "-o", "jsonpath={.spec.jobTemplate.spec.template.spec.containers[0].image}")
        with tempfile.TemporaryDirectory() as td:
            archive = Path(td) / "files.tar.gz"
            count = pack(repo, archive)
            print(f"fw1: {name}, {count} files of {repo.name}, {a.cores} cores, at most {a.minutes} min: {shlex.join(a.command)}", file=sys.stderr)
            asked_for = True  # from here a Job may be there, whatever the answer
            asked("create", "-f", "-", input=json.dumps(job(name, image, a.command, a.cores, a.minutes, a.memory)))
            pod = pod_of(name)
            send(pod, archive)
        code, seconds = follow(pod, name)
        at_its_time = code in (124, 137) and seconds >= a.minutes * 60
        print(f"fw1: {name} " + (f"was stopped after {a.minutes} min" if at_its_time else f"ended with {code}") + f", {seconds} s", file=sys.stderr)
        return code
    except (Stopped, OSError, subprocess.SubprocessError) as e:
        print(f"fw1: no whole result: {e}" + (f"\nfw1: {tell}" if asked_for else ""), file=sys.stderr)
        return 98
    except KeyboardInterrupt:
        print(f"fw1: {stop(name) if asked_for else 'nothing was started'}", file=sys.stderr)
        return 130


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
