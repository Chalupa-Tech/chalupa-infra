# Shared rules

The rules every repository's CI runs, kept here so a rule and the workflow that runs it change together.
Design and measurements: chalupa-brain `workstreams/platform/briefs/2026-12-enforcement-mechanisms.md`.

| File | Run by | Blocks |
|---|---|---|
| `golangci-rules.yml` | `go-ci-reusable.yml` Lint job, every Go repository | yes |
| `semgrep/rules.yml` | the Lint job of `go-ci-reusable.yml` and of `python-ci-reusable.yml` | `ERROR` rules; `WARNING` rules only report |
| `ruff.toml` | `python-ci-reusable.yml` Lint job, every Python repository (a repository's own `ruff.toml` is not read; `tests` directories are skipped here, not by the caller) | yes |
| `squawk.toml` | `shared-rules.yml`, over the migrations of `k8s/apps/schwab/timescaledb` and `k8s/apps/sharadar/db` | yes |
| `run.py` with `requirements.txt` | `shared-rules.yml` on every pull request, and `validate-infra.yml` (Ansible), over this repository | yes |
| `kyverno/policies/` | `shared-rules.yml`, over `helm template` of each chart under `k8s/apps` | yes |
| `check_datasource_secrets.py` | `shared-rules.yml`, over every YAML, template and JSON file under `k8s/` | yes |

`shared-rules.yml` also runs the rules' own tests: `semgrep --test --strict lint/semgrep/`, `kyverno test --require-tests lint/kyverno/tests` and `golangci-lint config verify`.
The Kyverno policies cover Pods, Deployments, StatefulSets, DaemonSets, Jobs, CronJobs, Argo Rollouts and CloudNativePG Clusters; a chart that renders another kind of workload adds it to both policies with a test case.

## A linter must say what it read

`python3 lint/run.py yaml|shell|ansible|python|sql` takes the files from git, asks the linter which of them it reads, prints both counts, and fails when a file is left out without a reason in `SKIPPED`, or when nothing was read.
A linter pointed at nothing passes: `ansible-lint --profile production .` read one file from 2026-03-28 to 2026-12-31.
`run.py rendered` and `run.py policies` do the same for the rendered app charts and the Kyverno policies.
Do not put a check before a `|` in a workflow step without `shell: bash`: GitHub's default shell has no `pipefail`, and `kyverno apply ... | tee` passed with failing workloads until platform phase 203.
`test_run.py` plants a fault in each kind of file for each linter; a new linter, or a new kind of file, gets its case there.
To run it here: `pip install -r lint/requirements.txt` in a virtual environment; `LINT_OFFLINE=1` keeps ansible-lint from downloading collections.

## Layout is a tool's work

`python3 lint/run.py fix` lays out every Python, shell and Go file (`ruff format`, `shfmt`, `gofmt`), makes the fixes ruff calls safe, and then runs the linters.
Run it before a commit; CI runs `python3 lint/run.py layout`, which changes nothing and fails on a file `fix` would change.
The settings are `ruff.toml` and `.editorconfig` at the root, and nowhere else.
Files under `k8s/` and `ansible/` are left out, because a change there reaches the cluster when it merges; so are YAML, whose faults yamllint finds, and Markdown.
A commit that only changes the layout is listed in `.git-blame-ignore-revs`: GitHub's blame view reads it, and `git config blame.ignoreRevsFile .git-blame-ignore-revs` does the same here.

## Adding a rule

A rule covers all code, not only new lines, so it goes in with every site it reports fixed, in every repository that runs it.
Measure first: run the rule over each caller of `go-ci-reusable.yml` (or of `python-ci-reusable.yml`, for Python) at `origin/main`.
A rule that waits for a primitive (platform 114b) is added in the change that lands the primitive, with the primitive's own package as its only exclusion.
A new Semgrep or Kyverno rule comes with test cases that it reports what it should and nothing else.

## Silencing one finding

On the line, with the reason:

- Go lint: `//nolint:<linter> // <reason>` (`nolintlint` refuses one without both).
- Semgrep: `// nosemgrep: <rule id> - <reason>` (Go) or `# nosemgrep: <rule id> - <reason>` (Python).
- ruff: `# noqa: <code> - <reason>` (`RUF100` refuses one that suppresses nothing).
- squawk: `-- squawk-ignore <rule>` above the statement in a new migration; an applied migration is never edited (its checksum is recorded), so it is excluded by name in `squawk.toml`, with its hash in `squawk-excluded.sha256`, which `check_squawk_exclusions.py` checks; a pull request that edits or removes a migration on `main` fails.

A path a repository's Semgrep run skips, such as generated code, goes in that repository's `.semgrepignore` with its reason.
