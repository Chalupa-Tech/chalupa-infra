# TimescaleDB schema migrations

Schema changes to the `market` database reach the live cluster through an ArgoCD PostSync Job, not `kubectl exec`.
The CloudNativePG bootstrap SQL (`configmap-init-sql.yaml`) runs once, when the cluster is first created, so it cannot carry a change to an existing database.

## How it works

- Migrations are numbered files in `k8s/apps/schwab/timescaledb/migrations/`, named `NNN_snake_case.sql`.
- Helm puts them in the `timescaledb-migrations` ConfigMap; the `timescaledb-migrate` Job (`templates/migrate-job.yaml`, hook `PostSync`) mounts it and runs `files/migrate.sh`.
  Argo CD applies that ConfigMap server-side: a client-side apply stores a second copy in an annotation, which stops at 256 KiB, and the files passed that with 031.
  A ConfigMap holds 1 MiB; `scripts/ci-tests/timescaledb-migrations-test.sh` fails before either limit.
- The script runs one `psql` session that takes `pg_advisory_lock`, so two syncs cannot interleave.
- For each file in filename order it looks the name up in the `migrations.schema_migrations` table (`name`, `checksum`, `applied_at`, `baseline`).
  - Not recorded: run the file and insert its row in one transaction. A failed file records nothing.
  - Recorded with the same checksum: skip.
  - Recorded with a different checksum: fail the Job. Applied files are never edited.
- The Job connects as `postgres` with the `timescaledb-superuser` Secret that CloudNativePG generates (`enableSuperuserAccess: true`).
  A fresh cluster gets that password at initdb. On a cluster that already existed when the flag was turned on, CloudNativePG creates the Secret but leaves the role without a password: see "Existing cluster: one-time password" below.
  The views, functions and continuous aggregates are owned by `postgres`, so a lesser role could not replace them.
  The credential lives only in Kubernetes: it is deliberately not in OpenBao, because the namespace's shared `default` ServiceAccount can read everything under `secret/data/schwab-ddowell/*`.
- Before running anything the Job waits up to 120 s for the primary to accept that login, because CloudNativePG sets the password shortly after the database reports ready.
- The ledger sits in its own schema `migrations`, created by the Job in the same transaction that turns on row-level security (no policy), so the application roles (which can create in `public`) cannot forge ledger rows.
  Migration 042 lets go-market-store's login read the column `name` and nothing else, so its update can wait for the migrations it needs (`docs/deploy-needs.md`); no other application login can.
  The Job refuses a ledger it does not own or that has triggers.
- The script copies the mounted files once and hashes and runs that copy, so a ConfigMap refresh during a run cannot put one file's checksum on another's SQL.

## Add a migration

1. Add `migrations/NNN_name.sql` with the next number. Do not edit an existing file.
2. Write forward-only SQL. It runs inside a transaction, so no `BEGIN`/`COMMIT`, and nothing that cannot run in a transaction (for example creating a continuous aggregate `WITH DATA`).
3. Make it safe to read: the Job takes locks on what it changes, and on this single-instance cluster that is a brief stall, not a failover.
4. Add its test, `scripts/ci-tests/timescaledb-migrations/NNN-name.sh`: a migration without one fails CI. The `README.md` there says how such a file starts, and how it states what the migration changes for a login.
5. Merge. ArgoCD syncs, the Job applies the file, and `SELECT * FROM migrations.schema_migrations` lists it.

If a migration has a first line `-- baseline-if: <one-line SQL returning boolean>`, the Job records the file as applied without running it when that query is true while the file is still unrecorded.
Migrations 001 and 002 use it with a fingerprint of the live definitions (and, for 002, the three scheduled jobs at their intervals, enabled), so a cluster whose objects differ runs the file instead of recording it.
The live cluster matches, so it is baselined; a fresh cluster runs them.
Migration 006 replaced the three functions, so if the ledger is ever lost on a cluster that has it, 002 runs again and 006 puts the current definitions back.

## Read the result

A clean run leaves no Job behind (`HookSucceeded` deletes it), so read the table:

```bash
kubectl exec -n schwab-ddowell svc/timescaledb-rw -c postgres -- psql -U postgres -d market -c "SELECT name, left(checksum, 12), applied_at, baseline FROM migrations.schema_migrations ORDER BY name"
```

A failed Job stays for its logs until the next sync: `kubectl logs -n schwab-ddowell job/timescaledb-migrate`.
The ArgoCD Application shows the sync as failed.

## Failure modes

- **Checksum mismatch** (`was edited after it was applied`): revert the edit and add a new numbered file instead.
- **`primary not reachable with these credentials`**: the `timescaledb-superuser` Secret is missing or `enableSuperuserAccess` is off. Check `kubectl get secret -n schwab-ddowell timescaledb-superuser`.
- **A migration fails**: nothing is recorded for it and the Job fails. Fix the file (it was never applied, so editing it is safe) or add a corrective migration, and merge.
- **A removed file**: the Job does not notice. Recorded rows stay; delete a row by hand only to re-run a file you know did not take effect.
- **No rollback**: migrations are forward-only. Undo with a new migration.

## Existing cluster: one-time password

Turning `enableSuperuserAccess` on for a cluster that already exists creates the `timescaledb-superuser` Secret but does not set the password inside Postgres, so the Job fails with `password authentication failed for user "postgres"`.
Check with `select rolpassword is not null from pg_authid where rolname = 'postgres'` (false means it is not set).
Set it once from the Secret, without printing it, then start a new sync (a failed sync does not retry by itself):

```bash
set -eu
PW="$(kubectl get secret -n schwab-ddowell timescaledb-superuser -o jsonpath='{.data.password}' | base64 -d)"
[ -n "$PW" ] || { echo "empty password: not changing anything" >&2; exit 1; }
# printf is a shell builtin and the password travels on stdin, so it is in no process arguments
# and not in the kubectl exec request. Generated passwords are alphanumeric (no quotes to escape).
printf "SET log_statement = 'none';\nSET log_min_duration_statement = -1;\nSET log_min_error_statement = 'panic';\n\\set pw '%s'\nALTER ROLE postgres PASSWORD :'pw';\n" "$PW" \
  | kubectl exec -i -n schwab-ddowell svc/timescaledb-rw -c postgres -- psql -U postgres -d market -v ON_ERROR_STOP=1
unset PW
# Only after the ALTER succeeded (a failed sync does not retry by itself):
kubectl -n argocd patch application schwab-ddowell-timescaledb --type merge -p '{"operation":{"sync":{}}}'
```

This was done on the live cluster on 2026-11-25. Rotating the Secret later needs the same `ALTER ROLE`.
Open risk, not yet observed: `timescaledb-app` (owner `postgres`) holds a different password for the same role. Earlier instance-manager restarts did not apply it, but if a restart ever replaces this password, the Job fails with the same authentication error and the steps above fix it again.

## Calling extension functions

The Job is a superuser and the application roles can create in `public`.
A call resolved by name can therefore land on a function one of them made, and for a function that takes an `any` argument, such as `add_compression_policy`, qualifying the schema and typing the arguments does not prevent it.
Checking `pg_proc` first leaves a race.
`007_compress_quotes.sql` shows the pattern that holds: drop `public` from the search path, bind the call in a temporary function in `migrations` with a `BEGIN ATOMIC` body, check through `pg_depend` that it bound to the extension's function, run it and drop it.

## Restricted schemas

A restricted data set is one tenant's or one licensee's rows (a brokerage account's history, a licensed vendor's tables).
It lives in a schema of its own that only the roles it names can read; derived data leaves it only through objects declared as released.
The rule, what it does and does not protect against, and who gates released data: chalupa-brain `workstreams/data-boundaries/briefs/2026-12-restricted-data-rule.md`.

### Add one

1. The roles that will read or write it exist first: a CloudNativePG managed role in `cluster.yaml` for a login, or a `NOLOGIN` role created in an earlier migration.
2. A migration creates the schema, then its objects as the owner:

   ```sql
   SELECT migrations.create_restricted_schema('ledger', 'ledger_owner', ARRAY['monthly_report'], ARRAY['marketstore']);
   SET LOCAL ROLE ledger_owner;
   CREATE TABLE ledger.account_transactions (...);
   SELECT create_hypertable('ledger.account_transactions', 'time');
   RESET ROLE;
   -- compression (ALTER TABLE ... SET (timescaledb.compress)) and its policies as postgres, after RESET ROLE
   ```

   `create_restricted_schema` (migration 021) makes the `NOLOGIN` owner, the schema with nothing for PUBLIC, USAGE for the named roles, and the owner's default privileges: SELECT for readers, SELECT, INSERT, UPDATE and DELETE for writers, no EXECUTE for PUBLIC on functions.
   A new set needs a new owner, an existing schema is taken again only if this function made it, and a reader or writer with members is refused, since its members would read the set unnamed.
   Calling it again with longer lists adds roles; it never revokes, and it does not inspect grants added since: the check does.
3. Declare the set in `k8s/apps/schwab/timescaledb/restricted-schemas.yaml`: schema, owner, readers, writers, `why`, and any `released` objects and `release_paths` roles.
4. A data contract for each table, as for any other relation (`data-contracts/`).

### The check

`k8s/apps/schwab/timescaledb/checks/restricted-grants.sh` fails when a set can be reached by anything the declaration does not name; `checks/restricted-grants.sql` lists each check.
The `sharadar` database's chart holds a copy of it as the CronJob `grants-check`: weekly and after each migration once `grants.suspend` is false, and until then suspended (`k8s/apps/sharadar/db/templates/grants-check.yaml`).
It also fails, whether or not a set is declared, on any login other than `postgres` that is superuser, has BYPASSRLS, CREATEROLE or REPLICATION, or is a member of `pg_read_all_data`, `pg_write_all_data` or the server-file roles: those read every schema whatever its grants.
CI runs it in `scripts/ci-tests/timescaledb-migrations-db-test.sh`, with one deliberate breach for each check.
Against the live database (read-only, rolled back):

```bash
PSQL="kubectl exec -i -n schwab-ddowell svc/timescaledb-rw -c postgres -- psql -U postgres -d market" \
  k8s/apps/schwab/timescaledb/checks/restricted-grants.sh
```

What a set must not have:
- a grant on any of its relations, chunks, compressed chunks or continuous-aggregate materializations to a role it does not name, or to PUBLIC, column grants, sequence USAGE and grant options included;
- a parent table outside the set that one of its tables inherits from: reading the parent reads the child's rows;
- a view, materialized view or continuous aggregate outside the schema that reads it, in another restricted set too, unless declared in `released`;
- a `SECURITY DEFINER` function whose owner can read it and that another role can execute, or that a trigger outside the set fires or a view outside it calls (neither needs the caller's EXECUTE), unless declared in `released`;
- a reader or writer that, as itself or as any role it can `SET ROLE` to, can also write (a single column too) or create outside restricted schemas, create schemas, or owns or can update a large object, unless declared in `release_paths`;
- a publication that includes any of its relations, by table, by schema (the chunks' schema too) or through a parent.

A grant on single columns of a compressed hypertable fails in TimescaleDB 2.19.3 (`column "<name>" of relation "_compressed_hypertable_N" does not exist`, measured in the DB test), so give a role a whole table or a released view, not columns.

The script exits 0 when nothing is found, 1 with the list of problems, and 2 when the check could not run or did not finish: an exit of 2 is never a pass.

## Purge a price source, or change a finished price fetch

A vendor's terms can require that everything from one source goes.
The owner deletes it by hand, with what was computed from it (`inferred` splits are derived from Schwab's bars, so they go with a Schwab purge).
Stop the source's loads first (for Schwab, suspend the CronJobs `go-schwab-feed-prices`, `go-schwab-feed-prices-month-end` and `go-schwab-feed-raw-daily`, and let a running Job and the store's `market-store-prices` consumer finish): a load that goes on would store new rows after the purge.

```sql
BEGIN;
SET LOCAL price.allow_delete = on;
SET LOCAL lock_timeout = '30s';   -- behind a longer read it gives up, and does not hold every other reader: run it again
-- Until the COMMIT no load adds a row and no fingerprint is computed: both read price_fetches first, and wait here.
LOCK TABLE price_fetches, price_daily, corporate_actions IN ACCESS EXCLUSIVE MODE;
DELETE FROM price_superseded_days    WHERE source = 'schwab';
DELETE FROM price_fetch_fingerprints WHERE source = 'schwab';
DELETE FROM price_daily              WHERE source = 'schwab';
DELETE FROM corporate_actions        WHERE source IN ('schwab', 'inferred');
DELETE FROM price_fetches            WHERE source = 'schwab';
DELETE FROM price_gaps               WHERE source = 'schwab';
COMMIT;
```

Whatever else changes or deletes rows of a finished fetch (a migration, as 019 did, or a deletion by subscription) takes the same lock and deletes every row of that source and symbol from the first two tables in the same transaction, not only the changed fetch's: a pair of fetches is stored with the newer one's fingerprint, so it comes back only when that one is computed again.
The job `price_fingerprints_fill` (migration 049) then computes them; without the delete, the stored fingerprint no longer matches the rows.

To pause that job when the database needs to be quiet, and with `true` to resume it (a run under way ends within about 4 minutes):

```sql
SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'price_fingerprints_fill';
```

## What stays in the bootstrap SQL

Tables, hypertables, continuous aggregates, retention and refresh policies, and grants stay in `configmap-init-sql.yaml` and run only at cluster creation.
A grant on a table that a migration creates goes in a migration, after it: at initdb the table does not exist yet. Migration 010 grants the `notify` role SELECT on five tables, two of them from migration 009.
The `candle_*` views (migration 001) and the `merge_quote_candles*` functions with their `add_job` schedules (migration 002) moved out, so a fresh cluster gets them from the Job after the cluster is healthy.

## The Sharadar database

The licensed data has its own cluster in namespace `sharadar` (`k8s/apps/sharadar/db/`, data-estate phase 3f), with its own `migrations/` applied by a copy of the same script.
`scripts/ci-tests/sharadar-db-test.sh` fails when the copied script or the restricted-schema function differs from this chart's, so change both together.
Its tables are the ones py-ranking-rig's loader expects: a new column is a migration here and a change to `scripts/sharadar_load/tables.py` there, and the loader refuses a database whose columns are not its own.
That database has no CloudNativePG backup, by design: it is dumped, encrypted, every day by the CronJob `sharadar/db-backup` (`k8s/apps/sharadar/jobs/README.md`), and the loader can also rebuild its `sharadar` schema from the first pulls and the diffs.
