# sharadar-jobs

The Jobs over the licensed Sharadar data. Nothing here starts by itself except `reconcile`, on Sundays; the operator starts the rest with `kubectl -n sharadar create job --from=cronjob/<template> <name>`. No session may create a Job, read a log or open a volume in this namespace.

## reconcile: the weekly comparison with our own data

py-ranking-rig `scripts/sharadar_reconcile` compares our security types, our S&P 500 option list and our daily prices with Sharadar's (data-estate phase 3m), on Sundays at 10:00 AM New York.
Prices are compared from Sharadar's first full month to the day of its newest verified pull that holds `stocks`, `actions` and `tickers`.
Its own README says what each count means.
Counts go to `derived.sharadar_checks` in the market database, which names no stock. Names go to `sharadar_findings.check_findings` in this namespace's database, which the operator reads as its owner; no session can.

It logs in to the market database as `sharadar_compare` (market migrations 038 and 039).
The password is seeded once, by hand, **before** the timescaledb chart first syncs the role: a managed role whose Secret is missing stops CloudNativePG's reconcile of every role.
`-cas=0` writes only if the path holds nothing:

```
bash -euo pipefail -c 'pw=$(openssl rand -hex 24); [[ $pw =~ ^[0-9a-f]{48}$ ]]; printf %s "$pw" | bao kv put -cas=0 secret/schwab-ddowell/timescaledb/sharadar_compare password=-'
```

Both charts read that one path: the timescaledb chart through `vault-backend` in `schwab-ddowell`, this one through `vault-backend` here, whose OpenBao role holds `sharadar-compare-reader-policy` for it (`ansible/roles/openbao_setup/tasks/platform_setup.yml`).

To see what a run found, as the owner of this namespace's database, who could also change it, so read-only:

```sql
SET default_transaction_read_only = on;
SELECT check_name, finding, symbol, details FROM sharadar_findings.check_findings
WHERE run_id = '<the run in the Job's log>' ORDER BY finding, symbol;
```

## rig-task: a ranking-rig trial on the licensed rows

The suspended CronJob `rig-task` is what py-ranking-rig's `rig_job.py` copies into each Job, as it does in the namespace `ranking-rig` (data-estate phase 3v).
Here only the operator can run it, from a checkout of py-ranking-rig at the image's release (`rig.tag` in `values.yaml`, moved by hand; both must be later than v0.15.2, whose wrapper prints a Job's whole log and whose image has no `check-login`).
The wrapper then uses `sudo -u k8sadmin kubectl` and prints ids, counts and statuses, never a row:

```
RIG_NAMESPACE=sharadar python3 rig_job.py check-login
RIG_NAMESPACE=sharadar python3 rig_job.py trial criteria/monthly/<trial>.md
RIG_NAMESPACE=sharadar python3 rig_job.py publish
```

It connects to this namespace's database only, as `sharadar_rig` (Sharadar migration 005): SELECT on the schema `sharadar` and nothing else.
It has no login for the market database, so a trial on free data runs in `ranking-rig`, uncounted; the rig refuses a counted one on those prices anyway. Carrying Sharadar's prices on with Schwab's is data-estate phase 3zb's.
What a trial may do with the rows is decided by py-ranking-rig's `rig/gates.yaml`, not here: every Sharadar gate is closed, so a trial is refused until the operator opens `cache`.

The password is seeded once, by hand, **before** the merge that adds the login, for the reason under `reconcile` above:

```
bash -euo pipefail -c 'pw=$(openssl rand -hex 24); [[ $pw =~ ^[0-9a-f]{48}$ ]]; printf %s "$pw" | bao kv put -cas=0 secret/sharadar/db-rig password=-'
```

The volume `sharadar-rig` holds the ledger, the cache and the withheld records, and is in no backup; the ledger's copy is in py-ranking-rig's Git, so publish, commit and push after each counted trial, and before `ops.py delete all`, which deletes this volume too.
`rig init-ledger --holdout-boundary 2019-12-31` marks it once as the counted chain.
Two ledgers that count would each miss the other's looks, so run that only when both hold: the namespace `ranking-rig` no longer says `CHALUPA_RIG_LEDGER: counted`, and none of its Jobs made before that change is still running or suspended (`kubectl -n ranking-rig get jobs`), since a Job keeps the setting it was made with.
Its first publish is refused while py-ranking-rig's `ledger/` still holds the chain `ranking-rig` counted on: once those Jobs are gone, publish that one a last time, then move it to `ledger/closed/<id>/` in the pull request that brings the new one (py-ranking-rig README, "A closed chain").
