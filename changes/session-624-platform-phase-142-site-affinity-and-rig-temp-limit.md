### Changed (platform phase 142)

- `go-schwab-auth`, `go-notify` and `go-paper-trader` run only at site-dpi, beside NATS and TimescaleDB: every pod and CronJob of the three charts has a required node affinity to `topology.kubernetes.io/zone: site-dpi`, set by the chart's `affinity` value.
- `rig_reader` has `temp_file_limit = '2GB'` (migration 050): a query process that would spill more than that is cancelled. The cap is per process; with the role's 4 connections and the default parallel workers, its queries' spill files hold at most 24 GB. Temporary tables are not counted.
