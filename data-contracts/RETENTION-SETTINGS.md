# Retention settings (retired)

Retired on 2026-12-11 (market-data phase 24, session 405); `REPORT.md` replaces it.

This was a hand-read list of where each store's retention is set, first read on 2026-12-05.
Kept by hand beside the generated register, it drifted with each deploy: a sweep on 2026-12-11 found 19 problems in 43 rows and claims (NATS cap and volume sizes, stream and table rows missing, stale line references).

Where to look instead:
- each dataset's `policy` property in its contract under `data-contracts/` gives the declared retention and compression with the file that sets it, and the live value;
- `REPORT.md`, generated from the contracts and the last collection, shows the same per dataset beside what the cluster holds, and lists "Declared policy not live" and "Claims the cluster contradicts";
- backups (CNPG, etcd snapshots, OpenBao snapshots, the B2 off-site copy) and the observability stores have their own contracts under `backups/`, `observability/` and `platform/`.

Shared settings no single dataset's contract carries, by the file that sets them (read the file for the value; none is copied here, so none can drift):
- the JetStream server cap that every stream's reservation counts against, and the JetStream volumes: `jetstream.fileStore` (`maxSize`, `pvc.size`) in `k8s/platform/nats/values.yaml`; what happens when it is exhausted and how to grow it: `docs/runbooks/nats-jetstream-storage-expand.md`;
- who prunes the backup buckets: CNPG prunes `cnpg-backups` by `backup.retentionPolicy` in `k8s/apps/schwab/timescaledb/values.yaml`, k3s prunes `etcd-snapshots` by the snapshot settings in `ansible/roles/k3s_hardening/defaults/main.yml`, and MinIO expires objects only where a bucket's `expire_days` in `minio_server_buckets` (`ansible/roles/minio_server/defaults/main.yml`) says so;
- what happens to a volume when its claim is deleted: the bound PersistentVolume's own `spec.persistentVolumeReclaimPolicy` decides, so read it before deleting a claim (`kubectl get pv "$(kubectl -n <ns> get pvc <claim> -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}'`); a StorageClass's `reclaimPolicy` is only the default given to volumes it provisions after it is set. `longhorn-single` and `longhorn-database` are declared in `k8s/platform/longhorn/templates/storageclass-*.yaml`, and the plain `longhorn` class comes from the pinned upstream Longhorn chart (`k8s/platform/longhorn/Chart.yaml`), configured by the `persistence` block in `k8s/platform/longhorn/values.yaml`.

The last hand-written version is in git history: `git log -- data-contracts/RETENTION-SETTINGS.md`.
