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

The programs are those of the ranking rig's image, of its newest release:
Python and the rig's libraries, on amd64 where the Mac is arm64, so a last
digit can differ. Keep runs that are compared with each other on one machine.
fw1 also holds the backups' storage and shares its host with the CI runners,
so a run takes 8 of its 12 cores unless told otherwise, and yields to the rest.
Its --memory is set aside for it: when that is not free, it does not start.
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
IMAGE_OF = "rig-task"  # the CronJob whose image is used: the newest release's, which rig-monthly's need not be
MOST_CORES, MOST_MINUTES = 10, 720
#: Seconds until the pod runs (a new image is pulled first), and until the files are in it.
STARTS_IN, SENT_IN = 600, 300
#: And until a deleted run's pod is gone.
GONE_IN = 60
#: Ctrl-C, a kill, a closed terminal.
STOPS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
#: What to do about a Job that is left.
LOOK = f"to look: kubectl -n {NAMESPACE} logs job/%(name)s; to stop it: kubectl -n {NAMESPACE} delete job %(name)s"
#: The pod waits for its files, then runs the command: the arguments of this script. Its last line
#: names this run and says the exit code, the seconds, and how many bytes the command printed.
INSIDE = f"""import os, subprocess, sys, time
until = time.monotonic() + {SENT_IN}
while not os.path.exists('/work/.sent'):
    if time.monotonic() > until:
        sys.exit('the files never came')
    time.sleep(0.5)
os.chdir('/work/repo')
began, size, name = time.monotonic(), 0, os.environ.pop('RUN_NAME')
run = subprocess.Popen(['timeout', '-k', '30', os.environ['RUN_SECONDS'], *sys.argv[1:]], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
while part := os.read(run.stdout.fileno(), 65536):
    sys.stdout.buffer.write(part)
    sys.stdout.buffer.flush()
    size += len(part)
code = run.wait()
code = code if code >= 0 else 128 - code
print(f"\\n{{name}} ended {{code}} {{int(time.monotonic() - began)}} {{size}}", flush=True)
os._exit(code)
"""


class Stopped(Exception):
    """Why there is no result, in one line."""


def kubectl(*args: str, **kw) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["kubectl", "-n", NAMESPACE, *args], text=True, capture_output=True, timeout=kw.pop("timeout", 60), **kw
    )


def asked(*args: str, **kw) -> str:
    r = kubectl(*args, **kw)
    if r.returncode != 0:
        raise Stopped(
            f"kubectl {args[0]} {args[1]}: {(r.stderr or r.stdout).strip()[:300] or f'exit code {r.returncode}'}"
        )
    return r.stdout


def literal(word: str) -> str:
    """`word` as Kubernetes must be given it: it puts variables into `$(NAME)`, and `$$` is one `$`."""
    return word.replace("$", "$$")


def job(name: str, image: str, command: list[str], cores: int, minutes: int, memory: str) -> dict:
    few = str(cores)  # what each library takes for the number of cores
    env = {
        "PYTHON_CPU_COUNT": few,
        "OMP_NUM_THREADS": few,
        "OPENBLAS_NUM_THREADS": few,
        "POLARS_MAX_THREADS": few,
        "PYTHONUNBUFFERED": "1",
        "HOME": "/work",
        "TMPDIR": "/work/tmp",
        "RUN_SECONDS": str(minutes * 60),
        "RUN_NAME": name,
    }
    return {
        "apiVersion": "batch/v1",
        "kind": "Job",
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
                    "securityContext": {
                        "runAsNonRoot": True,
                        "runAsUser": 10001,
                        "runAsGroup": 10001,
                        "fsGroup": 10001,
                        "seccompProfile": {"type": "RuntimeDefault"},
                    },
                    "containers": [
                        {
                            "name": "run",
                            "image": image,
                            "command": [literal(w) for w in ("python3", "-c", INSIDE, *command)],
                            "env": [{"name": k, "value": v} for k, v in env.items()],
                            # All the memory it may take is asked for: with less, it is let in beside other runs and the machine can run out,
                            # and what is killed then can be one of those.
                            "resources": {
                                "requests": {"cpu": "1", "memory": memory},
                                "limits": {"cpu": few, "memory": memory},
                            },
                            "securityContext": {
                                "allowPrivilegeEscalation": False,
                                "readOnlyRootFilesystem": True,
                                "capabilities": {"drop": ["ALL"]},
                            },
                            "volumeMounts": [{"name": "work", "mountPath": "/work"}],
                        }
                    ],
                    "volumes": [{"name": "work", "emptyDir": {"sizeLimit": "10Gi"}}],
                },
            },
        },
    }


def put(tar: tarfile.TarFile, root: int, name: str) -> bool:
    """Put one tracked file into the archive, opened folder by folder from
    `root` and never through a link. False when it is not there."""
    *folders, leaf = name.split("/")
    at = os.dup(root)
    try:
        for folder in folders:
            inner = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=at)
            os.close(at)
            at = inner
        info = tarfile.TarInfo(name)
        if stat.S_ISLNK(os.stat(leaf, dir_fd=at, follow_symlinks=False).st_mode):
            info.type, info.linkname = tarfile.SYMTYPE, os.readlink(leaf, dir_fd=at)
            tar.addfile(info)
            return True
        with open(os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=at), "rb") as f:
            st = os.fstat(f.fileno())
            if not stat.S_ISREG(st.st_mode):
                raise Stopped(f"{name} is a file in git and something else here; nothing was sent")
            info.size, info.mode, info.mtime = st.st_size, st.st_mode & 0o755, int(st.st_mtime)
            tar.addfile(info, f)
        return True
    except FileNotFoundError:
        return False
    except IsADirectoryError as e:
        raise Stopped(f"{name} is a file in git and a folder here; nothing was sent") from e
    except OSError as e:
        raise Stopped(
            f"{name} cannot be read as git tracks it, or a folder above it is a link ({e.strerror}); nothing was sent"
        ) from e
    finally:
        os.close(at)


def pack(repo: Path, to: Path) -> str:
    """An archive of the tracked files as they are now, and in words how many.
    A submodule is another checkout, whose files are not tracked here."""
    listed = subprocess.run(["git", "-C", str(repo), "ls-files", "-s", "-z"], capture_output=True, check=True).stdout
    entries = [e.partition(b"\t") for e in listed.split(b"\0") if e]
    root = os.open(repo, os.O_RDONLY | os.O_DIRECTORY)
    try:
        with tarfile.open(to, "w:gz") as tar:
            put_in = [
                put(tar, root, os.fsdecode(name)) for about, _, name in entries if not about.startswith(b"160000 ")
            ]
    finally:
        os.close(root)
    return f"{sum(put_in)} files of {repo.name}" + (
        f" ({len(entries) - sum(put_in)} that git tracks are not here)" if len(entries) > sum(put_in) else ""
    )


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
            no_room = [
                c.get("message")
                for c in pod["status"].get("conditions", [])
                if c["type"] == "PodScheduled" and c["status"] == "False"
            ]
            why = state.get("waiting", {}).get("reason") or (no_room and no_room[0]) or pod["status"].get("phase", why)
        time.sleep(2)
    raise Stopped(f"it did not start in {STARTS_IN // 60} minutes ({why})")


def send(pod: str, archive: Path) -> None:
    with archive.open("rb") as f:
        r = subprocess.run(
            [
                "kubectl",
                "-n",
                NAMESPACE,
                "exec",
                "-i",
                pod,
                "--",
                "sh",
                "-c",
                "mkdir -p /work/repo /work/tmp && tar -xzf - -C /work/repo && touch /work/.sent",
            ],
            stdin=f,
            capture_output=True,
            timeout=SENT_IN,
        )
    if r.returncode != 0:
        raise Stopped(f"the files could not be sent: {r.stderr.decode(errors='replace').strip()[:300]}")


def state_of(pod: str) -> dict | None:
    """How the pod's container ended, or None while it runs."""
    statuses = json.loads(asked("get", "pod", pod, "-o", "json"))["status"].get("containerStatuses") or [{}]
    return statuses[0].get("state", {}).get("terminated")


def show(stream, name: str, seen: int) -> tuple[int, list[int] | None]:
    """Pass a log on, but for its first `seen` bytes, which were passed on before. Gives how much
    has been now, and the numbers of its last line, or None when that has not come."""
    at, held = (
        0,
        b"",
    )  # `held`: a line's end, passed on only when more follows, since the last line brings one of its own
    for line in stream:
        if not line.endswith(b"\n"):
            break  # broken off within a line, maybe the last one
        if m := re.fullmatch(rb"%s ended (\d+) (\d+) (\d+)\n" % name.encode(), line):
            return seen, [int(n) for n in m.groups()]
        new, held = held + line[:-1], b"\n"
        if at + len(new) > seen:
            sys.stdout.buffer.write(new[max(seen - at, 0) :])
            sys.stdout.buffer.flush()
            seen = at + len(new)
        at += len(new)
    return seen, None


def follow(pod: str, name: str) -> tuple[int, int]:
    """Pass on what the command prints until its last line: (exit code, seconds). A log that breaks
    off is read again from its start, and what was passed on is left out."""
    seen = after_end = 0
    for again in range(20):
        time.sleep(min(again, 5))
        done = state_of(pod)  # before the log is read: what an ended pod says is all there is
        log = subprocess.Popen(["kubectl", "-n", NAMESPACE, "logs", "-f", pod], stdout=subprocess.PIPE)
        try:
            seen, last = show(log.stdout, name, seen)
        finally:
            log.kill()  # it follows for as long as the pod runs
            log.wait()
        if last is not None:
            code, seconds, size = last
            if seen != size:
                raise Stopped(
                    f"{name} ended with {code} and printed {size} bytes, of which {seen} came: the machine no longer has the rest"
                )
            return code, seconds
        after_end += bool(done)
        if after_end == 3:  # the first miss can be the connection's
            why = (
                "it took more memory than --memory allows"
                if done.get("reason") == "OOMKilled"
                else f"{done.get('reason')}, exit code {done.get('exitCode')}"
            )
            raise Stopped(f"{name} has ended ({why}) and its log has no last line; what is above is not all of it")
    raise Stopped(
        f"the log broke off too often, so what is above is not all of it. {name} may still run; {LOOK % {'name': name}}"
    )


def stop(name: str, made: bool) -> str:
    """Delete the Job, and say what is known of it. Not to be broken off by a second Ctrl-C."""
    for s in STOPS:
        signal.signal(s, signal.SIG_IGN)
    until = time.monotonic() + GONE_IN
    try:
        asked(
            "delete",
            "job",
            name,
            "--ignore-not-found",
            "--cascade=foreground",
            f"--timeout={GONE_IN}s",
            timeout=GONE_IN + 30,
        )
        # The Job can be gone before its pod is: someone deleted it otherwise, or it was not seen yet.
        while left := json.loads(asked("get", "pods", "-l", f"job-name={name}", "-o", "json"))["items"]:
            if time.monotonic() > until:
                raise Stopped(f"{left[0]['metadata']['name']} is still there")
            time.sleep(1)
    except (Stopped, OSError, ValueError, subprocess.SubprocessError) as e:
        return f"{name} could NOT be stopped and may still run ({e}); {LOOK % {'name': name}}"
    return (
        f"{name} is stopped and gone"
        if made
        else f"{name} was not seen; if it comes up after all, {LOOK % {'name': name}}"
    )


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--cores", type=int, default=8)
    p.add_argument("--minutes", type=int, default=60, help="it is stopped after this long")
    p.add_argument("--memory", default="6Gi")
    p.add_argument("command", nargs="+")
    a = p.parse_args(argv)
    if not (1 <= a.cores <= MOST_CORES and 1 <= a.minutes <= MOST_MINUTES and re.fullmatch(r"[1-9]\d?Gi", a.memory)):
        p.error(f"--cores is 1 to {MOST_CORES}, --minutes 1 to {MOST_MINUTES}, --memory like 6Gi")
    top = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True)
    if top.returncode != 0:
        p.error("start it in a git checkout")
    repo = Path(os.fsdecode(top.stdout.removesuffix(b"\n")))
    sid = os.environ.get("BRAIN_SESSION_ID", "")
    name = f"run-{sid if sid.isdigit() else 'x'}-{secrets.token_hex(4)}"
    asked_for = made = following = False
    for s in STOPS:
        signal.signal(s, signal.default_int_handler)
    try:
        image = asked(
            "get", "cronjob", IMAGE_OF, "-o", "jsonpath={.spec.jobTemplate.spec.template.spec.containers[0].image}"
        )
        with tempfile.TemporaryDirectory() as td:
            archive = Path(td) / "files.tar.gz"
            sent = pack(repo, archive)
            print(
                f"fw1: {name}, {sent}, {a.cores} cores, at most {a.minutes} min: {shlex.join(a.command)}",
                file=sys.stderr,
            )
            asked_for = True  # from here a Job may be there, whatever the answer
            asked("create", "-f", "-", input=json.dumps(job(name, image, a.command, a.cores, a.minutes, a.memory)))
            made = True
            pod = pod_of(name)
            send(pod, archive)
        following = True
        code, seconds = follow(pod, name)
        print(
            f"fw1: {name} ended with {code}, {seconds} s"
            + (f": its {a.minutes} min were over" if seconds >= a.minutes * 60 else ""),
            file=sys.stderr,
        )
        return code
    except (Stopped, OSError, subprocess.SubprocessError) as e:
        print(f"fw1: no whole result: {e}", file=sys.stderr)
        # A run that was being followed stays: its log can still be read. One that nobody reads, or that never began, goes.
        if asked_for and (not following or isinstance(e, BrokenPipeError)):
            print(f"fw1: {stop(name, made)}", file=sys.stderr)
        elif following and not isinstance(e, Stopped):
            print(f"fw1: {name} may still run; {LOOK % {'name': name}}", file=sys.stderr)
        return 98
    except KeyboardInterrupt:
        print(f"fw1: {stop(name, made) if asked_for else 'nothing was started'}", file=sys.stderr)
        return 130


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
