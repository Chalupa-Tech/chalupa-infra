#!/usr/bin/env python3
"""longhorn-mkfs-guard's reconcile.sh against an API server that answers, and one that does not.

One unreachable API server must not fail the run (2026-12-23: a tunnel was down, the script
waited on that server until the Job's deadline). No reachable server must still fail it.
Renders the chart's own template and runs the script with the real sh and curl against a
local server. Needs helm, curl and PyYAML. Where a port cannot be opened it checks the
time limits only and says so; in CI that is a failure.
"""
import os, pathlib, re, shutil, subprocess, sys, tempfile, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
work = pathlib.Path(tempfile.mkdtemp(prefix="mkfs-guard-"))


def rendered():
    chart = work / "chart"
    (chart / "templates").mkdir(parents=True)
    (chart / "files").mkdir()
    (chart / "Chart.yaml").write_text("apiVersion: v2\nname: guard\nversion: 0.0.0\n")
    shutil.copy(ROOT / "k8s/platform/longhorn/templates/mkfs-guard.yaml", chart / "templates")
    shutil.copy(ROOT / "k8s/platform/longhorn/files/mkfs-guard.sh", chart / "files")
    out = subprocess.run(["helm", "template", "guard", str(chart)], check=True, capture_output=True, text=True).stdout
    return [d for d in yaml.safe_load_all(out) if d]


def once(text, old, new):
    assert text.count(old) == 1, ("expected once in reconcile.sh", old, text.count(old))
    return text.replace(old, new)


docs = rendered()
data = next(d for d in docs if d["kind"] == "ConfigMap")["data"]
job = next(d for d in docs if d["kind"] == "CronJob")["spec"]["jobTemplate"]["spec"]
script = data["reconcile.sh"]
stamp = re.search(r'"chalupa\.tech/mkfs-guard": "([0-9a-f]+)"', data["patch.json"]).group(1)

# Every call goes through api(), so these limits are every call's. Words anywhere outside
# comments, so that an `if curl`, a pipe or a $(...) counts too.
code_lines = "\n".join(l for l in script.splitlines() if not l.lstrip().startswith("#"))
assert len(re.findall(r"\bcurl\b", code_lines)) == 1, "a curl outside api() has no time limit"
# The server below speaks HTTP/1.1 only, so it cannot show what curl does over HTTP/2.
assert re.search(r"\bcurl\b[^\n]*--http1\.1", code_lines), "over HTTP/2 a timed-out try can keep its connection"
limit = {k: int(re.search(rf"--{k} (\d+)", script).group(1)) for k in ("connect-timeout", "max-time", "retry", "retry-delay")}
call = (limit["retry"] + 1) * limit["max-time"] + limit["retry"] * limit["retry-delay"]
calls = len(re.findall(r'\bapi\s+["-]', code_lines))
assert calls == 2 and calls * call <= job["activeDeadlineSeconds"] - 30, ("too long for the Job", calls, call)
assert limit["connect-timeout"] < limit["max-time"] and limit["retry"] >= 2, limit


class API(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"  # it would keep a connection open, as the API server does

    def log_message(self, *a):
        pass

    def answer(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        s = self.server
        with s.lock:
            s.seen.append((self.command, body.decode()))
            s.ports.append(self.client_address[1])
            failing = s.errors > 0
            s.errors -= failing
            silent = self.command in s.silent and s.silent[self.command] > 0
            if silent:
                s.silent[self.command] -= 1
        if silent:
            s.over.wait(30)  # never answers
            return
        reply = s.reply.encode()
        self.send_response(503 if failing else s.status)
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    do_GET = do_PATCH = answer


def run(present=True, silent=None, status=200, errors=0):
    server = ThreadingHTTPServer(("127.0.0.1", 0), API)
    server.daemon_threads = True
    server.block_on_close = False
    server.lock, server.over, server.seen = threading.Lock(), threading.Event(), []
    server.silent, server.status, server.errors, server.ports = dict(silent or {}), status, errors, []
    server.reply = '{"metadata": {"annotations": {"chalupa.tech/mkfs-guard": "%s"}}}' % (stamp if present else "older")
    threading.Thread(target=server.serve_forever, daemon=True).start()
    d = pathlib.Path(tempfile.mkdtemp(dir=work))
    (d / "token").write_text("t")
    (d / "patch.json").write_text(data["patch.json"])
    text = once(script, "sa=/var/run/secrets/kubernetes.io/serviceaccount", f"sa={d}")
    text = once(text, "https://kubernetes.default.svc", "http://127.0.0.1:%d" % server.server_port)
    text = once(text, "@/guard/patch.json", f"@{d}/patch.json")
    text = once(text, "--connect-timeout 4 --max-time 8", "--connect-timeout 1 --max-time 1")  # the same shape, sooner
    env = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
    try:
        done = subprocess.run(["sh", "-c", text], capture_output=True, text=True, timeout=60, env={**env, "TMPDIR": str(d)})
    finally:
        server.over.set()
        server.shutdown()
        server.server_close()
    assert len(set(server.ports)) == len(server.ports), ("two tries shared a connection", server.ports)
    return done.returncode, done.stdout, [m for m, _ in server.seen], server.seen


try:
    ThreadingHTTPServer(("127.0.0.1", 0), API).server_close()
except PermissionError:
    if os.environ.get("CI"):
        raise
    print("SKIP the runs: no port can be opened here. Time limits checked; CI runs the rest.")
    sys.exit(0)

code, out, methods, _ = run()
assert code == 0 and "present" in out and methods == ["GET"], (code, out, methods)
code, out, methods, seen = run(present=False)
assert code == 0 and "patched" in out and methods == ["GET", "PATCH"], (code, out, methods)
assert seen[1][1] == data["patch.json"], "the PATCH sent something else"
for n in (1, limit["retry"]):
    code, out, methods, _ = run(silent={"GET": n})
    assert code == 0 and "present" in out and methods == ["GET"] * (n + 1), ("unanswered tries", n, code, out, methods)
code, out, methods, _ = run(errors=1)
assert code == 0 and "present" in out and methods == ["GET", "GET"], ("a try answered with an error", code, out, methods)
code, out, methods, _ = run(present=False, silent={"PATCH": 1})
assert code == 0 and "patched" in out and methods == ["GET", "PATCH", "PATCH"], (code, out, methods)
code, out, methods, _ = run(present=False, silent={"GET": 99})
assert code != 0 and not out and methods == ["GET"] * (limit["retry"] + 1), ("no server", code, out, methods)
code, out, methods, _ = run(present=False, silent={"PATCH": 99})
assert code != 0 and "patched" not in out, ("the patch never lands", code, out, methods)
code, out, methods, _ = run(present=False, status=403)
assert code != 0 and "PATCH" not in methods and not out, ("refused", code, out, methods)
shutil.rmtree(work, ignore_errors=True)
print("ok: reconcile.sh gets past an unanswered API call, and fails when none is answered")
