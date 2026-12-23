# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed (alert-triage phase 27: a failed Job alerts once, and only one nobody started by hand)

- `CronJobFailed` replaces itself and the stock `KubeJobFailed`, which both fired for every failed Job. It is now a warning, and counts a CronJob's own run (`<cronjob>-<scheduled minute>`), a Job CNPG or k3s Helm made, and the ArgoCD hook and applied Jobs it names. A one-off Job, or one started by hand from a CronJob, alerts nobody.
  `PriceLoadFailed` and `ForwardLogCheckFailed` count only the CronJob's own runs, and `CronJobFailed` leaves their Jobs to them.
- Discord is told of a failed Job once, not every 4 hours: its own Alertmanager route, one group per Job, `repeat_interval: 8760h` and no "resolved" message. A failed Job that still exists is sent again if Alertmanager restarts, or if vmalert or the metrics store is away long enough for the alert to resolve. vmalertmanager's retention goes from 120h to 8784h so that the sent message is remembered that long.
- `KubeJobNotCompleted` (a Job active over 12 hours) leaves out the same Jobs started by hand.
- `KubeStatefulSetUpdateNotRolledOut` waits a day instead of 15 minutes, so a rollout held on purpose with a partition does not alert.
- A new Job manifest fails `scripts/ci-tests/job-alert-rules-test.sh` until it is listed there.

### Added (market-data phase 55: which companies issue Schedule K-1s)

- Market migration 045: `listing_snapshots` and `listing_snapshots_latest` get `k1_status`, `k1_basis` and `k1_accession`.
  They say whether a listed company sends its holders a Schedule K-1, what said so, and the annual report it was read from.
  Every row reads NULL (not known) until go-market-store's and go-event-feed's phase-55 releases write them: merge this first, then the store, then the poller.

### Added (platform phase 98b: backups for the Sharadar files and the rig's ledger)

- CronJob `backup` in namespace `sharadar` copies the Sharadar pulls and diffs, encrypted by rclone in the pod, to a new MinIO bucket `sharadar-backup` every night. It cannot delete, never overwrites, and fails when a file differs from its backup or a pull is missing. The bucket is not in the off-site copy.
  `restore-check`, a suspended template, fetches the backup into a scratch volume and checks every file. `scripts/ci-tests/sharadar-backup-test.sh` runs both on made-up files.
- Alert `SharadarBackupMissing` (warning): no successful `backup` in 50 hours, or none on record.
- `ranking-rig/ranking-rig-data`, the rig's counted ledger, joins Longhorn's `backup-14d` group, and `LonghornBackupMissing` and `LonghornBackupUnwatched` watch it.

### Added (market-data phase 43a: Schwab's fundamentals, every session day)

- Market migration 043: table `instrument_snapshots`, Schwab's `/instruments` fundamentals of each stock of the price universe and each watched symbol, one row per symbol and session day (about 5,400 a day), with the answer as sent in `raw`.
  go-market-store's phase-43a release writes it, and go-schwab-feed v0.30.0 sends it: merge this first, then release the store, then the feed.
- CronJob `go-schwab-feed-instruments` at 6:45 and 8:45 PM New York, Monday to Friday, rendered only beside feed v0.30.0 or later. The second slot adds what the first one lacked.
- Alert `InstrumentSnapshotMissed` (warning): neither run succeeded last evening. Schwab serves the current values only, so a day not recorded by midnight New York is lost.
- Data contract `instrument_snapshots`, proposed until the table is live.

### Changed (market-data phase 54a: a security keeps its id when only its type is read differently)

- Market migration 044: the security id job takes one symbol under the same name for the same security whatever its type.
  Before, a type that changed from one kind to another (common to adr) gave a new id, which typing from Schwab and the SEC would have caused for 49 securities, and again when turned off.
  It changes nothing while types come from the name alone. Apply it before `LISTING_TYPES_FROM_SOURCES` is turned on.

### Changed (market-data phase 54a: the SEC's facts of every listed company sooner)

- Each attempt at the daily listing snapshot reads up to 6,000 companies' SEC submissions, up from go-event-feed's default of 1,500 (`listings.filerLookups`, new in the chart).
  An attempt still stops looking up after 15 minutes, about 4,200 companies. A failed snapshot is tried up to three times, each with a fresh budget. The request rate to SEC is unchanged.

### Added (data-estate phase 3v: a rig trial can run beside the licensed rows)

- The Sharadar database's login `sharadar_rig` (migration 005): SELECT on the schema `sharadar` and nothing else, named in `restricted-schemas.yaml`, so the grants check expects it.
  Its password is seeded by hand before the merge (`k8s/apps/sharadar/jobs/README.md`).
- The suspended Job template `rig-task` and the volume `sharadar-rig` in namespace `sharadar`, for py-ranking-rig's `rig_job.py` run by the operator. Nothing starts by itself.

### Changed (data-boundaries phase 3a: NATS mounts its login files)

- NATS includes `auth.conf` and `cluster.conf` from the Secret `nats-auth`, which an ExternalSecret renders from the nine login paths.
  `auth.conf` holds no rules, so NATS still accepts every client; the members' routes carry their login, which no member requires yet.
  Turning logins on later is a reload, not a restart.
- `scripts/ci-tests/nats-config-test.py` refuses a named account in the NATS config: one more restart would take JetStream from the default account, which holds every stream.

### Added (data-boundaries phase 3a: logins for NATS, not required yet)

- `openbao_setup` generates one login per NATS client and one for the members (`tasks/nats_logins_setup.yml`): nine OpenBao paths with `username` and `password`, written only where none exists, plus a policy and Kubernetes auth role for namespace `nats` that read exactly those paths.
  `scripts/ci-tests/nats-logins-setup-test.sh` runs it twice against an OpenBao dev server at the cluster's version.
- Vector counts each login, publish and subscription the NATS server refuses in `vector_nats_refusals_total` (`kind`, `user`), and the alert `NatsRefused` (warning) fires on any.
  NATS refuses nothing until it requires logins (phase 3c), so both are silent until then.
  `scripts/ci-tests/nats-refusal-lines-test.sh` feeds the counter lines that nats-server 2.12.15 wrote.

### Added (platform phase 159: go-market-store can read which migrations have run)

- Market migration 042: go-market-store's login reads the names in `migrations.schema_migrations`, and nothing else in that schema, so its update can wait for the migrations it needs (`docs/deploy-needs.md`).

### Changed (data-estate phase 3w: two layout flaws of the Sharadar database)

- Sharadar migration 004: an index on `actions` by security and date, since the rig reads it for 50 securities at a time and each read scanned all 735,000 rows; and `metrics` is compressed across securities, since batches by security held one row each and made it four times larger than uncompressed (37.5 MB against 9.6 MB, measured on the live database on 2026-12-21). No row changes.

### Added (market-data phase 39a: an alert for a message a consumer terminates)

- Alert `NatsConsumerTerminatedMessage` (warning) in the `nats-consumers` group: it fires when `natsconn_messages_settled_total{outcome="terminated"}` rises in 15 minutes, per consumer. A consumer that sends a termination for a message takes it out of the queue, so `NatsConsumerBacklog` does not see it; since go-market-store v0.25.0 the options, account and events consumers terminate a message the database refuses.
  Measured in VictoriaMetrics on 2026-12-21, the counter's maximum was 0 for all ten consumers over as long as each series has existed (2.2 days for `market-store`, `-account`, `-events` and `-options`, 5 to 9 days for the other six), so the rule has no `for:` and excludes no consumer. A refused row in a batch consumer terminates that one message and fires it too.
- Alert `NatsMarketStoreSkippedMessage` (warning), beside it: the shared `market-store` consumer (quotes, movers, orders, transactions, history, fundamentals, asset types) does not terminate a message it refuses, it acknowledges it as `outcome="skipped"`, so the first alert cannot see it. At go-market-store v0.26.0 that consumer skips only for `unidentified`, `unhandled_type`, `rejected` and `decode`, each a refused or unreadable message, so any skip fires it. `skipped` was 0 for that consumer over the 2.2 days its series have existed. Other consumers skip in normal running, so the rule reads this one consumer only.

### Added (data-estate phase 3m: a weekly comparison of our data with Sharadar's)

- CronJob `reconcile` in namespace `sharadar` compares our security types and our S&P 500 option list with Sharadar's, on Sundays at 10:00 AM New York.
- Market migration 038: schema `derived`, for what has been released from a licensed set, and its table `sharadar_checks`. It holds counts over at least ten securities, and takes no text but a fixed list of words, so a stock cannot be named in it.
- Market login `sharadar_compare`, which the Job uses: it reads `listing_snapshots_latest` and `option_snapshots`, and inserts into that one table. The database's log leaves out the values of a row it had refused.
  Its password is at `secret/data/schwab-ddowell/timescaledb/sharadar_compare` in OpenBao and must be there before the merge. Namespace `sharadar` may read that one path of the market namespace's.
- No login of the market database but its superuser can make a large object any more (038); there were none.
- Sharadar migration 003: a second restricted schema, `sharadar_findings`, with the stocks behind each count. The operator reads it as its owner; no session can.
- `reconcile` runs py-ranking-rig v0.15.1 and its third check, `prices`, which compares our daily prices with Sharadar's, from Sharadar's first full month to the day of its newest pull that holds them. It may take three hours.
- `reconcile` is no longer suspended: the first run by hand of its first two checks has been read. Its first Sunday is 2026-12-27; `prices` is run by hand before it.
- Market migration 039: `derived.sharadar_checks` also takes counts of stock-days, each with the number of stocks they are of (10 or more), for the day-by-day price comparison. `sharadar_compare` may read `price_daily`, `price_fetches` and `price_fetches_complete`.

### Added (platform phase 169: a push runs the tests its change reaches)

- `python-ci-reusable.yml` takes `test_map: true`: the caller's test command gets the map its last green run on the pull request left, and may run only the tests the change since then reaches.
  The new check "Full Test Suite" fails until everything has run on the last commit, which the label `full-tests` or a re-run of the workflow does. Only a full run is recorded for Change Scope.

### Fixed (platform phase 169: Go tests that had passed ran again on every push)

- `go-ci-reusable.yml`: Build & Test keeps a Go cache of its own. It shared a key with Lint, whose cache has no test results and was nearly always the one saved.
- Each file is given a time made from its content, so a package whose tests read files can be cached too; a checkout gave them all a new time.
  A caller with `timescaledb_image` or `test_env` runs every test: Go does not know that a test read the database.

### Added (market-data phase 54: Schwab's asset types every evening)

- CronJob `go-schwab-feed-asset-types` runs `feed asset-types` at 20:15 New York every evening, before the 21:00 listing snapshot, with one retry and a 15-minute limit; a failed run fires `CronJobFailed`. The chart leaves it out beside a feed image older than v0.28.0, so a rollback of the feed still renders.

### Added (platform phase 155: deleted files' space goes back to the disks)

- Longhorn job `trim-weekly` trims the volumes of the two backup groups on Sundays at 10:00 UTC, after the day's backups; it also removes their local snapshots, not their backups. The market database is not in it.
- The default disk of a new Longhorn node reserves 25%, as dpi1, dpi2 and dpi3 do since 2026-12-19, in place of 30%.
- Two Longhorn settings that were live but set by hand are in the chart: `remove-snapshots-during-filesystem-trim` and `snapshot-max-count`.
- Alert `LonghornRoomLow`: a node has under 15 GiB left to promise to new volumes, or its disk figures are missing. They come from Longhorn's node records through a new small exporter, `longhorn-state-metrics`.
- Alert `LonghornDiskFilling`: a Longhorn disk is over 65% used, before the 75% at which Longhorn stops placing replicas.

### Added (platform phase 159: a deploy waits for the migration it needs)

- A service names the migrations a version needs in `deploy/needs.yaml` in its own repository, and the release run copies the file beside the chart's `values.yaml` in the commit that changes the version (`docs/deploy-needs.md`). A service without the file deploys as before.
- `scripts/deploy-needs/check.py` checks that every migration named in the tree exists. It runs on every pull request, and in the release run before the deploy merges. A file it cannot read fails.
- A deploy pull request whose migration is not merged stays open with the label `waiting`, and `deploy-waiting.yml` merges it after the push to `main` that brings the migration.
- go-market-store's chart waits, before each update, until the migrations it names have run (a PreSync Job of at most two minutes). Its Argo CD app retries for about a day, on the newest commit.
- `user-apps` apps can be paused as `core-apps` apps can (`docs/runbooks/argocd-pause-app.md`).
- The data register reads an ApplicationSet list that has its own template when that template changes only the retry of a failed sync. Any other change in it is refused as before.

### Fixed (platform phase 159)

- The comments in `core-apps-appset.yaml` and `user-apps-appset.yaml` said that lower waves deploy first. They order nothing, because progressive syncs are off.

### Added (market-data phase 51: the market database records its slow queries)

- The market database counts the statements its clients send in `pg_stat_statements` (the 5,000 most used, with their disk time; not `COPY`, `CALL` or other utility statements, whose text could hold a password), and logs one that runs over 5 seconds, without its bound parameters.
- `shared_buffers` is 512 MB in place of PostgreSQL's 128 MB default.
  The merge restarts both instances, the replica first.

### Changed (data-estate phase 3c: the forward log records every model of a month)

- Migration 035: a model's entry in `forward_log_entries` says what kind of model it is, whether it is counted, the price basis it ranked on and its place in the book.
  All four are required on a model's entry and absent on a fund's, and a counted entry on `split_special` or unlabelled prices is refused.
- The equal-weighted mix of the models' inputs is an entry of its book (`model` `equal_weight_mix`, no horizon).
- `monthly_report_v` gives one record per book and model, where it averaged every model of a book together, and each entry's place and kind of model.
  It joins each close on its day in place of searching every price again for each line and horizon.
- `MonthlyRankingNotRecorded` still fires for a month in which only the mix was recorded: the exporter's count leaves it out.
- The log was empty when this was written, so no recorded entry changes; the migration stops if it finds a model entry without these columns.
  The rig release that writes the columns must be deployed before `rig-monthly` is switched on: an older one is refused.

### Added (market-data phase 46: a lost 3:45 PM option run alerts)

- `OptionRunMissingOrShort` (error) fires from about 4:15 PM to midnight New York on a weekday when no 3:45 PM run of that day published 480 chains, unless go-schwab-feed said the day has no run (holiday or early close).
  A feed that is down therefore fires too.
  It reads three gauges from go-schwab-feed v0.27.0, and CI fails on an older pin.

### Removed (platform phase 100: Gemini review cost observability)

- The Gemini pricing recording rules, the three spend-cap alerts, the Gemini Review Spend dashboard, its runbook and `scripts/ingest-gemini-telemetry.py`.
  Gemini reviews no longer run, so `gen_ai_review_cost_usd:monthly` had no input: `RecordingRulesNoData` fired for it and the alerts built on it could not fire.

### Changed (platform phase 155: the Sharadar database moves off dpi3)

- `sharadar-db`'s pod is placed on dpi2 by preference, with dpi1 also allowed, and never on dpi3, where the market database's primary normally runs, so a load does not compete with it there.
  The volume's replica on dpi3 is moved to dpi1 by hand afterwards; that step, not this change, gives dpi3 back 40 GiB of Longhorn's promised space.

### Fixed (the Market Overview panel shows its quotes)

- The Schwab Trading dashboard's Market Overview panel lists every followed symbol, where it showed "No data": its five queries now return a table with a symbol column, which the panel joins them on.

### Fixed (the Backfill Gaps panel loads)

- The Schwab Trading dashboard's Backfill Gaps panel reads only the days it shows, so it answers in under a second in place of running past its 30-second limit.
  It read the `candle_backfill_gaps` views, whose lookups have no date limit and scan every stored bar; the views stay as the definition of a gap, and the migrations DB test checks that the panel finds the same bars.

### Added (data-estate phase 3f: the licensed Sharadar data in its own namespace)

- `sharadar-db`: a one-instance PostgreSQL for the licensed data, with no backups by design, its restricted schema, three logins and a migration Job that checks what it applies.
- `sharadar-jobs`: the pull files' volume, the paid key and the suspended Job templates (checks, first load, update, rebuild proof), moved from `schwab-ddowell`.
- `scripts/sharadar/ops.py`: the operator's move of the volume, scratch database and deletion of every copy.
  The scratch database's volume is `database.scratchVolumeGb` of the Jobs chart, which the rebuild Job's loader also counts on.

### Removed (data-estate phase 3f)

- Chart `k8s/apps/schwab/sharadar` (app `schwab-ddowell-sharadar`).

### Added (data-estate phase 1zj: the model's tables document themselves)

- TimescaleDB migration 030 comments every table, view and column the ranking model reads; a table comment's first line says what the dataset is used for.
- `docs/schema/market`, one page per relation, written by `tbls` from the database the migrations build (`docs/schema/tbls.yml`).
  CI fails on a table or column the model reads without a comment, on a page that is not what the migrations give, and on a relation `rig_reader` may read that has no page.
- Argo CD applies the `timescaledb-migrations` ConfigMap server-side: with migration 031 the files passed the 256 KiB an annotation may hold, and the timescaledb sync failed before it ran any migration.
  CI now fails on a resource of that chart too large for the way it is applied.
- `data-register checks` runs the model's data checks on the market database, read-only: each common stock joined across the listing, Schwab prices, FINRA short interest and the SEC's company numbers, stale and short price histories, and missing days.
  The results are in `data-contracts/checks.json`.
- `data-contracts/INVENTORY.md`, generated: what each dataset the model reads is used for, what it holds, and what the checks found.
- The contracts of `securities`, `security_symbols` and `security_id_runs` are active; the Sharadar bundle is recorded as bought.
- TimescaleDB migration 031: `securities` and `security_symbols`, our own id for a security and the symbol each source uses for it, minted from the daily listing snapshot by an hourly job.
  `forward_log_lines` and `forward_log_rankings` gain a nullable `security_id`; an id is checked when the entry commits, and an entry without any is taken, so the writer deployed today keeps working.

### Fixed (platform phase 157: opening a promotion PR is not a failed release)

- In a repository with auto-merge off, the reusable Release workflow now succeeds after it opens the promotion PR, with a notice that the PR waits for `/release`.
- In such a repository it also no longer calls `gh pr merge` on the promotion PR, which could merge a mergeable PR at once and skip `/release` (go-event-feed #2, #8 and #11).
  In a repository with auto-merge on, nothing changes: a clean PR is still merged directly, and any other refusal still fails the run.

### Changed (platform phase 144: losing a node no longer takes the market database with it)

- `timescaledb` runs two instances, one on `dpi2` and one on `dpi3`; CloudNativePG promotes the replica when the primary is lost.
  Not while a replica is still joining: then, as before, the primary has to come back or be restored.
  A commit waits for the replica while there is one (`dataDurability: preferred`), and nothing is promoted that might lack a write acknowledged after that wait (`failoverQuorum`).
  A COMMIT that a client cancels during the wait can still succeed, with a warning, on the primary only.
  Adding the node rule restarts the primary once.
- A replica that is cut off from the primary while its node still reports it healthy stalls every write; `scripts/timescaledb/replace-replica.sh restart` ends that.
  The operator setting meant for this (`probes.readiness.type: streaming`) is left out: with it, losing the primary while the only replica is not ready gets neither a failover nor a new primary pod (cloudnative-pg#12043).
- A primary that finds itself cut off closes its open sessions as soon as it shuts down, not up to 180 s later (`smartShutdownTimeout: 0`).
- An absent replica keeps at most 10 GB of WAL on the primary (`max_slot_wal_keep_size`, was no limit); past that it has to be rebuilt (`replace-replica.sh rebuild`).
- Grafana avoids the node of the database's primary, not either instance's, when it is scheduled; a failover does not move it.

### Added (platform phase 144)

- `MarketDatabaseNoPrimary`, `MarketDatabaseNoReplica`, `MarketDatabaseWritesStalled`, `MarketDatabaseReplicaSlotLost` and `MarketDatabaseReplicaLagging`, with a rule test in CI.
  The third and fourth read new metrics (`timescaledb-metrics`): how long the oldest commit has waited for the replica, and whether its slot is lost.
- `scripts/timescaledb/replace-replica.sh restart|rebuild`: takes the replica away for the operator to bring back, and refuses when it cannot tell which instance that is.
- `scripts/timescaledb/rehearse-replicas.sh`: restores the last backup into a namespace of its own and kills and cuts off each instance, counting acknowledged rows that went missing.
- The data register may name the volume `schwab-ddowell/timescaledb-2`.

### Fixed (platform phase 144)

- The `timescaledb` chart names the operator's default metrics (`cnpg-default-monitoring`) beside its own: the operator adds them when they are missing, so Argo CD showed the cluster as out of sync.

### Added (data-boundaries phase-5: a private Grafana organization for the live account)

- The `grafana-private-org` Job creates the Grafana organization `schwab-ddowell` with its own datasource and the generated `schwab-account` dashboard, all from SQL.
- The main organization no longer shows the account: 13 panels are gone from Schwab Trading and Schwab Market Feed, the feed's `schwab_account_*` and `schwab_position_*` metrics are dropped at the scrape, and the `grafana` database login cannot read the six account tables (migration 033).
- That dashboard also has the price chart, quotes, market overview and movers, from the metrics store and from `candles` and `movers` (migration 032).
  Day P&L stays at the last trading day's result until the next day's open, when Schwab has long set it to zero, and the chart draws one bar per time where the table holds two.
- Database login `grafana_schwab_ddowell` (migration 028) reads the live account's six tables and nothing else.
  Its password is at OpenBao `secret/schwab-ddowell/timescaledb/grafana_schwab_ddowell`; seed it before this is merged (`docs/runbooks/grafana-private-organization.md`).
- OpenBao identity groups `grafana-admin` and `grafana-schwab-ddowell`, from `login_groups` in `managed_users`. They carry no policy.
- Grafana takes organizations and roles from those groups and refuses a login in neither; before, every OpenBao login was an Admin of the main organization, through a `grafana_role` claim that is gone.

### Added (market-data phase 36b: price levels as known at a time)

- Migration 029 adds `price_levels(symbol, as_of)`: each date's unadjusted bar if it was recorded by then, else the bar of the newest fetch complete by then, else no row.
  It divides nothing: a date from before a split recorded by then takes Schwab's adjusted bar, from a fetch known to hold the split.
  Where no bar is known to be right, the date has no price and `missing` says why.
  A split counts from when the database recorded it, so one learned later changes no earlier price, $5 floor or dollar volume.
  A time less than 60 seconds old is refused, a margin for a fetch or a split still being committed.
  `price_series` and every stored row are unchanged.
- `corporate_actions.recorded_at` is always the database's clock: an insert that gives its own is refused.

### Changed (platform phase 144: the database operator before the replica)

- CloudNativePG operator 1.30.2 to 1.30.3, by image tag: no chart release carries it yet.
  1.30.2 can promote a replica that lacks acknowledged writes (cloudnative-pg#12023), refuse a failover after a replica restarts (#12123), and leave a new replica without its slot (#12039).
  The operator restarts each database it manages once.
- The operator runs two pods on two nodes of site-dpi.
  Its only one was on `tpi1`, so losing the link between the homes would also have lost the failover.

### Changed (fw-infra phase-16b: the cross-site route checks are strict and re-run nightly)

- The `wireguard_tunnel` role accepts a saved NetworkManager profile or networkd drop-in only in the shapes a plain route takes.
  A bad or extra metric, a route option, or an unknown key or section fails the run and keeps the `wg-static-routes` oneshot; these passed before.
- `deploy-infra.yml` also runs `wireguard.yml` nightly on the Dustin-site client nodes (`dpi1`, `dpi3`, `fw1`), so a failed post-merge run is retried.
  It applies their routes only (`wg_routes_only`), to all of them at once, so one failing node does not stop the others.
  `deploy-infra.yml` also queues waiting runs (`queue: max`) instead of keeping only the newest.
  GitHub emails a failed scheduled run to whoever last changed the cron line.
- `CrossSiteRouteMissing` counts only routes on `eth0`.
- node-exporter tolerates the tiebreaker taint, so `oracle1` has host and route metrics.
  `NodeDown` already covered it through its kubelet.

### Changed (fw-infra phase-13: losing dpi2 no longer takes the cluster's quorum with it)

- `dpi3` has its own wg0 tunnels to `oracle1` and `tpi1` (10.100.0.4, UDP 51822 on the Dustin router), and `oracle1` and `tpi1` have a direct one.
  Every cross-site path ran through `dpi2`, so losing it also cut `dpi3` off from the third etcd and OpenBao vote.
  `dpi1` and `fw1` still use `dpi2` (`docs/adr/007-cross-site-wireguard-routing.md`).
- The `wireguard_tunnel` role restarts a changed wg0 before it checks it; it used to report the old interface.
  It pings the peers named in `wg_peers`, so `wg_transit_peers` is gone.
- `wireguard.yml` with `wg_gateway_apply=true` fails unless every peer answers through its own tunnel and each server joined to another by one can reach its etcd, and before it changes any gateway if one is unreachable or a server's etcd certificate does not list its tunnel address.
- A gateway is not written unless every peer that gains a prefix from it (every peer, if its key changed or its wg0 is down) is in the same batch, so CI (which cannot reach `tpi1`) or a narrow `--limit` cannot apply half of a move.
- A gateway change is written on every gateway of the run before any wg0 restarts; if one fails or drops off while writing, none restarts.
- A push no longer starts a gateway's stopped wg0: it fails and says so. After a rollback it would have cut the gateway off again.
- `test_mesh.py` fails CI on peers that disagree on a key, are listed on one side only, or answer through another tunnel.

### Changed (fw-infra phase-13: one OpenBao member per node is now a rule)

- OpenBao's pod anti-affinity on the node name is required; it was a preference, so a member whose volume was recreated could land beside another and make that node's loss a loss of quorum.
  Nothing restarts: the StatefulSet is `OnDelete`, and each member takes the rule when its pod is next deleted.

### Added (fw-infra phase-13: an alert for one broken path between nodes)

- `MeshPathDown`: no mesh probe from one node reached another's pod for 15 minutes while that node is Ready.

### Fixed (fw-infra phase-13: the rolling restart did not check the server it restarted)

- `k3s-rolling-restart.yml` asks the restarted server about etcd, not `dpi2`, which answers ok while the restarted member is still out.
  Before each restart it also checks that the servers staying up are healthy and reach each other's etcd, and before a reboot that they do not do so through the node going down.

### Fixed (fw-infra phase-13: a tunnel repair limited to dpi1 or fw1 was refused)

- `deploy-infra` with `playbook=wireguard` counts the hosts of every play in `wireguard.yml`, not only the first, which is now the gateways' check.

### Fixed (fw-infra phase-13: docs that named the wrong nodes)

- `CLAUDE.md`, `README.md` and `GEMINI.md` listed `tpi2` and `tpi3` as cluster nodes, and named a main playbook, scripts and ApplicationSet paths that no longer exist.

### Changed (market-data phase-42c: FRED's terms bar its data)

- The wanted entry `macro-vintages` is gone: FRED's and ALFRED's terms bar storing the data and training on it.
  `treasury-par-curve` and `board-credit-spread` replace it, each promoted on its own; no loader is planned until a test shows market conditions help.
- `factor-returns` is marked not backfillable: the files are rebuilt each month, so a version not saved is lost unless the library archived it.

### Added (market-data phase-36a, migration 027: raw daily bars every night)

- CronJob `go-schwab-feed-raw-daily` runs `feed raw-daily` at 00:05 New York on the nights after Monday to Friday, with a retry slot at 06:05 that stops at once when the night is stored.
  It records each universe symbol's unadjusted bar of the last session as one `raw_daily` fetch (`price_daily.adjustment` `none`).
  `CronJobFailed` covers a failed run.
- Migration 027: a unique index allows one complete `raw_daily` fetch per source and session (go-market-store records a second one as failed), and a trigger of its own refuses an unadjusted row in a full or append fetch.
  No stored row changes.
- Data contracts: `price_daily`, `price_fetches`, `price_fetches_complete` and the `PRICES` stream describe `raw_daily`; `candles` is marked not for research (overwritten in place, no receipt time); the `PRICES` message ids are corrected to what go-schwab-feed sends.

### Security (fw-infra phase-13: the wg0 private keys were public)

- `dpi2` and `oracle1` have new wg0 key pairs, applied to all three gateways by hand on 2026-12-18 (`wireguard.yml` with `wg_gateway_apply=true`).
  The old private keys, and `tpi2`'s, were committed to this public repository in plain-text `vault.yml` files on 2026-03-28, so treat them as known to anyone.
  `tpi1`'s key was always encrypted and does not change.
- The new keys are encrypted with Ansible Vault, and `tpi2`'s key files are deleted: the gateways dropped it as a peer on 2026-03-29, and it needs a new key if it returns.
- CI fails when a vault file under `ansible/` is not encrypted, or when a variable in `ansible/inventory/` whose name says it is a secret holds a literal (`scripts/ci-tests/ansible-vault-encrypted-test.py`).

### Added (data-estate phase-3n: loss alerts for the tables the model reads)

- Alert group `model-tables`: 12 rules over prices, FINRA short interest and short volume, the listing snapshots and the forward log, none of which any alert read.
  `ListingDayMissing` fires at 10:00 PM New York when the day has no complete listing run, two hours before the day is lost.
- The counter rules also read a counter's first appearance and a restarted process: on 2026-12-17 the store skipped 61,009 price rows in one burst, and `increase()` on VictoriaMetrics returned 0 for it.
- `rig-verify-log` (chart `ranking-rig`): a daily `rig verify-log`, read-only, whose failure or absence alerts.
  It does not see the newest entries gone, as after an old backup is restored.
- The contracts of these tables, their views, streams and state buckets name their signal and alert, or why they need none.

### Changed (market-data phase-28c: timescaledb's memory limit)

- `timescaledb`'s memory limit goes from 1Gi to 2Gi: compressing `price_daily` peaked at 866Mi and batched reads of it at 943Mi, and a read of the whole table was OOMKilled (2026-12-18 03:14 UTC).
  The sync restarts the database, which has one instance; go-market-store retries the writes that fail meanwhile.

### Changed (market-data phase-28c: the price history CronJob runs)

- `go-schwab-feed-prices` is no longer suspended: it runs on Saturdays at 06:00 New York.
  The universe was loaded on 2026-12-17 and a symbol is skipped for 20 days after its last completed fetch, so the runs before 2027-01-09 fetch only symbols without a series.
- `startingDeadlineSeconds: 3600`: a slot missed by more than an hour is skipped, so unsuspending does not start a missed run at once.
- Its `RATE_LIMIT` goes from 90 to 30 requests a minute: at 90 the `PRICES` stream filled and a NATS server was OOMKilled (2026-12-17 08:08 UTC); at 30 the stream stayed empty.

### Added (market-data phase-28h, migration 025: Schwab's adjustment named `split_special`)

- `price_daily.adjustment` accepts `split_special` (Schwab's daily bars as served: splits divided out, spin-offs by one ratio, special dividends subtracted, regular dividends not adjusted), and `corporate_actions.action` accepts `special_dividend` and `spinoff`.
  Both checks are replaced validated, so the migration proves every stored row is in the new lists; TimescaleDB checks each compressed chunk's rows, which needs 2.20 or later (the cluster runs 2.32.3).
  Measured on the live store: a read of all 3,731,426 `price_daily` rows with the new predicate took 2.2 s, about how long both tables stay locked.
- Before it changes anything the file requires the old (015) or the new check, exactly, on the hypertable, every chunk and `corporate_actions`, and TimescaleDB 2.20 or later, and fails otherwise.
- Order: chalupa-infra and go-market-store in any order; go-schwab-feed after go-market-store's phase-28g release.
  The loader refuses to start until this check accepts `split_special`, and go-market-store from 28g retries a row either check refuses, but the loader cannot see the store's version, and an older store terminates `split_special` rows.
  To roll go-market-store back below 28g: suspend `go-schwab-feed-prices`, let a running Job finish and let the store drain `PRICES` first. Once a series is relabelled, a go-schwab-feed older than 28g has its `split` appends refused by 015's guard.

### Fixed (the nightly off-site copy filled the site's uplink)

- `offsite-copy` uploads to B2 at 1 MiB/s at most (`offsiteCopy.bwLimit`, rclone `--bwlimit`).
  Unlimited, it sent 24 to 30 Mbit/s from 05:30 UTC for up to 48 minutes, and most cross-site pings failed while it ran.

### Security (platform phase-133, NATS 2.12.15)

- NATS moves from 2.12.5 to 2.12.15 (chart `nats` 2.12.5 to 2.12.11 with the server image pinned), for `GHSA-q59r-vq66-pxc2` (remote crash through connection listing) and `GHSA-g9p6-654w-mr9v` (does not apply as configured).
  `GHSA-4fpp-8grw-j976` (route pool panic) stays open: no 2.12 release fixes it.

### Fixed (platform phase-133, NATS 2.12.5 could lose consumers on restart)

- `meta_compact_sync: true`: the running server's background metadata snapshot drops the consumers of an updated stream, so a later restart loses them (nats-server#7939).
  Applied by config reload, with no pod restart.
  It protects a server only once that server has written a new snapshot after the reload: check `/jsz?raft=true` on all three before any restart.

### Fixed (platform phase-133, ArgoCD never updated CloudNativePG's CRD schemas)

- The core-apps ApplicationSet ignored `.spec.versions` on every CRD while `RespectIgnoreDifferences` was on, so a sync kept the live schema and still reported the app Synced.
  The rule now excludes CRDs of group `postgresql.cnpg.io`; other operators' CRDs are unchanged.

### Security (platform phase-133, CloudNativePG operator 1.30.2)

- The operator moves from 1.29.0 to 1.30.2 (chart `cloudnative-pg` 0.28.0 to 0.29.2), for `GHSA-423p-g724-fr39` and `GHSA-x8c2-3p4r-v9r6` (both critical) and `GHSA-w3gf-xc94-wvmj` (high).
  It leaves the 1.29 line because that line is out of support and no 1.29 chart carries a release with the second fix.
  The chart adds one CRD, `databaseroles.postgresql.cnpg.io`; the upgrade restarts the database instance once.

### Changed (platform phase-131, Grafana's database password out of git)

- The TimescaleDB datasource no longer holds the `grafana` role's password: `secureJsonData.password` is `${GRAFANA_TIMESCALEDB_PASSWORD}`, an environment variable of the Grafana pod (`grafana.envValueFrom`) from the Secret `grafana-timescaledb-secret`, which the ExternalSecret of that name fills from OpenBao.
  The literal added in #296 is still in git history, so it is rotated: the old value stops working once the OpenBao value changes (`docs/runbooks/grafana-database-password.md`).
  Rotated on 2026-12-15: the role and the Secrets took the new value and the database refuses the old; Grafana needs a restart after a rotation (the runbook has the steps).
- The password moves to its own OpenBao path, `secret/data/schwab-ddowell/timescaledb/grafana` (property `password`), read by both the timescaledb chart (`vault.grafanaSecretPath`: the managed role and the init SQL) and a new SecretStore on Grafana's service account.
  The policy `grafana-timescaledb-reader-policy` and role `grafana-timescaledb-reader-role` (`openbao_setup`) read that path only: a policy grants a path, and the old one also holds `app_password`.
- `lint/check_datasource_secrets.py`, run by `shared-rules.yml` (Datasource Secrets, with `k8s/platform/**` added to its path filter): a literal under any datasource's `secureJsonData` fails the build, with failing and passing fixtures under `lint/fixtures/datasource-secrets`.

### Added (data-estate phase 1zy, the Sharadar pulls in the cluster)

- Chart `k8s/apps/schwab/sharadar` (app `schwab-ddowell-sharadar`): three suspended CronJobs, `sharadar-receive`, `sharadar-digest-baselines` and `sharadar-day4`, that run py-ranking-rig's `scripts/sharadar_checks/run.sh` from the rig's image (v0.4.0, moved by hand: the rig's release moves only the ranking-rig chart). The ExternalSecret `sharadar-api` reads the paid key from OpenBao `secret/schwab-ddowell/sharadar` through the namespace's `vault-backend`, and only `sharadar-day4` mounts it. The Jobs run as their own service account with no token, so they cannot use the default account that OpenBao's `schwab-ddowell-role` trusts.
- The volume `sharadar-data` (20Gi, `longhorn-single`: Retain, two replicas, ArgoCD neither prunes nor deletes it) holds the pulls, which cannot be downloaded again. It is in no Longhorn backup group until the backups are encrypted (below); the operator's own copy of the first two pulls is the second copy meanwhile.
- `sharadar-data` leaves the `backup-14d` group before its first backup (`storage.backupGroup: ""`; checked live on 2026-12-15: at 07:04:27 UTC the bound Longhorn volume's only group label was `default`, which no recurring job uses, and at 08:12 the 07:30 run had backed up the other volumes and no backup or backup volume of `sharadar-data` existed): Sharadar's written yes covers our own *encrypted* backups, and the Longhorn backups on fw1 have no encryption set. It rejoins once platform phase-98a encrypts them; until then `LonghornBackupMissing` and `LonghornBackupUnwatched` no longer list it (seven claims), and rejoining means adding it back to both and their test.
- Longhorn's recurring backups now include detached volumes (`allowRecurringJobWhileVolumeDetached: true`): Longhorn attaches the volume for the backup and detaches it after. `sharadar-data` is attached only while one of its Jobs runs, so it would otherwise almost never be backed up; every other claim in a backup group is attached by its workload already.

### Added (platform phase-126a, a placeholder commit for the image check)

- `image-check-reusable.yml` takes `placeholder_commit_arg`, a build argument name ending in `_COMMIT` that the check sets to 40 zeros.
  A Dockerfile that must be given a commit no longer needs `${{ github.sha }}` in `build_args`, so a release PR's image check can reuse the base's pass.
  A caller that keeps the commit in `build_args` is unchanged and still runs on every release PR.

### Changed (platform phase-127, no token for Go CI or image builds)

- `go-ci-reusable.yml` takes a `runner` input, the only way a caller names a third-party runner; `CI_RUNNER` stays on our own, so a re-run of an older run never takes `GH_PAT` there.
- No job of `go-ci-reusable.yml` reads `GH_PAT`: the Chalupa-Tech modules are public.
  The secret stays declared, and ignored, for a caller that still passes it; `Go CI Prefetch Test` is removed with the download steps it tested.
- `release-reusable.yml` passes the image build no `GH_PAT`.

### Changed (platform phase-126, CI runs only what the change needs)

- `go-ci-reusable.yml`, `python-ci-reusable.yml` and `image-check-reusable.yml` have a `Change Scope` job (`scripts/ci/change_scope.py`) that skips a heavy job (Go `Build & Test` and `Lint`, the Python `Tests` job's test command and `Lint`, the image check) when the same caller's same job already passed on the exact tree it would test, with the same configuration: the workflow file, `lint/` where the workflow reads it, the call's inputs, the runner label and whether `GH_PAT` was given.
  That tree is the pull request's own (a title or description edit runs only the cheap checks), or the base's for a one-commit pull request whose only change is to `CHANGELOG.md`, with at least one changed line a version heading and the rest headings, their link references or blank lines (a release PR).
  So a release PR skips a heavy job only when the base commit's tree already passed it; a PR merged while behind `main` leaves an untested tree, and the next release PR then runs everything.
  A job whose inputs hold the commit (an image check with `${{ github.sha }}` in `build_args`) cannot reuse the base's pass and runs on every release PR.
  Each heavy job that runs records `ci-tested-tree: <job> tree=<tree> config=<config>` as a notice.
  This caller's job is told apart from another caller's by the prefix of Change Scope's own check run, found by `job.check_run_id`; without it every job runs.
  On a commit, the job's run created last and every run tied for the latest completion must be successes with that record, and no run of the job may be unfinished; a failure with no record (one before the record step), a run with more than one record or no completion time, an unfinished Change Scope of the same caller on a commit whose evidence is used, any executed run of the job on a release PR's own head (the base's pass is then not used), runs or annotations short of GitHub's counts, more than 99 check runs on a commit, a symbolic link among the rules, a re-run attempt, or anything the script cannot read runs the job.
  A job reads the answer only from a Change Scope that succeeded, and only on a run's first attempt: a re-run of failed jobs reuses Change Scope's answer, so it always does the work.
  `Conventional PR Title`, `Enforce Changelog`, the Python `check_command` (which now must not rely on anything `test_command` leaves behind) and `Database Tests` (which reads `main`'s migrations) always run.
  Markdown is not skipped: a glob or a `COPY . .` can read it unnamed.
- The caller grants `checks: read` (with `contents: read`) for Change Scope to read earlier runs; without it every job runs, as before.
  `Change Scope` sets no permissions of its own, so a caller without `checks: read` still starts; `python-ci-reusable.yml` and `image-check-reusable.yml` set `contents: read` per job instead of for the whole workflow.
- A skipped job reports "skipped", which a required check accepts.
- Every shared workflow clears its `$RUNNER_TEMP` destination before moving a checkout there, so a directory a reused runner kept cannot stand in for it.
- `scripts/ci-tests/ci-change-scope-test.sh` (validate-infra `CI Change Scope Test`) tests the classes, the decision against a fake GitHub, the wiring of the three workflows (each gate evaluated over every Change Scope outcome) and the jobs run end to end; `workflow-job.py` evaluates `toJSON(<context path>)`.

### Fixed (platform phase-121, review of #623)

- `go-ci-reusable.yml`: the "Download private modules" steps load packages with `go list` in place of `go mod download`, so they load what the later steps load, the way those load it: a vendored module needs no network there, and a dependency only a test imports is fetched while the token is present.
  Build and Test's step loads Build's packages and Test's, with the race build tag when Test runs with `-race`; Lint's loads test files with no tags, as golangci-lint does.
- `image-check-reusable.yml`: the tested image's tag has a random part, so two jobs of one run attempt (matrix legs, or two calls of the workflow) never share it.
  Removing it is done only when Docker says that tag does not exist (`No such image: <tag>`); a daemon that does not answer, or an image that stays, is retried and then fails the job.
  The exported archive of every platform's image, which holds the token when the scan fails, is removed at the end of the job, before the Docker removal, which has a 5-minute limit.
- `release-reusable.yml`: the version base is the nearest tag of exactly `vX.Y.Z`, so a prerelease tag, or the stray `v` and `vUnreleased` tags go-market-store, go-schwab-accounts-and-trading and go-telemetry-mesh carry, never numbers a release.
  Every release tag must resolve to a commit before any is used (`git describe` and `git tag --merged` skip one git cannot read without a word, so an older tag could hide a newer one), and "no prior release" means the repository has no release tag at all; otherwise the version step stops, where it numbered the release from 0.0.0 or from an older tag.
- `release-reusable.yml`, `build-push-reusable.yml` and `image-tag-existence-gate.yml`: "Add Gitea to /etc/hosts" fails, naming the lookup's answer, when neither lookup finds Gitea's address, where it wrote `null gitea.tailbecff0.ts.net`, and its fallback takes the peer whose MagicDNS name is `gitea.tailbecff0.ts.net`, not any peer whose OS hostname is `gitea`; `scripts/ci-tests/gitea-hosts-test.sh` tests it and that the three blocks stay the same.
- `scripts/ci-tests/go-ci-prefetch-test.sh` (a new `Go CI Prefetch Test` job) runs both download steps offline on a vendored module, one with a dependency it cannot fetch, one whose only use of a dependency is in a test, and tests built only with or only without `race`.
  `image-check-inputs-test.sh` checks that two jobs get different tags, runs the removal against a Docker that removes exactly the requested tag, never had it, does not answer, fails before reaching a daemon, or keeps it, and checks that the archive is removed after a scan that fails on it.

### Changed (paper-trading-realism phase-20, the reconciler pages)

- `alert-rules.yaml`: a new `paper-trader-reconcile` group replaces the warning-level `PaperTraderReconcilerStalled`.
  `PaperTraderReconcileDivergence` (critical, no `for`) fires for 15m after any divergent sweep, per book and kind, through a pod restart or a vanished series (a 15m `max_over_time` lookback), from v0.21.0's `paper_reconcile_last_divergence_timestamp_seconds`, now that the read races behind transient divergences are removed.
  It reads that gauge rather than `increase()` of the divergence counter, which misses a divergence the series already holds when first scraped; the gauge does not exist before v0.21.0, so the rule is inert against older images.
  `PaperTraderReconcileStale` (critical, `for: 2m`) fires when a book's `paper_reconcile_last_run_timestamp_seconds` is more than 5m old; from v0.21.0 that gauge advances only on a completed comparison and starts at the reconciler's start time, so failing reads and a first sweep that never completes page too.
  `PaperTraderFillsHeld` (warning, `for: 5m`) fires when a book's `paper_held_fills` (v0.21.0) stays above zero: a held fill pauses the book's trading until its retry lands, so 5m held means the book is stopped; its description names both a failing write and a fill the writes stored but the fold refused.
- `alertmanager-config.yaml`: the three alerts have their own route, grouped by `alertname`, `namespace`, `book_id` and `kind` with a 30s wait and a 1m group interval, so a second book's first firing alert is sent within a minute instead of waiting for another book's group; the 15m divergence window outlives that interval and the scrape and evaluation lag.
- `scripts/ci-tests/paper-reconcile-alert-rules-test.sh` checks the Alertmanager route (receiver, per-book grouping, wait and interval for each alert) and runs promtool unit tests for the three rules at VMAlert's 20s evaluation interval, as a step of the `NATS Alert Rules Test` job (its name is a required check).
  The tests cover a divergence already present at the first scrape, firing at the first evaluation, firing at the last evaluation inside its 15m window and clearing after it, a stale reconciler that resumes, a held fill whose first scraped sample is already positive, a divergence kept through a restart while a vanished stale gauge clears, two books diverging on one kind, and one book whose first sweep never completes beside a healthy one.
  Merge this after go-paper-trader v0.21.0 is deployed.
- go-paper-trader: every book's `risk:` block sets `duplicateWindow: 10s` and `priceCollarBps: 500` (v0.21.0's duplicate-order gate and price collar), and the configmap template renders both keys.
  Older versions ignore them, and `release-check-paper-trader-books.sh` passes on both the deployed and these books with v0.21.0.

### Fixed (Gitea registry token URL after the loopback change)

- `gitea_setup` role: the nginx proxy tells Gitea the request came over `https` on port 443, as it did through `tailscale serve`, instead of its own listener's `http` and port 80.
  Gitea trusts the proxy's headers and built the registry's token URL from them: `Bearer realm="http://gitea.tailbecff0.ts.net/v2/token"`.
  Once port 80 was published on loopback only (the change below), every `docker login` and image pull from another host failed on that URL with "connection refused": go-notify v0.13.2's build failed at the login step (2026-12-13), and a node pulling an image it does not hold fails the same way.
  Applying it recreates the `gitea-nginx-proxy` container, so the registry is unavailable for a moment.

### Security (platform phase-121, credentials on a reused runner)

- `go-ci-reusable.yml` Build & Test fetches private modules with `GH_PAT` in one step (`go mod download`, the rewrite in that step's `GIT_CONFIG_*` variables, as Lint already did) instead of `git config --global`.
  Build and Test, and so the repository's test binaries, no longer see the token, and on a runner whose home directory outlives the job, such as our own runner `chalupa-fw`, it no longer stays in `~/.gitconfig` for every later job on the host.
  On GitHub's runners nothing else changes.
- `image-check-reusable.yml` loads the tested image under a tag of its own run attempt (`image-check-local:<run id>-<attempt>`, was `image-check:local`) and removes it in a last step that runs whatever failed before it, failing the job if Docker refuses: when the secret scan fails, that image holds the token, and on a reused runner it stayed in Docker.

### Security (Gitea host ports bound to loopback)

- `gitea_setup` role: the Gitea container's HTTP (3000) and SSH (2222) ports and the nginx proxy's port 80 are published on `127.0.0.1` only.
  They were published on every interface of a host with a public address, so Gitea's web site, API and container registry answered anyone on the internet over plain HTTP on ports 80 and 3000 (seen 2026-12-13: `/v2/` returned the registry's 401 challenge and `/api/v1/version` returned the version).
  Nothing changes for clients: `tailscale serve` on 443 forwards to `localhost:80`, and the role's own API calls use `http://localhost:3000`.
  Applying it recreates the `gitea` and `gitea-nginx-proxy` containers, so the registry is unavailable for a moment.

### Changed (CI runner chosen by the calling repository)

- `go-ci-reusable.yml`, `python-ci-reusable.yml` and `image-check-reusable.yml`: every job's `runs-on` is `${{ vars.CI_RUNNER || 'ubuntu-latest' }}`.
  A repository with no `CI_RUNNER` Actions variable runs exactly as before; one that sets it moves those jobs to that runner label with no change to its own workflow files.
  The value must be a single label for an x64 Linux runner with Docker and Buildx.
  An organization variable of the same name also counts as set, and a label that no runner serves leaves the job queued; it does not fall back.
  `release-reusable.yml` and `build-push-reusable.yml` take `${{ vars.RELEASE_RUNNER || 'ubuntu-latest' }}` the same way. Those jobs hold the Tailscale OAuth client, the Gitea registry password and `GH_PAT`, so `RELEASE_RUNNER` is only ever set to a runner we own, never a third party's; that runner needs Docker with Buildx, git, gh, jq, yq and passwordless sudo.
  Go CI and the image check pass `GH_PAT` when the caller gives it, so a repository that passes it should not set `CI_RUNNER` until that secret is replaced by one that can only read go-platform.
  Why: the organisation's included Actions minutes ran out on 2026-12-12 and private repositories' jobs stopped starting; this lets each private repository move its CI to another hosted runner while public repositories stay on GitHub's.
- `go-ci-reusable.yml` does not save `setup-go`'s or `golangci-lint`'s cache when `CI_RUNNER` is `chalupa-fw`, our own runner: its caches stay on its disk, and saving them to GitHub from there held a job for 17 minutes (2026-12-13).

### Added (platform phase-114e, reusable Python CI)

- `python-ci-reusable.yml`: the Python repositories' CI, as `go-ci-reusable.yml` is the Go ones'. Jobs `Conventional PR Title`, `Tests` (`test_command`, then the caller's `check_command`, which runs even after a test failure), `Database Tests` (a TimescaleDB `timescaledb_image` and `db_test_command`, given `TIMESCALEDB_URL` and main's migrations as `TIMESCALEDB_MIGRATIONS`; skipped when no image is given), `Lint` and `Enforce Changelog` (with the same `changelog_release_gate`).
  A caller whose job id is `ci` reports `ci / Tests`, `ci / Lint` and so on: those are the names a ruleset requires.
  No input skips a check a ruleset could require: Lint has no switch, Database Tests runs (and fails) when only one of its two inputs is given, a command of only blanks or comments is refused, and a PR that deletes `CHANGELOG.md` fails Enforce Changelog with the release gate off too (the Go copy checks that only under the gate).
  A caller that tracks `.shared-rules` or `.infra-migrations`, where the workflow checks out other repositories, is refused.
- `lint/ruff.toml`: the ruff selection (phase 114c), moved from py-ranking-rig so every Python repository runs one file. The Lint job passes it with `--config`, so a repository's own `ruff.toml` is not read, with `--target-version` from `python_version`; what ruff skips (any `tests` directory, as the shared Semgrep rules skip `tests/`) is set in that file alone, so no caller input can narrow the scan. Semgrep runs the shared rules after ruff, even when ruff fails.
  Both tools scan tracked files that `.gitignore` names, and Semgrep files over 1 MB; the tools run on Python 3.13 whatever the caller's version, at versions pinned in the workflow (ruff 0.17.7, Semgrep 1.189.0), installed outside the caller's checkout.
- `scripts/ci-tests/python-ci-test.sh`, run by `validate-infra.yml`'s `Python CI Workflow Test` with the pinned ruff and Semgrep: the Tests and Lint jobs fail on a failing test, check, ruff finding or Semgrep `ERROR` rule, read no repository `ruff.toml`, and honour the target version and the excludes.

### Changed (platform phase-114e)

- `scripts/ci-tests/workflow-job.py` evaluates `failure()`, `always()` and `cancelled()` as well as `success()`, and keeps going after a failed step as GitHub does: a step whose `if:` names no status function is skipped, and one with `!cancelled()` runs.
  Status calls are found from the parsed tokens (case-insensitive, spaces allowed in the parentheses, never inside a quoted string), `!` binds tighter than `==` as on GitHub, and an expression that does not parse, a chained comparison, empty parentheses, or a step with `continue-on-error`, is a harness error (exit 2).

### Added (platform phase-114d, shared enforcement rules)

- `lint/`: the rules every repository's CI shares (design: chalupa-brain `workstreams/platform/briefs/2026-12-enforcement-mechanisms.md`).
  `golangci-rules.yml` turns on `noctx`, `bodyclose` and `nolintlint` (a named linter and a reason on every `//nolint`), test files excluded, with no cap on repeated findings.
  `semgrep/rules.yml` holds the structural rules for Go (an `http.Client` without a positive `Timeout`, `oauth2.NewClient` and the `Config.Client` methods, `http.DefaultClient`, `DefaultTransport` and `http.Get`/`Head`/`Post`/`PostForm`, `io.ReadAll` or `ioutil.ReadAll` without a limit) and Python (`isnan` without `isinf`, `fill_null` with a constant, `dict.get(k, 0)`), all blocking, and two report-only rules (a success value set first, a decode error skipped uncounted); `semgrep/rules.go` and `rules.py` are its test cases.
  `squawk.toml` and `kyverno/` are below.
  The forbidigo bans (direct settle, raw JetStream publish, `strconv` in config packages, `Weekday`) and the counted-skip rule turn on with their primitives (platform 114b).
- `go-ci-reusable.yml`'s Lint job runs the shared golangci config and Semgrep after the repository's own lint, as separate steps that run even when it fails, from the commit the workflow itself runs at (`job.workflow_repository`, `job.workflow_sha`).
  Every Go caller passes today: each site the rules reported was fixed, or carries `nosemgrep: <rule> - <reason>`, in the same change.
- `shared-rules.yml` checks `lint/` on every change to it, to the app charts or to `go-ci-reusable.yml`: Semgrep's rule tests (`--strict`), `golangci-lint config verify`, squawk over the TimescaleDB migrations, and our Kyverno policies (`require-requests-limits` with positive quantities, `disallow-latest-tag`, matching Pod, Deployment, StatefulSet, DaemonSet, Job, CronJob, Argo Rollout and CloudNativePG Cluster) tested with `kyverno test --require-tests` and applied to `helm template` of every app chart.
- squawk (`lint/squawk.toml`) assumes each file is one transaction, as the migration Job runs it, and excludes the timeout and `bigint` preference rules with their reasons.
  The six applied migrations whose only report is `ban-drop-function` on a temporary helper are excluded by name, each bound to its hash in `lint/squawk-excluded.sha256`: an applied file cannot carry a `-- squawk-ignore` line, because the Job fails on its changed checksum.

### Fixed (fw-infra phase 16, cross-site routes survive a link drop)

- `wireguard_tunnel`: on client nodes, the cross-site routes belong to the uplink's manager instead of the `wg-static-routes` oneshot, which installed them once at boot: NetworkManager `ipv4.routes` on the uplink connection (dpi1, dpi3), or a systemd-networkd drop-in (fw1). A carrier loss on 2026-11-24 flushed the routes for 17.5 hours; a 70 s link drop on each node now restores them by itself. The oneshot and its script are removed only after the link manager holds every route live and in the file the next boot reads (the NetworkManager profile under `/etc`, or the networkd drop-in), parsed from disk.
- `deploy-infra.yml` runs `wireguard.yml` when the role, a playbook or the inventory changes; the role was never applied by CI before, so the 2026-04 boot-race fix (#373) had not reached any node. Dispatch takes `playbook=wireguard`, `limit` (one host or group of the play, else the run fails) and `check` (dry run). `wireguard.yml` runs one host at a time, the `wg0.conf` task no longer prints its diff (the private key), and CI skips tpi2.
- `wireguard_tunnel` on a gateway (dpi2, oracle1): CI never rewrites `wg0.conf` or restarts wg0 as a side effect. A config that differs from the repo, or was written but never applied (older than wg0's start), fails the run and names the dispatch that applies it, `gateways=true`, which restarts wg0 (a restart, not `wg syncconf`, so changed `AllowedIPs` routes, Address and MTU take effect). CI always passes the flag, so no inventory variable can switch it on.

### Added (fw-infra phase 16)

- `CrossSiteRouteMissing` (critical, 5m): a Dustin-site client node without all of its cross-site routes via 192.168.2.24, or without route data. The client list comes from `kube_node_info` or `node_uname_info`, so losing kube-state-metrics alone does not silence it. node-exporter's `network_route` collector is enabled for it; gateway-less route series (one per Tailscale peer) are dropped at scrape.

### Changed (fw-infra phase 16)

- vmagent must run in site-dpi, beside vmsingle, so a TP partition shows as TP targets down instead of stopping every scrape.

### Fixed (market-data phase 28)

- go-market-store memory: request 64Mi, limit 256Mi (was 32Mi and 64Mi). A `market-store-prices` batch of up to 40,000 rows was OOMKilled on the first watchlist load, restarting every consumer in the pod.

### Added (market-data phase 28, free price history)

- TimescaleDB migration `015_price_history.sql`: `price_daily` (hypertable on `trade_date`, one-year chunks, compressed after 180 days, segmented by `source, symbol`), `price_fetches` and `corporate_actions`, all append-only.
  Triggers enforce the load rule: a fetch is `complete` only in the transaction that counts its stored rows and finds the declared count and dates, no row joins a closed fetch, an `append` must start after the series it extends, and nothing follows `complete`.
  Readers call `price_series(symbol, as_of)`, which serves the latest complete full fetch as of that time plus its complete appends.
  Roles: `price_writer` (INSERT and SELECT only, granted to `marketstore`, whose price transactions run as it) and `pricereader` (SELECT on the price and listing tables, `statement_timeout` 60s).
- `pricereader` is a CloudNativePG managed role with its password from OpenBao `secret/schwab-ddowell/timescaledb/pricereader` (`timescaledb-pricereader-secret`).
- go-schwab-feed: a `go-schwab-feed-prices` CronJob (Saturdays 06:00 New York) runs `feed prices` as `pricereader`, publishing to the new `PRICES` stream (256 MiB). It ships **suspended** until Schwab's Developer Program Agreement is read; `prices.suspend: false` starts the load.
- Data contracts for the three tables, the `price_fetches_complete` view and the `PRICES` stream.

### Changed (market-data phase 28)

- The watchlist adds the comparator funds AIED, AIEQ and MTUM.

### Added (market-data phase 27, alerts for the 2026-12-09 outage)

- `EventFeedFeatureDown` (`eventfeed_feature_up == 0` for 10 minutes): go-event-feed v0.5.1 keeps running when an optional feature's JetStream stream cannot be declared, so a crash loop no longer says so.
- `NatsJetStreamReservedHigh`: JetStream's reserved storage over 75% of `max_file_store` for 15 minutes. The reservation was 100% of the old 1Gi limit when v0.5.0 crash-looped on err_code 10047; it is 25% of the 4GiB limit now.
  Three promtool cases for it are in `scripts/ci-tests/nats-alert-rules.test.yaml`; `EventFeedFeatureDown` was checked with promtool by hand and has no CI test yet.

### Changed (market-data phase 27, listing snapshots on again)

- `go-event-feed` `listings.enabled` is `true` again, now that NATS JetStream has a 4GiB limit with 3GiB unreserved (runbook `docs/runbooks/nats-jetstream-storage-expand.md`).
  The service declares the `LISTINGS` stream and `LISTINGS_STATE` bucket at start; the first snapshot is taken at start when 21:00 New York has passed and no day record exists.

### Changed (market-data phase 27, NATS JetStream storage)

- NATS JetStream volumes grow from 1Gi to 5Gi and `maxSize` from 1Gi to 4Gi.
  The four streams' `max_bytes` (SCHWAB_MARKET 512MiB, FINRA 256MiB, EVENTS 128MiB, LISTINGS 128MiB) add up to 1GiB, so JetStream had nothing left to reserve and go-event-feed v0.5.0 could not declare `LISTINGS_STATE`.
  `volumeClaimTemplates` is immutable: follow `docs/runbooks/nats-jetstream-storage-expand.md` (patch the three PVCs, merge this, then delete the StatefulSet with `--cascade=orphan`).

### Fixed (market-data phase 27, go-event-feed v0.5.0 crash loop)

- `go-event-feed` `listings.enabled` is `false` again: v0.5.0 declares the `LISTINGS` stream and the `LISTINGS_STATE` bucket at start, JetStream's 1Gi volumes are already fully reserved (SCHWAB_MARKET 512MiB, FINRA 256MiB, EVENTS 128MiB, LISTINGS 128MiB), the bucket was refused with `insufficient storage resources available`, and the pod exited, which stopped the Finnhub, Kalshi and FINRA pollers.
  With the switch off the service never declares the stream and starts as before.
  Turn it on again after NATS has more storage.

### Added (market-data phase 27, daily listing snapshots)

- **Migration `014_listing_snapshots.sql`**: plain tables `listing_snapshots` (key `(run_id, source, symbol)`, one row per listed security per source per attempt, with the source's whole row in `raw` and a `security_class` derived from the name) and `listing_snapshot_runs` (the status log of each attempt: `loading`, `complete`, `failed`), and the views `listing_snapshot_complete_runs` and `listing_snapshots_latest`. An attempt is `complete` only in the transaction that counts its own rows and finds them equal to the counts the poller declared; a trigger refuses a `complete` row that does not match and any row after one, so a reader of the views never sees a half-loaded run or rows of two attempts. No retention: the lists cannot be re-fetched for a past day. Written by go-market-store's new `market-store-listings` consumer from the new `LISTINGS` stream; a purge under Nasdaq Trader's terms is `DELETE FROM listing_snapshots WHERE source IN ('nasdaqlisted','otherlisted')`, run after the source is left out of `LISTINGS_SOURCES` and `market-store-listings` has drained the stream.
- **go-event-feed chart**: values `listings.secUserAgent`, `listings.secMaxPerSec`, `listings.at` and `listings.sources` become `SEC_USER_AGENT`, `SEC_MAX_PER_SEC`, `LISTINGS_AT` and `LISTINGS_SOURCES`. With `SEC_USER_AGENT` set, the next go-event-feed release also runs the `listing_snapshots` poller (once a day at 21:00 New York time); the SEC User-Agent is sent to sec.gov only. The image tag is bumped by the release's deploy PR, not here.
- A third review round: the guard triggers refuse a writer that is not at READ COMMITTED (a Repeatable Read writer would read its run before the lock), and `values.schema.json` requires `listings.enabled` to be a boolean, so `--set-string listings.enabled=false` fails to render instead of leaving the poller on.
- A second review round: the database stamps `completed_at` with its own clock under the run's lock (a writer's skewed clock cannot order the complete runs of a date), and a run's status is ranked complete over failed over loading before status_id (the identity is allocated before the trigger takes the lock).
- A review of the first version changed these: a run has one date (the guard trigger refuses a status row of another date and a completion over rows of another date; the views join on `run_id` and `snapshot_date`), both tables refuse UPDATE by trigger, a listing row is refused for a run that is closed or dated otherwise, `loading` can only be a run's first status, status rows are not deleted unless the session says `SET listing.allow_delete = on`, the migration comments and the contract give the order of a purge (stop publishing the source, drain the stream, then DELETE), and the chart has `listings.enabled` (false renders none of the listing variables, so an emptied User-Agent can no longer leave a source list that requires one).
- Data contracts for `listing_snapshots`, `listing_snapshot_runs`, `listing_snapshot_complete_runs`, `listing_snapshots_latest`, stream `LISTINGS` and bucket stream `KV_LISTINGS_STATE` (all `status: proposed`: set them `active` and run `collect` after the deploy), the four relations in `schema-catalog.json`, and the `wanted/listing-snapshots.yaml` entry removed (it is now held; `REPORT.md` regenerated).
- `scripts/data-register` tests no longer use the promoted entry: `wanted_test.go` and `scripts/ci-tests/data-register-test.sh` take `EDGAR_EARNINGS_DATES` and give it the two subject patterns the listing entry had, so the promotion-by-subject probes keep their coverage.

### Added (data-estate phase 1i5, FINRA short-interest collector)

- **data-register**: a contract with `status: proposed` is skipped by `collect` and needs no `measured.json` entry in `check`, so a contract can ship in the same change as the migration or stream it describes (collect refused a contract whose objects were not deployed yet, and check refused a table without a contract). The four FINRA contracts are `proposed`; set them to `active` and run `collect` after the deploy.
- **Migration `013_finra_short_interest.sql`**: plain table `finra_short_interest` (key `(settlement_date, symbol, row_hash)`, every version of a row kept) and view `finra_short_interest_latest`, written by go-market-store's new `market-store-finra` consumer from the new `FINRA` stream. Kept apart from every other table so a purge under FINRA's terms is one statement.
- **go-event-feed chart**: a second ExternalSecret `go-event-feed-finra` reads `client_id` and `client_secret` from `secret/data/schwab-ddowell/finra/public-credential` (`vault.finraSecretPath`), and the Deployment passes them as `FINRA_CLIENT_ID` and `FINRA_CLIENT_SECRET` (`optional: true`, so a missing Secret leaves the FINRA poller off and the others running). With both set, the next go-event-feed release also runs the FINRA poller; this change merges before that release so the Secret exists when the new image starts. The image tag is bumped by the release's deploy PR, not here.
- Data contracts for `finra_short_interest`, `finra_short_interest_latest`, stream `FINRA` and bucket stream `KV_FINRA_STATE`, and the two relations in `schema-catalog.json`, and the `wanted/finra-short-interest.yaml` entry removed (it is now held) (written by hand from the migration; `timescaledb-migrations-db-test.sh` compares them with a fresh database). `measured.json` and `REPORT.md` need `collect` and `report` before `data-register check` passes: the contracts name objects the cluster does not hold yet.

### Added (market-data phase 18, compress candles)

- **Migration `012_compress_candles.sql` compresses `candles` chunks older than 30 days** (`compress_segmentby = 'symbol, frequency'`, `compress_orderby = 'time DESC'`), bound to the extension's own `add_compression_policy` as in 007 and 008. The 30 days leave a month beyond the 7-day window the daily merge job rewrites. It follows go-market-store v0.11.3, whose upsert sends only new or changed candles, so the nightly backfill no longer locks or decompresses compressed chunks. No data is dropped.
- `timescaledb-migrations-db-test.sh` asserts the `candles` policy and settings (fresh and upgraded from the live shape of compression on with no settings), and that the feed's upsert, a changed candle and the merge jobs still succeed against compressed `candles` chunks.

### Changed (platform phase-108, reusable Go CI follow-through)

- **`go-ci-reusable.yml` lists every lint finding in one run** (`--max-same-issues=0`), where the default showed at most three repeats of a message.
- **The lint job downloads modules only when `GH_PAT` is set**, and passes the URL rewrite through `GIT_CONFIG_*` for that step alone, so a failed download cannot leave the token in global git config.
- **`test_env` rejects a line with no `=`.**
  A bare key exported nothing and let a database test skip without a sign.
- **`Enforce Changelog` matches exactly.**
  Paths are read NUL-delimited, only the root `CHANGELOG.md` satisfies it, and the CI-only exemption covers `.github/` and `.gitignore`.
  A nested `docs/CHANGELOG.md` no longer counts.
- **New input `changelog_release_gate`** (default `false`, so the six services are unchanged) adds the check that a PR adding lines under `[Unreleased]` cuts a numbered release heading or carries the `release-deferred` label.
- **The PR-title check accepts `release: vX.Y.Z`**, the subject `release-reusable.yml` tells people to use for a manual release.
- **`actions/checkout` and `actions/setup-go` move to `v6`**, which run on Node 24.
- The caller example uses `secrets: { GH_PAT: ... }` instead of `secrets: inherit`.

### Fixed (platform phase-105, release deploy rerun and inputs)

- **A rerun of an older release's deploy job no longer lowers the deployed tag.**
  The deploy job reads `.image.tag` on chalupa-infra's main and stops, with a notice, when main already runs that version or a newer one; a tag that is not `vX.Y.Z` stops it with an error, for a person to set.
  It also stops when the chart's `.image.registry`/`.image.repository` is not the image the release built.
  It compares again just before opening the PR, and stops if main moved in between.
  Old runs keep the old deploy logic on "Re-run failed jobs", and main has no required checks that could stop their merge (register R49).
- **`release-reusable.yml` and `build-push-reusable.yml` pass caller inputs to shell only through `env:`**, and check them before any tag, push or PR: `image_name` and `values_path` at the start of the release run, the Docker tag `v<version>` (from the input or the pushed ref) before the build.
  An input written into a `run:` block as `${{ }}` was shell source.
- **One build per release.** The release run pushes its tag with `GITHUB_TOKEN`, which starts no workflow run, so the caller's tag-triggered `build-push.yml` no longer builds and pushes the same `<image>:v<version>` again (go-schwab-auth v0.8.3 was pushed twice, with different digests).
  `build-push.yml` still builds a tag a person pushes.
  A rerun that finds its tag on the same commit with no GitHub release resumes the release, build and deploy, since that tag push started no build.
- **The deploy job checks that the registry tag is the digest the release run built**; the deploy PR names that digest and links the calling repo's release, a reused PR gets its body rewritten, and both merges name the commit the job pushed (`--match-head-commit`).
- `scripts/ci-tests/release-deploy-test.sh` runs these jobs against throwaway repos through `scripts/ci-tests/workflow-job.py`, which expands `${{ }}` into `run:` blocks as GitHub does (a documented subset of the expression language), and checks the job wiring it does not run.

### Added (market-data phase-21 — insider-trade lines)

- **`EventsKeyCollision` alert** while go-market-store's last same-poll key collision (`marketstore_event_last_collision_timestamp_seconds`, counted in `marketstore_event_messages_skipped_total{reason="same_received_at"}`) is under an hour old: one go-event-feed poll gave two items one key, and only the first was stored.
  The lines of an insider filing shared one id until go-event-feed v0.4.0, and 3,481 versions were lost without an alert.
  Its description points to go-market-store's per-collision warn line `events key collision`, which carries the key and content hash that find the dropped message in stream `EVENTS`.
- **Migration 011** hides from `events_current` an insider row stored under an id from before go-event-feed v0.4.0 once a row with the same content exists under a per-line id (`insider:<filing id or SYM>:<first 16 hex of the content hash>[:n]`), so it hides nothing until the lines are stored per line, whenever it runs. No row changes.

### Fixed (platform phase-102c, token watcher image)

- **`token-expiration-watcher` moves from v0.7.0 to v0.8.1**, the server's version.
  A go-schwab-auth release builds both images but its deploy PR bumps only the server's tag, so the watcher had missed the go-platform adoption and still logged `NATS_URL`.

### Added (alert-triage phase-21 — NATS JetStream dashboard)

- **A `nats-jetstream` Grafana dashboard** for the streams, the durable consumers and the services' NATS connections, generated by `scripts/dashboards` (`cmd/nats-jetstream`).
  The panels the three `Nats*` alerts read carry their expressions and thresholds.

### Fixed (platform phase-102c, go-market-store trace export)

- **go-market-store's pod sets `APP_VERSION`, `HOST_IP` and `OTEL_EXPORTER_OTLP_ENDPOINT`**, as go-notify does.
  Without them its OTLP exporter dialled its default, logged `OpenTelemetry error` every 10 s, and its logs said `version: dev`.

### Added (market-data phase-19 — live account history)

- **Tables for the live account's history** (migration 009), written by go-market-store: `account_snapshots` and `position_snapshots` (one row per registration, and per position, for every `market.account` message), `order_status_history` (one row per change of an order's status or filled quantity) and `account_message_rejects` (raw messages that could not be stored). `position_snapshots` is a hypertable compressed after 7 days. No retention policy.

### Added (notifications phase-1 — go-notify message routing)

- **go-notify chart values set a level and an optional thread per message kind** (`notifications.*`, all `ping`, no thread), and `metrics.pushUrl`, where the report CronJob writes its sent-message counts.
  Images up to v0.9.x ignore the new variables.

### Added (alert-triage phase-19 — alerts for a consumer that stops consuming)

- **NATS pods run the prometheus-nats-exporter sidecar**, scraped by a new VMPodScrape, so per-consumer waiting pulls, pending and delivered counts are in VictoriaMetrics. Enabling it rolls the three NATS pods once.
- **Three alerts in a new `nats-consumers` group:** `NatsConsumeFailing` (the service's `natsconn_consume_errors_total`, more than 15 in 15 minutes), `NatsConsumerNotPulling` (no waiting pull and nothing delivered for 10 minutes, or a known durable not reported) and `NatsConsumerBacklog` (for 30 minutes, more than 1,000 pending without draining, or unacknowledged messages with an ack floor that does not move).
  `NatsConsumerBacklog` replaces `EventsConsumerBacklog` and covers every consumer.
  `MetricsPipelineStale` inhibits `NatsConsumerNotPulling`, which has absent clauses.
  On 2026-11-16 two dead consume loops paged only as node CPU.
- `scripts/ci-tests/nats-alert-rules-test.sh` runs the group against simulated series with `promtool test rules`; the `NATS Alert Rules Test` job in `validate-infra.yml` runs it with a version- and checksum-pinned `promtool` when the rules or tests change.

### Changed (market-data phase-17 — market DB compression and WAL)

- **`quotes` and `paper_equity` compress chunks older than 7 days** (migrations 007 and 008). `quotes` had compression on with no `segmentby`; it now segments by `symbol`, `paper_equity` by `book_id`.
  `candles` gets no policy until the feed backfill's upsert stops reaching unchanged history, and the bootstrap SQL no longer adds one on a new cluster.
- **The market database volume grows from 10 GiB to 50 GiB.** It also holds the WAL that piles up while the backup server is unreachable, about 4.7 GB a day with a forced segment every 5 minutes, which 6 GiB free covered for little more than a day.
- **The `merge_quote_candles*` jobs write only new or changed candles** (migration 006). They rewrote their whole 1, 3 and 7 day windows on every run, which was the main source of the database's WAL.

### Fixed (news-signals phase-1f — go-event-feed telemetry and version)

- **go-event-feed sends traces to the node's OTel collector** (`HOST_IP` and `OTEL_EXPORTER_OTLP_ENDPOINT`, as go-notify and the Schwab services set them).
  Without them the exporter dialled `localhost:4317` and logged an export error about every 10 seconds.
- **go-event-feed logs its version**: `APP_VERSION` is the chart's image tag, so the start-up line no longer says `dev`.
- **go-event-feed memory limit 192Mi with `GOMEMLIMIT=150MiB`** (was 256Mi and 200MiB): v0.1.1 peaked at 15 MiB of heap in use and 33 MiB RSS over its first six minutes.

### Changed (strategy-research phase-6b — dashboard reads `paper_equity`)

- **The Paper Trading dashboard's equity queries read `paper_equity`** instead of joining `paper_cash` to `paper_positions` (`cte.Equity` in `scripts/dashboards`; `paper-trading.json` regenerated).
  Six panels use it (equity curve, equity multiple, returns, Sharpe/Sortino and the like); `Live positions` is unchanged.
  The trader's v0.19.0 writes one `paper_equity` row per book per minute at the last known mark, and `backfill-equity` filled the history on 2026-11-17 (about 1.46M rows, 50 sampled snapshots per book matched the old join to the cent).
  Measured against the live table, a 30-day range at 30-minute buckets returns 1,441 points for each of 5 books in under a second with `timescaledb-1` memory unchanged.
  The equity-curve panel description now says where the number comes from.
- **90-day retention on `paper_positions` / `paper_cash` is not attached.**
  `backfill-equity --attach-retention` refused: 90 minutes on 2026-04-19 for `ddowell-alt-30s` and `-alt-60s`, and 244 minutes on 2026-04-18 for `ddowell-alt-v03`, have a snapshot with a zero-mark position and no `paper_equity` row.
  Compression (attached by v0.19.0) already took `paper_positions` from 2,598 MB to 181 MB and `paper_cash` from 328 MB to 6.9 MB.

### Added (strategy-research phase-6b — database jobs)

- **`go-paper-trader-equity-backfill` CronJob** (`k8s/apps/schwab/go-paper-trader/templates/equity-backfill-cronjob.yaml`, values `equityBackfill`).
  It runs the trader image's `/backfill-equity` with the trader's own DB credentials (`papertrader-db-secrets`, `PAPER_TRADER_POSTGRES_URL`), so the backfill, `--verify` and `--attach-retention` need no password on a command line.
  The image is `scratch` and the trader pod sets only `DATABASE_URL` (with `$(DB_PASSWORD)` unexpanded under `kubectl exec`), so the runbook's `kubectl exec ... /backfill-equity` could not connect.
  It ships suspended (`equityBackfill.suspend: true`): run it once with `kubectl create job --from=cronjob/go-paper-trader-equity-backfill <name>`; the default args are the idempotent `--dry-run=false` gap repair.

### Changed (strategy-research phase-6 — equity summary table)

- **The `grafana` database role's `statement_timeout = 30s` is now in the timescaledb chart** (`values.database.grafanaStatementTimeout`, applied in `timescaledb-init-roles`), so a rebuilt cluster has it.
  It was set by hand on the live database on 2026-11-13; init SQL only runs at bootstrap, so this changes nothing on the running cluster.
- **The dashboard is not switched to `paper_equity` in this change.**
  The `paper_equity` table, compression and retention arrive with go-schwab-accounts-and-trading's next release, and the dashboard can read the table only after that image has rolled and `backfill-equity` has run.
  The replacement for `cte.Equity` is recorded in the brain's phase-6 follow-up prompt.

### Changed (chalupa-brain phase-104 — release workflow)

- **`release-reusable.yml` Tier-2 auto-promote goes through a PR.**
  The `chore: promote Unreleased to vX.Y.Z` commit was pushed straight to `main`, which the org "Protect Main" ruleset rejects, so Tier 2 never cut a release.
  It now goes on `ci/promote-vX.Y.Z` with an auto-merged PR; the Release run on the squash-merged promotion commit tags, builds and deploys that version.
  That recognition replaces the old bot-author loop guard, which a squash merge (PAT author, ` (#N)` suffix) would not have matched.
  A merge landing after the promotion but before its tag does not promote the same version twice.
- **A Release run that cuts nothing says why.**
  Each skip writes the reason, the last tag and its age, and the line count under `[Unreleased]` to the job summary, and warns when that section has entries; an already-tagged version gets a notice.
  The v0.13.0 to v0.14.0 gap went six months behind green runs.
- **The deploy job's `Create PR and merge` step is safe to rerun.**
  A rerun after a failed attempt found the old `ci/<image>-vX.Y.Z` branch and open PR, and failed on the plain `git push` before reaching the merge.
  It now force-pushes the branch and reuses the open PR for it, as the Tier-2 promotion step already did.

### Added (chalupa-brain phase-104)

- `scripts/ci-tests/release-detect-version-test.sh` runs the version-detect step against throwaway repos with a stub `gh`; `validate-infra.yml` runs it when the workflow or the test changes.

### Changed (paper-trading-realism phase-13c — panel descriptions)

- **`Reject share of submitted orders by book` (id 854) narrows its first-reject caveat.**
  go-schwab-accounts-and-trading now registers every `paper_order_rejects_total` series at zero when a book starts, so `rate()` sees the first reject of a reason after a restart once the zero has been scraped; a reject before Prometheus first scrapes the restarted pod (about 43 s on v0.17.0) is still missed, and until a pod runs that image the old caveat applies to it.
  The query is unchanged, and its `or` arm now only matters for a pod on an older image.
- **`Order-to-fill P50 / P95 by book and stage` (id 1005) explains the readings.**
  An immediate MARKET fill is not 0: the interval includes the sim's write-through of the Submitted and Acknowledged order events plus the sim's own work in between (about 0.06-0.5 s on the cluster; the split is not measured), and does not include the fill's own persist.
  Only the description changed; the JSON is regenerated.

### Added (paper-trading-realism phase-13b — fill-quality panels)

- **Three panels on the paper-trading dashboard** (generated from `scripts/dashboards/`, JSON regenerated):
  `Reject share of submitted orders by book` (id 854, Orders row), `Fill vs mid P50 / P95 by book` (id 1004) and `Order-to-fill P50 / P95 by book and stage` (id 1005), both in Execution quality.
  The last two read `paper_fill_vs_mid_bps` and `paper_order_to_fill_duration_seconds`, which go-schwab-accounts-and-trading v0.16.0 introduces, so they stay empty until that image rolls and a fill is persisted.
- **The Orders and Execution quality rows are 8 units taller**, so the rows below each move down by 8 units per row grown.
- **The fill spread heatmap and quantile panels and the slippage-vs-decision heatmap now say they cover every fill path.**
  Before v0.16.0 they covered immediate MARKET fills only and also counted orders refused after pricing, so data from before the rollout is not comparable.

### Added (platform phase-93 — database backups)

- **The `market` database is backed up to MinIO on fw1** (timescaledb chart 0.3.0).
  CloudNativePG takes a base backup daily at 04:00 UTC and archives WAL continuously to the `cnpg-backups` bucket, keeping 14 days.
  Until now nothing backed up the database's contents: Velero only ever captured Kubernetes definitions.
- **It uses the operator's in-tree `barmanObjectStore`**, because the Barman Cloud plugin's current release needs operator 1.30 and the cluster runs 1.29.0.
  In-tree support is deprecated and is due to be removed in operator 1.31; move to the plugin as part of that upgrade.
- **Credentials come from OpenBao** at `secret/schwab-ddowell/timescaledb/backup` (`access_key`, `secret_key`) through the new `timescaledb-backup-s3` ExternalSecret.
  Ansible seeds that path from the MinIO key in Ansible Vault (`managed_apps` in `vars.yml`).
- **New alert `TimescaleDBBackupUnhealthy`**: no successful backup in 48 hours, the backup metric missing, or more than 64 WAL segments waiting to be archived.
- **New dependency:** while fw1 is unreachable, WAL accumulates on the 10Gi data volume and Postgres stops when it fills.
  Set `backup.enabled: false` if fw1 will be down for more than a few hours.

### Removed (platform phase-93 — Velero)

- **Velero is removed** (`k8s/platform/velero`, its ApplicationSet entry, and its `managed_apps` entry).
  It never captured volume data: no `VolumeSnapshotClass` exists and file-system backup never ran, so its backups held only Kubernetes definitions, which git already holds.
  It also failed silently from about 2026-07-28 to 2026-11-13 while fw1 was powered off.
- The `velero` namespace, the `velero-backups` bucket in MinIO and the OpenBao entries `secret/velero/minio` and `velero-role` are left in place and can be deleted by hand.

### Removed (`GeminiPricingTableStale` alert)

- Dropped the alert that fires when the AI-review pricing table is more than 180 days old.
  Gemini PR reviews are being retired, so nobody refreshes that table and the alert was permanently silenced.
  The spend-cap alerts and the pricing recording rules are unchanged.

### Changed (OpenBao root token rotated in Ansible Vault)

- The root token stored in `ansible/inventory/group_vars/all/vault.yml` had been revoked; replaced with one generated on 2026-11-13 using the unseal key.
  The unseal key is unchanged.

### Fixed (Paper Trading dashboard no longer exhausts TimescaleDB memory)

- **Seven panels on the Paper Trading dashboard read only the time range they show** (go-paper-trader chart 0.3.16).
  Their equity query aggregated every row of `paper_positions` (11.4M rows) on each refresh, which OOM-killed `timescaledb-1` twice on 2026-11-13.
  Each panel now samples one snapshot per chart point from `paper_cash` and looks up positions for those snapshots only.
- **Snapshots whose positions have no mark price are skipped.**
  Outside market hours the trader records `mark_price = 0`, which made equity fall to the cash balance every evening and distorted drawdown, Sharpe and Sortino.
- **Live positions shows each book's latest snapshot only**, so a closed position no longer lingers.
- **"Max drawdown (session)" is now "Max drawdown (visible range)".**
  It measures drawdown inside the dashboard's time range; the all-history version was one of the unbounded scans.
- **The `symbol` dropdown lists symbols held in the last 7 days**, not every symbol ever held.
- The change is made in the generator source (`scripts/dashboards/internal/common/cte`, new `cte.Equity` helper) and the JSON is regenerated.
- **Dashboard refresh is 5 minutes**, down from every 30 seconds.

### Changed (strategy-research phase 3b — warm `sma` on paper)

- **`ddowell-sma-5x20` runs on 5-minute bars** (`barFrequency: 5m`), on go-paper-trader v0.14.0 (chart 0.3.15, appVersion aligned).
  This changes how the book trades, not just how it starts: averages are taken over 5-minute bar closes instead of every quote, it decides once per bar, and it reads its position from the adapter instead of memory.
  It is warmed from the recorded `quotes` table at start-up, so it is ready on the first bar after a restart.
- **Alternator and `limit_example` books use the singular `symbol:` key** (phase-11j §6, carried from closed PR #460).
  go-paper-trader v0.14.0 refuses a single-symbol strategy with more than one entry in `symbols:`, so the v0.14.0 image bump (#466) crash-looped on `ddowell-alt-30s` until this landed.
  The ConfigMap template renders `symbol:` or `symbols:`, never both, and the symbol-coverage lint reads both shapes.
- **The books ConfigMap template renders `barFrequency`.**
  The template lists book fields one by one, so the setting would otherwise have been dropped silently.
- **`papertrader` gets `SELECT` on `quotes` and `candles`** in the TimescaleDB init SQL (`schema.sql`, after both tables are created; chart 0.2.1).
  Nothing wider: no `pg_read_all_data`, no views.
  The init SQL only runs at database creation, so the same grant was applied to the running database by hand.

### Fixed (CI — false "image NOT found" after every release build)

- **`build-push-reusable.yml` verify step now uses a `/v2/` manifest GET with basic auth** instead of `crane manifest`.
  crane refuses the `http://` token realm that Gitea advertises, so the step failed after a successful push and the deploy job that bumps `image.tag` was skipped (sessions 68, 100, 167, 174).
  This is the same check `image-tag-existence-gate.yml` already makes.

### Fixed (CI — Tailscale join broken on current runners)

- **`tailscale/github-action` bumped from v2 to v4** in `build-push-reusable.yml`, `release-reusable.yml`, `image-tag-existence-gate.yml` and `deploy-infra.yml`.
  v2 is a shell wrapper that calls `sudo -E tailscale up`; the current `ubuntu-latest` image's sudo ignores `-E` ("preserving the entire environment is not supported"), and the join step exits 1 in under a second.
  Every image build and deploy that needs the tailnet has failed since at least 2026-11-12 (the previous successful build was 2026-05-22).
  v4 is the maintained Node-based action and takes the same `oauth-client-id`, `oauth-secret`, `tags` and `args` inputs.

### Added

- **go-schwab-feed daily history backfill CronJob** (`go-schwab-feed-backfill`, 21:30 ET on weekdays).
  Runs the feed image in its one-shot `backfill` mode to request the maximum `1d`, `30m` and `5m` history Schwab serves for the watchlist and publish it through the normal history path.
  Requires go-schwab-feed v0.9.0 or later; an older image ignores the argument and would start a second poller.
- **`SPY` and `QQQ` added to the `ddowell-individual` watchlist** (catalog and `feed.watchlist`) as research benchmarks.

### Changed

- **`candles` hypertable chunk interval is now one year** (was the 7-day default) in the TimescaleDB init SQL.
  Daily bars now go back decades, and 7-day chunks would cut that into thousands of near-empty chunks.
  Applied to the live database by hand on 2026-11-12 (`set_chunk_time_interval`); existing 2026 chunks keep their 7-day size.

### Removed

- **`cleanup_old_candles` retention job** from the TimescaleDB init SQL.
  It deleted `5m` candles older than 90 days and `1h` candles older than a year, which is why no `5m` history survived from before June.
  Schwab only serves intraday bars for about 8.5 months, so deleted rows cannot be re-fetched.
  The job was removed from the live database by hand on 2026-11-12 (`delete_job` + `DROP FUNCTION`); init SQL only runs at first bootstrap.

### Fixed

- **`PaperTraderStrategyStuck` vmalert rule — false positives and a
  silent false negative.** The original expr
  `rate(paper_order_rejects_total[15m]) > 0 AND on(book_id)
  rate(paper_fills_total[15m]) == 0` was wrong in both directions:
  - *False positive:* every order reject off-hours is a market-closed
    reject, so any book that had filled earlier (and thus carries a
    `paper_fills_total` series sitting at rate 0 while the market is
    shut) tripped the alert overnight. Observed firing on the three
    healthy books `alt-30s`, `alt-60s`, `limit-example`.
  - *False negative:* a book that has never filled has no
    `paper_fills_total` series at all, so the `and on(book_id) ... == 0`
    join silently dropped it. `ddowell-buy-and-hold` (49,140
    non-market-closed rejects / 24h, 0 fills) and `ddowell-sma-5x20`
    (27,629 / 24h, 0 fills) — the exact reject-loop the alert exists to
    catch — escaped it entirely.
  Fix subtracts `paper_market_closed_rejects_total` from the reject
  rate and switches the fills clause to `unless on(book_id)`, which
  retains LHS series that have no match on the RHS.
- **`SchwabRefreshTokenExpiringSoon` re-auth URL.** The annotation
  pointed at `go-schwab-auth.tailbecff0.ts.net`, a hostname with no
  IngressRoute — the link was not navigable. Corrected to
  `schwab-auth.chalupatech.com`, the host served by
  `k8s/apps/schwab/go-schwab-auth/templates/ingressroute.yaml`.

### Added (paper-trading-realism phase-11l — strategy reject-loop)

- **`PaperTraderStrategyStuck` vmalert rule.**
  Fires `warning` when
  `rate(paper_order_rejects_total[15m]) > 0 AND rate(paper_fills_total[15m]) == 0`
  per book for 30m. Catches the failure mode the 2026-05-14 audit
  found — a book whose adapter is rejecting every order attempt while
  no fills land. Complements the existing
  `PaperTraderAdapterEventsDroppingHigh` alert by detecting the same
  class of bug at the strategy-behavior layer rather than at the
  downstream channel-drop noise floor.
- **`paper-trader-risk-gate-lint.yml` workflow.**
  Asserts every `paperTrader.books[].risk.requireSufficientBuyingPower`
  in `k8s/apps/schwab/go-paper-trader/values.yaml` is `true`. Pre-gate
  over-spending was the primary cause of the negative-cash residue
  caught in the 2026-05-14 audit (-$4548.80 on `ddowell-buy-and-hold`,
  -$142.78 on `ddowell-sma-5x20`); CI enforces the invariant on every
  paper-trader PR going forward.

### Added (paper-trading-realism phase-11g — post-11e cluster stabilization)

- **`PaperTraderReconcilerStalled` vmalert rule.**
  Fires `warning` when `increase(paper_reconcile_healthy_sweeps_total[15m]) == 0`
  per book for 5m, gated on `paper_reconcile_last_run_timestamp_seconds > 0`
  so a freshly-deployed book that hasn't reported a sweep yet doesn't
  trip the alert. Sized against the 2026-05-11 latent-failure mode
  where alt-30s / alt-60s / sma-5x20 had the counter flat at zero
  since deploy and the dashboard row was a permanent red zero with
  no alert behind it.
  Lives in `k8s/platform/observability/templates/alert-rules.yaml`
  under the `warning` group, adjacent to `PaperTraderAdapterEventsDroppingHigh`.
- **`PaperTraderMemoryPressure` vmalert rule.**
  Fires `warning` when `container_memory_working_set_bytes` for the
  go-paper-trader container in `schwab-ddowell` exceeds 85% of its
  `kube_pod_container_resource_limits` for 5m. Vector match on
  `(pod, namespace, container)`. Sized against the post-PR-#445
  256 Mi limit and post-phase-11e bounded memory shape — gives
  ~15% headroom before a reconcile-sweep spike OOMKills the pod.
  The 2026-05-11 audit found the pre-phase-11e working-set ran at
  99 MB / 96 Mi (≈103%) for an unknown duration before three
  OOMKills made the failure visible; this alert would have warned
  days earlier.

### Added (paper-trading-realism phase-11f — adapter channel backpressure)

- **`Simulator health` row gains an "Adapter events dropped (rate/5m)"
  panel (id 904) on the paper-trading dashboard.**
  Surfaces `sum by (book_id) (rate(paper_adapter_events_dropped_total[5m]))`
  per book; amber 0.1/s (current steady state during quote bursts),
  red 1.0/s (catastrophic). Description text points operators at the
  policy brief in chalupa-brain. The row is still collapsed by
  default; expanded height bumped 9 → 17 to fit the new panel below
  the existing three. Source: `scripts/dashboards/internal/papertrading/rows/simulator_health.go`.
- **`PaperTraderAdapterEventsDroppingHigh` vmalert rule.**
  Fires `warning` when any book sustains drop rate > 1.0/s for 10m
  on the `SimAdapter.Events()` channel. Description links to the
  policy brief so on-call doesn't need to re-derive the rationale.
  Lives in `k8s/platform/observability/templates/alert-rules.yaml`
  under the `warning` group.

### Added (platform phase-7a — chart-bump verification gate)

- **`verify-chart-bumps.yml` cron workflow.**
  Runs every 30 minutes against `Chalupa-Tech/go-*` repos derived
  from `k8s/apps/**/values.yaml` (`image.repository: chalupa-tech/*`).
  For each release published in the last hour, asserts a matching
  `deploy: <image_name> <tag>` PR exists in this repo (open or
  merged).
  Closes stage-4 of the three "silent drop" gaps the phase-6 brief
  identified — phase-7 (PR #447) shipped the image-existence gate
  and `ServiceUnhealthyPostDeploy` vmalert; this closes the auto-PR
  silence gap.
- **Warning-only on first ship.** `WARN_ONLY=true` env var emits
  `::warning::` annotations + workflow summary without failing the
  workflow. After ~1 month of clean baseline data, flip to `false`
  to convert misses into hard failures.
- **Tag-shape filter.** Only `v<semver>` tags are checked.
  Historical malformed releases on `go-telemetry-mesh`
  (`vUnreleased`, `v`, etc.) are skipped — phase-6's strict
  `^[0-9]+\.[0-9]+\.[0-9]+$` regex prevents recurrence going
  forward.
- **GitHub-release signal vs Gitea-tag signal.** A GitHub release is
  cut BEFORE `build-push`; using `gh release list` as the trigger
  catches strict superset of failures (deploy-job silence AND
  build-push silence), which is desirable since neither was
  otherwise gated. If a tighter "image actually pushed" check is
  needed later, swap to a Tailscale-joined `curl /v2/<repo>/tags/list`
  pattern (mirrors `image-tag-existence-gate.yml`).

### Changed (repo-hygiene phase-6 — auto-release-promotion)

- **`release-reusable.yml` learns tier-2 auto-promote.**
  Two-tier behavior on every workflow run.
  Tier 1 (unchanged): if CHANGELOG's first section is `## [X.Y.Z]`,
  use it as-is.
  Tier 2 (new): if the first section is `## [Unreleased]`, derive the
  next version from conventional-commit subjects in `LAST_TAG..HEAD`
  (`feat:`/`feat(scope):` → minor; `fix:`/`fix(scope):` → patch;
  any type with `!:` or `BREAKING CHANGE:` in body → major; only
  `chore:`/`docs:`/`ci:`/`test:`/`refactor:` → skip release), rewrite
  CHANGELOG.md (`## [Unreleased]` → `## [Unreleased]\n\n## [X.Y.Z] -
  DATE`), commit + push to main with `chore: promote Unreleased to
  vX.Y.Z`, then continue to the existing tag → image → chart-bump
  pipeline. Replaces the manual "hotfix: cut vX.Y.Z" PR pattern that
  produced two reactive trader releases (v0.10.0, v0.11.0) in the
  preceding week.
- **`release-deferred` label escape hatch.** If every commit since
  `LAST_TAG` is on a PR labeled `release-deferred`, the auto-promote
  exits without bumping. Same label honored by the existing
  check-changelog gate; now also honored on the release side.
- **Bot-commit loop guard.** If HEAD's author is
  `github-actions[bot]` AND subject matches `^chore: promote
  Unreleased to v`, the auto-promote exits immediately. Second line
  of defense: chore-only classification ensures the bot's commit
  alone since `LAST_TAG` produces no release.
- **Checkout now uses `GH_PAT`** so the auto-promote bot can push past
  the org "Protect Main" ruleset. Default `GITHUB_TOKEN` cannot
  bypass; existing `Create Tag` and `deploy` jobs already needed
  PAT-equivalent privileges. No change to the input/secret surface
  exposed to callers — auto-promote is internal to the reusable.

### Fixed (hotfix — paper-trader CrashLoopBackOff after phase-11c)

- **`go-paper-trader` chart bumped to `0.3.13`** with `appVersion`
  `"0.11.0"` and `image.tag` `v0.11.0`. Phase-11c (#443) added the
  `ddowell-buy-and-hold` book entry to `values.yaml` but the trader
  binary release that knows the `buy_and_hold` strategy never shipped
  — the trader-side phase-11c PR
  (`Chalupa-Tech/go-schwab-accounts-and-trading#37`) merged without
  a `release-deferred` label and without a version bump (CI gate from
  `Chalupa-Tech/go-schwab-accounts-and-trading#35` should have caught
  it but didn't). Result: cluster ran the v0.10.0 binary against the
  v11c configmap for ~5 hours, crashing on
  `book ddowell-buy-and-hold: quantity must be > 0`. The companion
  trader hotfix at
  `Chalupa-Tech/go-schwab-accounts-and-trading#38` cuts v0.11.0;
  this PR bumps the chart to consume it. Recurrence of the pattern
  PR #424's predecessor (trader v0.10.0 hotfix #33) already fixed.

### Added (paper-trading-realism phase-11c — evaluation cleanup)

- **5th paper-trader book `ddowell-buy-and-hold`** in
  `k8s/apps/schwab/go-paper-trader/values.yaml`. `strategy:
  buy_and_hold`, `startingCash: 10000`, `session: regular`, full
  24-symbol watchlist matching `ddowell-alt-30s` /
  `ddowell-alt-60s` / `ddowell-sma-5x20` so the equity-multiple panel
  comparison is apples-to-apples. No `quantity` / cadence / window
  knobs — sizing is derived from `StartingCash` and the symbol set;
  the trader-side validate skips `quantity > 0` for `buy_and_hold`.
- **Equity-multiple-of-starting-cash panel** (id 607) under the Account
  row. Renders `paper_equity_usd / on(book_id) group_left()
  paper_starting_cash_usd`, palette-classic per-book coloring
  (memory `reference_grafana_multi_series_coloring`). The canonical
  "which strategy wins?" panel — absolute USD curves mislead when
  books start at different wall-clock times. Account row height grows
  from 34 → 42 grid units.

### Changed (paper-trading-realism phase-11c — evaluation cleanup)

- **Summary row's "Equity vs starting cash" stat** (panel 201) divides
  by `paper_starting_cash_usd{book_id}` instead of the hardcoded
  `10000` literal. Books that start with anything other than $10k
  (e.g. `ddowell-limit-example` at $5k) now render correctly instead
  of silently misreporting. Description annotates the migration so
  operators can audit.
- **Default-collapsed rows: `Simulator health` + `Fill realism`.** Both
  rows nest their child panels under a `Collapsed(true)` row builder
  so the operator-debug surface stays one click away during a 30-day
  evaluation window without dominating the landing view. Strategy
  evaluation rows (Summary, Risk, Strategy quality, Strategy
  comparison, Account, Positions & trades, Activity, Orders, Working
  orders, Reconciliation, Execution quality, Hygiene) remain expanded.
- **Variable display labels.** `book_id` → `Book`, `symbol` →
  `Symbol`, `strategy` → `Strategy` via
  `QueryVariableBuilder.Label(...)` in `templating.go`. Cosmetic but
  legible.
- **Tooltip text on 9 evaluation-flagship panels** that previously
  rendered with no `description`: 601 (Equity curve), 603 (Open
  positions), 604 (Cumulative realized P&L), 701 (Live positions),
  702 (Trade log), 805 (By-strategy notional), 901 (Quote age), 902
  (NATS dropped messages), 903 (Fill persist p99 latency).

### Added (paper-trading-realism phase-11a — Reconciliation dashboard row)

- **New `Reconciliation` row on `paper-trading.json`** (row id 920,
  panels 921-923), inserted directly below `Simulator health`. Three
  panels surface the per-book reconciler state shipped in
  `go-schwab-accounts-and-trading` phase-11a:
  - **Panel 921: Seconds since last reconcile sweep** (stat). Renders
    `time() - paper_reconcile_last_run_timestamp_seconds{book_id=~"$book_id"}`.
    Green at < 60s (default cadence), yellow at the next missed tick
    (60–120s), red past 2× cadence — a stalled reconciler goroutine
    surfaces here before the divergence counter goes silent.
  - **Panel 922: Healthy sweeps (last 15m)** (stat). Renders
    `sum by (book_id) (increase(paper_reconcile_healthy_sweeps_total[15m]))`.
    Red at zero (reconciler not running OR every sweep is divergent);
    green at ≥1.
  - **Panel 923: Divergence rate by kind** (timeseries,
    palette-classic, red threshold at 0.001). Renders
    `sum by (book_id, kind) (rate(paper_reconciliation_divergence_total[15m]))`.
    Sim's steady state is a flat zero line; any non-zero rate is a
    write-through ordering bug. Drilldown to the structured log line
    via VictoriaLogs explorer with `_msg:"reconciliation discrepancy"`
    is documented in each panel description.
- **`thresholds.ReconcileLiveness` and
  `thresholds.ReconcileDivergence`** in
  `scripts/dashboards/internal/common/thresholds/thresholds.go` for
  the new panels' threshold tables.

### Added (paper-trading-realism phase-10b — limit_example deploy)

- **4th paper-trader book `ddowell-limit-example`** in
  `k8s/apps/schwab/go-paper-trader/values.yaml`. Single-symbol
  (`AMD`) LIMIT-using book exercising the phase-10
  place / cancel / replace lifecycle. Knobs:
  `offsetBps: 10`, `maxRestDuration: 5m`, `rebalanceBps: 5`,
  `quantity: 5`, `startingCash: 5000`, `session: regular`.
  Exists so the phase-10 "Working orders" dashboard row populates
  with real acknowledged LIMITs during market hours and the
  EOD-cancel + matching-engine paths see live traffic — phase-10
  shipped the surface but no shipping strategy exercised it.
- **`go-paper-trader` chart bumped to `0.3.12`** with image tag
  `v0.10.0`, picking up the trader-side `limit_example` strategy
  package and `cmd/paper-trader` wiring. The book added above
  references `strategy: limit_example`, which only exists at
  `appVersion >= 0.10.0`; the chart bump and book add land in the
  same PR so ArgoCD never reconciles a state where the YAML
  references a strategy the running image cannot construct.

### Added (paper-trading-realism phase-10 — working-orders dashboard row)

- **New `Working orders (phase-10)` row** on `paper-trading.json`,
  inserted directly below the existing `Orders` row (id 850 → 870).
  Three panels:
  - **Panel 871: Open orders by type** (timeseries, stacked,
    palette-classic). Renders
    `sum by (order_type) (paper_orders_by_type{state=~"acknowledged|partial", book_id=~"$book_id"})`
    so a sudden climb in resting LIMITs / STOPs is visible without
    hunting through individual queries. Steady state for the
    market-only alternator + SMA strategies is flat zero;
    limit-using strategies oscillate as orders rest and fill.
  - **Panel 872: Limit-fill price improvement (bps)** (heatmap on
    `paper_limit_fill_improvement_bps_bucket`). v1 sim fills at the
    limit price exactly, so the current steady state is mass at
    the 0-bps bucket; phase-14 (SchwabAdapter) or a future
    improvement model populates the right tail. Sub-zero buckets
    are a regression signal — sim must never fill worse than the
    limit demanded.
  - **Panel 873: Working orders** (Postgres-backed table). Lists
    every `paper_orders` row in `state='acknowledged'` for the
    selected `$book_id`, including `client_order_id`, `symbol`,
    `side`, `order_type`, `time_in_force`, `limit_price`,
    `stop_price`, `stop_triggered`, `quantity`, `filled_quantity`,
    `created_at`, and `NOW() - created_at AS age`. Sorted
    `created_at DESC` so the freshest are at the top; LIMIT 50.
    Drives the operator's "what's outstanding right now?" question
    without leaving the dashboard.
- **Source change** in `scripts/dashboards/internal/papertrading/`:
  new `rows/working_orders.go` registered after `rows.Orders` in
  `build.go`'s `orderedRows`. The row is 9 grid units tall (1 row
  header + 8 panel) and the three panels split the 24-wide grid
  evenly at x=0/8/16. Generated `paper-trading.json` is +166 / -14
  lines; CI's drift gate
  (`.github/workflows/validate-dashboards.yml`) is unchanged.

### Added (paper-trading-realism phase-9b — Risk row utilization + concentration panels)

- **Two new panels on the `paper-trading.json` Risk row**, both
  observability-shaped (not part of the gate-correctness path):
  - **Panel 307: Buying-power utilization per book** (timeseries,
    stacked, palette-classic, `percentunit`). Renders
    `1 - (paper_cash_usd / paper_starting_cash_usd)` per book — the
    fraction of the book's risk envelope currently in positions
    rather than parked cash. Approaching 1.0 = next BUY likely
    rejected with `reason=risk_buying_power`; persistently low =
    strategy under-decided or over-rejected upstream.
  - **Panel 308: Position concentration vs cap (per book, symbol)**
    (timeseries, stacked, palette-classic, `percentunit`). Renders
    `paper_position_qty / paper_risk_max_position_qty_per_symbol`
    per `(book, symbol)`, with the denominator filtered through
    `> 0` so books that didn't opt into the per-symbol cap don't
    render (rather than producing NaN/+Inf — dashboards shouldn't
    divide by zero). Series approaching 1.0 = next BUY of that
    symbol on that book will be rejected with
    `reason=risk_max_position`.
- **`riskHeight` 18 → 26** on `internal/papertrading/rows/risk.go`
  to fit the new sub-row at `yBase + 18`. Both panels are 12 wide ×
  8 high, side-by-side. `paper-trading.json` regenerated
  deterministically via `scripts/dashboards/build.sh`; the
  `validate-dashboards` CI gate (build twice → byte-identical, then
  drift check) passes locally.

### Added (paper-trading-realism phase-8 — Orders dashboard row)

- **New "Orders" row on `paper-trading.json`** rendering the phase-8
  order-lifecycle metrics from the trader. Three panels:
  - **Pending orders** (stat) — count of orders currently in
    `submitted | acknowledged | partial`. v1 sim collapses the full
    sequence inside one PlaceOrder so the value is typically zero;
    phase-10 limit orders will sit in `acknowledged` until the limit
    crosses the market.
  - **Rejection rate by reason** (timeseries) —
    `rate(paper_order_rejects_total[5m])` split by the bounded
    `reject_reason` enum (`stale_quote | market_closed |
    daily_loss_halt | insufficient_long | append_fill | validation`).
    Steady state flat-zero; any bar means orders the strategy fired
    could not land.
  - **State transitions** (timeseries) —
    `rate(paper_order_state_transitions_total[5m])` split by
    `(from_state → to_state)`. Healthy operation shows three
    matching curves (`→submitted`, `submitted→acknowledged`,
    `acknowledged→filled`); divergence between them flags
    validation rejecting work the strategy still thinks is
    succeeding.
- **Source-of-truth row** at
  `scripts/dashboards/internal/papertrading/rows/orders.go`; wired
  into `build.go`'s `orderedRows` between `Activity` and
  `SimulatorHealth`. Regenerated `paper-trading.json` artifact via
  `scripts/dashboards/build.sh`.

### Changed (platform-dashboards phase-4 — port `schwab-rollouts` to grafana-foundation-sdk)

- **Port `k8s/apps/schwab/go-schwab-feed/files/schwab-rollouts.json` to the SDK.** New `cmd/schwab-rollouts/` + `internal/schwabrollouts/` packages following the phase-2 schwab-feed layout (no `rows/` subdir — source has no row separators). Output path is unchanged so the existing chart's ConfigMap mount keeps working.
- **First SDK-builder usage of `state-timeline` and `barchart`.** Both reproduce the source dashboard's value-mapped color behavior. Like phase-2's piechart, every legend block requires explicit `ShowLegend(true)` — the SDK defaults `showLegend` to `false` even when `displayMode` is set, which would silently hide legends.
- **First use of `stat` panel value-mappings** (Rollout Phase, 6 mappings: Completed/Progressing/Paused/Abort/Error/Timeout) via `dashboard.ValueMap` + `MappingTypeValueToText`.
- **`$namespace` promoted from hidden constant to single-value query variable** backed by `label_values(rollout_phase, exported_namespace)`. Single-value (non-multi) keeps the dependent `$service` query (`exported_namespace="$namespace"`) sensible without rewriting it as `=~`. Aligns with the multi-tenant paper-trading direction.
- **4 deferred 7e3 palette-classic fixes shipped.** Panels 3–6 (Pod Up Status, Container Restarts, Canary vs Stable Restarts, Rollout Replicas) all multi-series via `pod` label — without palette-classic, every series collided on the same hash color.
- **Tag taxonomy cleanup.** Tags `[schwab, rollouts, canary]` → `[chalupa, platform, argo-rollouts]`. The pre-port `canary` tag was too narrow (the dashboard covers all rollout phases).
- **CI drift gate extended** to cover `schwab-rollouts.json`. `pull_request.paths`, the determinism loop (which already iterates `cmd/*/`), and the explicit `guarded` array all updated.
- **Three-render md5 stability** verified (`9f5b9ad0fa1d0f408b0431e57ec55877`). Cosmetic JSON diff is +257 lines, dominated by SDK default-emission (panel-option defaults like `repeatDirection: h`, `transparent: false`, expanded option/threshold structures).

### Changed (platform phase-9a — Schwab clients flipped from `openbao-active` to load-balanced `openbao` service)

- **Flip Vault client `addr` for `go-schwab-auth`, `go-schwab-feed`,
  `go-notify`, and the Schwab `base` chart from
  `openbao-active.openbao.svc.cluster.local` to
  `openbao.openbao.svc.cluster.local`.** The session-130 outage
  root-caused to every cluster-internal client pointing at the
  leader-only Service: when 2 of 3 OpenBao pods were sealed and the
  third couldn't claim leadership, `service_registration "kubernetes"`
  pulled `vault-active=true` off all pods, leaving `openbao-active`
  with zero endpoints and every client receiving `connect: connection
  refused`.
- **Why this is strictly safer.** The load-balanced `openbao` Service
  has a readiness-filtered selector (no `openbao-active=true`
  requirement). Standbys forward writes to the active leader (or
  return 307 if forwarding is disabled); the OpenBao Go client
  follows one redirect hop natively. During a routine leader
  election, clients now see ~1–4s of retry instead of the full
  election window of hard failure. Research backing the change at
  `docs/research/2026-05-08-openbao-client-service-choice.md`.
- **What this does NOT solve.** When ≥2 of 3 pods are sealed, the
  load-balanced Service still drops them from endpoints (readiness
  probe `bao status` exits 2 for sealed) — the surviving unsealed
  standby returns structured 503s instead of `connection refused`.
  Phase-8 (auto-unseal) eliminates the seal cascade itself; phase-9
  only narrows the leader-transition failure window. Phase-9b will
  flip ESO + Grafana OIDC + the remaining `observability/templates/*`
  client sites once 9a has baked.
- **Out of scope for this PR.** ESO `SecretStore`, Grafana OIDC
  endpoints, and the `gh-actions-telemetry` / `grafana-sa-mint` /
  `grafana-admin` external-secret + script-cm sites all still point
  at `openbao-active` and ship in phase-9b after 24h of bake time on
  9a.

### Added (platform-dashboards phase-2 — schwab-feed dashboard ported to the SDK)

- **Port `schwab-feed.json` (14 panels) from hand-written JSON to the
  grafana-foundation-sdk Go module.** New
  `scripts/dashboards/cmd/schwab-feed` binary plus
  `internal/schwabfeed/{build.go, templating.go, rows/{feed_health,
  market_data}.go}`. The committed JSON at
  `k8s/apps/schwab/go-schwab-feed/files/schwab-feed.json` is now a
  generated artifact; CI fails any PR that hand-edits it.
- **First SDK-builder usage of `bargauge` and `piechart` panel types.**
  Both reproduce the source dashboard's behaviour without
  escape-hatch overlays — neither resisted the SDK. Documented in
  `docs/dashboards-as-code.md` § Phase-7e split.
- **Generalize `scripts/dashboards/build.sh`** to iterate every binary
  in `cmd/*`, indexed by a `bin:relpath` `RENDERS` array. Onboard a
  new dashboard by adding `cmd/<name>/main.go`, one `RENDERS` entry,
  and one path to `.github/workflows/validate-dashboards.yml`'s
  `pull_request.paths` + drift loop.
- **Extend the CI drift gate** to cover `schwab-feed.json` alongside
  `paper-trading.json`. The determinism + drift checks now loop over
  every `cmd/*/` and an explicit `guarded` array.
- **Tag taxonomy cleanup.** Tags renumbered from `[schwab, feed,
  market]` → `[chalupa, schwab-feed, trading]` per the
  `briefs/dashboard-navigation-plan.md` tag-axis rule. The
  palette-classic fix shipped inline in 7e3 (panels 106 / 107) is
  preserved by the port.

### Changed (platform-dashboards phase-1a — Grafana SQLite persistence)

- **Enable PVC-backed persistence for Grafana** in `k8s/platform/observability/values.yaml`.
  Flip `victoria-metrics-k8s-stack.grafana.persistence.enabled` from `false` → `true`, 10Gi on `longhorn-single` to match the rest of the observability stack (VMSingle 20Gi, VictoriaLogs 10Gi, VictoriaTraces 8Gi, NATS JetStream 1Gi).
  ADR-008 §D6 documents the decision and why we chose PVC over Grafana Operator or external Postgres for a single-replica homelab Grafana.
- **Switch Grafana Deployment strategy from RollingUpdate to Recreate.**
  ReadWriteOnce PVC + `replicas: 1` cannot surge — the new pod would stay Pending on volume attach while the old pod still holds the PVC.
  Brief downtime during upgrade is acceptable for a single-user instance.
- **Why now.**
  Phase-1 (Image Renderer install) rolled the Grafana pod via a Helm template hash change, which wiped the SQLite DB and took the `claude-desktop` service account with it.
  The token in OpenBao then pointed at a SA-id that no longer existed; mcp-grafana's Bearer auth started 401-ing; the OIDC auto-redirect converted the 401 into HTML; mcp-grafana base64-encoded the HTML as a "PNG"; Anthropic's Vision API rejected it with HTTP 400.
  With persistence on, this class of bug goes away — and UI-saved dashboards, folders, alerts, and annotations now survive helm upgrades too.
- **Admin password drift protection unchanged.**
  `admin.existingSecret` plus `GF_SECURITY_ADMIN_*` env vars still reset the SQLite admin hash on every boot — defense in depth in case the PVC is ever recreated.
- **Out of scope for this PR.**
  Re-minting the `claude-desktop` SA into the now-persistent DB and rotating its token in OpenBao + Claude Desktop is phase-1a PR #2.
  Bumping mcp-grafana to a release with the [#745](https://github.com/grafana/mcp-grafana/issues/745) fix (visible error on non-`image/*` `/render` responses) is phase-1b PR #3.

### Added (paper-trading-realism phase-7b)

- **Paper Trading dashboard — research-grade upgrade for
  promotion-decision support.** `go-paper-trader` chart bump to
  `0.3.11`; `paper-trading.json` only (no app/image change). The
  dashboard now opens with a four-panel KPI strip (`Equity vs
  starting cash`, `Today P&L per book`, `Max drawdown (session)`,
  `Win rate per book`) before the existing Risk row, so an operator
  can answer `is this strategy ready to promote from sandbox to
  live?` without scrolling. Two new rows below Risk —
  `Strategy quality` (Sharpe / Sortino 30d-rolling annualized,
  Profit factor, Avg win / Avg loss) and `Strategy comparison`
  (Equity by strategy, Fills/hr by strategy, Slippage tax by
  strategy, Realized-P&L distribution heatmap by strategy) — surface
  every metric the sandbox-live-separation brief commits to as a
  promotion gate. A new `Rolling return %` panel at the bottom of
  the Account row chains 7d / 30d returns geometrically against the
  daily-returns SQL CTE shared with Sharpe/Sortino. The Fill realism
  row gains a fourth panel: heatmap of `paper_slippage_vs_decision_bps`
  (new metric in `go-schwab-accounts-and-trading`), measuring total
  cost of trading from signal-time including latency drift —
  distinct from the existing `Fill-price advantage lost` heatmap
  which compares pricing models. KPI stat tiles use per-tile
  thresholds (pass/fail semantics); multi-book timeseries panels use
  `palette-classic` per the multi-series coloring rule. Daily-returns
  uses query-time SQL against `paper_cash` + `paper_positions` rather
  than a Timescale continuous aggregate (paper_fills is intentionally
  NOT a hypertable; see go-schwab-accounts-and-trading CLAUDE.md
  §Safety-7). The transformation is checked in as
  `scripts/phase-7b-dashboard-upgrade.py` for traceability — the
  y-reflow logic is the kind of thing future phases would otherwise
  re-derive painfully.

### Changed (paper-trading-realism phase-7a)

- **Paper Trading dashboard — audit remediation (truthful banner,
  evergreen row names, panel descriptions, risk-scaled equity
  thresholds, continuous drawdown).** `go-paper-trader` chart
  `0.3.9 → 0.3.10`; appVersion / image unchanged
  (`paper-trading.json` only). Surfaced by an operator audit of the
  live dashboard during 2026-04-23 market open (session 116).
  - Banner replaced. Old text claimed "mid-quote ± 5bps slippage,"
    which has been wrong since phase-4 swapped to ask-on-BUY /
    bid-on-SELL with a 100ms constant submit-to-fill latency.
    New text describes the actual fill model and notes
    `ExtraSlippageBps = 0` in production.
  - Row titles dropped phase suffixes: `Risk (phase-6) — daily
    max-loss guard` → `Risk`; `Realism metrics (phase-2)` →
    `Execution quality`; `Realism metrics (phase-4)` → `Fill
    realism`; `Hygiene (phase-3)` → `Hygiene`. Internal
    construction-history notes don't belong on an operator surface.
    Panel-level `description:` strings retain `phase-N` for code
    traceability.
  - Activity row stat panels (Total fills / Buys / Sells / Notional
    traded) gained `description:` hover-text matching the
    phase-2/4/6 panels' style; previously only the realism-metrics
    panels had hover docs.
  - `Current equity by book` thresholds re-scaled. Was: red below
    $10,000, green at-or-above. New: `red <$9,000` / `orange
    $9,000–$9,500` / `transparent $9,500–$10,500` / `green
    ≥$10,500`. The neutral-band uses `transparent` so the panel
    falls back to the default Grafana panel background (no one-off
    hex). Color scale matches the per-book daily-loss-guard floor
    of $500 (5% of the $10K starting cash); a 4% slippage-tax
    bleed is no longer painted as emergency.
  - `Drawdown % by book` switched datasource from Postgres
    (`paper_cash` JOIN `paper_positions`) to VictoriaMetrics
    (`paper_equity_usd`). The old SQL went sparse because the
    snapshot tables only emit on change; the new MetricsQL query
    `100 * (paper_equity_usd - running_max(paper_equity_usd)) /
    running_max(paper_equity_usd)` is continuous because
    `paper_equity_usd` is scraped every step. Verified live.

### Added (paper-trading-realism phase-5)

- **`ddowell-sma-5x20` paper book deployed — first non-alternator
  strategy in production.** `go-paper-trader` chart bumped to
  `0.3.8`; `values.yaml` `paperTrader.books` gains a third entry
  using `pkg/strategy/sma` (already shipped + unit-tested in
  paper-trading phase-3, never deployed). Long-only,
  single-position-per-symbol, edge-triggered on sign change of
  (fast - slow); 5m / 20m windows over the full 24-symbol
  `ddowell-individual` catalog with `quantity: 1`, `startingCash:
  10000`, `session: regular`, identical `fillModel` to the
  alternator books (`extraSlippageBps: 0`, `latencyMs: 100`). Same
  appVersion (`v0.8.0`) — pure config change; ConfigMap checksum
  annotation drives the rollout. Makes the Grafana `$strategy`
  dropdown show `alternator + sma` and unlocks cross-strategy
  comparison on the shared panels. Symbol-coverage lint iterates
  books generically; no workflow changes needed.

### Changed (ai-reviews phase-56c)

- **Gemini PR-review context priming: pre-inject + tool prune +
  positive framing.** Eliminates the redundant
  `mcp_github_pull_request_read` calls phase-55 telemetry flagged
  (~28K input tokens/review at the 4× cached-rate multiplier,
  ~$50/yr at current volume).
  - `compose_context` job gains a new `Fetch PR metadata for
    pre-inject` step that runs `gh pr view --json title,body,author,
    state,labels,baseRefName,headRefName,createdAt,files` and formats
    the result to `/tmp/pr_metadata.md` (body truncated at 10KB).
    The compose step emits that block before the diff block so the
    review model sees metadata → diff → rubric before reasoning.
  - `.github/commands/gemini-review.toml` Input Data section rewrites
    the three `pull_request_read.*` bullet points as "use the
    Additional Context block for all PR data; it is complete and
    canonical — do not attempt to re-fetch." Positive-framing
    language per Google's Gemini 3 prompting guide (blanket negatives
    are documented to drop or over-index).
  - `includeTools` drops `pull_request_read`, keeping only
    `add_comment_to_pending_review` and `pull_request_review_write`
    (the posting surface).
  - Rationale, citations, and supersede criteria:
    `docs/research/2026-04-22-pr-review-context-priming.md` in
    chalupa-brain. Phase-56a reverted the tool-prune-alone attempt
    after shell-fallback flailing (`gh pr view`, `curl api.github.com`,
    `cat $GITHUB_EVENT_PATH`); phase-56c coordinates the three changes
    so the model has no informational reason to probe for PR data.

### Changed

- **paper-trading market-hours gate + spread histogram —
  paper-trading-realism phase-2.** Paired with
  `go-schwab-accounts-and-trading` v0.6.0 (adds configurable session
  window + `paper_market_closed_rejects_total` +
  `paper_fill_spread_bps` histogram). `go-paper-trader` chart
  bumped to 0.3.5 + appVersion 0.6.0 + image tag v0.6.0. Values
  changes: every book in `paperTrader.books[]` gains
  `session: regular` (09:30-16:00 ET M-F ex US holidays). Rationale:
  in the 17.5h post-close window on 2026-04-20 the 30s-cadence
  alternator fired 384 off-hours fills, biasing the 30s-vs-60s
  cadence comparison against its 60s sibling.
  - ConfigMap template (`templates/configmap.yaml`) renders
    `session: "<value>"` when set; omits the line otherwise
    (binary falls back to `regular` inside `sim.ParseSession`).
  - Dashboard adds a new "Realism metrics (phase-2)" row with
    three panels in `files/paper-trading.json`:
    - Panel 21 — `rate(paper_market_closed_rejects_total[5m])` by
      book/strategy; non-zero during market hours flags a stale
      holiday calendar or a clock-skew pod.
    - Panel 22 — heatmap of `paper_fill_spread_bps_bucket` rate
      across all symbols, log Y-axis for resolution at both tight
      (1bps) and wide (1000bps) ends.
    - Panel 23 — P50/P95/P99 by book from the same histogram over
      a 15m window; drives phase-4's mid-vs-ask/bid fill-model
      decision.

- **paper-trading dashboard truth-up — paper-trading-realism
  phase-1.** Paired with `go-schwab-accounts-and-trading` v0.5.0
  (adds `book_id` label to every per-book `paper_*` Prom metric).
  `go-paper-trader` chart bumped to 0.3.4 + appVersion 0.5.0 +
  image tag v0.5.0. Dashboard edits in `k8s/apps/schwab/go-paper-
  trader/files/paper-trading.json`:
  - Panel 4 (`Current equity`) and panel 5 (`Open positions`)
    renamed to `by book`, re-scoped to
    `paper_equity_usd{book_id=~"$book_id"}` and
    `paper_open_positions{book_id=~"$book_id"}` with
    `legendFormat: "{{book_id}}"`. Both pods previously aggregated
    silently — the stat disagreed with the per-book SQL panels.
  - Panel 8 (`Live positions`) SQL gains `AND quantity != 0` so
    closed positions no longer linger in the table.
  - Panel 15 (`By-strategy notional`) SQL gains
    `AND book_id IN ($book_id)` so the `$book_id` dropdown
    actually scopes the bar chart.
  - `$book_id` template variable query constrained to the last
    7 days (`WHERE time > NOW() - INTERVAL '7 days'`) so orphan
    `book_id`s from long-retired deployments stop appearing in
    the dropdown.

- **Gemini review cost gates — phase-56 Tier 1** (new `filter_review`
  job in `gemini-dispatch.yml`). Auto-triggered PR reviews
  (`opened` / `synchronize`) now skip when the PR is draft, under
  20 lines, or touches only exempt paths (CHANGELOG, docs, lock
  files, generated code). New `skip-review` and `force-review`
  labels let operators override; `@gemini-cli /review` comments
  bypass all gates. Expected volume reduction ~30%, moving projected
  monthly spend from ~$35 toward ~$24. Labels and gate behavior
  documented in new `CONTRIBUTING.md`.
  - `pull_request_read` remains in the GitHub MCP server allowlist.
    Phase-56 initially pruned it to eliminate phase-55's observed
    redundant fetches (~28K redundant fresh-input tokens, ~$0.006
    wasted/review). Live validation on this PR showed Gemini
    falling back to `gh pr view` (fails — no shell auth) and
    `cat $GITHUB_EVENT_PATH` (hung 5min on empty-var expansion) or
    running up to 40 turns of shell/curl/git probing — net more
    expensive than the redundant MCP call. Eliminating the
    redundancy properly requires a coordinated prompt rewrite
    (`.github/commands/gemini-review.toml` directs Gemini to call
    `pull_request_read.{get,get_files,get_diff}` — the directive
    has to move with the tool); tracked as phase-56c.
- **Gen-AI metrics use delta temporality — queries switch from
  `rate()` to `sum_over_time()`** (phase-55, Gemini PR #403 review
  catch). The stateless GitHub Actions ingester emits per-run
  totals, not cumulative counters. `rate()`/`increase()` interpret
  each smaller sample as a counter reset and undercount by ~50%.
  Dashboard and recording rules now use `sum_over_time()` for
  window-aggregate math, and per-run cost uses the raw sample
  (one dot per review).
- **Cost-per-review panel restored with delta-temp math + $1 cap**
  (phase-55). Replaced the intermediate "Tokens per API call" pivot
  with a bounded per-run cost scatter: `min: 0`, `max: 1.00`,
  thresholds `$0.25` (yellow) / `$0.50` (red). Worst-case pricing
  (`gemini-2.5-pro-long` on a pathological review) tops out
  ~$3.50; any single review at $0.50 is already "investigate."
  Pre-fix the panel auto-scaled to $100 — two orders of magnitude
  past reality.
- **Gen-AI metrics reshape to OTel SemConv Histogram** (phase-55).
  Pre-phase-55 emitted `gen_ai_client_token_usage_total` as a counter
  with absolute-per-run values and a unique `github_run_id` label on
  every sample. This broke `rate()` (one sample per series), broke
  `increase(...[30d])` in the `:monthly` / `:per_run` recording rules
  (returning 0 for every run — verified 10/10 over 30d pre-fix), and
  grew series cardinality unbounded. Phase-55 emits
  `gen_ai_client_token_usage_{bucket,sum,count}` as a **Histogram**
  with OTel-mandated token-count boundaries, and drops `github_run_id`
  from both token and duration metrics. Per-run drill-down is deferred
  to phase-44's VictoriaLogs event fan-out.
  - `scripts/ingest-gemini-telemetry.py build_samples()` — emits
    histogram observations (one per api_response event × token_type)
    instead of per-run absolute-total counter samples. Docstring
    notes delta temporality explicitly.
  - `k8s/platform/observability/templates/gen-ai-pricing-rules.yaml`
    — `:monthly` aggregates with `sum_over_time(_sum[30d])` (see
    first bullet for temporality rationale); `:per_run` retired (no
    successor in this phase); `:age_days` retired (never produced a
    sample, same-group cross-rule dependency bug).
  - `k8s/platform/observability/templates/gen-ai-alert-rules.yaml` —
    `GeminiPricingTableStale` now computes age inline
    (`(time() - gen_ai_pricing_table_as_of_timestamp) / 86400`)
    instead of consuming the retired `:age_days` recording rule.
  - `k8s/platform/observability/files/gemini-review-spend.json` —
    panel 2 (Tokens) uses `sum_over_time(_sum[$__rate_interval])`;
    panel 3 (Latency p50/p95) uses
    `histogram_quantile(sum by(le)(sum_over_time(_bucket[...])))`;
    panel 4 (Cost per review) stays as USD, one dot per run with
    `min: 0 / max: 1.00` and yellow/red thresholds at $0.25/$0.50;
    panel 5 inlines the pricing-table age expression. Template
    variables switch from `label_values(..._total, ...)` to
    `label_values(..._sum, ...)`.
- **Review workflow ceilings aligned** (phase-55). In
  `.github/workflows/gemini-review.yml`: `timeout_minutes: 4 → 8`
  (covers observed 6min P95 wallclock with ~2min headroom);
  `maxSessionTurns: 75` kept (observed max 69 turns over 30d, ~6
  turns of headroom). Pairing rationale: at observed ~5s/turn, 75
  turns × 5s = 375s, under the new 480s timeout. Accepts Gemini's
  PR #402 🟡 inline suggestion.

### Added

- **Artifact-based ingest of Gemini review telemetry to VictoriaMetrics**
  (phase-51c). Replaces the Alloy OTLP sidecar path (never actually
  delivered metrics — see phase-51 retro) with a post-review parse of
  `.gemini/telemetry.log` and POST to VM `/api/v1/import/prometheus`.
  Emits `gen_ai_client_token_usage_total` (counter, per token type) and
  `gen_ai_client_operation_duration_seconds_{bucket,sum,count}`
  (histogram) with the labels the phase-39c recording rules expect
  (`gen_ai_system`, `gen_ai_request_model`, `gen_ai_token_type`,
  `github_repository`, `github_run_id`). Runs with `if: always()` so
  `FatalTurnLimitedError` runs still emit tokens (cost observability
  does not depend on review success). Alloy sidecar retirement is a
  follow-up PR (phase-51c AI3).
  - `scripts/ingest-gemini-telemetry.py` — parser + pusher.
  - `.github/workflows/gemini-cli-reusable.yml` — new
    `Ingest telemetry to VictoriaMetrics` step before the artifact
    upload, gated on `SIDECAR_STARTED` (piggybacks on the sidecar's
    Tailscale join).
  - `k8s/platform/observability/templates/vm-write-ingress.yaml` —
    second Traefik route adds `POST /api/v1/import/prometheus` under
    the existing `gh-actions-telemetry-auth` middleware.

### Fixed

- **Gemini reviews all failing with `Invalid telemetry target: otlp`** (phase-51 PR 1).
  `gemini-cli-reusable.yml` was rewriting `settings.telemetry.target` to
  `"otlp"` when the Alloy sidecar came up, but Gemini CLI v0.38.2's
  `TelemetryTarget` enum is `{local, gcp, genkit}` — `otlp` was never
  valid, and upstream PR #22282 (shipped in v0.38.x) tightened
  validation so `settings.json` with `target: "otlp"` now fails loudly
  at load. OTLP export is layered on top of `target=local` via
  `useCollector: true` + `otlpEndpoint`, not a separate target.
  PR 1 normalizes to `target=local` + strips OTLP fields universally,
  so reviews run green again against the `.gemini/telemetry.log`
  outfile (file-based telemetry). Restoring live OTLP export to the
  Alloy sidecar is deferred to phase-51b / PR 2. Requires
  `vars.GEMINI_CLI_VERSION=0.38.2` pinned at the org level to prevent
  implicit `'latest'` drift. (`.github/workflows/gemini-cli-reusable.yml`)

### Added

- **Gemini review telemetry emit + dashboard + alerts** (phase-39c). Gemini
  CLI emits OTLP metrics over a backgrounded Grafana Alloy sidecar
  (`grafana/alloy:v1.15.1`) launched in `gemini-review.yml`; Alloy fans
  out to VictoriaMetrics `remote_write` at `vm-write.chalupatech.com`
  via the BasicAuth ingress from phase-39b. Log fan-out (finding
  classification events) and extraction into a reusable composite
  action are deferred to phase-44.
  - `.github/alloy/gemini-review.alloy` — Alloy River config
    (OTLP receiver → resource-detect → batch → prometheus.remote_write).
  - `k8s/platform/observability/templates/gen-ai-pricing-rules.yaml` —
    VMRule with per-model pricing rates and monthly/per-run cost
    recording rules (`gen_ai_review_cost_usd:monthly`,
    `gen_ai_review_cost_usd:per_run`), plus a
    `gen_ai_pricing_table_age_days` staleness metric.
  - `k8s/platform/observability/templates/gen-ai-alert-rules.yaml` —
    four VMRules: `GeminiSpendSoftCap80` (info, >$16/mo),
    `GeminiSpendSoftCap100` (warning, >$20/mo, `auto_comment_pr`
    label), `GeminiSpendHardCap` (critical, >$50/mo, `page` label),
    `GeminiPricingTableStale` (warning, >180d).
  - `k8s/platform/observability/templates/gemini-review-spend-dashboard.yaml`
    + `files/gemini-review-spend.json` — Grafana dashboard (monthly
    spend gauge, token-type stacked timeseries, latency p50/p95,
    cost per review, pricing-table age).
  - `docs/runbooks/gemini-review-spend-cap.md` — operator runbook
    including the manual `gh api` hard-cap halt procedure pending
    the alertmanager→GitHub Actions bridge in phase-44.

### Changed

- **Gemini Dispatch gate on `GEMINI_DISPATCH_ENABLED` org var**
  (phase-39c). `gemini-dispatch.yml` now refuses to spawn
  review/triage/invoke jobs when the org var is set to `false`.
  Undefined or any other value keeps dispatch enabled (backward
  compatible). Intended to be flipped by `GeminiSpendHardCap` once
  the alertmanager webhook bridge lands.
- `go-paper-trader` chart `0.3.0` → `0.3.1`: `paper-trading.json` multi-series colouring fix. The
  drawdown % panel and the cumulative realized P&L panel both still carried single-series
  `color.mode: thresholds`, which paints every series by value instead of by identity — with
  three books (`ddowell-alt-30s`, `ddowell-alt-60s`, `ddowell-alt-v03`) clustered near 0 %
  drawdown all three rendered in the same green shade and were visually indistinguishable.
  Switched both panels to `color.mode: palette-classic` (the default Grafana classic palette) so
  each book gets its own colour — matches the equity-curve panel's behaviour. Dropped the
  threshold colour stops that were no longer doing anything useful on a multi-series chart.
  (paper-trading phase-5a follow-up)
- `go-paper-trader` chart `0.2.0` → `0.3.0`: `paper-trading.json` dashboard split by `book_id`. New
  `$book_id` multi-select template variable (populated from `SELECT DISTINCT book_id FROM paper_fills`).
  Equity curve + drawdown % panels now render one series per selected book (GROUP BY / PARTITION BY
  `book_id`). New `Cumulative realized P&L by book` timeseries panel (id 20) placed directly under the
  equity curve for side-by-side research-question comparison (alternator-30s vs alternator-60s). Live
  positions table + trade-log table gain a `book_id` column and `WHERE book_id IN ($book_id)` filter;
  activity stats (total fills / buys / sells / notional) add the same filter. Pod-wide Prometheus
  stats (current equity, open positions, simulator-health row) are left unfiltered — their backing
  metrics do not carry a `book_id` label today; per-book equity is visible on the curve. PAPER TRADING
  banner retained (safety guarantee #6); `paper-dashboard-banner-lint.yml` passes. Image/appVersion
  unchanged. (paper-trading phase-5a)
- `go-paper-trader` deploy: image tag `v0.3.0` → `v0.4.0` (paper-trading phase-5 multi-book). Chart bumped
  to `0.2.0`. `values.yaml` replaces scalar `paperTrader.strategy`/`.symbol`/`.quantity`/`.startingCash`/
  `.alternatorCadence` with a `paperTrader.books:` list. New `templates/configmap.yaml` renders
  `books.yaml` from the list; mounted at `/etc/paper-trader/books.yaml`. Deployment passes
  `--config=/etc/paper-trader/books.yaml`; the scalar flags are gone. Default config runs two alternator
  books (`ddowell-alt-30s`, `ddowell-alt-60s`) on the 23-symbol watchlist (24 minus AAPL, which is not
  in the feed's watchlist), each starting with $10k cash. Pod resource bumps 32Mi→48Mi requests,
  64Mi→96Mi limits, 10m→20m CPU requests (two adapters + per-book NATS connections). The v0.4.0 image
  ships a schema migration that ALTERs `paper_fills` / `paper_positions` / `paper_cash` to add
  `book_id TEXT NOT NULL`, backfilling pre-phase-5 rows with the sentinel `ddowell-alt-v03`, then
  dropping the DEFAULT so future INSERTs must specify book_id. `UNIQUE(order_id)` replaced with
  `UNIQUE(book_id, order_id)` on `paper_fills`. Migration runs on pod start via
  `store.EnsureSchema` — same path phase-3a and phase-4b used. (paper-trading phase-5)
- `go-paper-trader` deploy: image tag `v0.2.0` → `v0.3.0` (bundles phase-4 hotfix + phase-4a + phase-4b). The
  one-shot `PAPER_TRADER_ALLOW_REALIZED_PL_BACKFILL=1` env was used to roll pre-phase-4a NULL `realized_pl`
  SELL rows through `BackfillMissingRealizedPL` on the cluster `market` DB, then removed once `null_sell == 0`
  was verified on the cluster. Backfill outcome: `scanned=49 updated=24 null_before=24 null_after=0`.
  (paper-trading phase-4c)

### Added

- `base-images/chalupa-base-go`: Tier 1 shared base image built `FROM scratch` with CA certificates
  and nonroot user (UID 65532). Replaces the repeated `FROM scratch` + CA cert copy pattern across
  all Go services.
- `base-images/chalupa-base-job`: Tier 2 shared base image extending `chalupa-base-go` with static
  `bao` (OpenBao CLI v2.2.0), `nats` (natscli v0.2.3), and `jq` (official static v1.7.1) binaries
  for job/CronJob workloads.
- `.github/workflows/build-base-images.yml`: CI pipeline that builds and pushes both base images to
  the Gitea registry. Triggers on `base-images/**` path changes to main, weekly schedule (Monday
  4am UTC for security updates), manual dispatch, and semver git tags (`v*`). `chalupa-base-job`
  build depends on `chalupa-base-go` completing first.
- `renovate.json`: Added `dockerfile` manager and `hostRules` for `gitea.tailbecff0.ts.net`.
  Patch/minor base image bumps auto-merge; major bumps require dashboard approval.
- Extended `build-push-reusable.yml` with optional `context` input (default `.`) so callers can
  specify a subdirectory build context without duplicating buildx/login logic.

### Changed

- `go-paper-trader` dashboard (`paper-trading.json`): `Total fills`, `Buys`, `Sells` stat panels
  now query Timescale `paper_fills` instead of Prometheus `paper_fills_total`. Matches the data
  source of the adjacent `Notional traded` panel, so activity-row counters no longer reset on
  pod restart while notional continues showing lifetime totals.
- `timescaledb` chart: `papertrader` role is now declaratively provisioned via CNPG
  `managed.roles` + `timescaledb-init-roles` bootstrap SQL + new `timescaledb-papertrader-secret`
  ExternalSecret. Grants `CREATE, USAGE ON SCHEMA public` (no blanket `pg_read_all_data` —
  least-privilege; papertrader owns the execution-state tables it creates via `EnsureSchema`).
  Fresh-cluster bootstrap no longer requires the manual `psql -c "CREATE ROLE papertrader"` +
  `GRANT` operator steps that phase-4 deferred; the only remaining prereq is seeding the
  `secret/schwab-ddowell/timescaledb/papertrader` vault subpath with `APP_PASSWORD` before
  ArgoCD sync (same shape as the existing `app_password` / `grafana_password` prereqs).
