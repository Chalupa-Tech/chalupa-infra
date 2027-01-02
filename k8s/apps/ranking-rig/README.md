# ranking-rig

The chart for the ranking rig (`Chalupa-Tech/py-ranking-rig`): its namespace's service account, volume, the suspended `rig-task` CronJob that `rig_job.py` copies into Jobs, the monthly CronJob `rig record` (suspended until data-estate phase 1u), and a NetworkPolicy allowing no ingress and egress only to the market database and DNS.

## The database credential (news-signals phase 2s)

Rig pods read the market database as `rig_reader` (migrations 016 and 031 in the timescaledb chart: SELECT on the price, listing and security id tables only), from `PGHOST` and the rest in the Job template and `PGPASSWORD` from the Secret `rig-reader-db`.
That Secret comes from the SecretStore `openbao-rig`, which logs in to OpenBao as this namespace's `ranking-rig` service account through the Kubernetes auth role `ranking-rig-role`, whose policy `ranking-rig-reader-policy` reads one path, `secret/data/schwab-ddowell/timescaledb/rig_reader`; the timescaledb chart gives CloudNativePG the same value for the managed role.
The policy and role are in `ansible/roles/openbao_setup/tasks/platform_setup.yml`.
The password is seeded once, by hand, before the timescaledb chart first syncs the role (a managed role whose Secret is missing stalls CloudNativePG's role reconcile). The password is generated and checked first (48 hex characters, no newline), and `-cas=0` writes only if the path holds nothing, so a rerun cannot replace a password the database already uses:

```
bash -euo pipefail -c 'pw=$(openssl rand -hex 24); [[ $pw =~ ^[0-9a-f]{48}$ ]]; printf %s "$pw" | bao kv put -cas=0 secret/schwab-ddowell/timescaledb/rig_reader password=-'
```

`PGHOST` is the read replica's service (`database.host`) and `RIG_WRITE_PGHOST` the primary's (`database.writeHost`).
A Job reads the replica once it has replayed what the primary had when the connection was made, and is refused after 10 minutes behind; no Job retries by itself, so it is run again.
Every write goes to the primary, and so do these reads: `rig record`, `reasons` and `import-preview`; what runs on a writer's login (`verify-log`, so the daily `rig-verify-log`, `event`, `action`, `kalshi` and `previews`); and a purge's count.
The weekly `rig-verify-prices` checks the replica's copy, so damage to the primary's disk alone does not show in it.
`rig-monthly` has the primary in `PGHOST` too (`ranking-rig.monthlyContext`), so the replica asks nothing of `monthly.version`.
With no replica to read, set `database.host` to the same name as `database.writeHost`.
A checkout of py-ranking-rig from before v0.27.0 leaves `RIG_WRITE_PGHOST` out of a preview's Job, which then refuses to store: update the checkout.

`PGPASSWORD` is optional in the pod, so a Job that reads no database dataset starts without it.

The rig's Jobs in the namespace `sharadar` have the same login, from their own copy of the password (ExternalSecret `sharadar-rig-market-db`, policy `sharadar-rig-reader-policy`; data-estate phase 3o), which the steps below name beside the rig's own.

Rotating the password: the database and the rig read it through three ExternalSecrets that refresh hourly, each on its own clock, and a Job takes its copy when it starts. So, with no database-backed rig Job submitted meanwhile:

1. Write the new value as the seed does, without `-cas=0`, and note its sha256 (`printf %s "$pw" | shasum -a 256`).
2. Force the three copies to refresh: `kubectl -n schwab-ddowell annotate externalsecret timescaledb-rig-reader-secret force-sync=$(date +%s) --overwrite`, `kubectl -n ranking-rig annotate externalsecret rig-reader-db force-sync=$(date +%s) --overwrite` and `kubectl -n sharadar annotate externalsecret sharadar-rig-market-db force-sync=$(date +%s) --overwrite`.
3. Wait until the three Secrets hold it (`SecretSynced` alone can be the refresh before): `kubectl -n schwab-ddowell get secret timescaledb-rig-reader-secret -o jsonpath='{.data.password}' | base64 -d | shasum -a 256` and the same for `-n ranking-rig secret/rig-reader-db` and `-n sharadar secret/sharadar-rig-market-db` all print the sha256 of step 1 (the last needs k8sadmin).
4. Check that PostgreSQL accepts the new password and refuses the old one (a `psql` login as `rig_reader` with each, through the port-forward), then submit again.

Taking the access away is not a revert: CloudNativePG stops managing a role whose declaration is removed and leaves it as it was, the migration's grants stay (and keep `DROP ROLE` from succeeding), and the OpenBao policy and role are Ansible's. In this order, checking each step before the next:

1. In the timescaledb chart, keep the managed role with `ensure: present`, `login: false` and `disablePassword: true`, and no `passwordSecret`; sync, then check a fresh login as `rig_reader` is refused.
2. As the database owner, `SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'rig_reader';`, and check no session of it remains.
3. A new migration (numbered after 050, so a fresh or restored database that replays them ends with no grants or settings either) revoking the grants and the role's settings (`RESET ALL` covers 016's read-only and timeouts and 050's `temp_file_limit`): `REVOKE ALL ON public.price_daily, public.price_fetches, public.price_fetches_complete, public.corporate_actions, public.listing_snapshots, public.listing_snapshot_complete_runs, public.securities, public.security_symbols, public.security_id_runs, public.statement_facts, public.statement_fetch_counts, public.price_fetch_fingerprints, public.price_superseded_days, public.finra_short_interest FROM rig_reader; REVOKE ALL ON FUNCTION public.price_series_fetches(text, timestamptz, text) FROM rig_reader; ALTER ROLE rig_reader RESET ALL;`. Compare the list with what the role holds by then, and check that `SELECT count(*) FROM information_schema.role_table_grants WHERE grantee = 'rig_reader'` is 0.
4. The credentials, once steps 1 and 2 are checked (they need not wait for the role to be dropped): remove the ExternalSecrets and the SecretStore from both charts (their Secrets go with them: `creationPolicy: Owner`), and `sharadar-rig-market-db` with the `FINRA_PG*` settings from `k8s/apps/sharadar/jobs` (its SecretStore stays), remove the policy and role tasks from `platform_setup.yml` and delete them in OpenBao by hand (`bao delete auth/kubernetes/role/ranking-rig-role`, `bao policy delete ranking-rig-reader-policy`, `bao policy delete sharadar-rig-reader-policy` once `sharadar-role`'s list no longer names it; Ansible never deletes), and `bao kv metadata delete secret/schwab-ddowell/timescaledb/rig_reader`. Tokens the role already issued live out their one-hour TTL: wait it out before calling the access gone. A Job that copied the password into its environment holds a password the database no longer accepts (step 1).
5. To drop the role as well: as the database owner, in the `market` database (the only one it was granted in), `REASSIGN OWNED BY rig_reader TO postgres; DROP OWNED BY rig_reader;` (it may have created large objects, which would block the drop), then set `ensure: absent`, sync, and check `SELECT 1 FROM pg_roles WHERE rolname = 'rig_reader'` returns nothing.

## The forward log's writer (data-estate phase 1z)

`rig record`, `rig verify-log`, `rig event add`, `rig action add` and `rig kalshi log` write the forward log (migration 018) as `forward_log_writer`: INSERT and SELECT on the forward log's tables and `kalshi_trade_log`, and EXECUTE on `record_manual_action`; it cannot update or delete a row, and the database refuses a model entry recorded at or after its month's first open.
The Job template gives it as `RIG_LOG_PGUSER` and `RIG_LOG_PGPASSWORD` (optional, from the Secret `forward-log-writer-db`), beside the reader's `PG*`.
The same SecretStore reads it through a second policy, `ranking-rig-writer-policy`, for one path, `secret/data/schwab-ddowell/timescaledb/forward_log_writer`; the timescaledb chart gives CloudNativePG the same value.
It is seeded the same way, before the timescaledb chart first syncs the role:

```
bash -euo pipefail -c 'pw=$(openssl rand -hex 24); [[ $pw =~ ^[0-9a-f]{48}$ ]]; printf %s "$pw" | bao kv put -cas=0 secret/schwab-ddowell/timescaledb/forward_log_writer password=-'
```

Rotation and removal follow the reader's steps above, with the writer's names (`timescaledb-forward-log-writer-secret`, `forward-log-writer-db`, `ranking-rig-writer-policy`); a removal migration revokes its grants on the forward log's tables, `kalshi_trade_log`, `security_symbols`, `security_id_runs` and `record_manual_action`, and the log's rows stay.

The monthly CronJob runs `rig record` at 1:30, 6:30 and 8:30 AM New York on days 1 to 3, before the month's first open (a run skips what is recorded, and one after the open does nothing), and stays suspended (`monthly.enabled: false`) until data-estate phase 1u freezes the first production model in the rig's `rig/production.yaml`.

### The version that records the month

`monthly.version` in `values.yaml` is the release `rig-monthly` runs, and the one `rig-image-fetch-*` fetches the day before (platform phase 208).
A release of the rig moves `image.tag`, which every other Job here runs, and leaves `monthly.version` alone, so no release has to wait for a month's ranking.
While `monthly.plan` is empty, the rehearsal is a rule for people: CI checks that the version exists, not that anybody rehearsed it.
Once a plan is set, the version moves with the plan (next section) and the program itself refuses a version that did not pass.

To move it with no plan set, after a release:

1. Rehearse the new version. `rig_job.py preview`, with the files under py-ranking-rig's `criteria/monthly/` that have the names `rig/production.yaml` lists, runs on `rig-task`, so on `image.tag`, and writes no entry to the forward log.
   It ranks as `rig record` does, but does not read the list in `production.yaml` and does not write the log.
2. Check that the image each preview names is the version you are about to set: a release in between moves `image.tag`.
3. Open a pull request that changes `monthly.version` alone to that version, with the rehearsal's result in it.

**It has to move before a month whose models change.** The list of each month's models is in the image (`books_from` in `rig/production.yaml`), an entry cannot be taken back, and an older version would record the month with the old list.
v0.25.0 has none for February 2027, so the chart refuses a version before v0.26.0 (`templates/_helpers.tpl`).
The pull request that deploys a later change of the models raises that floor: nothing else notices.
A fix reaches the month's recording only when `monthly.version` names a release that has it.

The rest of the chart is shared, and `preview` rehearses `image.tag` alone.
So after a change to a setting, to the database or to a login, move `monthly.version` to the release that was rehearsed with it.
`preview` does not have the forward log's login. After a change to that one, start a Job from `rig-verify-log`, which reads the log with it; that it may still write shows only when a month is recorded.

### The plan that records the month (data-estate phase 30)

A plan names the models, the comparison funds and the image that record a month; py-ranking-rig's README has what it holds and when a recording takes it.
It is stored in the market database (migration 080), and storing approves nothing: **merging `monthly.version`, `monthly.plan` and `monthly.digest` here is the approval.**
It holds for its month and each one after it, until another is merged.

`rig-rehearse-<the plan's first 12 characters>` runs that plan every night at 5:00 AM New York, as far as the insert, on the image that will record, with the recording's own settings and without the forward log's login.
A second run at 1:00 PM does nothing after a pass.
`rig-monthly` records only after a pass of the last 7 days with no fault of the plan since, and it starts by itself only with `monthly.enabled: true`, which the chart refuses without a plan.
Neither mounts the rig's volume, so no other Job can keep them waiting for it.

| Alert | It means |
|---|---|
| `MonthlyPlanNotRehearsed` | no pass for 34 hours, or a fault of the plan stands; or the month's first open cannot be read, so nothing says how near it is |
| `MonthlyPlanNotReady` | the same in the last 8 days before the month's first open, or the plan is for a later month |
| `MonthlyPlanInUse` | told once, 8 days before: which plan will record the month if nobody changes it |

To replace the plan, or to take a newer version:

1. Store a plan made by the new version's own image (py-ranking-rig's README), and rehearse it there as a candidate.
2. Open a pull request that sets the three values together, and say in it which models it holds and how its rehearsal ended.
3. After the merge, start a Job from its `rig-rehearse-...` at once rather than wait for the night: in the last 8 days before a month an alert comes after 3 hours without a pass.

The way back is a revert of that pull request and a rehearsal of the older plan.
The first plan (February 2027) has no older one: its revert takes away the CronJob `rig-rehearse-...`, and with it what the three alerts read.
A person then records the month with a Job from `rig-monthly`, by the list of models in the image of `monthly.version`, which no rehearsal has tried: compare that version and its list with what is wanted first.
**Do that only for a month with no entry yet.** v0.26.0 knows no plan: it skips what is recorded and adds the rest from its own list, so it would finish a month that the plan began, and no entry can be taken back.
Before it, see that Argo CD has synced the revert, that no Job of `rig-monthly` runs, and that this counts 0 (database `market`): `SELECT count(*) FROM forward_log_entries WHERE period = '<YYYY-MM>'`.
When the plan wrote entries of that month, put version, plan and digest back and let the plan finish it.
`monthly.digest` is also the image that the `rig-image-fetch-...` CronJobs fetch, with `rig-monthly` suspended or not; without one they fetch the version's tag.
Do not change the plan while a month is recorded in part: the rig refuses to finish a month with another plan than the one that began it.

The CronJob `rig-verify-log` runs `rig verify-log` every day at 10:15 AM New York (data-estate phase 3n), as the writer, in a read-only transaction and without the rig's volume; an empty log passes.
The alerts `ForwardLogCheckFailed` and `ForwardLogCheckMissed` read its Jobs.
It finds a changed row, and a missing one anywhere but at the end of the log: without its newest entries the chain still verifies, so after a restore compare the head hash in the Job's log with an earlier one.

## The ledger here does not count (data-estate phase 3zf)

`ledger: uncounted` in `values.yaml` sets `CHALUPA_RIG_LEDGER` in every rig Job here: trials on free data run, and the rig refuses a counted run, a seal and an opening.
The one ledger that counts is in the namespace `sharadar` (`k8s/apps/sharadar/jobs/README.md`, "rig-task").
`scripts/ci-tests/rig-ledger-test.py` fails a pull request after which any chart but `sharadar`'s renders `counted`, or `sharadar`'s does not.
It reads the charts, not the cluster: a Job keeps the setting it was made with, so let every Job end before the setting changes.
A ledger is marked with one role for good, so a change of `ledger` needs a new `storage.chainSuffix` and `rig_job.py init-ledger` with it.
**Do not revert the change that made it `uncounted`** once the ledger in `sharadar` is initialized: a revert brings back `counted`, the `-2` directories and no test, and the old chain's own mark still says `counted`, so both ledgers would count.
To undo something else in that change, change it forward and keep `uncounted` and `-3`.

## The weekly price check (data-estate phase 3zn)

The CronJob `rig-verify-prices` runs `rig verify-prices` every Sunday at 2:00 PM New York, as the reader and without the rig's volume.
It is rendered from rig v0.20.0, the first with the command.
It computes every stored price fingerprint (migration 049) and every superseded pair again from the price rows, over one connection, and fails on a difference, on a fetch finished more than a day ago that has none, and when there is nothing to check.
The alerts `PriceFingerprintCheckFailed` and `PriceFingerprintCheckMissed` read its Jobs.
Run it after a restore or a purge of the market database, before the next trial:

```
kubectl -n ranking-rig create job --from=cronjob/rig-verify-prices "rig-verify-prices-$(date +%m%d-%H%M%S)-by-hand"
```

A Job started by hand raises no alert: read its log.

## The practice rankings' writer (data-estate phase 3zl)

`rig preview` and `rig import-preview` store practice rankings (migration 046) as `practice_ranking_writer`: INSERT and SELECT on the four `practice_ranking_` tables, and nothing else.
No Job template names it. `rig_job.py preview` and `rig_job.py import-preview` add the Secret `practice-ranking-writer-db` to their own Jobs, and take out the forward log's login, the rig's storage settings and its volume.
The SecretStore reads it through a third policy, `ranking-rig-practice-policy`, for one path, `secret/data/schwab-ddowell/timescaledb/practice_ranking_writer`; the timescaledb chart gives CloudNativePG the same value.
The deploy workflow writes the policy and adds it to `ranking-rig-role` (Ansible's `openbao_setup`, `platform_setup.yml`) when the change merges; until it has, `practice-ranking-writer-db` does not sync.
The password is seeded by hand before the merge, since the timescaledb chart needs it at its first sync of the role:

```
bash -euo pipefail -c 'pw=$(openssl rand -hex 24); [[ $pw =~ ^[0-9a-f]{48}$ ]]; printf %s "$pw" | bao kv put -cas=0 secret/schwab-ddowell/timescaledb/practice_ranking_writer password=-'
```

Rotation follows the reader's steps above, with this writer's names (`timescaledb-practice-ranking-writer-secret`, `practice-ranking-writer-db`, `ranking-rig-practice-policy`).
Removal follows the reader's steps 1 to 3 and 5 with those names; the rows stay.
In step 4 take away only what is this writer's: its two ExternalSecrets, its policy (out of `ranking-rig-role`'s list in `platform_setup.yml` first, then `bao policy delete ranking-rig-practice-policy`), and `bao kv metadata delete secret/schwab-ddowell/timescaledb/practice_ranking_writer`.
The SecretStore `openbao-rig` and the role `ranking-rig-role` stay: the reader and the forward log's writer use them.

## The monthly rehearsals' writer (data-estate phase 30)

`rig plan` and `rig rehearse` store monthly plans and their rehearsals (migration 080) as `monthly_rehearsal_writer`: INSERT and SELECT on `monthly_plans`, `monthly_rehearsals` and `monthly_rehearsal_results`, and SELECT on the forward log.
It cannot write the forward log, and each rehearsal asks the database whether that is still so.
The SecretStore reads it through the policy `ranking-rig-rehearsal-policy`, for one path, `secret/data/schwab-ddowell/timescaledb/monthly_rehearsal_writer`; the timescaledb chart gives CloudNativePG the same value.
The deploy workflow writes the policy and adds it to `ranking-rig-role` when the change merges; until it has, `monthly-rehearsal-writer-db` does not sync.
The password is made before the merge, since the timescaledb chart needs it at its first sync of the role:

```
python3 scripts/openbao/secret.py save secret/schwab-ddowell/timescaledb/monthly_rehearsal_writer password --generate
```

Rotation and removal follow the practice writer's section above, with this writer's names.

## Known limits

- `rig_reader` holds what every login role in the database holds by default (PUBLIC): it can read TimescaleDB's job views (`timescaledb_information.job_errors` lists failed background jobs' error text), in a transaction it sets read-write create large objects, and execute TimescaleDB's SECURITY DEFINER routines that PUBLIC may execute, among them one that writes continuous-aggregate watermarks (where the candle views switch from materialized to live rows); its default read-only transaction is not a privilege. Every other login role (notify, pricereader, grafana, the services) has the same. It reads no account, order or position table (the migrations DB test checks the six relations it can SELECT). Revoking PUBLIC defaults is a change for every role, not this chart's.
- The rig's SecretStore reaches OpenBao by its in-cluster HTTP service and the rig connects with `sslmode=require` (encrypted, server not verified), as every other SecretStore and database client in the cluster does; verifying both is a platform change.

Carried from the 2rb reviews (stopped at round 6 by the operator), for a later phase:

- The rig pods' affinity prefers the node of other rig pods, finished ones included, rather than the node the volume is attached to; a Job placed elsewhere waits for the attach within its deadline.
- `image-check-reusable.yml`'s secret scan reads gzip layers and refuses plain zstd ones, but does not walk the OCI index by media type, so a zstd layer that opens with a skippable frame would be left unread.
- The NetworkPolicy is not enforced: the K3s servers run with `disable-network-policy` (`ansible/roles/k3s_config/templates/config.yaml.j2`, since #168), and in the 2rb live check a rig pod resolved DNS and connected out. Phase 2s gave the rig its first credential (`rig_reader`, read-only, free price and listing data) before enforcement, by the operator's choice (2026-12-09); the egress rule is written for when policies are enforced, a cluster-wide change for its own prompt, needed before licensed data reaches the cluster.
- The volume is in Longhorn's nightly `backup-14d-detached` group (platform phase 98b), which is not encrypted: it may hold no licensed row. The ledger's other copy is in the rig's Git repository, under `uncounted/`.
- The two closed counted chains' directories (`eval`, `cache`, `state`, `files`, and the same with `-2`) stay on the volume beside the uncounted chain's (`-3`, `storage.chainSuffix`), and `rig delete-subscription` sweeps only the chain in use. They hold synthetic panels and free Schwab prices, and nothing writes to them any more.
