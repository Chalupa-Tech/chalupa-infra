# Retention settings

Where each store's retention is set, read on 2026-12-05.
Paths without a repo name are in chalupa-infra.
"Live" was read from the running cluster with read-only calls; "not read live" means the setting could not be checked from here.

## Metrics, logs and traces

| Store | Retention | Where set | Live |
|---|---|---|---|
| VictoriaMetrics (vmsingle-vmstack) | 14d, no size cap | k8s/platform/observability/values.yaml:12 | 14d, from /flags |
| VictoriaLogs | 14d, no size cap | k8s/platform/victoria-logs/values.yaml:19 | 14d, from /flags |
| VictoriaTraces | 3d and 5GiB, whichever binds first | k8s/platform/victoria-traces/values.yaml:11-12 | 3d and 5GiB, read by the register from its /metrics flag lines |
| Grafana database (SQLite) | not set | no setting in k8s/platform/observability/values.yaml | not applicable |

## NATS JetStream

Each stream is created or updated by the services from one shared definition, so the last service to start applies it.
The server cap is `maxSize: 1Gi` per node (k8s/platform/nats/values.yaml:20) on a 1Gi PVC (values.yaml:14), three replicas.

| Stream | Retention | Where set | Live |
|---|---|---|---|
| SCHWAB_TOKENS | work queue, MaxAge 6h, no byte cap | go-platform streams/streams.go:21 and :32-39; applied by go-schwab-auth (internal/events/publisher.go:58) and go-notify (internal/nats/subscriber.go:76) | workqueue, 6h, empty |
| SCHWAB_MARKET | limits, MaxAge 48h and MaxBytes 512 MiB | go-platform streams/streams.go:46-47 and :66-74; applied by go-schwab-feed (internal/feed/publisher.go:47) | 48h and 512 MiB, 294 MB held |
| EVENTS | limits, MaxAge 7d and MaxBytes 128 MiB, duplicates window 2m | go-platform streams/streams.go:92-94 and :102-112; applied by go-event-feed (internal/publisher/publisher.go:129) | 7d and 128 MiB; the register measures the stream at the byte cap, so the byte cap binds before the age cap |

## TimescaleDB (database market)

No table has a live retention job (read 2026-12-11, session 405).
The Live column below was re-read on 2026-12-11 from the collection's jobs (`measured.json`, `jobs`), compression included.
Migration 017_keep_market_history.sql removed the jobs on transactions (2 years), movers (90 days) and orders (1 year) on 2026-12-11, and the bootstrap SQL no longer declares retention on quotes, orders, transactions or movers (market-data phase 24).

| Table | Declared retention | Where declared | Live |
|---|---|---|---|
| quotes | none since 2026-12-11 (was 30 days, never live) | configmap-init-sql.yaml declares none; migrations/017_keep_market_history.sql removes any | none |
| quotes compression | 7 days | configmap-init-sql.yaml:89 and migrations/007_compress_quotes.sql:28 | 7 days |
| candles | none, kept forever; compression 30 days | comment "No retention on candles" in configmap-init-sql.yaml; compression migrations/012_compress_candles.sql | none; compression 30 days (job 1032) |
| candles_from_quotes, candles_1h, candles_1d (continuous aggregates) | none | configmap-init-sql.yaml:105-176, refresh policies only | none |
| orders | none since 2026-12-11 (was 1 year) | migrations/017_keep_market_history.sql | none |
| transactions | none since 2026-12-11 (was 2 years) | migrations/017_keep_market_history.sql | none |
| movers | none since 2026-12-11 (was 90 days) | migrations/017_keep_market_history.sql | none |
| option_snapshots | none, compression 7 days | migrations/004_option_snapshots.sql:4 and :31 | none; compression 7 days (job 1026) |
| events | none, compression 7 days | migrations/005_events.sql:4 and :28 | none; compression 7 days (job 1027) |
| position_snapshots | none, compression 7 days | migrations/009_live_account_history.sql:2 and :102 | none; compression 7 days (job 1030) |
| account_snapshots, order_status_history, account_message_rejects | none (plain tables) | migrations/009_live_account_history.sql | none |
| paper_equity | none, compression 7 days | migrations/008_compress_paper_equity.sql:24 | none; compression 7 days (job 1029) |
| paper_positions, paper_cash | 90 days only after `backfill-equity --attach-retention` | go-schwab-accounts-and-trading internal/store/equity.go:123 and :135 (read at origin/main of 2026-11-17) | none; compression 7 days (jobs 1024 and 1025) |
| price_daily | none, compression 180 days | migrations/015_price_history.sql | none; compression 180 days (job 1033) |
| finra_short_interest, listing_snapshots, listing_snapshot_runs, price_fetches, corporate_actions | none (plain tables) | migrations/013_finra_short_interest.sql, 014_listing_snapshots.sql, 015_price_history.sql | none |

## Backups

| Store | Retention | Where set | Live |
|---|---|---|---|
| CNPG backups (bucket cnpg-backups) | 14d, base backups and WAL | k8s/apps/schwab/timescaledb/values.yaml:58 and templates/cluster.yaml:90 | 14d, from the Cluster spec |
| MinIO bucket cnpg-backups | no lifecycle rule, CNPG prunes it | not in ansible/roles/minio_server/defaults/main.yml:20-26 | not read live |
| etcd snapshots, local | 14 per node, every 12h, so 7 days | ansible/roles/k3s_hardening/defaults/main.yml:11-12 and templates/etcd-snapshots.yaml.j2:3-4 | not counted per node: the register counts ready local snapshots in total only |
| etcd snapshots, S3 (bucket etcd-snapshots) | 48 across all servers, about 8 days | ansible/roles/k3s_hardening/defaults/main.yml:13 and templates/etcd-snapshots.yaml.j2:5 | 48 (16 per node) |
| MinIO bucket etcd-snapshots | no lifecycle rule (k3s prunes) | ansible/roles/minio_server/defaults/main.yml:21-23 | not read live |
| OpenBao snapshots | 14d, MinIO lifecycle rule | ansible/roles/minio_server/defaults/main.yml:25-26; comment at k8s/platform/openbao/values.yaml:66 | not read live |
| B2 off-site (bucket in k8s/platform/openbao/values.yaml:94) | Object Lock governance 30d, hide at 30d, delete 7 days after hiding | comment at k8s/platform/openbao/values.yaml:90-93; the rules are set on the B2 bucket by the operator, not in git | not read live, B2 not contacted |

## Volumes

| Volume | Class and replicas | Where set | Backup |
|---|---|---|---|
| vmsingle-vmstack 20Gi | longhorn-single, 1 replica by class default, Retain (live Longhorn volume: 2 replicas) | k8s/platform/observability/values.yaml:38 | none |
| observability-grafana 10Gi | longhorn-single, 1 replica by class default, Retain (live Longhorn volume: 2 replicas) | k8s/platform/observability/values.yaml:71 | none |
| victoria-logs server 10Gi | longhorn, 2 replicas, Delete | k8s/platform/victoria-logs/values.yaml:12 and :17 | none |
| victoria-traces server 8Gi | longhorn, 2 replicas, Delete | k8s/platform/victoria-traces/values.yaml:16 and :21 | none |
| nats-js-nats-0, -1, -2 1Gi | longhorn, 2 replicas, Delete | k8s/platform/nats/values.yaml:14 and :19 | none, streams are replicated 3 ways |
| timescaledb-1 50Gi | longhorn-database, 1 replica, Retain (live Longhorn volume: 1 replica) | k8s/apps/schwab/timescaledb/values.yaml:17 | CNPG backups, daily, 14 days |
| data-openbao-0, -1, -2 1Gi | local-path | k8s/platform/openbao/values.yaml:51-53 | Raft snapshots |

Longhorn has no recurring job and no backup target value set (`kubectl -n longhorn-system get recurringjobs.longhorn.io` returns none; `settings backup-target` is empty).
Class replica counts are from `kubectl get sc`; the chart sets the default at k8s/platform/longhorn/values.yaml:12 and the single-replica classes in templates/storageclass-single.yaml and templates/storageclass-database.yaml.
