#!/usr/bin/env python3
"""Tests scripts/fw1/run.py against a stub kubectl. No cluster, no network.

The pod's own script runs here, taken from the Job the stub was given, on the
files the stub was sent, so what is held is what a run does: the tracked files
and no other, the command's output and exit code, and a stop that is said.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUN = ROOT / "scripts" / "fw1" / "run.py"

# A cluster of files: `create` keeps the Job, `exec` unpacks what it is sent, `logs` runs the command there.
KUBECTL = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
at, args = os.environ["STUB"], sys.argv[3:]
p = lambda n: os.path.join(at, n)
open(p("calls"), "a").write(" ".join(args[:3]) + "\n")
def pod(state): return {"metadata": {"name": "pod-1"}, "status": {"containerStatuses": [{"state": state}]}}
if args[0] == os.environ.get("REFUSE"):
    sys.exit("refused by the stub")
if args[:2] == ["get", "cronjob"]:
    print("registry/rig:v1", end="")
elif args[0] == "create":
    open(p("job.json"), "w").write(sys.stdin.read())
elif args[:2] == ["get", "pods"]:
    print(json.dumps({"items": [pod({"running": {}})]}))
elif args[0] == "exec":
    script = args[-1].replace("/work", p("work"))
    os.makedirs(p("work"), exist_ok=True)
    sys.exit(subprocess.run(["sh", "-c", script], stdin=sys.stdin.buffer).returncode)
elif args[0] == "logs":
    if os.environ.get("BREAKS") and not os.path.exists(p("broke")):
        open(p("broke"), "w").close()
        sys.exit(1)
    c = json.load(open(p("job.json")))["spec"]["template"]["spec"]["containers"][0]
    argv = [a.replace("/work", p("work")) if i == 2 else a for i, a in enumerate(c["command"])]
    env = {**os.environ, **{e["name"]: e["value"] for e in c["env"]}, "TMPDIR": at, "HOME": at}
    r = subprocess.run(argv, env=env)
    open(p("ended"), "w").write(str(r.returncode))
elif args[:2] == ["get", "pod"]:
    done = os.path.exists(p("ended"))
    print(json.dumps(pod({"terminated": {"exitCode": int(open(p("ended")).read())}} if done else {"running": {}})))
'''
# macOS has no `timeout`; what matters here is that the command runs under it with the seconds asked for.
TIMEOUT = '#!/bin/sh\necho "$3" > "$STUB/seconds"\nshift 3\nexec "$@"\n'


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
        return subprocess.run([sys.executable, str(RUN), *args], cwd=self.repo, capture_output=True, text=True, timeout=60,
                              env={**os.environ, "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}", "STUB": str(self.at),
                                   "BRAIN_SESSION_ID": "7", **env})

    def spec(self) -> dict:
        return json.loads((self.at / "job.json").read_text())

    def test_the_tracked_files_as_they_are_and_no_other_are_sent(self):
        r = self.run_it("--", "sh", "-c", "find . -type f; cat 'sub dir/a.txt'")
        self.assertEqual((r.returncode, r.stdout), (0, "./sub dir/a.txt\nedited\n"), r.stderr)

    def test_the_commands_words_output_and_exit_code_come_back(self):
        r = self.run_it("--minutes", "2", "--", "sh", "-c", 'printf "%s|" "$@"; exit 7', "x", "a b", "$HOME", "'q'")
        self.assertEqual((r.returncode, r.stdout), (7, "a b|$HOME|'q'|"))
        self.assertEqual((self.at / "seconds").read_text(), "120\n")
        self.assertIn("ended with 7", r.stderr)
        self.assertIn("stopped after 2 min", self.run_it("--minutes", "2", "--", "sh", "-c", "exit 124").stderr)

    def test_a_log_that_breaks_off_is_taken_up_again(self):
        r = self.run_it("--", "echo", "hello", BREAKS="1")
        self.assertEqual((r.returncode, r.stdout), (0, "hello\n"), r.stderr)
        self.assertIn("taking it up again", r.stderr)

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
        self.assertEqual(c["resources"]["limits"], {"cpu": "3", "memory": "2Gi"})
        self.assertIn({"name": "PYTHON_CPU_COUNT", "value": "3"}, c["env"])
        self.assertEqual(job["spec"]["backoffLimit"], 0)
        self.assertGreater(job["spec"]["activeDeadlineSeconds"], 5 * 60)

    def test_what_goes_wrong_is_no_result(self):
        for refuse, says in (("create", "the Job was not made"), ("exec", "could not be sent"), ("get", "kubectl get")):
            with self.subTest(refuse):
                r = self.run_it("--", "true", REFUSE=refuse)
                self.assertEqual((r.returncode, r.stdout), (98, ""))
                self.assertIn(says, r.stderr)
                self.assertEqual("delete job" in r.stderr, refuse == "exec")

    def test_a_size_out_of_bounds_makes_no_job(self):
        for bad in (["--cores", "11"], ["--cores", "0"], ["--minutes", "721"], ["--memory", "6"], ["--memory", "600Gi"]):
            self.assertEqual(self.run_it(*bad, "--", "true").returncode, 2, bad)
        self.assertFalse((self.at / "calls").exists())

    def test_the_image_is_that_of_a_cronjob_that_is_there(self):
        name = re.search(r'^IMAGE_OF = "([a-z-]+)"', RUN.read_text(), re.M)[1]
        texts = [p.read_text() for p in (ROOT / "k8s/apps/ranking-rig").rglob("*.yaml")]
        self.assertTrue(any(re.search(rf"name: {name}\b", t) for t in texts), name)


if __name__ == "__main__":
    unittest.main()
