# Shared rules

The rules every repository's CI runs, kept here so a rule and the workflow that runs it change together.
Design and measurements: chalupa-brain `workstreams/platform/briefs/2026-12-enforcement-mechanisms.md`.

| File | Run by | Blocks |
|---|---|---|
| `golangci-rules.yml` | `go-ci-reusable.yml` Lint job, every Go repository | yes |
| `semgrep/rules.yml` | `go-ci-reusable.yml` Lint job; py-ranking-rig `ci.yml` Lint job | `ERROR` rules; `WARNING` rules only report |
| `squawk.toml` | `shared-rules.yml`, over `k8s/apps/schwab/timescaledb/migrations/*.sql` | yes |
| `kyverno/policies/` | `shared-rules.yml`, over `helm template` of each chart under `k8s/apps` | yes |

`shared-rules.yml` also runs the rules' own tests: `semgrep --test --strict lint/semgrep/`, `kyverno test --require-tests lint/kyverno/tests` and `golangci-lint config verify`.
The Kyverno policies cover Pods, Deployments, StatefulSets, DaemonSets, Jobs, CronJobs, Argo Rollouts and CloudNativePG Clusters; a chart that renders another kind of workload adds it to both policies with a test case.

## Adding a rule

A rule covers all code, not only new lines, so it goes in with every site it reports fixed, in every repository that runs it.
Measure first: run the rule over each caller of `go-ci-reusable.yml` (and the rig, for Python) at `origin/main`.
A rule that waits for a primitive (platform 114b) is added in the change that lands the primitive, with the primitive's own package as its only exclusion.
A new Semgrep or Kyverno rule comes with test cases that it reports what it should and nothing else.

## Silencing one finding

On the line, with the reason:

- Go lint: `//nolint:<linter> // <reason>` (`nolintlint` refuses one without both).
- Semgrep: `// nosemgrep: <rule id> - <reason>` (Go) or `# nosemgrep: <rule id> - <reason>` (Python).
- ruff (the rig): `# noqa: <code> - <reason>`.
- squawk: `-- squawk-ignore <rule>` above the statement in a new migration; an applied migration is never edited (its checksum is recorded), so it is excluded by name in `squawk.toml`, with its hash in `squawk-excluded.sha256`, which `check_squawk_exclusions.py` checks; a pull request that edits or removes a migration on `main` fails.

A path a repository's Semgrep run skips, such as generated code, goes in that repository's `.semgrepignore` with its reason.
