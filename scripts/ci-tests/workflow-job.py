#!/usr/bin/env python3
"""Run one job of a GitHub Actions workflow locally, the way the runner would.

Each `run:` step runs in order with `bash -e` in the current directory.
`${{ ... }}` in `run:`, `env:` and `if:` is expanded first, by text
substitution, as GitHub does it: a value that reaches `run:` this way becomes
shell source. Steps with `uses:` are skipped (the caller sets up what they
would have), and so are steps named with --skip.

Only a subset of the expression language is supported, and anything outside it
is a harness error: context paths (inputs, secrets, needs, github, steps),
'single-quoted' strings, whole numbers, true/false/null, ==, !=, &&, ||, !, parentheses and
the status functions success(), failure(), always() and cancelled() (a job
run here is never cancelled), toJSON(<context path>), where a path may end in
`.*.<name>` over a list, and startsWith(<context path>, '<text>'). As on GitHub, a step whose `if:` names no status function
runs only while every step before it succeeded, and one that names one, such
as `!cancelled()`, runs after a failure too. A step with `continue-on-error`
is a harness error. The env context is the job's env, rendered (step env is not in it). String comparison ignores case, as GitHub's does; GitHub's coercion of null and numbers in a comparison (null == '' is true there) is not modelled. A `}}` inside a
quoted string is not supported. The job's own `if:`, its outputs and
reusable-workflow outputs are not evaluated; the test checks those statically.

Usage:
  workflow-job.py WORKFLOW JOB CONTEXT_JSON [--skip NAME]...

CONTEXT_JSON holds the contexts the job reads: {"inputs": {...},
"secrets": {...}, "needs": {...}, "github": {...}}. `steps` is filled in as
the job runs, from each step's $GITHUB_OUTPUT.

Prints each step's output, writes step outputs to $JOB_OUTPUTS (JSON) when
set, appends the job summary to $GITHUB_STEP_SUMMARY when set, and exits 1
when a step fails (the steps after it run only by a status function, as on
GitHub). A harness
error (an unknown context, an unsupported expression) exits 2.
"""

import json
import os
import re
import subprocess
import sys
import tempfile

import yaml


def harness_error(msg):
    print(f"workflow-job: {msg}", file=sys.stderr)
    sys.exit(2)


class CIStr(str):
    """A string that compares case-insensitively, as GitHub expressions do."""

    def __eq__(self, other):
        return isinstance(other, str) and self.lower() == other.lower()

    def __ne__(self, other):
        return not self.__eq__(other)

    __hash__ = str.__hash__


def ci(value):
    return CIStr(value) if isinstance(value, str) else value


STATUS_FUNCTIONS = ("success", "failure", "always", "cancelled")

TOKEN = re.compile(
    r"""\s*(?:
    (?P<str>'(?:[^']|'')*')
  | (?P<num>\d+)(?![\w.])
  | (?P<op>==|!=|&&|\|\||!|\(|\))
  | (?i:tojson)\(\s*(?P<tojson>[A-Za-z_][\w-]*(?:\.(?:[\w-]+|\*))*)\s*\)
  | (?i:startswith)\(\s*(?P<starts>[A-Za-z_][\w-]*(?:\.[\w-]+)*)\s*,\s*'(?P<prefix>[^']*)'\s*\)
  | (?P<call>[A-Za-z_]\w*)\s*\(\s*\)
  | (?P<ref>[A-Za-z_][\w-]*(?:\.[\w-]+)*)
)""",
    re.X,
)


class Ctx:
    def __init__(self, contexts):
        self.contexts = contexts
        # Whether a step of the job has failed: what the status functions read.
        self.failed = False
        # Whether the run was cancelled: only a test that evaluates conditions sets it.
        self.cancelled = False

    def lookup(self, path):
        root, *rest = path.split(".")
        if root in ("true", "false") and not rest:
            return root == "true"
        if root == "null" and not rest:
            return None
        if root not in self.contexts:
            harness_error(f"unknown context {path!r}")
        value = self.contexts[root]
        for i, key in enumerate(rest):
            if key == "*" and isinstance(value, list):
                # The object filter: what follows, of each item that has it.
                if len(rest) != i + 2:
                    harness_error(f"{path!r}: one name after .* is supported")
                return [item[rest[-1]] for item in value if rest[-1] in item]
            if not isinstance(value, dict):
                harness_error(f"{path!r} is not an object")
            if key not in value:
                # GitHub yields '' for a missing step output; a missing
                # input, secret or need is a test setup error.
                if root == "steps":
                    return ""
                harness_error(f"{path!r} is not set in the test context")
            value = value[key]
        return value

    @staticmethod
    def tokens(expr):
        pos = 0
        while pos < len(expr):
            m = TOKEN.match(expr, pos)
            if not m or m.end() == pos:
                if expr[pos:].strip() == "":
                    return
                harness_error(f"cannot parse expression {expr!r}")
            pos = m.end()
            yield m

    def evaluate(self, expr):
        out = []
        # `!` binds tighter than `==` on GitHub and looser in Python: each `!`
        # opens NOT( and is closed after the operand that follows it, a value
        # or a parenthesised group. `pending` holds the depth each was opened at.
        depth, pending = 0, []
        # The token order is checked before Python sees it: an operand (a
        # value, a call or a group, each optionally after `!`) and a binary
        # operator must alternate. Python would accept `(a)(b)` as a call and
        # `()` as a tuple; GitHub refuses both. GitHub does not chain
        # `a == b == c` and Python does, so that is refused too.
        # cmp[d]: a comparison is open at depth d.
        cmp, want_operand = [False], True

        def order_error(what):
            harness_error(f"{what} in {expr!r}")

        def operand_done():
            while pending and pending[-1] == depth:
                pending.pop()
                out.append(")")

        for m in self.tokens(expr):
            op = m["op"]
            if op in ("!", "("):
                if not want_operand:
                    order_error(f"{op!r} after an operand")
                if op == "(":
                    cmp.append(False)
            elif op == ")":
                if want_operand or len(cmp) == 1:
                    order_error("')' with no operand before it, or unbalanced")
                cmp.pop()
            elif op:
                if want_operand:
                    order_error(f"{op!r} with no operand before it")
                want_operand = True
                if op in ("==", "!="):
                    if cmp[-1]:
                        order_error("chained comparison")
                    cmp[-1] = True
                else:
                    cmp[-1] = False
            else:
                if not want_operand:
                    order_error("two operands with no operator between them")
                want_operand = False
            if m["str"]:
                out.append(f"CIStr({m['str'][1:-1].replace(chr(39) * 2, chr(39))!r})")
                operand_done()
            elif m["num"]:
                out.append(str(int(m["num"])))
                operand_done()
            elif m["op"] == "!":
                out.append("NOT(")
                pending.append(depth)
            elif m["op"] == "(":
                out.append("(")
                depth += 1
            elif m["op"] == ")":
                out.append(")")
                depth -= 1
                operand_done()
            elif m["op"]:
                out.append({"&&": " and ", "||": " or "}.get(m["op"], m["op"]))
            elif m["tojson"]:
                # GitHub's toJSON pretty-prints with two spaces.
                out.append(f"CIStr({json.dumps(self.lookup(m['tojson']), indent=2)!r})")
                operand_done()
            elif m["starts"]:
                # Without regard to case, as GitHub's.
                out.append(str(str(self.lookup(m["starts"]) or "").lower().startswith(m["prefix"].lower())))
                operand_done()
            elif m["call"]:
                # Function names are case-insensitive on GitHub.
                status = {
                    "success": not (self.failed or self.cancelled),
                    "failure": self.failed,
                    "always": True,
                    "cancelled": self.cancelled,
                }
                name = m["call"].lower()
                if name not in status:
                    harness_error(f"unsupported function {m['call']}()")
                out.append(str(status[name]))
                operand_done()
            else:
                out.append(f"ci({self.lookup(m['ref'])!r})")
                operand_done()
        if want_operand or len(cmp) != 1:
            order_error("an expression that ends early or is unbalanced")
        try:
            # Joined with spaces, so two adjacent operands stay two tokens.
            return eval(" ".join(out), {"__builtins__": {}, "CIStr": CIStr, "ci": ci, "NOT": lambda v: not v})
        except (SyntaxError, NameError):
            harness_error(f"cannot parse expression {expr!r}")

    def render(self, text):
        def sub(m):
            value = self.evaluate(m.group(1))
            if isinstance(value, bool):
                return "true" if value else "false"
            return "" if value is None else str(value)

        return re.sub(r"\$\{\{(.*?)\}\}", sub, str(text))

    def condition(self, cond):
        if cond is None:
            return not self.failed
        cond = str(cond).strip()
        m = re.fullmatch(r"\$\{\{(.*)\}\}", cond, re.S)
        expr = m.group(1) if m else cond
        # GitHub adds `success() &&` to a condition that calls no status
        # function; a name inside a quoted string is not a call.
        if not any(m["call"] and m["call"].lower() in STATUS_FUNCTIONS for m in self.tokens(expr)):
            expr = f"success() && ({expr})"
        return bool(self.evaluate(expr))


def main():
    args = sys.argv[1:]
    skip = []
    while "--skip" in args:
        i = args.index("--skip")
        skip.append(args[i + 1])
        del args[i : i + 2]
    wf_path, job_id, ctx_path = args
    wf = yaml.safe_load(open(wf_path))
    job = wf["jobs"][job_id]
    contexts = json.load(open(ctx_path))
    contexts.setdefault("steps", {})
    ctx = Ctx(contexts)

    job_env = {k: ctx.render(v) for k, v in (job.get("env") or {}).items()}
    # The env context a step condition reads: the job's env, rendered.
    contexts["env"] = dict(job_env)
    tmp = tempfile.mkdtemp(prefix="workflow-job.")
    for n, step in enumerate(job["steps"]):
        name = step.get("name") or step.get("id") or f"step {n}"
        # A tolerated failure would need outcome and conclusion kept apart;
        # nothing tested here uses it, so it is refused, not half-supported.
        if "continue-on-error" in step:
            harness_error(f"step {name!r}: continue-on-error is not supported")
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
            ctx.failed = True

    if os.environ.get("JOB_OUTPUTS"):
        with open(os.environ["JOB_OUTPUTS"], "w") as f:
            json.dump(contexts["steps"], f)
    sys.exit(1 if ctx.failed else 0)


if __name__ == "__main__":
    main()
