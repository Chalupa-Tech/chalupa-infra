# Data contracts

One file per dataset the running engines produce: what it is, who writes and reads it, how it ages, what governs it and what would show that it is lost.
`REPORT.md` is generated from these files and from `measured.json`, the last read-only collection from the cluster; do not edit either by hand.

Scope: the `schwab-ddowell` tenant and the platform stores it depends on (NATS, TimescaleDB, VictoriaMetrics, VictoriaLogs, VictoriaTraces, Grafana, OpenBao, backups).
Other tenant namespaces are not covered.
`RETENTION-SETTINGS.md` lists where each store's retention is set and whether the live value matches, read by hand on 2026-12-05.

## Commands

From `scripts/data-register/`:

```bash
go run ./cmd/data-register collect   # read-only; needs kubectl against the cluster; writes ../../data-contracts/measured.json
go run ./cmd/data-register report    # offline; writes ../../data-contracts/REPORT.md
go run ./cmd/data-register check     # offline; what CI runs
```

`check` fails when a stream or table has no contract, when a contract lacks a required label, or when `REPORT.md` is not what `report` would write.
Streams are declared in the services' Go code, not here, so `check` takes stream names from `measured.json` and from the alert rules, and table names from the TimescaleDB migrations, its init SQL and `measured.json`.
Run `collect` and commit its output after adding a stream or a table that a service creates for itself.
`collect` writes nothing when it cannot list the streams or the database's relations, so a failed read cannot drop a stream from the snapshot.
The gap that remains: a service release that declares a new stream passes CI here until someone collects again or an alert names the stream, because the stream definitions live in go-platform, not in this repository.

CI runs `bash scripts/ci-tests/data-register-test.sh`.

## Shape

A subset of the Open Data Contract Standard v3.2.0: `apiVersion`, `kind`, `id`, `name`, `version`, `status`, `domain`, `description`, `servers`, `schema` and `slaProperties` keep their ODCS meaning.
Our labels go in `customProperties`, each a `property` and a `value`.
`id` is `<store>.<database or account>.<schema or namespace>.<name>`.

Every contract carries every label below.
Write `unknown` when nobody has looked, and `none` when someone looked and there is none; never guess.
Account data is personal financial data: no account number, balance, position or order value enters any file here.

| Label | What it holds |
|---|---|
| `replaceability` | `irreplaceable`, `refetchable-until <date or window>`, `derived`, `operational` (metrics, logs, traces) or `buffer` (a stream that holds data only until its consumer stores it); this is the label that should drive retention. A map of part to value when parts differ |
| `producer` | the service and function that writes it |
| `transport` | how it reaches the store: stream and subjects, durable, or `direct` |
| `readers` | every reader with file, or `none` written out |
| `clock` | the event time column or field and the receipt stamp, `none` if there is no receipt stamp |
| `policy` | retention and compression (or the store's equivalent), each with where it is declared (file) and what is live; `none` when not set |
| `aging` | the tiers it passes through, each with its age: hot, compressed, tiered, deleted |
| `quality` | checks by dimension (completeness, timeliness, uniqueness, validity): what checks exist, `none` or `unknown` |
| `backup` | what copies it and where; `none` if nothing does |
| `lossSignal` | `{ signal, alert }`: the metric or check that would show data lost, and the alert rule that reads it; either is `none` when there is none |
| `alerts` | alert rules that watch it, with the rule file |
| `sensitivity` | `public market data`, `personal financial`, `operational`, `secret` |
| `measure` | what the collector reads: `kind` and `target` (below) |
| `claims` | optional: what the contract says the cluster holds, as a list of `{ measure, subject, equals }`; `measure` is a fact key and slot the collector writes (`internal/value/facts.go`), `subject` names the consumer or other item when the fact has one; each is checked against the collection and listed in REPORT.md under "Claims the cluster contradicts" |

`slaProperties` holds the retention the contract claims as `{ property: retention, value: <n>, unit: <d|y> }`, or `value: unlimited`.

### Measure kinds

| `kind` | `target` | Collector reads |
|---|---|---|
| `hypertable` | `schema.table`, plus `timeColumn` | `hypertable_detailed_size`, compression stats, `approximate_row_count`, rows in the last 7 days, oldest and newest row, its jobs and their settings |
| `table` | `schema.table`, optional `timeColumn` | `pg_total_relation_size`, `pg_class.reltuples` (a count when under 64 MiB), rows in the last 7 days when there is a time column |
| `cagg` | `schema.view` | size of the materialized hypertable, refresh job |
| `view` | `schema.view` | nothing measured; listed for readers |
| `nats-stream` | stream name | `/jsz`: messages, bytes, limits, first message time, consumers |
| `victoriametrics`, `victorialogs`, `victoriatraces` | the store's service | its own metrics: size on disk, ingest per day, series, retention flag |
| `pvc` | `namespace/name` | capacity and used bytes from `kubelet_volume_stats_*` |
| `cnpg-backup` | `namespace/cluster` | the last backups and their status |
| `cronjob` | `namespace/name` | last schedule and last successful run |
| `etcd-snapshots` | `-` | `ETCDSnapshotFile` objects: count, size, newest |

## How the collector reads

`scripts/data-register` reads the cluster through one shared layer, so a new dataset of an existing kind needs a contract and no code.
- **Sources** (`internal/source`): every read is a declared call (Kubernetes object, `/jsz`, PromQL, SQL), and its decoder fails closed: a missing, garbled or ambiguous field is a recorded problem, never a zero.
- **Values** (`internal/value`): every number, time, word and name carries a state: `measured`, `provisional` (a follower's counts), `estimate` (with why), `not-read` (with why), `n/a` or `withheld`. A value not read never renders as 0, and a sum with any input not read is itself not read (partial).
- **Facts**: what a dataset says beyond its numbers is a typed fact from a fixed phrase table, not free text. A word from the cluster is kept only when it is in its fixed set. A stream, consumer, subject or relation name is kept only when a contract or `schema-catalog.json` declares it, and a job procedure only when it is one of TimescaleDB's or the migrations'. Volume, owner, node, storage-class, server and workload names are the names of objects the API server lists: they are checked for shape and kept, and volumes outside the covered namespaces are not read. Anything else is withheld, so no free text from the cluster reaches a committed file.
- **Recipes** (`internal/collect/recipes.go`): one per measure kind, built only from sources, values and facts.
- **Claims** (`internal/report`): contract text reaches REPORT.md only through one function that marks it as claimed; the report keeps what contracts say apart from what was measured.

`internal/collect` has the tests that hold this up: a fake cluster (`world_test.go`), a fault on every field of every read (`fault_test.go`), planted secrets in every string the cluster returns (`sentinel_test.go`), and a provenance test that rewrites every word of every contract (`internal/report/provenance_test.go`).

## Data Contract CLI

Tried on 2026-12-05 (datacontract-cli 1.2.12, offline, no database connection).
`datacontract lint` validates a file against the ODCS v3.2.0 schema; it caught four contracts whose unquoted commas had split a value into a stray key, and `check` now rejects that case itself.
`datacontract import sql --dialect postgres` on the `quotes` DDL produced a plain table: it dropped `create_hypertable`, the index, and the retention and compression policies, and did not mark `time` as the partition column.
So it is useful here as a linter and a column scaffold, not as a source of anything TimescaleDB-specific; the collector reads those from the database.
`datacontract test` against the live database was not tried (it needs a connection with the database password).
