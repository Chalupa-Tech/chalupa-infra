#!/usr/bin/env python3
"""Run one job of a GitHub Actions workflow locally, the way the runner would.

Each `run:` step runs in order with `bash -e` in the current directory.
`${{ ... }}` in `run:`, `env:` and `if:` is expanded first, by text
substitution, exactly as GitHub does it: a value that reaches `run:` this way
becomes shell source. Steps with `uses:` are skipped (the caller sets up what
they would have), and so are steps named with --skip.

Usage:
  workflow-job.py WORKFLOW JOB CONTEXT_JSON [--skip NAME]...

CONTEXT_JSON holds the contexts the job reads: {"inputs": {...},
"secrets": {...}, "needs": {...}, "github": {...}}. `steps` is filled in as
the job runs, from each step's $GITHUB_OUTPUT.

Prints each step's output, writes step outputs to $JOB_OUTPUTS (JSON) when
set, appends the job summary to $GITHUB_STEP_SUMMARY when set, and exits 1
when a step fails (the steps after it do not run, as on GitHub).
"""
import json
import os
import re
import subprocess
import sys
import tempfile

import yaml

TOKEN = re.compile(r"""\s*(?:
    (?P<str>'(?:[^']|'')*')
  | (?P<op>==|!=|&&|\|\||!|\(|\))
  | (?P<call>[A-Za-z_]\w*)\(\)
  | (?P<ref>[A-Za-z_][\w-]*(?:\.[\w-]+)*)
)""", re.X)


class Ctx:
    def __init__(self, contexts):
        self.contexts = contexts

    def lookup(self, path):
        root, *rest = path.split(".")
        if root in ("true", "false") and not rest:
            return root == "true"
        if root == "null" and not rest:
            return None
        if root not in self.contexts:
            raise SystemExit(f"workflow-job: unknown context {path!r}")
        value = self.contexts[root]
        for i, key in enumerate(rest):
            if not isinstance(value, dict):
                raise SystemExit(f"workflow-job: {path!r} is not an object")
            if key not in value:
                # GitHub yields '' for a missing step output; a missing
                # input, secret or need is a test setup error.
                if root == "steps":
                    return ""
                raise SystemExit(f"workflow-job: {path!r} is not set in the test context")
            value = value[key]
        return value

    def evaluate(self, expr):
        out, pos = [], 0
        while pos < len(expr):
            m = TOKEN.match(expr, pos)
            if not m or m.end() == pos:
                if expr[pos:].strip() == "":
                    break
                raise SystemExit(f"workflow-job: cannot parse expression {expr!r}")
            pos = m.end()
            if m["str"]:
                out.append(repr(m["str"][1:-1].replace("''", "'")))
            elif m["op"]:
                out.append({"&&": " and ", "||": " or ", "!": " not "}.get(m["op"], m["op"]))
            elif m["call"]:
                if m["call"] != "success":
                    raise SystemExit(f"workflow-job: unsupported function {m['call']}()")
                out.append("True")
            else:
                out.append(repr(self.lookup(m["ref"])))
        return eval("".join(out), {"__builtins__": {}})

    def render(self, text):
        def sub(m):
            value = self.evaluate(m.group(1))
            if isinstance(value, bool):
                return "true" if value else "false"
            return "" if value is None else str(value)
        return re.sub(r"\$\{\{(.*?)\}\}", sub, str(text))

    def condition(self, cond):
        if cond is None:
            return True
        cond = str(cond).strip()
        m = re.fullmatch(r"\$\{\{(.*)\}\}", cond, re.S)
        return bool(self.evaluate(m.group(1) if m else cond))


def main():
    args = sys.argv[1:]
    skip = []
    while "--skip" in args:
        i = args.index("--skip")
        skip.append(args[i + 1])
        del args[i:i + 2]
    wf_path, job_id, ctx_path = args
    wf = yaml.safe_load(open(wf_path))
    job = wf["jobs"][job_id]
    contexts = json.load(open(ctx_path))
    contexts.setdefault("steps", {})
    ctx = Ctx(contexts)

    job_env = {k: ctx.render(v) for k, v in (job.get("env") or {}).items()}
    tmp = tempfile.mkdtemp(prefix="workflow-job.")
    failed = False
    for n, step in enumerate(job["steps"]):
        name = step.get("name") or step.get("id") or f"step {n}"
        if "uses" in step or name in skip:
            print(f"--- skip: {name}")
            continue
        if not ctx.condition(step.get("if")):
            print(f"--- not run (if): {name}")
            continue
        out_file = os.path.join(tmp, f"out{n}")
        open(out_file, "w").close()
        script = os.path.join(tmp, f"step{n}.sh")
        with open(script, "w") as f:
            f.write(ctx.render(step["run"]))
        env = dict(os.environ)
        env.update(job_env)
        env.update({k: ctx.render(v) for k, v in (step.get("env") or {}).items()})
        env["GITHUB_OUTPUT"] = out_file
        env.setdefault("GITHUB_STEP_SUMMARY", os.path.join(tmp, "summary"))
        print(f"--- run: {name}", flush=True)
        rc = subprocess.call(["bash", "-e", script], env=env)
        outputs = {}
        for line in open(out_file):
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                outputs[k] = v
        if step.get("id"):
            contexts["steps"][step["id"]] = {"outputs": outputs, "outcome": "success" if rc == 0 else "failure"}
        if rc != 0:
            print(f"--- failed ({rc}): {name}")
            failed = True
            break

    if os.environ.get("JOB_OUTPUTS"):
        with open(os.environ["JOB_OUTPUTS"], "w") as f:
            json.dump(contexts["steps"], f)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
