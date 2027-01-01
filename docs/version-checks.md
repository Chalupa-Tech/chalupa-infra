# How a new version proves itself

A new version of a service either does real work on the cluster or is rolled back by itself.
These are smoke tests on real work: they show that the version starts, reaches what it needs and does its main job once.
They do not show that its results are right; that is for the service's own tests and the data checks.

## The four Rollouts

`go-schwab-feed`, `go-schwab-auth`, `go-notify` (the subscriber) and `go-market-store` are Argo Rollouts with one pod.
On a release the new pod takes over, and then the shared check runs (`k8s/apps/schwab/base/templates/work-check.yaml`).

| Service | The new pod must | Within |
|---|---|---|
| go-schwab-feed | publish a quote | 5 minutes |
| go-schwab-auth | read the login record from OpenBao | 5 minutes |
| go-notify | handle the orders, which the feed publishes every 5 minutes | 10 minutes |
| go-market-store | store a quote | 10 minutes |

There is one reading a minute, and three good ones in a row pass: the pod is up, has never restarted and has done its work, all in the same reading.
A missing metric makes a bad reading, and when the readings run out the check has failed, 2 minutes after the times above.
A query that the metrics store does not answer is not a reading: it is asked again after 10 seconds, makes the check longer, and the 21st in a row fails it.
The three good readings start again after it, so near the end of the readings one such query can fail a good version.
That is 3 to 4 minutes when the store refuses at once, and up to 14 when it does not answer at all.
So a gap in the metrics costs a good version nothing unless it lasts for most of that time.
The times come from the releases of November and December 2026: the slowest good one took 2 minutes for the feed and auth, and 6 for go-market-store and go-notify; of go-notify there were only three to measure.

When the check fails, or the new pod is not ready in 10 minutes, the old version starts again by itself and the alert `VersionRolledBack` says so, once and then daily.
Until then the new version did the work: what a bad feed published stays stored, and quotes it missed are gone.

**What to do then.** Git still names the version that failed, so revert its deploy commit in this repository, or release a fixed version.

```bash
kubectl -n schwab-ddowell get analysisruns
kubectl -n schwab-ddowell describe analysisrun <name>   # each reading
```

**What go-notify's check leaves out.** When no order is due, it shows that the order messages arrive and are read, not that an order reaches Discord.

**What go-schwab-auth's check leaves out.** It reads the stored login; renewing it is due once a week and is not tried.

**The first version on a new cluster is not checked.** Argo Rollouts skips the check when there is no older version to go back to: look at it by hand.

**When a good version is rolled back.** The metrics store or kube-state-metrics was away for most of the check, or the feed was: then go-notify gets no orders and go-market-store no quotes.
Or something the new pod needs was away: the image registry, OpenBao or NATS.
Once that is mended, retry the same version: `kubectl argo rollouts retry rollout <name> -n schwab-ddowell`.

## go-notify's reports

The close, morning and monthly reports are CronJobs on the same image.
Before a change of the chart is applied, `go-notify-trial-run` runs each of them once with sending off.
If one fails, Argo CD applies nothing: the CronJobs and the subscriber keep the old version, and `CronJobFailed` names the Job.
If a second version fails within about an hour, it sends no new message: look at the app in Argo CD after a fix.

It does not prove the send to Discord, nor the close message itself, which is not built with sending off.
It logs in with the database password in use now, not with one the same change brings.
On a day the market is closed, the close and morning runs stop after reading the calendar.
The next scheduled run proves those.

Argo CD tries five more times, a few minutes apart at most, and then stops; a fix or a revert that is merged meanwhile is taken once those tries end.
After an outage that outlasted them, start the same version again: `argocd app sync schwab-ddowell-go-notify`.
If the node that runs the Job dies, the sync can hang with the Job: `argocd app terminate-op schwab-ddowell-go-notify`, then the same `sync`.

Set `trialRun.enabled: false` in `k8s/apps/schwab/go-notify/values.yaml`, and back to `true` once the release is in:

- to deploy while the market database is down, or on a trading day while the feed is, since the close report needs an account snapshot less than 30 minutes old;
- on a rebuilt cluster, where the reports' Secrets arrive with the first sync, which the Job would hold up.

## Services that cannot be Rollouts

`go-event-feed`, `headline-tagger` and `go-paper-trader` must never run twice, and `telemetry-mesh` is a DaemonSet, so nothing puts their old version back.
The alert `VersionDoesNoWork` tells of a pod that has run for more than 10 minutes and shows no finished work: an event read, the names loaded, a healthy comparison of a paper book, a probe that came back.
One finished piece is enough, so it does not tell of one broken source among several, nor of a paper book that no longer trades.
For `headline-tagger` it is the names alone, since the next headline can be hours away.
It also fires when the pod's metrics are not collected, and for a pod that only restarted.
Read the pod's log, and revert its deploy in this repository if the version is the cause.

`statements-live` has no metric that shows its work, and can have none to do for days.
The feed's scheduled jobs are proved by their next run: `CronJobFailed` tells of one that fails.

## Adding a service

Every long-running workload says how it is checked, or CI refuses its chart (`lint/kyverno/policies/require-version-check.yaml`).
One that is no Rollout carries the annotation `chalupatech.com/version-check` with `alert VersionDoesNoWork`, and is added to that alert, or with `none: <why>`.
For a Rollout:

1. Find a metric of the service that rises above 0 only when it has done its job, and measure how long past releases took.
2. Give the Rollout the same two steps as the others, with that metric, its labels and `readings`: the minutes it has for its work plus 3, and 16 at most.
3. Add a working series for it to `WORK` in `scripts/ci-tests/version-check-test.py`.
