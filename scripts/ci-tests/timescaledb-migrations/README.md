# Tests of the market database's migrations

`../timescaledb-migrations-db-test.sh` builds a database from the chart, runs every migration, and then sources these files one after the other into its own shell.
A file can use the functions, roles and rows of the files that ran before it, so the order is part of the test.

## A new migration

Add one file, named after it: `079-compress-listing-snapshots.sh` for `079_compress_listing_snapshots.sql`.
It runs after the files of lower numbers, and no shared list changes.

```bash
# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 079
# Rights: marketstore loses UPDATE,DELETE on some_table
echo "== what holds after the migration, in one line (079)"
[ "$(sql "SELECT count(*) FROM some_table")" = 0 ] || fail "079: some_table is not empty"
```

- `# Tests:` names the migrations the file is about. A migration that no file names fails the test.
- `# Rights:` says what the migration changes for a login that is compared with everything it may do. Leave it out when nothing changes. The forms:

  | Line | Meaning |
  |---|---|
  | `marketstore loses UPDATE,DELETE on <tables>` | the store gives up these rights; `ALL` is all four |
  | `grafana loses SELECT on <tables>` | the main Grafana does not read them |
  | `rig_reader reads <tables>` | the ranking rig reads them; each needs a page in `docs/schema/market` |
  | `forward_log_writer reads <tables>`, `forward_log_writer adds to <tables>` | the log's writer reads them, or reads and inserts |
  | `forward_log_writer inserts into <tables>` | the log's writer inserts, and may not read every column |
  | `grafana_schwab_ddowell reads <tables>` | the private Grafana reads them |

- End names of functions and variables with the number (`state079`), since every file shares one shell.
- Leave no rows behind that a later file could count.

`../timescaledb-migrations-db-test.sh --list` prints the order, and checks what needs no database.
