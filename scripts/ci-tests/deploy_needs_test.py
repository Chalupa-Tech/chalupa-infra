#!/usr/bin/env python3
"""Tests what holds a deploy until the migrations it needs are there
(docs/deploy-needs.md): scripts/deploy-needs/check.py on small trees, the
PreSync Job of every chart that waits, and the retry in the ApplicationSet.

The Job's own script runs here, taken from the rendered chart, against a stub
psql. Needs python3 with PyYAML, helm and sh. No cluster, no network.
"""
import contextlib
import glob
import importlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CHECK = os.path.join(ROOT, "scripts/deploy-needs/check.py")
sys.path.insert(0, ROOT)
sys.dont_write_bytecode = True  # no __pycache__ beside the script
# By its full path, the name `bin/brain evidence mutate` knows it by.
check = importlib.import_module("scripts.deploy-needs.check")
MIGRATIONS = "k8s/apps/schwab/timescaledb/migrations"
APPSET = "k8s/bootstrap/user-apps-appset.yaml"
MET, UNMET = 0, 10
DAY = 24 * 60 * 60


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(text if isinstance(text, bytes) else text.encode())


class Temp(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="deploy-needs-test.")
        self.addCleanup(shutil.rmtree, self.dir, ignore_errors=True)


class Tree(Temp):
    """A tree with one chart that waits, and migrations 001 and 002."""

    def setUp(self):
        super().setUp()
        self.chart = "k8s/apps/schwab/svc"
        self.put(f"{self.chart}/Chart.yaml", "name: svc\n")
        self.put(f"{self.chart}/templates/wait.yaml", '{{ .Files.Get "needs.yaml" }}\n')
        self.put(f"{MIGRATIONS}/001_first.sql", "")
        self.put(f"{MIGRATIONS}/002_second.sql", "")

    def put(self, path, text):
        write(os.path.join(self.dir, path), text)

    def needs(self, text, name="needs.yaml"):
        self.put(f"{self.chart}/{name}", text)


class CommandLine(Tree):
    def test_the_command_itself(self):
        """The exit status the workflows read, from the folder they run it in."""
        for text, want in (('migrations:\n  - "001_first"\n', MET), ('migrations:\n  - "009_x"\n', UNMET)):
            self.needs(text)
            r = subprocess.run([sys.executable, CHECK], cwd=self.dir, capture_output=True, text=True)
            self.assertEqual(r.returncode, want, r.stdout + r.stderr)
        self.needs("")
        r = subprocess.run([sys.executable, CHECK], cwd=self.dir, capture_output=True, text=True)
        self.assertNotIn(r.returncode, (MET, UNMET))


class Check(Tree):
    def run_check(self, *args):
        """main() in this process, so that a mutation run sees which lines ran."""
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = check.main(["check.py", *(args or [self.dir])])
        return code, out.getvalue()

    def refused(self, *said):
        """The answer is neither yes nor "not yet", and says why."""
        code, out = self.run_check()
        self.assertNotIn(code, (MET, UNMET), out)
        for text in said:
            self.assertIn(text, out)

    def test_no_file_needs_nothing(self):
        self.assertEqual(self.run_check()[0], MET)

    def test_migrations_that_exist(self):
        self.needs('---\n# why\nmigrations:   # these\n  - "001_first"\n\n  # and\n  - "002_second"  # new\n')
        code, out = self.run_check()
        self.assertEqual(code, MET, out)
        self.assertEqual(out, "deploy needs: met (2 named and here)\n")

    def test_entries_need_no_indent_and_no_last_newline(self):
        self.needs('migrations:\n- "001_first"\n- "002_second"')
        self.assertEqual(self.run_check()[0], MET)

    def test_a_migration_that_does_not_exist(self):
        self.needs('migrations:\n  - "001_first"\n  - "003_third"\n')
        code, out = self.run_check()
        self.assertEqual(code, UNMET, out)
        # Only what is missing, by its path in the tree.
        self.assertEqual(out, f"{self.chart} needs migration 003_third, which is not in {MIGRATIONS}\n")

    def test_a_name_is_matched_whole(self):
        for name in ("001_firs", "001_first_x", "002_first"):
            with self.subTest(name):
                self.needs(f'migrations:\n  - "{name}"\n')
                self.assertEqual(self.run_check()[0], UNMET)

    def test_a_folder_is_not_a_migration(self):
        self.put(f"{MIGRATIONS}/003_third.sql/x", "")
        self.needs('migrations:\n  - "003_third"\n')
        self.assertEqual(self.run_check()[0], UNMET)

    def test_every_chart_is_looked_at(self):
        self.needs('migrations:\n  - "001_first"\n')
        for path in ("k8s/apps/other", "k8s/platform/deep/er"):
            self.put(f"{path}/Chart.yaml", "name: o\n")
            self.put(f"{path}/templates/w.yaml", '"needs.yaml"')
            self.put(f"{path}/needs.yaml", 'migrations:\n  - "009_missing"\n')
        code, out = self.run_check()
        self.assertEqual(code, UNMET, out)
        self.assertIn("k8s/apps/other needs", out)
        self.assertIn("k8s/platform/deep/er needs", out)

    def test_unreadable_wins_over_unmet(self):
        self.needs('migrations:\n  - "009_missing"\n')
        self.put("k8s/apps/other/needs.yaml", "")
        self.refused("k8s/apps/other/needs.yaml", "009_missing")

    def test_refused_text(self):
        one = 'migrations:\n  - "001_first"\n'
        for what, text, said in [
            ("an empty file", "", "empty"),
            ("only a comment", "# migrations:\n", "empty"),
            ("a typo in the key", 'migration:\n  - "001_first"\n', "unknown key 'migration'"),
            ("a key that does not exist yet", one + "services:\n", "unknown key 'services'"),
            ("a key in another case", 'Migrations:\n  - "001_first"\n', "unknown key"),
            ("no entry", "migrations:\n", "lists nothing"),
            ("an empty list", "migrations: []\n", "line 1"),
            ("a list on one line", 'migrations: ["001_first"]\n', "line 1"),
            ("the key twice", one + one, "twice"),
            ("an entry twice", one + '  - "001_first"\n', "listed twice"),
            ("an entry before the key", '- "001_first"\n' + one, "line 1"),
            ("no quotes: YAML reads 026_1 as a number", "migrations:\n  - 001_first\n", "line 2"),
            ("the .sql ending", 'migrations:\n  - "001_first.sql"\n', "not a migration's name"),
            ("a path", 'migrations:\n  - "../001_first"\n', "not a migration's name"),
            ("two digits", 'migrations:\n  - "01_first"\n', "not a migration's name"),
            ("shell in a name", 'migrations:\n  - "001_first; true"\n', "not a migration's name"),
            ("a nested entry", one + '    - "002_second"\n', "indented differently"),
            ("a tab", 'migrations:\n\t- "001_first"\n', "character"),
            ("Windows line ends", one.replace("\n", "\r\n"), "character"),
            ("a line of no-break spaces, text to YAML", "\u00a0\n" + one, "line 1"),
            ("a comment after a no-break space", "\u00a0# x\n" + one, "line 1"),
            ("a line end only YAML sees", "# a\u2028services:\n" + one, "character"),
            ("a comment glued to an entry", 'migrations:\n  - "001_first"#x\n', "line 2"),
            ("a second document", one + "---\n" + 'migrations:\n  - "009_x"\n', "line 3"),
            ("two document starts", "---\n---\n" + one, "line 2"),
            ("not UTF-8", b"migrations:\n  - \"001_first\"\n# \xff\n", "decode"),
        ]:
            with self.subTest(what):
                self.needs(text)
                self.refused(f"cannot read {self.chart}/needs.yaml: ", said)

    def test_accepted_text_means_the_same_as_yaml(self):
        text = '---\n# a: b\nmigrations: # c\n\n  - "001_first" # d\n  # - "x"\n  - "002_second"\n'
        self.needs(text)
        self.assertEqual(self.run_check()[0], MET)
        self.assertEqual(yaml.safe_load(text), {"migrations": ["001_first", "002_second"]})

    def test_a_misnamed_file(self):
        for name in ("needs.yml", "need.yaml", "Needs.yaml"):
            with self.subTest(name):
                self.needs('migrations:\n  - "001_first"\n', name)
                self.refused("must be named needs.yaml")
                os.remove(os.path.join(self.dir, self.chart, name))

    def test_a_file_that_cannot_be_opened(self):
        path = os.path.join(self.dir, self.chart, "needs.yaml")
        with self.subTest("a dangling link"):
            os.symlink("nowhere", path)
            self.refused("needs.yaml")
            os.remove(path)
        with self.subTest("a folder"):
            os.mkdir(path)
            self.refused("needs.yaml")

    def test_a_file_no_chart_reads(self):
        self.needs('migrations:\n  - "001_first"\n')
        os.remove(os.path.join(self.dir, self.chart, "templates/wait.yaml"))
        self.refused("would not wait")
        self.put("k8s/apps/nochart/needs.yaml", 'migrations:\n  - "001_first"\n')
        self.refused("not beside a Chart.yaml")

    def test_no_migrations_folder(self):
        shutil.rmtree(os.path.join(self.dir, MIGRATIONS))
        self.needs('migrations:\n  - "001_first"\n')
        self.refused("does not exist")

    def test_not_a_tree(self):
        shutil.rmtree(os.path.join(self.dir, "k8s"))
        self.refused("cannot read the tree")

    def test_usage(self):
        code, out = self.run_check(self.dir, self.dir, "x")
        self.assertNotIn(code, (MET, UNMET))
        self.assertIn("usage: check.py [ROOT [BASE]]", out)

    def test_the_tree_is_the_current_folder_when_none_is_named(self):
        self.needs('migrations:\n  - "009_missing"\n')
        with contextlib.chdir(self.dir), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(check.main(["check.py"]), UNMET)


class Change(Check):
    """A change from one tree to another. All of Check holds for it too, from
    a base with no needs at all."""

    def setUp(self):
        super().setUp()
        self.base = tempfile.mkdtemp(prefix="deploy-needs-test.")
        self.addCleanup(shutil.rmtree, self.base, ignore_errors=True)
        os.mkdir(os.path.join(self.base, "k8s"))

    def run_check(self, *args):
        return super().run_check(*(args or [self.dir, self.base]))

    def merged(self):
        """What is in the tree now is on main; what follows is the change."""
        shutil.rmtree(self.base)
        shutil.copytree(self.dir, self.base)

    def other(self, needs):
        self.put("k8s/apps/other/Chart.yaml", "name: o\n")
        self.put("k8s/apps/other/templates/w.yaml", '"needs.yaml"')
        self.put("k8s/apps/other/needs.yaml", needs)

    def test_another_charts_problem_on_main_holds_nothing(self):
        for needs in ('migrations:\n  - "009_missing"\n', ""):
            with self.subTest(needs):
                self.other(needs)
                self.merged()
                self.needs('migrations:\n  - "001_first"\n')
                self.assertEqual(self.run_check(), (MET, "deploy needs: met (1 named and here)\n"))
                self.needs('migrations:\n  - "008_missing"\n')
                code, out = self.run_check()
                self.assertEqual(code, UNMET)
                self.assertNotIn("k8s/apps/other", out)
                os.remove(os.path.join(self.dir, self.chart, "needs.yaml"))

    def test_a_chart_answers_for_its_own_problem_on_main(self):
        # Merged by hand without its migration; the next version needs it too.
        self.put(f"{self.chart}/values.yaml", "tag: v1\n")
        self.needs('migrations:\n  - "009_missing"\n')
        self.merged()
        self.put(f"{self.chart}/values.yaml", "tag: v2\n")
        self.assertEqual(self.run_check()[0], UNMET)

    def test_a_change_that_takes_a_migration_away(self):
        self.needs('migrations:\n  - "001_first"\n')
        self.merged()
        os.remove(os.path.join(self.dir, MIGRATIONS, "001_first.sql"))
        self.assertEqual(self.run_check()[0], UNMET)

    def test_without_a_base_every_problem_counts(self):
        self.other('migrations:\n  - "009_missing"\n')
        self.merged()
        self.assertEqual(self.run_check()[0], MET)
        self.assertEqual(self.run_check(self.dir)[0], UNMET)

    def test_a_values_file_is_compared_as_it_is(self):
        # Another tool reads it; here only whether it changed matters.
        self.needs('migrations:\n  - "009_missing"\n')
        values = os.path.join(self.dir, self.chart, "values.yaml")
        with open(values, "wb") as f:
            f.write(b"tag: v1 # \xe9\n")
        self.merged()
        self.assertEqual(self.run_check()[0], MET)
        with open(values, "wb") as f:
            f.write(b"tag: v1 # \xe8\n")
        self.assertEqual(self.run_check()[0], UNMET)

    def test_a_base_that_cannot_be_read(self):
        shutil.rmtree(os.path.join(self.base, "k8s"))
        self.needs('migrations:\n  - "009_missing"\n')
        self.refused("cannot read the tree")


class PullRequestCheck(Tree):
    """The step of deploy-needs.yml, on a merge commit as GitHub makes one."""

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                       cwd=self.dir, check=True, capture_output=True)

    def test_a_pull_request_answers_for_what_it_changes(self):
        with open(os.path.join(ROOT, ".github/workflows/deploy-needs.yml"), encoding="utf-8") as f:
            steps = yaml.safe_load(f)["jobs"]["check"]["steps"]
        self.assertEqual(steps[0]["with"]["fetch-depth"], 2)
        os.makedirs(os.path.join(self.dir, "scripts/deploy-needs"))
        shutil.copy(CHECK, os.path.join(self.dir, "scripts/deploy-needs"))
        # Main has a problem in this chart.
        self.needs('migrations:\n  - "009_missing"\n')
        self.git("init", "-q", "-b", "main")
        self.git("add", "-A")
        self.git("commit", "-qm", "main")
        for branch, path, want in (("docs", "docs/a.md", MET), ("deploy", f"{self.chart}/values.yaml", UNMET)):
            self.git("checkout", "-q", "-b", branch, "main")
            self.put(path, "x\n")
            self.git("add", "-A")
            self.git("commit", "-qm", branch)
            self.git("checkout", "-q", "--detach", "main")
            self.git("merge", "-q", "--no-ff", "-m", "merge", branch)
            with tempfile.TemporaryDirectory() as temp:
                r = subprocess.run(["bash", "-e", "-c", steps[1]["run"]], cwd=self.dir, capture_output=True, text=True,
                                   env={**os.environ, "RUNNER_TEMP": temp})
            self.assertEqual(r.returncode, want, r.stdout + r.stderr)


class ReleaseRun(unittest.TestCase):
    def test_the_needs_are_those_of_the_commit_that_was_built(self):
        """Both check out the commit of the run: the build by default, the deploy by name."""
        def checkouts(workflow, job):
            with open(os.path.join(ROOT, ".github/workflows", workflow), encoding="utf-8") as f:
                steps = yaml.safe_load(f)["jobs"][job]["steps"]
            return [s.get("with", {}) for s in steps if s.get("uses", "").startswith("actions/checkout@")]

        source = [c for c in checkouts("release-reusable.yml", "deploy") if c.get("path") == "source"]
        self.assertEqual([c["ref"] for c in source], ["${{ github.sha }}"])
        built = checkouts("build-push-reusable.yml", "build-push")
        self.assertTrue(built)
        self.assertFalse([c for c in built if "ref" in c or "repository" in c])


def charts_that_wait():
    """Charts with a template that reads needs.yaml, from the repository's root."""
    found = []
    for folder, _, files in os.walk(os.path.join(ROOT, "k8s")):
        if os.path.basename(folder) == "templates":
            for name in files:
                with open(os.path.join(folder, name), encoding="utf-8") as f:
                    if '"needs.yaml"' in f.read():
                        found.append(os.path.relpath(os.path.dirname(folder), ROOT))
    return sorted(set(found))


class Chart(Temp):
    """Every chart that waits, rendered with needs of the test's own."""

    def render(self, chart, needs):
        copy = os.path.join(self.dir, "chart")
        shutil.rmtree(copy, ignore_errors=True)
        shutil.copytree(os.path.join(ROOT, chart), copy)
        path = os.path.join(copy, "needs.yaml")
        if os.path.exists(path):
            os.remove(path)
        if needs is not None:
            write(path, needs)
        return subprocess.run(["helm", "template", "t", copy], capture_output=True, text=True)

    def jobs(self, chart, needs):
        r = self.render(chart, needs)
        self.assertEqual(r.returncode, 0, r.stderr)
        return [d for d in yaml.safe_load_all(r.stdout) if d and d["kind"] == "Job"
                and "PreSync" in d["metadata"].get("annotations", {}).get("argocd.argoproj.io/hook", "")]

    def test_go_market_store_waits(self):
        self.assertIn("k8s/apps/schwab/go-market-store", charts_that_wait())

    def test_no_needs_no_job(self):
        for chart in charts_that_wait():
            with self.subTest(chart):
                self.assertEqual(self.jobs(chart, None), [])

    def test_the_job(self):
        for chart in charts_that_wait():
            with self.subTest(chart):
                (job,) = self.jobs(chart, 'migrations:\n  - "001_first"\n  - "002_second"\n')
                notes, spec = job["metadata"]["annotations"], job["spec"]
                self.assertEqual(notes["argocd.argoproj.io/hook"], "PreSync")
                # A Job is immutable: without this the second attempt cannot start.
                self.assertIn("BeforeHookCreation", notes["argocd.argoproj.io/hook-delete-policy"])
                self.assertEqual(spec["backoffLimit"], 0)
                self.assertEqual(spec["template"]["spec"]["restartPolicy"], "Never")
                (box,) = spec["template"]["spec"]["containers"]
                env = {e["name"]: e.get("value") for e in box["env"]}
                self.assertEqual(env["NEEDED"], "001_first 002_second")
                # Two minutes to look, and time to pull the image on top.
                self.assertEqual(env["WAIT_SECONDS"], "120")
                self.assertGreaterEqual(spec["activeDeadlineSeconds"], 180)
                # A rollback waits for a running attempt to end.
                self.assertLessEqual(spec["activeDeadlineSeconds"], 300)
                self.assertTrue(box["resources"]["requests"] and box["resources"]["limits"])

    def test_the_chart_refuses_what_the_check_refuses(self):
        for chart in charts_that_wait():
            for what, needs in [
                ("empty", ""), ("no entry", "migrations:\n"), ("an empty list", "migrations: []\n"),
                ("a typo in the key", 'migration:\n  - "001_first"\n'),
                ("another key", 'migrations:\n  - "001_first"\nservices: {}\n'),
                ("a word for a list", "migrations: 001_first\n"),
                ("a number", "migrations:\n  - 026_1\n"),
                ("shell in a name", 'migrations:\n  - "001_first; true"\n'),
                ("not YAML", "a: b: c\n"),
            ]:
                with self.subTest(what, chart=chart):
                    self.assertNotEqual(self.render(chart, needs).returncode, 0)

    # -- the script ---------------------------------------------------------

    def wait(self, chart, answers, seconds):
        """Run the Job's script. Each answer is (exit code, output) of one
        psql call; the last one repeats. Returns (exit code, output, calls)."""
        (job,) = self.jobs(chart, 'migrations:\n  - "001_first"\n  - "002_second"\n')
        (box,) = job["spec"]["template"]["spec"]["containers"]
        stub = os.path.join(self.dir, "bin")
        shutil.rmtree(stub, ignore_errors=True)
        for i, (code, text) in enumerate(answers, 1):
            write(f"{stub}/answer{i}", text)
            write(f"{stub}/code{i}", str(code))
        write(f"{stub}/psql", '#!/bin/sh\nd=$(dirname "$0"); echo x >> "$d/calls"\n'
              'n=$(grep -c x "$d/calls"); [ -f "$d/answer$n" ] || n=$(ls "$d" | grep -c "^answer")\n'
              'cat "$d/answer$n"; exit "$(cat "$d/code$n")"\n')
        write(f"{stub}/sleep", "#!/bin/sh\nexit 0\n")
        for name in ("psql", "sleep"):
            os.chmod(f"{stub}/{name}", 0o755)
        env = {"PATH": f"{stub}:{os.environ['PATH']}", "NEEDED": "001_first 002_second", "WAIT_SECONDS": str(seconds)}
        r = subprocess.run(box["command"], env=env, capture_output=True, text=True, timeout=60)
        with open(f"{stub}/calls") as f:
            return r.returncode, r.stdout + r.stderr, len(f.readlines())

    def test_the_script(self):
        both = (0, "000_zero.sql\n001_first.sql\n002_second.sql\n")
        denied = (1, "ERROR:  permission denied for schema migrations")
        for chart in charts_that_wait():
            with self.subTest("all applied", chart=chart):
                self.assertEqual(self.wait(chart, [both], 0)[0], 0)
            with self.subTest("one is missing: it is named, and the other is not", chart=chart):
                code, out, _ = self.wait(chart, [(0, "001_first.sql\n")], 0)
                self.assertNotEqual(code, 0)
                self.assertIn("not applied yet: 002_second", out)
            with self.subTest("a longer name is another migration", chart=chart):
                self.assertNotEqual(self.wait(chart, [(0, "001_first.sql\n002_second_x.sql\n1002_second.sql\n")], 0)[0], 0)
            with self.subTest("nothing applied", chart=chart):
                self.assertNotEqual(self.wait(chart, [(0, "")], 0)[0], 0)
            with self.subTest("the login may not read the list: not yet, not a pass", chart=chart):
                code, out, _ = self.wait(chart, [denied], 0)
                self.assertNotEqual(code, 0)
                self.assertIn("permission denied", out)
            with self.subTest("psql fails with the list on its output", chart=chart):
                self.assertNotEqual(self.wait(chart, [(2, both[1])], 0)[0], 0)
            with self.subTest("denied, then missing, then applied: passes in one attempt", chart=chart):
                code, out, calls = self.wait(chart, [denied, (0, "001_first.sql\n"), both], 30)
                self.assertEqual((code, calls), (0, 3), out)
            with self.subTest("it keeps asking until the time is up", chart=chart):
                code, _, calls = self.wait(chart, [denied], 2)
                self.assertNotEqual(code, 0)
                self.assertGreater(calls, 1)


def seconds(text):
    return int(text[:-1]) * {"s": 1, "m": 60, "h": 3600}[text[-1]]


class AppSet(unittest.TestCase):
    def setUp(self):
        with open(os.path.join(ROOT, APPSET)) as f:
            self.spec = yaml.safe_load(f)["spec"]
        self.lists = [g["list"] for g in self.spec["generators"]]
        self.shared = self.spec["template"]["spec"]

    def policy(self, generator):
        return (generator.get("template") or {}).get("spec", {}).get("syncPolicy") or self.shared["syncPolicy"]

    def test_every_app_is_listed_once(self):
        for field in ("name", "path"):
            got = [e[field] for g in self.lists for e in g["elements"]]
            self.assertEqual(sorted(got), sorted(set(got)))

    def test_a_chart_that_waits_is_retried_for_a_day_on_the_newest_commit(self):
        paths = {e["path"]: self.policy(g) for g in self.lists for e in g["elements"]}
        for chart in charts_that_wait():
            with self.subTest(chart):
                retry = paths[chart].get("retry") or {}
                self.assertIs(retry.get("refresh"), True)
                pause = seconds(retry["backoff"]["maxDuration"])
                self.assertGreaterEqual(retry["limit"] * (120 + pause), DAY)
                # A rollback takes at most an attempt and a pause to start.
                self.assertLessEqual(pause, 5 * 60)

    def test_only_a_chart_that_waits_is_retried_for_long(self):
        # The database is in this file: a day of retries would run a failing
        # migration again every few minutes.
        waits = charts_that_wait()
        for g in self.lists:
            if (self.policy(g).get("retry") or {}).get("limit", 0) > 5:
                self.assertEqual([e["path"] for e in g["elements"] if e["path"] not in waits], [])

    def test_a_retry_of_its_own_is_for_a_chart_that_waits_or_tries_its_image(self):
        # The second kind runs its new image before a sync (docs/version-checks.md):
        # a fix must be taken by the next try, and more than a few say nothing new.
        tries = {os.path.relpath(os.path.dirname(os.path.dirname(p)), ROOT)
                 for p in glob.glob(os.path.join(ROOT, "k8s/apps/**/templates/trial-run.yaml"), recursive=True)}
        self.assertTrue(tries)
        retried = {e["path"]: self.policy(g)["retry"] for g in self.lists if self.policy(g).get("retry") for e in g["elements"]}
        self.assertEqual(set(retried), set(charts_that_wait()) | tries)
        for chart in tries:
            self.assertIs(retried[chart]["refresh"], True)
            self.assertLessEqual(retried[chart]["limit"], 5)

    def test_a_list_with_its_own_template_changes_only_the_retry(self):
        for g in self.lists:
            own = (g.get("template") or {}).get("spec")
            if own:
                policy = {k: v for k, v in own["syncPolicy"].items() if k != "retry"}
                self.assertEqual(policy, self.shared["syncPolicy"])
                self.assertEqual(own["destination"], self.shared["destination"])
                self.assertEqual(own["project"], self.shared["project"])
                self.assertNotIn("source", own)
                self.assertEqual(g["template"]["metadata"], {})

    def test_an_app_can_be_paused(self):
        # As the runbook says (docs/runbooks/argocd-pause-app.md): the field is
        # ignored, and no template sets it.
        ignored = [p for d in self.spec["ignoreApplicationDifferences"] for p in d["jsonPointers"]]
        self.assertIn("/spec/syncPolicy/automated/enabled", ignored)
        for g in self.lists:
            self.assertNotIn("enabled", self.policy(g)["automated"])


if __name__ == "__main__":
    unittest.main()
