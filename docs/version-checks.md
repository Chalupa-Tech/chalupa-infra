# How a new version proves itself

A new version of a service either does real work on the cluster or is rolled back by itself.
These are smoke tests on real work: they show that the version starts, reaches what it needs and does its main job once.
They do not show that its results are right; that is for the service's own tests and the data checks.

## The three Rollouts

`go-schwab-feed`, `go-schwab-auth` and `go-notify` (the subscriber) are Argo Rollouts with one pod.
On a release the new pod takes over, and then the shared check runs (`k8s/apps/schwab/base/templates/work-check.yaml`).

| Service | The new pod must | Within |
|---|---|---|
| go-schwab-feed | publish a quote | 5 minutes |
| go-schwab-auth | read the login record from OpenBao | 5 minutes |
| go-notify | handle a message (the feed publishes the orders every 5 minutes) | 10 minutes |

It must also be up in three readings in a row, a minute apart, and must not restart before it has done its work or within those readings.
No data counts as a failure, so a check never waits with no end.
The times come from the releases of November and December 2026: the slowest good one took 2 minutes for the feed and auth, and 6 for go-notify, of which there were only three to measure.

When the check fails, or the new pod is not ready in 10 minutes, the old version starts again by itself and the alert `VersionRolledBack` says so, once and then daily.
Until then the new version did the work: what a bad feed published stays stored, and quotes it missed are gone.

**What to do then.** Git still names the version that failed, so revert its deploy commit in this repository, or release a fixed version.

```bash
kubectl -n schwab-ddowell get analysisruns
kubectl -n schwab-ddowell describe analysisrun <name>   # which of the three failed, and each reading
```

**When a good version is rolled back.** The metrics store was down for 10 minutes, or, for go-notify, the feed was: no order messages came.
Once that is mended, retry the same version: `kubectl argo rollouts retry rollout <name> -n schwab-ddowell`.

## go-notify's reports

The close, morning and monthly reports are CronJobs on the same image.
Before a change of the chart is applied, `go-notify-trial-run` runs each of them once with sending off.
If one fails, Argo CD applies nothing: the CronJobs and the subscriber keep the old version, and `CronJobFailed` names the Job.

It does not prove the send to Discord, nor the close message itself, which is not built with sending off.
On a day the market is closed, the close and morning runs stop after reading the calendar.
The next scheduled run proves those.

Argo CD tries a failed sync five more times, each time with the newest commit, so a revert or a fix is taken without waiting for the tries to end.

Set `trialRun.enabled: false` in `k8s/apps/schwab/go-notify/values.yaml`:

- to deploy while the market database is down, or on a trading day while the feed is, since the close report needs an account snapshot less than 30 minutes old;
- on a rebuilt cluster, where the reports' Secrets arrive with the first sync, which the Job would hold up.

## Adding a service

1. Find a metric of the service that rises above 0 only when it has done its job, and measure how long past releases took.
2. Give the Rollout the same two steps as the others, with that metric, its labels and the minutes (15 at most).
3. Add a working series for it to `WORK` in `scripts/ci-tests/version-check-test.py`.
