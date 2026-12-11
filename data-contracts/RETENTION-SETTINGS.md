# Retention settings (retired)

Retired on 2026-12-11 (market-data phase 24, session 405); `REPORT.md` replaces it.

This was a hand-read list of where each store's retention is set, first read on 2026-12-05.
Kept by hand beside the generated register, it drifted with each deploy: a sweep on 2026-12-11 found 19 problems in 43 rows and claims (NATS cap and volume sizes, stream and table rows missing, stale line references).

Where to look instead:
- each dataset's `policy` property in its contract under `data-contracts/` gives the declared retention and compression with the file that sets it, and the live value;
- `REPORT.md`, generated from the contracts and the last collection, shows the same per dataset beside what the cluster holds, and lists "Declared policy not live" and "Claims the cluster contradicts";
- backups (CNPG, etcd snapshots, OpenBao snapshots, the B2 off-site copy) and the observability stores have their own contracts under `backups/`, `observability/` and `platform/`.

The last hand-written version is in git history: `git log -- data-contracts/RETENTION-SETTINGS.md`.
