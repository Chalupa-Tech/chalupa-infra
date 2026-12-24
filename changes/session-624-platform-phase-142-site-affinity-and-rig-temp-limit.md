### Changed (platform phase 142)

- `go-schwab-auth`, `go-notify` and `go-paper-trader` run only at site-dpi, beside NATS and TimescaleDB: every pod and CronJob of the three charts has a required node affinity to `topology.kubernetes.io/zone: site-dpi`, set by the chart's `affinity` value.
- `rig_reader` has `temp_file_limit = '2GB'` (migration 050): a query process that would spill more than that is cancelled. The cap stops a runaway query; it is per process, not a total for the role, and temporary tables are not counted.
- `go-schwab-feed`, `go-market-store` and `go-event-feed` run only at site-dpi too, with every CronJob and Job their charts render.
  The feed's live poller takes `liveAffinity` when set, so it can move apart from the CronJobs, which stay beside the database.
  `headline-tagger`'s preference for site-dpi is now that requirement.
- ArgoCD runs only at site-dpi (`global.nodeSelector` in the `argocd_setup` role's Helm values), and the role installs the chart at version 10.20.13 instead of the newest.
- A failed `longhorn-mkfs-guard` run is removed after a day, so its `CronJobFailed` clears by itself.
- `LonghornRoomLow` and `SharadarUpdateMissing` are sent again once a day, not every 4 hours.
