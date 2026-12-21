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
