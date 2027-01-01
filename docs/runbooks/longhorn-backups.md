# Runbook: Longhorn Backups

Longhorn backs up every claim in the `backup-7d`, `backup-14d` and `backup-14d-detached` groups (the table under "What runs") to MinIO on fw1 every night (platform phase-98).
timescaledb is not in it: CloudNativePG backs it up to the `cnpg-backups` bucket (the timescaledb chart's `ScheduledBackup`, platform phase-93).
The `longhorn-backups` bucket stays on fw1: the nightly B2 copy (`offsite-copy`, `k8s/platform/openbao/values.yaml`) copies the openbao, etcd and cnpg buckets only.
Recurring jobs include detached volumes (`allowRecurringJobWhileVolumeDetached`, data-estate phase 1zy): Longhorn attaches one for its backup and detaches it after, which is how `ranking-rig/ranking-rig-data`, attached only while one of its Jobs runs, is backed up.
These backups are not encrypted, so no volume with licensed rows may join a group. The Sharadar files have their own encrypted backup: `k8s/apps/sharadar/jobs/README.md`, "backup" (platform phase 98b).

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
| `snapshot-daily` | snapshot | 06:00 | 2 | `backup-7d`, `backup-14d`, `backup-14d-detached` |
| `backup-daily-7d` | backup | 06:30 | 7 | `backup-7d` |
| `backup-daily-14d` | backup | 07:30 | 14 | `backup-14d`, `backup-14d-detached` |
| `trim-weekly` | filesystem-trim | Sundays 10:00 | nothing | `backup-7d`, `backup-14d` |
| `trim-daily` | filesystem-trim | 10:20 | nothing | `trim-only`, `trim-daily` |

`trim-weekly` and `trim-daily` give the space of deleted files back to the disks; the daily one is for the volumes that refill in days ([disk-space.md](disk-space.md)).
It also removes each volume's local snapshots, so after it runs the quick local revert is gone until the next 06:00 snapshot; the backups in MinIO stay.
`trim-only` is the trim and nothing else, never a backup or a snapshot: the `sharadar-db` claim, whose rows are licensed, and the market database's claims (`timescaledb-1`, `-2`), which CloudNativePG backs up.
`backup-14d-detached` is `backup-14d` without the trim, for a volume that is attached only while a Job runs.
Longhorn 1.7.2 refuses to trim a detached volume, and one refusal fails the whole `trim-weekly` Job, though the other volumes are still trimmed (2026-12-24, `ranking-rig-data`).
So a volume that is not always attached never goes in a group that a trim names.

## Reading the two kinds of space

- **Promised**: Longhorn counts each replica's full size, used or not, and refuses a new or larger volume when a disk's size less its reserve would be passed. Only moving, removing or recreating a replica smaller changes it; a trim does not.
- **Allocated**: what one replica's chain of snapshots and live data takes (`status.actualSize`), deleted files included until a trim. A volume with two replicas takes about this much on each of two disks.

Each disk's headroom (`unknown` when Longhorn reports no capacity, as it does for a disk that is not ready):

```bash
kubectl -n longhorn-system get nodes.longhorn.io -o json | jq -r '.items[] | .metadata.name as $n | .spec as $s | (.status.diskStatus // {}) | to_entries[] | .value as $v | $s.disks[.key] as $d | if ($v.storageMaximum // 0) == 0 or $d == null then "\($n) \(.key): unknown" else "\($n) \(.key): \(($v.storageMaximum - $d.storageReserved - $v.storageScheduled) / 1073741824 | floor) GiB to promise, \($v.storageAvailable / 1073741824 | floor) GiB free of \($v.storageMaximum / 1073741824 | floor), schedulable: \($s.allowScheduling and $d.allowScheduling and any($v.conditions[]?; .type == "Schedulable" and .status == "True"))" end'
```

A replica fits a schedulable disk when both are true: its volume's size is no more than the room to promise, and the free space less its volume's `actualSize` stays above 25% of the disk.

Allocated per replica, against the volume's size:

```bash
kubectl -n longhorn-system get volumes.longhorn.io -o json | jq -r '.items[] | "\(.status.kubernetesStatus.pvcName) \(.status.actualSize / 1073741824 * 10 | round / 10) of \(.spec.size | tonumber / 1073741824) GiB, \(.spec.numberOfReplicas) replica(s)"'
```

**After a trim, read the allocated size again.** The Job can succeed and free nothing: during a replica rebuild the trim is skipped, and a failed snapshot purge is only logged.
If the size did not fall, look for purge errors in the Job's log and for snapshots that are still there (`kubectl -n longhorn-system get snapshots.longhorn.io`).
The filesystem may also remember the skipped blocks as trimmed; then they go only after the volume is unmounted and mounted again (restart its pod) and trimmed once more.

One snapshot marked removed, just under the live data, stays after a trim, and that is not a failure.
Longhorn 1.7.2 does not merge a snapshot into the live data: it only drops the blocks the live data has overwritten (`processPrepareRemoveDisks` in longhorn-engine).
A later snapshot would not get rid of it: the next purge (the trim job runs one) folds the two into one, which then sits in the same place.
So no volume needs to join a snapshot group for this.

The reserve is 25% of each dpi disk, set by hand on 2026-12-19 (`storageReserved` on `nodes.longhorn.io`).
`storageReservedPercentageForDefaultDisk` covers only the default disk of a new node: set `storageReserved` yourself on a disk added to a node that exists.

### When a space alert fires

`LonghornRoomLow` and `LonghornDiskFilling` stay up for an hour after the cause is gone, and nothing is sent when they end.

- **`LonghornRoomLow`, cause `low-room`**: under 15 GiB left to promise on the node's disk.
  Read the headroom command above, then move a replica to a node with room, remove one, or recreate a volume at a smaller size.
  A trim changes nothing here.
- **`LonghornRoomLow`, cause `no-data`**: the node's `longhorn_cr_*` series are missing, so neither alert can see it.
  Look at the `longhorn-state-metrics` pod's log in `longhorn-system`, first of all after a Longhorn upgrade.
- **`LonghornDiskFilling`**: a disk is over 65% used; Longhorn refuses a replica that would take it past 75%.
  Compare allocated size with the files in each volume, and trim the ones that hold much more than their files.

Both are early warnings for the usual 5 to 10 GiB volume.
A large one can be refused while they are quiet (a 50 GiB database volume does not fit a disk with 32 GiB to promise), so read the headroom before you create one.

### A smaller volume for logs, traces or Grafana

Longhorn grows a volume and never shrinks one, so a smaller one is a new one.
Change the size in the store's chart, merge, wait until ArgoCD is at that commit, then run, for one store at a time and from an up-to-date checkout:

```bash
KUBECTL="sudo -u k8sadmin kubectl --kubeconfig=/Users/k8sadmin/.kube/config" scripts/longhorn/shrink-store.sh logs   # or traces, or grafana
```

Logs and Grafana are copied and compared by hash, and the old volume stays until you run the command it prints last; until then its size is still promised.
The script takes that old volume out of its backup group, because the weekly trim fails on a detached volume; its backups stay.
The new volume's first backup is that night's.
`LonghornBackupMissing` leaves a volume under 28 hours old out, so it fires only if there is still no backup when the volume is about 30 hours old.
Traces start empty, and the old volume goes at once.
The store is down for some minutes, and the log lines of those minutes are lost.
Between the merge and the run, the logs and traces apps can read `Unknown` with the `ComparisonError` described below.
The logs volume the script makes is `Retain`, though its class says `Delete`: when its claim is deleted one day, delete the volume too.
Traces and logs have a space cap (`retentionDiskSpaceUsage`), which must stay below the volume's size.

## Which volumes, and how they join

A volume joins a group through two labels on its **PVC**; Longhorn copies them to the volume:

```
recurring-job.longhorn.io/source: enabled
recurring-job-group.longhorn.io/<group>: enabled
```

| PVC | Group | Label set by |
|-----|-------|--------------|
| `observability/vmsingle-vmstack` | `backup-7d`, `trim-daily` | git: observability values, `vmsingle.spec.storageMetadata.labels` |
| `observability/server-volume-victoria-logs-victoria-logs-single-server-0` | `backup-7d` | git: victoria-logs values, `persistentVolume.extraLabels` |
| `observability/server-volume-victoria-traces-vt-single-server-0` | `backup-7d` | git: victoria-traces values, `persistentVolume.extraLabels` |
| `observability/observability-grafana` | `backup-14d` | git: observability values, `grafana.persistence.extraPvcLabels` |
| `nats/nats-js-nats-0`, `-1`, `-2` | `backup-14d` | git: nats values, `jetstream.fileStore.pvc.merge` |
| `ranking-rig/ranking-rig-data` | `backup-14d-detached` | git: ranking-rig values, `storage.backupGroup` (platform phase 98b): the rig's uncounted ledger, and its closed counted chains |
| `schwab-ddowell/filing-text` | `backup-14d-detached` | git: filing-text values, `storage.backupGroup`: annual reports from the SEC, kept until the conditions at the top of those values are met (data-estate phase 5d); `LonghornBackupMissing` does not watch it |
| `sharadar/sharadar-db-1` | `trim-only` | git: sharadar db chart, `inheritedMetadata` on the Cluster; the CronJob `sharadar/db-backup` dumps it, encrypted, every day |
| `schwab-ddowell/timescaledb-1`, `-2` | `trim-only` | git: timescaledb chart, `inheritedMetadata` on the Cluster |
| `sharadar/sharadar-data` | none, on purpose | its files are backed up encrypted by the CronJob `sharadar/backup`, not by Longhorn |

To take a volume out of its group, use two merges: first remove the group's label and keep `recurring-job.longhorn.io/source: enabled`, then, once the volume no longer has the group (`kubectl -n longhorn-system get volumes.longhorn.io <volume> --show-labels`), remove that one too.
With both removed at once Longhorn 1.7.2 stops copying the claim's labels, and the volume stays in the group.
While a backup of a volume runs, do not start a Job that mounts it: on another node than the last one it can wait until the backup is done.

For the three StatefulSets the labels are in their `volumeClaimTemplates`, which reach only claims created after the StatefulSet itself was created.
`volumeClaimTemplates` cannot change on a live StatefulSet, and `core-apps` ignores them on one (ignoreDifferences), so after a label change in git:

Until the StatefulSet is recreated the app's sync status is `Unknown`, with a `ComparisonError` saying "updates to statefulset spec for fields other than ... are forbidden": the server-side diff still sends the claim template the ignore leaves out.
That is expected, and it also holds back every other change to that app (seen on victoria-logs, victoria-traces and nats in phase-98, 2026-12-11).

1. wait until the app is at the commit that has the labels (`Unknown` with that error, or `Synced`), with auto-sync on and no operation queued or running (`kubectl -n argocd get application <app> -o jsonpath='{.status.sync.status} {.status.sync.revision} automated={.spec.syncPolicy.automated} phase={.status.operationState.phase} operation={.operation}'`: `automated` must not say `"enabled":false`, and `operation=` must be empty), and note the pod UIDs (`kubectl -n <ns> get pods -o custom-columns=N:.metadata.name,UID:.metadata.uid`);
2. recreate the StatefulSet so its live template carries the labels: `kubectl -n <ns> delete statefulset <name> --cascade=orphan`; ArgoCD recreates it from git and adopts the running pods.
   If the app is paused (docs/runbooks/argocd-pause-app.md), nothing recreates it: sync it by hand at once (`argocd app sync <app>`) and check the StatefulSet is back before going on;
3. check the new live template has both labels (`kubectl -n <ns> get statefulset <name> -o jsonpath='{.spec.volumeClaimTemplates[*].metadata.labels}'`) and the pod UIDs are unchanged; if the labels are missing, ArgoCD recreated it from an older comparison: repeat from step 1;
4. label the claims that already exist (a template never changes an existing claim):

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

Spread of the stores (preferences, so a rollout or a node loss can leave two together): vmsingle and VictoriaLogs on different nodes, Grafana on a node with neither and without timescaledb's primary.

```bash
kubectl -n observability get pods -o wide -l 'app.kubernetes.io/name in (vmsingle,victoria-logs-single,grafana)'
kubectl -n schwab-ddowell get pods -o wide -l cnpg.io/cluster=timescaledb,cnpg.io/instanceRole=primary
```

Each command must list its pods Ready with a node before the spread means anything.
If two share a node once all three nodes are up, move one pod at a time (`kubectl -n observability delete pod <pod>`; its volume reattaches on the new node) and read the placement again after each:
- vmsingle and VictoriaLogs together: delete VictoriaLogs.
- Grafana with the database primary and the stores on the other two nodes: delete vmsingle first (it prefers the database node), then Grafana.
- Grafana with a store: delete Grafana.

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

Two alerts watch the eight claims in a backup group.
`LonghornBackupMissing` fires when a claim has had no completed backup for 30h.
It finds each claim's volume through kube-state-metrics' current binding (`kube_persistentvolumeclaim_info`), not Longhorn's labels, which a released volume keeps: after a claim is recreated, its old volume's backups do not count for the new one.
It holds a binding for 6h after its series stops, so an overdue claim keeps firing through a gap; `LonghornBackupUnwatched` fires for the claim 2h after the series stops (claim deleted or renamed, kube-state-metrics not scraped), before that hold ends.
If Longhorn's own metrics stop, every claim looks unbacked and `LonghornBackupMissing` fires for all eight.
Both rules list the same claims, and `scripts/ci-tests/longhorn-backup-alert-test.sh` fails if they differ: a claim added to or renamed in one goes in the other.

## Turning backups off

Longhorn keeps a setting's last value when its key leaves `defaultSettings`, so do not just delete the values: set them empty, in two merges.

1. In `k8s/platform/longhorn/values.yaml` set `backupTarget: ""` and `recurringJobs: []`, keep `backupTargetCredentialSecret`, merge, and check `kubectl -n longhorn-system get settings.longhorn.io backup-target` shows an empty value.
   Deleting the last job of a group makes Longhorn remove that group's labels from volumes and PVCs; re-enabling later needs the StatefulSet claims relabelled (below).
2. Set `backupTargetCredentialSecret: ""`: the ExternalSecret, SecretStore and ServiceAccount stop rendering and ArgoCD prunes them.
   In the same merge delete the `LonghornBackupMissing` and `LonghornBackupUnwatched` rules (the first would fire within 30h) and its CI test: `scripts/ci-tests/longhorn-backup-alert-test.sh`, `scripts/ci-tests/longhorn-backup-alert.test.yaml` and their step in `.github/workflows/validate-infra.yml`.

## Restore

Run on 2026-12-11 (platform phase-98, item 7): Grafana's first backup restored to a scratch volume, mounted, and read: SQLite `integrity_check` ok, 30 dashboards (unified storage, the `resource` table) and 7 datasources, matching the live Grafana.
A backup to the NAS took under 9 minutes for all seven volumes (about 34 GB); the 1 GB Grafana restore took under a minute.

Restore into a **new** volume and look at it before touching the workload; the backed-up volume is never overwritten.

1. Find the backup from the backup records themselves, not the live claim: they still name it after the claim is deleted or recreated.
   Each completed backup records the namespace and claim it was taken from, the volume, the volume's provisioned size, the data size and the URL (newest last):

   ```bash
   kubectl -n longhorn-system get backups.longhorn.io -o json | jq -r --arg ns <ns> --arg pvc <claim> '
     .items[] | select(.status.state=="Completed")
     | (.status.labels.KubernetesStatus | fromjson) as $k
     | select($k.namespace==$ns and $k.pvcName==$pvc)
     | [.status.backupCreatedAt, .status.volumeName, .status.volumeSize, .status.size, .status.url] | @tsv' | sort
   ```

   A claim recreated since shows more than one volume name: pick the rows for the volume you mean.
   For example, `observability` / `observability-grafana` gave `2026-12-11T21:49:46Z pvc-8536b420-... 10737418240 1067450368 s3://longhorn-backups@us-east-1/?backup=backup-c28557f7835a408d&volume=pvc-8536b420-...`.

2. Create the volume from it, with the provisioned size (`volumeSize`, the first size) and the URL from the same row:

   ```yaml
   apiVersion: longhorn.io/v1beta2
   kind: Volume
   metadata: {name: restore-<what>, namespace: longhorn-system}
   spec:
     fromBackup: "<URL from step 1>"
     size: "<bytes>"
     numberOfReplicas: 1
     frontend: blockdev
     dataEngine: v1
     accessMode: rwo
   ```

   It is done when `kubectl -n longhorn-system get volumes.longhorn.io restore-<what> -o jsonpath='{.status.state} {.status.restoreRequired}'` reads `detached false`.
   `.status.actualSize` starts near the backup's data size (the second size) but Longhorn recomputes it from snapshots, so it is not a completion check: the data is judged in step 4.
3. Bind it to a claim: a PV named `restore-<what>`, the same as the Longhorn volume, with `csi: {driver: driver.longhorn.io, fsType: ext4, volumeHandle: restore-<what>}`, `storageClassName: ""`, `persistentVolumeReclaimPolicy: Retain` and a `claimRef` to the claim; the claim with `storageClassName: ""` and `volumeName` set to the PV.
   The PV name must equal the volume name: the backup alerts take a claim's Longhorn volume from its PV name (`kube_persistentvolumeclaim_info` `volumename`).
4. Read it from a pod with resource limits, running as the files' owner (Grafana is UID 472), before deciding anything.
   For a database file, copy it out of the mount before opening it.
5. To put it back, run the workload on the restored volume and leave the original volume untouched, so going back is a rebind, not a copy.
   Do not copy restored files onto the original volume: a partial copy leaves a mix of old and restored files, and the original is the only way back.

   1. Pause the workload's ArgoCD app first (`docs/runbooks/argocd-pause-app.md`), and wait for its running operation to finish: self-heal would otherwise put back the claim reference or the StatefulSet's replicas mid-cutover, and a StatefulSet scaled up before its claim is rebound makes a new, empty claim from its template.
   2. Free the restored PV from the validation claim: delete the validation pod and claim, wait for the PV to read `Released`, then point its `claimRef` at the production claim, without a UID:

      ```bash
      kubectl patch pv restore-<what> --type json -p '[{"op":"replace","path":"/spec/claimRef","value":{"namespace":"<ns>","name":"<claim>"}}]'
      ```

   3. Make the original PV keep its data, and check it took, because the `longhorn` class deletes a volume with its claim:

      ```bash
      PV=$(kubectl get pvc -n <ns> <claim> -o jsonpath='{.spec.volumeName}')
      kubectl patch pv "$PV" -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
      kubectl get pv "$PV" -o jsonpath='{.spec.persistentVolumeReclaimPolicy}'   # must print Retain
      ```

   4. Scale the workload to 0 and wait until it has no pods.
      A Deployment: point it at a new claim bound to `restore-<what>`.
      A StatefulSet (fixed claim name): delete the claim (the original PV goes `Released` and keeps its volume) and recreate it under the same name with `storageClassName: ""` and `volumeName: restore-<what>`.
   5. Before scaling up, check the claim is `Bound` to `restore-<what>`: `kubectl get pvc -n <ns> <claim> -o jsonpath='{.status.phase} {.spec.volumeName}'`.
      Scale up and check the workload on the restored data, then resume the ArgoCD app.
   6. To go back: pause the app again, scale to 0, delete the claim, clear the original PV's `claimRef` (`kubectl patch pv "$PV" --type json -p '[{"op":"remove","path":"/spec/claimRef"}]'`), recreate the claim with `volumeName: $PV`, check it is `Bound`, scale up and resume.

   `sharadar/sharadar-data` has no Longhorn backup to restore. After losing it, fill a new, empty volume from the encrypted backup (`k8s/apps/sharadar/jobs/README.md`, "Put files back"), then put that one in place as below.
   Putting it in place differs: its app `sharadar-jobs` comes from ApplicationSet `sharadar`, which puts back a paused `syncPolicy` (`docs/runbooks/argocd-pause-app.md` covers `core-apps` only), the chart declares the claim with `storageClassName: longhorn-single`, which cannot change on a live claim, and every Job mounts that claim by name.
   So the claim's PV is chosen in git, and self-heal does the recreating:
   1. Give the restored Longhorn volume two replicas, as the class does (`kubectl -n longhorn-system patch volumes.longhorn.io restore-<what> --type merge -p '{"spec":{"numberOfReplicas":2}}'`), and the restored PV `storageClassName: longhorn-single`.
   2. With no sharadar Job running (`kubectl -n sharadar get jobs -l app.kubernetes.io/name=sharadar`), merge a PR setting `storage.volumeName: restore-<what>` in `k8s/apps/sharadar/jobs/values.yaml` (and `PV` in `scripts/sharadar/ops.py`, which `delete all` looks for by name); the app shows a sync error on the immutable claim until the next step.
   3. Point the restored PV's `claimRef` at `sharadar/sharadar-data` (step 2 above), make the original PV `Retain` (step 3), then delete the claim and start a sync at once (`argocd app sync sharadar-jobs`): ArgoCD may have given up retrying the failed revision, and self-heal does not retry it on its own. The claim comes back with `volumeName: restore-<what>` and binds only to that PV. Check it is `Bound` to `restore-<what>`.
   4. Before anything deletes the original volume, the restored one must hold both replicas: with a Job running on it (Longhorn adds a replica only to an attached volume), wait until `kubectl -n longhorn-system get volumes.longhorn.io restore-<what> -o jsonpath='{.spec.numberOfReplicas} {.status.robustness}'` reads `2 healthy`.
   5. To go back, the same with `storage.volumeName` set to the original PV's name (`$PV`). Reserve that PV for this claim rather than freeing it: replace its `claimRef` with `{"namespace":"sharadar","name":"sharadar-data"}` and no UID (the patch in step 2 above), so no other claim can bind it while ArgoCD recreates this one. Once a claim is bound, `storage.volumeName` may stay set.

   Delete the original volume only once the workload has run on the restored data, and only with the operator's yes for that volume.
   The `Retain` on the restored PV (step 3 of the restore) protects the restored copy.

Cleanup, for a restore that was only read and not put back: delete the validation pod, the claim, the PV and then the Longhorn volume (`kubectl -n longhorn-system delete volumes.longhorn.io restore-<what>`).
A restore that was put back is the workload's data: delete only the validation pod, and treat its PV and volume like any other production volume.
