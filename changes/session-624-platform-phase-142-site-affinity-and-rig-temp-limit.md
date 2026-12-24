### Changed (platform phase 142)

- `go-schwab-auth`, `go-notify` and `go-paper-trader` run only at site-dpi, beside NATS and TimescaleDB: every pod and CronJob of the three charts has a required node affinity to `topology.kubernetes.io/zone: site-dpi`, set by the chart's `affinity` value.
- `rig_reader` has `temp_file_limit = '8GB'` (migration 050): a process of its queries that would hold more temp space than that is cancelled. The cap is per process, so parallel workers and concurrent connections together can still use more.
