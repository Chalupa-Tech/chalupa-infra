# Runbook: Longhorn Backups

Longhorn backs up the observability and NATS volumes to MinIO on fw1 every night (platform phase-98).
timescaledb is not in it: CloudNativePG backs it up to the `cnpg-backups` bucket (the timescaledb chart's `ScheduledBackup`, platform phase-93).

## What runs

| Piece | Where |
|-------|-------|
| Backup target `s3://longhorn-backups@us-east-1/` (MinIO `http://192.168.2.51:9000`) | `k8s/platform/longhorn/values.yaml`, `defaultSettings.backupTarget` |
| Credential Secret `longhorn-backup-target` | `k8s/platform/longhorn/templates/backup-target-secret.yaml`, from OpenBao `secret/platform/longhorn-backup` |
| MinIO user `longhorn-backup`, read/write/delete on `longhorn-backups` only | `ansible/roles/minio_server/defaults/main.yml` |
| OpenBao policy, role and seeded key | `ansible/roles/openbao_setup/tasks/longhorn_backup_setup.yml` (`control-plane-backups.yml --tags longhorn-backup`) |
| Recurring jobs | `k8s/platform/longhorn/values.yaml`, `recurringJobs` |

Jobs (UTC):

| Job | Task | Cron | Keeps | Groups |
|-----|------|------|-------|--------|
| `snapshot-daily` | snapshot | 06:00 | 2 | `backup-7d`, `backup-14d` |
| `backup-daily-7d` | backup | 06:30 | 7 | `backup-7d` |
| `backup-daily-14d` | backup | 07:30 | 14 | `backup-14d` |

## Which volumes, and how they join

A volume joins a group through two labels on its **PVC**; Longhorn copies them to the volume:

```
recurring-job.longhorn.io/source: enabled
recurring-job-group.longhorn.io/<group>: enabled
```

| PVC | Group | Label set by |
|-----|-------|--------------|
| `observability/vmsingle-vmstack` | `backup-7d` | git: observability values, `vmsingle.spec.storageMetadata.labels` |
| `observability/server-volume-victoria-logs-victoria-logs-single-server-0` | `backup-7d` | hand (below) |
| `observability/server-volume-victoria-traces-vt-single-server-0` | `backup-7d` | hand (below) |
| `observability/observability-grafana` | `backup-14d` | git: observability values, `grafana.persistence.extraPvcLabels` |
| `nats/nats-js-nats-0`, `-1`, `-2` | `backup-14d` | hand (below) |

The StatefulSets' `volumeClaimTemplates` are immutable (changing them means recreating the StatefulSet with `--cascade=orphan`), so their PVCs are labelled by hand.
A PVC recreated from the template comes back **without** the labels: label it again.

```bash
kubectl -n observability label pvc \
  server-volume-victoria-logs-victoria-logs-single-server-0 \
  server-volume-victoria-traces-vt-single-server-0 \
  recurring-job.longhorn.io/source=enabled recurring-job-group.longhorn.io/backup-7d=enabled --overwrite
kubectl -n nats label pvc nats-js-nats-0 nats-js-nats-1 nats-js-nats-2 \
  recurring-job.longhorn.io/source=enabled recurring-job-group.longhorn.io/backup-14d=enabled --overwrite
```

A volume with no recurring-job label falls in Longhorn's `default` group, which no job uses.
Do not add `default` to any job's groups: that would back up timescaledb a second time.

## Check

```bash
# Target reachable
kubectl -n longhorn-system get backuptargets.longhorn.io default
# Group membership as Longhorn sees it
kubectl -n longhorn-system get volumes.longhorn.io -o json | python3 -c '
import json,sys
for v in json.load(sys.stdin)["items"]:
    g=[k.split("/")[1] for k,x in v["metadata"].get("labels",{}).items() if k.startswith("recurring-job-group.longhorn.io/")]
    print(v["status"]["kubernetesStatus"].get("pvcName"), g, v["status"].get("lastBackupAt"))'
# Backups per volume
kubectl -n longhorn-system get backupvolumes.longhorn.io
```

## Turning backups off

Longhorn keeps a setting's last value when its key leaves `defaultSettings`, so reverting the values alone leaves the target set while ArgoCD prunes the credential Secret.
Clear both settings first, then remove them from git:

```bash
kubectl -n longhorn-system patch settings.longhorn.io backup-target --type merge -p '{"value":""}'
kubectl -n longhorn-system patch settings.longhorn.io backup-target-credential-secret --type merge -p '{"value":""}'
```

## Restore

Proven in phase-98 item 7; the procedure is added below once it has been run.
