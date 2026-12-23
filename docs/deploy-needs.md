# A deploy waits for what it needs

A service can need a migration before a new version of it runs.
It says so in a file, and nothing deploys until that migration is merged and has run.
Nobody has to hold a branch back or watch the order.

Why it works this way: chalupa-brain `workstreams/platform/briefs/2026-12-deploy-on-merge.md`, design A.
Today it covers migrations of the `market` database, and one service: go-market-store.

## Say what a version needs

In the service's repository, `deploy/needs.yaml`:

```yaml
# What must be in place before this version runs.
migrations:
  - "041_fund_and_bdc_types"
```

- The names are the files in `k8s/apps/schwab/timescaledb/migrations/`, without `.sql`, in double quotes.
- `migrations` is the only key. A version that needs nothing has no file.
- Anything else in the file fails the release run before it opens a deploy pull request: a typo in the key, an empty file, a name without quotes, a file called `needs.yml`, or one in another folder.
- A service's first file also names `042_read_applied_migrations`, which lets its login read what has run. Until it has run, the wait in step 3 below cannot end.
- Leave a name in the file for as long as the code needs it. A rollback puts back the older version's file with it.

The release run copies the file to `needs.yaml` beside the chart's `values.yaml`, in the commit that changes `image.tag`.
Do not edit that copy by hand.

## What happens

1. **The deploy pull request waits.**
   The release run checks whether every named migration is on `main` (`scripts/deploy-needs/check.py`).
   Only this deploy's own needs count: a problem another chart has on `main` does not hold it.
   If a migration is missing, it leaves the pull request open with the label `waiting` and a comment naming what is missing, and ends green.
   The check `Every version has what it needs` is red on that pull request until then.
2. **It merges itself.**
   After every push to `main`, and every hour, `.github/workflows/deploy-waiting.yml` tries each waiting pull request against the newest `main`, one at a time.
   A newer release of the same service closes the older one that waits.
3. **The update waits for the migration to run.**
   Merged is not applied: the database and the service are two Argo CD apps, and each syncs by itself.
   The chart's PreSync Job reads `migrations.schema_migrations` for up to two minutes.
   If a migration is missing, the Job fails and Argo CD stops the sync before it changes anything, so the old version keeps running.
   Argo CD tries again for about a day, every five minutes at most, each time on the newest commit.

## When something is stuck

| What you see | What it means | What to do |
|---|---|---|
| A deploy pull request labelled `waiting` | A migration it names is not on `main` | Merge the migration. To deploy without it, take the name out of the service's file and release again |
| `Deploy Waiting` is red | A waiting pull request conflicts with `main`, could not be checked, or GitHub refused its merge; the log says which | Conflict: close it, or rerun the deploy job of its release. Otherwise rerun `Deploy Waiting` |
| `ArgoCDOutOfSync` for the service, and a failed Job `<service>-wait-for-migrations` | The migration is merged and has not run | `kubectl -n schwab-ddowell logs job/go-market-store-wait-for-migrations` names it. Then look at the migration Job: `docs/timescaledb-migrations.md`, "Read the result" |
| The app stays `OutOfSync` for more than a day | The retries ended, and Argo CD does not try a failed commit again | Fix the migration, then sync the app once by hand |

**Roll back** by reverting the deploy commit, also while an update waits.
The next attempt takes the revert, so it can take five minutes to start.
The older version's own needs are looked up too, and have run already.
If the database cannot be asked at all, remove `needs.yaml` from the chart in the same revert.

**Turn the wait off** for a service by removing `needs.yaml` from its chart in a pull request: the Job is only made when the file is there.
A deploy that is already waiting then merges too, unless it changes the file itself: that one conflicts with `main` and stays open, so close it, and take the migration out of `deploy/needs.yaml` in the service before its next release.
The service's next release copies the file back.

## Add another service

1. Copy `k8s/apps/schwab/go-market-store/templates/wait-for-migrations.yaml` into its chart, with the service's name and its database login.
   A new migration lets that login read `migrations.schema_migrations`, as 042 does for go-market-store: no other login can.
2. Move its entry in `k8s/bootstrap/user-apps-appset.yaml` to the list that has the retry.
   The database's own app must not be in that list: it would run a failing migration again every few minutes.
3. Merge that before the service's first `deploy/needs.yaml` is released.
   The check refuses a `needs.yaml` in a chart that would not wait.

`scripts/ci-tests/deploy_needs_test.py` tests every chart that waits, and that each has the retry.

## A rebuilt cluster

The Job needs the database and the Secret `timescaledb-secrets`, which other apps create, and every app starts at once.
Until both are there, the Job's pod cannot start or cannot log in. Its deadline of four minutes fails it, and the retry covers the rest.
Expect go-market-store to be `OutOfSync`, with failed syncs, until the database is up and the migrations have run.
Nothing has to be done in a special order.

## What it does not do

- It does not know a need that nobody wrote down.
- A sync of chosen resources by hand (`argocd app sync --resource`, or ticking resources in the UI) skips the Job, as it skips every hook. Sync the whole app.
- One automatic path skips the Job too (read in the source of Argo CD v3.6.7).
  When the live app was changed by hand, Argo CD repairs only the changed resources, and a sync of chosen resources runs no hooks.
  If that repair fails and is tried again, the next attempt takes the newest commit, so a release merged in between would start without the wait.
  Turning `selfHeal` off would close this, but a Deployment deleted by accident would then stay deleted, which is the worse of the two.
- It does not order one service after another. A consumer that holds what it is too old to read makes that harmless (the brief, "The rules that remove most of the order").
- A person can merge a red pull request: checks are not required on `main` today. The Job in the cluster still waits.
- When checks become required (platform phase 149), a waiting pull request's red check must be run again before it can merge itself.
