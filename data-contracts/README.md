# Data contracts

One file per dataset the running engines produce: what it is, who writes and reads it, how it ages, what governs it and what would show that it is lost.
`go run ./cmd/data-register report` writes two pages to read from these files and from `measured.json`, the last read-only collection from the cluster: `REPORT.md`, everything known of each dataset, and `INVENTORY.md`, what we hold and what it is for.
Git keeps neither since 2027-01-01 (platform phase 211): every change of a contract rewrote both, and `REPORT.md` was in 20 of a week's 38 merge conflicts.
They come from committed files alone, so the command gives those of any past commit too; CI keeps a change's for 30 days as the artifact `data-register-pages`.
Do not edit `measured.json` by hand.

Scope: the `schwab-ddowell` tenant and the platform stores it depends on (NATS, TimescaleDB, VictoriaMetrics, VictoriaLogs, VictoriaTraces, Grafana, OpenBao, backups).
Other tenant namespaces are not covered.
`RETENTION-SETTINGS.md` is retired (2026-12-11): each contract's `policy` and `REPORT.md` show where retention is set and whether the live value matches.

## Commands

From `scripts/data-register/`:

```bash
go run ./cmd/data-register collect   # read-only, under a minute; a Claude session can run it; writes ../../data-contracts/measured.json
go run ./cmd/data-register report    # offline; writes ../../data-contracts/REPORT.md and INVENTORY.md, which Git ignores
go run ./cmd/data-register check     # offline; what CI runs
```

`check` fails when a stream or table has no contract, when a contract lacks a required label, or when a table's schema page does not say what the table is for.
Streams are declared in the services' Go code, not here, so `check` takes stream names from `measured.json` and from the alert rules, and table names from the TimescaleDB migrations, its init SQL and `measured.json`.
Run `collect` and commit its output after adding a stream or a table that a service creates for itself.
A Claude session runs it with its own `kubectl` (user `claude-session`), and needs nobody else for it (data-estate phase 3zu).
A contract for a dataset that the same change creates (a new migration, a new stream) has `status: proposed`: `collect` does not look for it and `check` does not ask for a `measured.json` entry, since the dataset does not exist until the change is deployed.
The change after the deploy sets `status: active` and commits a collection; `check` then asks for the entry, and fails a proposed contract as soon as a collection finds its table or stream live.
A contract for a table that the same change turns into another kind (a plain table into a hypertable) names the new kind in `measure` and adds `changingFrom: table`: `check` then accepts the old kind in `measured.json`, and fails once a collection finds the new one, until `changingFrom` is removed.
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
This repository is public, so of a table whose `sensitivity` is `personal financial` the register also writes no row count, no daily rate and no row's time: `collect` withholds them in `measured.json` (of a NATS key-value bucket also its size), `check` fails a file that holds one, and a contract's own text states none, nor what the account did or did not do (an order, a trade, a position opened, changed or closed): such findings go in the private chalupa-brain.

| Label | What it holds |
|---|---|
| `replaceability` | `irreplaceable`, `refetchable-until <date or window>`, `derived`, `operational` (metrics, logs, traces) or `buffer` (a stream that holds data only until its consumer stores it); this is the label that should drive retention. A map of part to value when parts differ |
| `replay` | tables, views and streams only: for a table, what NATS alone would put back if its rows were lost; for a stream, what a consumer can read again while the stream holds it: `none`, `window <N>h` or `window <N>d`, or `full`, each followed by why in brackets. A map of part to value when parts differ (see below) |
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
| `sensitivity` | `public market data`, `licensed market data` (some or all of it may not be passed on or put to another use), `personal financial`, `operational`, `secret` |
| `measure` | what the collector reads: `kind` and `target` (below) |
| `claims` | optional: what the contract says the cluster holds, as a list of `{ measure, subject, equals }`; `measure` is a fact key and slot the collector writes (`internal/value/facts.go`), `subject` names the consumer or other item when the fact has one; each is checked against the collection and listed in REPORT.md under "Claims the cluster contradicts"; a stream limit is claimed as a size or duration, or `unlimited` for no limit (`stream.config.maxAge`, `stream.config.maxBytes`); a claim about one consumer contradicts only when the stream's consumer list was read whole (every copy of the stream was read, each copy's own `consumer_count` equals the consumers it lists, and every copy lists the same consumers) and the consumer is not in it; a consumer row beside a list not read whole is unchecked |

`replay` means reading again what a stream still holds, through the writer as it is; a producer publishing again is not a replay.
A stream that is itself purged or lost gets nothing back from NATS, whatever its window.
A work-queue stream deletes a message once it is acknowledged, so it and every table fed only by it say `none`.
A view or a table computed inside the database says `none` and names what it follows.

**A window is not a restore.**
It says how long the messages can be read again, not that the table comes back as it was.
Replay into an empty staging copy and reconcile from it; do not replay into a live table.
Nothing here can do that today: each writer binds a fixed durable name that the live writer has already acknowledged, so reading again needs a consumer of another name, or a reset, that no writer offers.
A replayed write can:

- put an older value over a newer one (the upserts keep no message order, and a delayed retry can land last);
- write a second row where there is no unique key;
- store as new, or as a revision, what the original writer skipped as unchanged, when the earlier row is gone;
- carry the replay's `received_at`, so a read with a receipt cutoff does not see it, while a read by observation time does;
- be computed by newer code or names than the lost row was.

A message can carry older rows than itself (a poll of past days), so rows can reach back past the window.
A window is the most a stream keeps: a byte cap or a count limit can remove a message sooner.
`check` refuses a `window` or `full` value unless its reason starts with `stream <NAME>`.
A stream contract must have one `replay` value, not a map, name itself, not be a key-value bucket (`KV_`, where a newer value replaces the older), have no claim of its limits that the collection contradicts, unless it is `proposed` have its retention, max age, subjects and consumer filters read and confirmed by the collection, claim `stream.config.retention` `limits` once, and claim one `stream.config.maxAge` equal to the window.
It refuses `full` on a stream, so on everything, because the collection records no message-count limit.
A view or a continuous aggregate may state no window.
For a table, the named stream's contract (not a `proposed` one, unless the dataset is proposed too) must offer the same window and `transport` must name that stream; where `replay` is a map, `transport` is a map too and the part under the same key must name it; where `transport` is a map and `replay` is not, every part must name it.
Two contracts for one stream are refused.

`slaProperties` holds the retention the contract claims as `{ property: retention, value: <n>, unit: <d|y> }`, or `value: unlimited`.

### Measure kinds

| `kind` | `target` | Collector reads |
|---|---|---|
| `hypertable` | `schema.table`, plus `timeColumn` | `hypertable_detailed_size`, compression stats, `approximate_row_count`, rows in the last 7 days, oldest and newest row, its jobs and their settings |
| `table` | `schema.table`, optional `timeColumn` | `pg_total_relation_size`, `pg_class.reltuples` (a count when under 64 MiB), rows in the last 7 days when there is a time column |
| `cagg` | `schema.view` | size of the materialized hypertable, refresh job |
| `view` | `schema.view` | nothing measured; listed for readers |
| `nats-stream` | stream name | `/jsz`: messages, bytes, limits, first message time, consumers |
| `victoriametrics`, `victorialogs`, `victoriatraces` | the store's service | its own metrics, as VictoriaMetrics scraped them: size on disk, ingest per day, series, retention flag |
| `pvc` | `namespace/name` | capacity and used bytes from `kubelet_volume_stats_*` |
| `cnpg-backup` | `namespace/cluster` | the last backups and their status |
| `cronjob` | `namespace/name` | last schedule and last successful run |
| `etcd-snapshots` | `-` | `ETCDSnapshotFile` objects: count, size, newest |

## Wanted datasets

`wanted/` holds one file per dataset we intend to acquire and do not hold, so `REPORT.md` shows what we hold and what we are seeking in one place.
It is its own directory: the collected loader skips it, and a wanted entry is not a contract.
It has no source declaration (`servers`, `schema`, `slaProperties` and the `measure` label are refused), so the collector measures nothing for it, and the report's Rows and Size columns say "not collected, nothing measured" instead of showing a blank.
The ranked list comes from `workstreams/data-estate/briefs/2026-12-data-needs.md` (phase 1c) and `2026-12-data-sufficiency.md` sections 4 and 5 (phase 1g) in chalupa-brain.

`status` is `wanted` (free, or no price found), `priced` (a paid source with a price and no purchase; the operator decided on 2026-12-06 to keep things free for now) or `bought` (paid for, and held as files or in a database the collector does not read, until it has contracts of its own).
`priced` needs a `cost` that starts with `priced, not bought`, and that cost needs `priced`; `bought` and `bought: ` go together in the same way.
Write `unknown` when nobody has looked, and `none` where there is none; never guess.

| Label | What it holds |
|---|---|
| `source` | `{ what, where, terms }`: the source, the brief ids that checked it, and whether its terms permit the use |
| `cost` | `free`, `unknown`, `priced, not bought: <price and where it was found>`, or `bought: <price and plan>` |
| `servesPlan` | `{ plan, workstream }`: the plan or learning-curve arm (sufficiency brief 3.3) that would test it |
| `priority` | `{ rank, basis, override }`: the rank from phase 1c and 1g and where it comes from; `override` is `none`, or `{ rank, by, date, reason }` set by the operator, and the report sorts on it |
| `backfillable` | `{ answer: yes\|no\|unknown, reason }`; `no` means each day not recorded is lost |
| `owner` | `{ collector, storage, scoped }`: who would bring it in and where it would land |
| `gate` | the check that must pass before it is built or bought |
| `measurement` | what would show the source helps |
| `appearsAs` | `{ streams, tables, subjectsLike }`: the names the dataset will have once it exists; each a list, empty when it will have no such name |

`check` fails an entry that is missing a label or has a malformed one, and one whose `appearsAs` now matches a stream (live, in an alert rule or measured by a contract), a table or view (in the chart catalog, live, or covered by a contract) or a subject in a collected contract's schema (`*` stands for one dot-separated token, `>` for the rest), or whose `name` or `id` is a collected contract's.
Promote it then: write the collected contract and delete the wanted file.
`appearsAs` is a prediction of the names: a dataset that will be Parquet files, or whose names are not yet known, lists none, and CI cannot see it arrive, so promote it by hand when it does.

## How the collector reads

`scripts/data-register` reads the cluster through one shared layer, so a new dataset of an existing kind needs a contract and no code.
- **Sources** (`internal/source`): every read is a declared call (Kubernetes object, `/jsz`, PromQL, SQL), and its decoder fails closed: a missing, garbled or ambiguous field is a recorded problem, never a zero.
- **Paths**: every read is one `claude-session` may make (`k8s/platform/session-access`), so never a pod's proxy, a Secret or anything in `sharadar`. NATS is asked with `wget` inside each server's pod. VictoriaMetrics and VictoriaLogs are asked through their Services, and an answer counts only while the Service's Endpoints object, by which the API server routes it, holds the store's pod alone and is unchanged after the reads. VictoriaTraces' numbers come from VictoriaMetrics' scrape of it: sessions have no path to the traces.
- **Values** (`internal/value`): every number, time, word and name carries a state: `measured`, `provisional` (a follower's counts), `estimate` (with why), `not-read` (with why), `n/a` or `withheld`. A value not read never renders as 0, and a sum with any input not read is itself not read (partial).
- **Facts**: what a dataset says beyond its numbers is a typed fact from a fixed phrase table, not free text. A word from the cluster is kept only when it is in its fixed set. A stream, consumer, subject or relation name is kept only when a contract or `schema-catalog.json` declares it, and a job procedure only when it is one of TimescaleDB's or the migrations'. Volume, owner, node, storage-class, server and workload names are the names of objects the API server lists: they are checked for shape and kept, and volumes outside the covered namespaces are not read. Anything else is withheld, so no free text from the cluster reaches a committed file.
- **Recipes** (`internal/collect/recipes.go`): one per measure kind, built only from sources, values and facts.
- **Claims** (`internal/report`): contract text reaches REPORT.md only through one function that marks it as claimed; the report keeps what contracts say apart from what was measured.

Known limits of the stream reads (data-estate phase 1zr, review rounds 1 to 3; the register reads the servers one after another, not at one instant):
- A consumer or a limit changed on one server between its read and the others' reads can look absent or differ for one collection; the next `collect` corrects it. Confirming against JetStream state bound to a stream incarnation is not built.
- A stream whose copies are not its configured replicas (a placement move that holds both old and new peers) gives a partial `/jsz` read problem, so `collect` writes nothing until the move ends and it is run again.
- A consumer's properties (filters, kind, paused) can come from a copy that is not the consumer's leader after a leadership conflict; only a consumer's absence is judged from a list read whole.

`internal/collect` has the tests that hold this up: a fake cluster (`world_test.go`), a fault on every field of every read (`fault_test.go`), planted secrets in every string the cluster returns (`sentinel_test.go`), and a provenance test that rewrites every word of every contract (`internal/report/provenance_test.go`).

## Data Contract CLI

Tried on 2026-12-05 (datacontract-cli 1.2.12, offline, no database connection).
`datacontract lint` validates a file against the ODCS v3.2.0 schema; it caught four contracts whose unquoted commas had split a value into a stray key, and `check` now rejects that case itself.
`datacontract import sql --dialect postgres` on the `quotes` DDL produced a plain table: it dropped `create_hypertable`, the index, and the retention and compression policies, and did not mark `time` as the partition column.
So it is useful here as a linter and a column scaffold, not as a source of anything TimescaleDB-specific; the collector reads those from the database.
`datacontract test` against the live database was not tried (it needs a connection with the database password).
