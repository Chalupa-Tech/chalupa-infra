#!/usr/bin/env python3
"""Tests scripts/fw1/run.py against a stub kubectl. No cluster, no network.

The pod's own script runs here, taken from the Job the stub was given, on the
files the stub was sent, so what is held is what a run does: the tracked files
and no other, the command's output and exit code, and a stop that is said.
"""

import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUN = ROOT / "scripts" / "fw1" / "run.py"

# A cluster of files: `create` keeps the Job, `exec` unpacks what it is sent and runs the
# command to its end, `logs` prints what it said. As the kubelet does, `$(NAME)` is filled in and `$$` is one `$`.
KUBECTL = r"""#!/usr/bin/env python3
import json, os, re, subprocess, sys
at, args = os.environ["STUB"], sys.argv[3:]
p = lambda n: os.path.join(at, n)
has = lambda n: os.path.exists(p(n))
open(p("calls"), "a").write(" ".join(args[:3]) + "\n")
def pod(state): return {"metadata": {"name": "pod-1"}, "status": {"containerStatuses": [{"state": state}]}}
if args[0] == "create":
    open(p("job.json"), "w").write(sys.stdin.read())
if args[0] == os.environ.get("REFUSE"):
    sys.exit(3 if os.environ.get("SILENT") else "refused by the stub")
if args[0] == "delete":
    os.replace(p("job.json"), p("deleted.json"))
if args[:2] == ["get", "cronjob"]:
    print("registry/rig:v1", end="")
elif args[:2] == ["get", "pods"] and os.environ.get("FULL") and has("job.json"):
    print(json.dumps({"items": [{"metadata": {"name": "pod-1"}, "status": {"phase": "Pending", "conditions": [
        {"type": "PodScheduled", "status": "False", "message": "1 Insufficient memory"}]}}]}))
elif args[:2] == ["get", "pods"]:
    print(json.dumps({"items": [pod({"running": {}})] if has("job.json") or os.environ.get("LINGERS") else []}))
elif args[0] == "exec":
    os.makedirs(p("work"), exist_ok=True)
    if r := subprocess.run(["sh", "-c", args[-1].replace("/work", p("work"))], stdin=sys.stdin.buffer).returncode:
        sys.exit(r)
    c = json.load(open(p("job.json")))["spec"]["template"]["spec"]["containers"][0]
    given = {e["name"]: e["value"] for e in c["env"]}
    fill = lambda w: re.sub(r"\$\$|\$\((\w+)\)", lambda m: "$" if m[0] == "$$" else given.get(m[1], m[0]), w)
    argv = [fill(a) for a in c["command"]]
    argv[2] = argv[2].replace("/work", p("work"))
    env = {**os.environ, **given, "TMPDIR": at, "HOME": at}
    with open(p("log"), "wb") as log:
        open(p("ended"), "w").write(str(subprocess.run(argv, env=env, stdout=log, stderr=log).returncode))
elif args[0] == "logs":
    text = open(p("log"), "rb").read()
    if os.environ.get("CUT"):
        text = text[:-20]
    if os.environ.get("ROLLED"):  # the machine has turned the log over: its beginning is gone
        text = text[int(os.environ["ROLLED"]):]
    if os.environ.get("BREAKS") and not has("broke"):
        open(p("broke"), "w").close()
        text = text[:int(os.environ["BREAKS"])]
    sys.stdout.buffer.write(text)
    if os.environ.get("STAYS"):
        sys.stdout.flush(); open(p("following"), "w").close(); __import__("time").sleep(30)
elif args[:2] == ["get", "pod"]:
    running = os.environ.get("BREAKS") and not has("broke") and not os.environ.get("ENDED")
    print(json.dumps(pod({"running": {}} if running else {"terminated": {"reason": "Error", "exitCode": int(open(p("ended")).read())}})))
"""
# macOS has no `timeout`: this one notes the seconds asked for, and ends as it does when they are over.
TIMEOUT = """#!/bin/sh
echo "$3" > "$STUB/seconds"
[ -n "$LATE" ] && sleep 1 && exit 124
shift 3
exec "$@"
"""


class TestRun(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name)
        self.repo, self.at, self.bin = (self.tmp / n for n in ("a repo", "at", "bin"))
        for d in (self.repo, self.at, self.bin):
            d.mkdir()
        for name, text in (("kubectl", KUBECTL), ("timeout", TIMEOUT)):
            (self.bin / name).write_text(text)
            (self.bin / name).chmod(0o755)
        (self.repo / "sub dir").mkdir()
        (self.repo / "sub dir" / "a.txt").write_text("committed\n")
        (self.repo / "gone.txt").write_text("x")
        self.git("init", "-q", ".")
        self.git("add", "-A")
        self.git("-c", "user.name=x", "-c", "user.email=x@example.org", "commit", "-qm", "x")
        (self.repo / "sub dir" / "a.txt").write_text("edited\n")
        (self.repo / "gone.txt").unlink()
        (self.repo / "licensed.csv").write_text("a row")

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True)

    def run_it(self, *args, **env):
        return subprocess.run(
            [sys.executable, str(RUN), *args],
            cwd=self.repo,
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env(**env),
        )

    def env(self, **more) -> dict:
        return {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "STUB": str(self.at),
            "BRAIN_SESSION_ID": "7",
            **more,
        }

    def spec(self) -> dict:
        return json.loads((self.at / "job.json").read_text())

    def test_the_tracked_files_as_they_are_and_no_other_are_sent(self):
        r = self.run_it("--", "sh", "-c", "find . -type f; cat 'sub dir/a.txt'")
        self.assertEqual((r.returncode, r.stdout), (0, "./sub dir/a.txt\nedited\n"), r.stderr)

    def test_a_linked_folder_or_a_folder_in_a_files_place_sends_nothing(self):
        away = self.tmp / "away"
        away.mkdir()
        (away / "a.txt").write_text("a licensed row")
        (self.repo / "sub dir").rename(self.tmp / "kept")
        (self.repo / "sub dir").symlink_to(away)
        for wrong in ("a folder above it is a link", "a folder here"):
            r = self.run_it("--", "true")
            self.assertEqual((r.returncode, r.stdout), (98, ""))
            self.assertIn(wrong, r.stderr)
            self.assertFalse((self.at / "job.json").exists())
            if (self.repo / "sub dir").is_symlink():
                (self.repo / "sub dir").unlink()
                (self.repo / "sub dir" / "a.txt").mkdir(parents=True)
                (self.repo / "sub dir" / "a.txt" / "row").write_text("a licensed row")

    def test_a_submodules_files_are_not_sent_and_a_link_is_sent_as_one(self):
        inner = self.repo / "inner"
        inner.mkdir()
        (inner / "data").write_text("x")
        sha = subprocess.run(
            ["git", "-C", str(self.repo), "rev-parse", "HEAD"], capture_output=True, text=True
        ).stdout.strip()
        self.git("update-index", "--add", "--cacheinfo", f"160000,{sha},inner")
        (self.repo / "link").symlink_to("/etc/hosts")
        self.git("add", "link")
        r = self.run_it("--", "sh", "-c", "find . -name data; readlink link")
        self.assertEqual((r.returncode, r.stdout), (0, "/etc/hosts\n"), r.stderr)

    def test_the_commands_words_output_and_exit_code_come_back(self):
        words = ["a b", "$HOME", "'q'", "$(HOME)", "$$"]
        r = self.run_it(
            "--minutes", "2", "--", "sh", "-c", 'printf "%s|" "$@"; echo to stderr >&2; exit 7', "x", *words
        )
        self.assertEqual((r.returncode, r.stdout), (7, "|".join(words) + "|to stderr\n"))
        self.assertEqual((self.at / "seconds").read_text(), "120\n")
        self.assertIn("ended with 7", r.stderr)
        self.assertIn("1 that git tracks are not here", r.stderr)

    def test_only_a_run_that_took_its_time_was_stopped(self):
        self.assertNotIn("were over", self.run_it("--", "sh", "-c", "exit 124").stderr)
        source = RUN.read_text().replace("minutes * 60", "minutes")
        early = self.tmp / "run.py"
        early.write_text(source)
        r = subprocess.run(
            [sys.executable, str(early), "--minutes", "1", "--", "true"],
            cwd=self.repo,
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env(LATE="1"),
        )
        self.assertIn("ended with 124, 1 s: its 1 min were over", r.stderr)

    def test_an_output_that_breaks_off_anywhere_comes_back_whole_and_once(self):
        whole = "one\n\ntwo\nno end"
        for at in range(0, len(whole) + 3):
            with self.subTest(at):
                (self.at / "broke").unlink(missing_ok=True)
                r = self.run_it("--", "printf", whole.replace("\n", "\\n"), BREAKS=str(at) if at else "")
                self.assertEqual((r.returncode, r.stdout), (0, whole), r.stderr)

    def test_a_break_after_the_run_has_ended_is_read_again(self):
        r = self.run_it("--", "echo", "hello", BREAKS="3", ENDED="1")
        self.assertEqual((r.returncode, r.stdout), (0, "hello\n"), r.stderr)

    def test_an_output_that_is_not_whole_is_no_result(self):
        for gone, says in (({"CUT": "1"}, "is not all of it"), ({"ROLLED": "4"}, "printed 14 bytes, of which 10 came")):
            with self.subTest(says):
                r = self.run_it("--", "printf", "one\\ntwo\\nthree\\n", **gone)
                self.assertEqual(r.returncode, 98)
                self.assertIn(says, r.stderr)

    def test_another_runs_last_line_is_output_like_any_other(self):
        whole = "run-7-00000000 ended 0 0 0\nmore\n"
        r = self.run_it("--", "printf", whole.replace("\n", "\\n"))
        self.assertEqual((r.returncode, r.stdout), (0, whole), r.stderr)

    def test_a_tracked_file_that_cannot_be_read_sends_nothing(self):
        (self.repo / "sub dir" / "a.txt").chmod(0)
        r = self.run_it("--", "true")
        self.assertEqual(r.returncode, 98)
        self.assertFalse((self.at / "job.json").exists())

    def test_a_stop_is_said_only_when_job_and_pod_are_gone(self):
        quick = self.tmp / "quick.py"
        quick.write_text(RUN.read_text().replace("GONE_IN = 60", "GONE_IN = 1"))
        unsaid = "could NOT be stopped and may still run"
        for sig, more, says in (
            (signal.SIGTERM, {}, "is stopped and gone"),
            (signal.SIGHUP, {}, "is stopped and gone"),
            (signal.SIGINT, {"REFUSE": "delete"}, unsaid),
            (signal.SIGINT, {"REFUSE": "delete", "SILENT": "1"}, unsaid),
            (signal.SIGINT, {"LINGERS": "1"}, unsaid),
        ):
            with self.subTest(sig=sig, **more):
                (self.at / "following").unlink(missing_ok=True)
                with subprocess.Popen(
                    [sys.executable, str(quick), "--", "true"],
                    cwd=self.repo,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    env=self.env(STAYS="1", CUT="1", **more),
                ) as run:
                    until = time.monotonic() + 30
                    while not (self.at / "following").exists() and time.monotonic() < until:
                        time.sleep(0.05)
                    run.send_signal(sig)
                    err = run.communicate(timeout=30)[1]
                self.assertEqual(run.returncode, 130)
                self.assertIn(says, err)
                self.assertEqual((self.at / "job.json").exists(), more.get("REFUSE") == "delete")

    def test_a_checkout_whose_name_ends_in_a_space_is_the_one_sent(self):
        spaced = self.tmp / "a repo "
        self.repo.rename(spaced)
        self.repo.mkdir()  # the one a trimmed name would mean
        self.git("init", "-q", ".")
        self.repo = spaced
        r = self.run_it("--", "cat", "sub dir/a.txt")
        self.assertEqual((r.returncode, r.stdout), (0, "edited\n"), r.stderr)

    def test_the_job_holds_nothing_and_stays_on_fw1_within_its_bounds(self):
        self.run_it("--cores", "3", "--memory", "2Gi", "--minutes", "5", "--", "true")
        job = self.spec()
        pod = job["spec"]["template"]["spec"]
        [c] = pod["containers"]
        self.assertRegex(job["metadata"]["name"], r"^run-7-[0-9a-f]{8}$")
        self.assertIs(pod["automountServiceAccountToken"], False)
        self.assertNotIn("serviceAccountName", pod)
        self.assertEqual([list(v) for v in pod["volumes"]], [["name", "emptyDir"]])
        self.assertFalse([e for e in c["env"] if "valueFrom" in e] or c.get("envFrom"))
        self.assertEqual(pod["nodeSelector"], {"compute-class": "framework"})
        self.assertEqual(
            c["resources"], {"requests": {"cpu": "1", "memory": "2Gi"}, "limits": {"cpu": "3", "memory": "2Gi"}}
        )
        self.assertIn({"name": "PYTHON_CPU_COUNT", "value": "3"}, c["env"])
        self.assertEqual(job["spec"]["backoffLimit"], 0)
        self.assertGreater(job["spec"]["activeDeadlineSeconds"], 5 * 60)

    def test_a_run_the_machine_has_no_room_for_says_so_and_is_gone(self):
        quick = self.tmp / "quick.py"
        quick.write_text(RUN.read_text().replace("STARTS_IN, SENT_IN = 600, 300", "STARTS_IN, SENT_IN = 1, 300"))
        r = subprocess.run(
            [sys.executable, str(quick), "--", "true"],
            cwd=self.repo,
            capture_output=True,
            text=True,
            timeout=60,
            env=self.env(FULL="1"),
        )
        self.assertEqual((r.returncode, r.stdout), (98, ""))
        self.assertIn("(1 Insufficient memory)", r.stderr)
        self.assertIn("is stopped and gone", r.stderr)

    def test_what_goes_wrong_is_no_result(self):
        for refuse, says in (("create", "kubectl create"), ("exec", "could not be sent"), ("get", "kubectl get")):
            with self.subTest(refuse):
                r = self.run_it("--", "true", REFUSE=refuse)
                self.assertEqual((r.returncode, r.stdout), (98, ""))
                self.assertIn(says, r.stderr)
                self.assertEqual("is stopped and gone" in r.stderr, refuse == "exec")
                self.assertEqual(
                    "if it comes up after all" in r.stderr, refuse == "create"
                )  # the answer can be lost, not the Job

    def test_a_size_out_of_bounds_makes_no_job(self):
        for bad in (
            ["--cores", "11"],
            ["--cores", "0"],
            ["--minutes", "721"],
            ["--memory", "6"],
            ["--memory", "600Gi"],
        ):
            self.assertEqual(self.run_it(*bad, "--", "true").returncode, 2, bad)
        self.assertFalse((self.at / "calls").exists())

    def test_the_image_is_that_of_a_cronjob_that_is_there(self):
        name = re.search(r'^IMAGE_OF = "([a-z-]+)"', RUN.read_text(), re.M)[1]
        texts = [p.read_text() for p in (ROOT / "k8s/apps/ranking-rig").rglob("*.yaml")]
        there = [t for t in texts if re.search(rf"name: {name}\b", t)]
        self.assertTrue(there, name)
        # The live ranking's Jobs may be releases behind (rig-image-fetch-test.py renders the chart and looks too).
        self.assertFalse(
            [t for t in there if "ranking-rig.monthly" in t], name + " runs monthly.version, not the newest release"
        )


if __name__ == "__main__":
    unittest.main()
