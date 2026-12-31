# Disk space on the storage nodes

Volumes, container images and the system share one 252 GB disk on dpi1, dpi2 and dpi3.
Longhorn places no new copy on a disk over 75% used, so old images and deleted data can stop a volume from being repaired.
The design, its measurements and its weak sides: chalupa-brain `workstreams/platform/briefs/2026-12-disk-space-lifecycle.md` (platform phase 199).

## What leaves by itself

| What | How | Where it is set |
|---|---|---|
| An image no container used for 8 days | the kubelet's `imageMaximumGCAge` | `ansible/roles/k3s_config`, `k3s_image_max_age` |
| A finished Job, which keeps its image on the node | `ttlSecondsAfterFinished` | each chart that sets it |
| Deleted data in `sharadar-db-1`, `timescaledb-1`, `-2` and `vmsingle-vmstack` | `trim-daily`, 10:20 UTC | `k8s/platform/longhorn/values.yaml` |
| Deleted data in the attached volumes of the groups `backup-7d` and `backup-14d` | `trim-weekly`, Sundays 10:00 UTC | the same |

- Each trim also removes the volume's local snapshots, so on a daily trimmed volume the 06:00 one lasts about four hours. Its backups stay.
- A kubelet restart starts every image's 8 days again, so for 8 days after one nothing leaves by age.
- Nothing trims `sharadar-data`, `sharadar-rig`, `canary` (in no group) or `filing-text` and `ranking-rig-data` (attached only while a Job runs, and Longhorn refuses to trim a detached volume).
- Jobs of `filing-text` have no limit on purpose, so they and their image stay until someone deletes them.
- Jobs of `sharadar` stay 7 days: that namespace's logs are not collected, so the finished pod is the only copy. `restore-check` stays 1 day.
- Practice rankings (py-ranking-rig, `PRACTICE_TTL`) stay 30 days, and hold their image as long.
- The registry keeps every version: nodes fetch our own images from it again. Images from outside (docker.io and others) come from their own registries, which promise nothing.

## The monthly ranking's image

The CronJobs `rig-image-fetch-dpi1`, `-dpi2` and `-dpi3` in `ranking-rig` each pull the image on their node at noon New York from the 28th to the end of each month, so also on the day before the 1st.
They ask the registry even when the node has the image, so a registry that is down shows up as `PodImagePullBackOff` or, after 30 minutes, `CronJobFailed`.
A new rig version that Argo CD applies after the last noon of the month is not fetched ahead. Fetch it by hand, and wait for all three to be Complete before the ranking:

```bash
t=$(date +%m%d%H%M%S)   # a name of its own: an earlier fetch stays 3 days and would pass for this one
for n in dpi1 dpi2 dpi3; do kubectl -n ranking-rig create job --from=cronjob/rig-image-fetch-$n "fetch-$n-$t"; done
kubectl -n ranking-rig wait --for=condition=complete --timeout=30m "job/fetch-dpi1-$t" "job/fetch-dpi2-$t" "job/fetch-dpi3-$t"
```

## When an alert fires

- **`LonghornVolumeHoldsDeletedData`**: in every hourly reading of the last 26 hours (at least 20 of them) the volume took over 3 GB more than its files, local snapshots included.
  A volume in no trim group ("What leaves by itself") needs a trim by hand, or a group. For the others:
  see whether the last `trim-daily` or `trim-weekly` Job failed (`kubectl -n longhorn-system get jobs`), then "After a trim" in [longhorn-backups.md](longhorn-backups.md).
  A trim during a replica rebuild frees nothing and still succeeds.
  A trim by hand also removes the volume's local snapshots; its backups stay. Run none while a backup runs.
- **`NodeSpaceOutsideVolumes`**: over 50 GB on the node belongs to no volume Longhorn knows, for a day.
  The limit is where dpi2 and dpi3, with 106 GB of volumes each, come to 65% disk use; set it again if their volumes grow much.
  Measured on 2026-12-31, before any clean-up: dpi3 78 GB, dpi2 44, tpi1 43, dpi1 31. Without the images no container has: about 31, 22, 12 and 11.
  First look for replica data it left behind (`kubectl -n longhorn-system get orphans.longhorn.io`, with the node in `.spec.nodeID`): clearing images does not free it, and deleting an orphan deletes that data for good.
  Then see what is large (`for d in /var/lib /var/lib/rancher/k3s/agent /var/log; do sudo du -xhd1 $d | sort -h | tail -5; done`).
  Count the images (`sudo k3s crictl images | wc -l`), see when the kubelet last started, and look for finished pods that hold old versions.

## Turning the age limit on, one node at a time

The file does nothing until k3s is restarted on the node.
A merge that changes the role makes CI write it on every node but tpi1, and that run restarts k3s only on a server whose etcd settings had drifted.
tpi1 goes first: it holds no Longhorn volume, and a file the kubelet cannot read keeps it from starting.

Before each node: every node is Ready, every volume is healthy, no trim, backup or load is running.

```bash
cd ansible && ansible-playbook -i inventory/hosts.yml playbooks/k3s-rolling-restart.yml --vault-password-file vault-password.sh -e k3s_restart_drain=false -e k3s_restart_reboot=false --limit tpi1
kubectl get --raw /api/v1/nodes/tpi1/proxy/configz | jq .kubeletconfig.imageMaximumGCAge
```

The second command must print `"192h0m0s"`.
Then dpi1, and after it dpi2 and dpi3, each a control plane: one at a time, and only when the one before is Ready.

fw1 and oracle1 take it up at their next restart; until then their images leave only from 85% disk use.

**To turn it off:** set `k3s_image_max_age` to `"0s"` and restart the same way.

## Clearing old images once

The age limit frees nothing for its first 8 days, so clear by hand after the restart, on one node at a time:

```bash
sudo k3s crictl rmi --prune
```

It keeps the image of every container, finished ones too.
Check first that the registry answers (`sudo k3s crictl pull` of any image of ours), read the list of images from outside registries it would remove (`sudo k3s crictl images`), and look at the node's pods before the next node.
If a pod cannot fetch its image: stop, and clear no other node.

**To see that the age limit works:** after this clean-up, which would take it too, pull an image nothing uses, for example `sudo k3s crictl pull docker.io/library/hello-world:linux`.
It must still be there 7 days later and be gone after 9, with no kubelet restart between and the disk below 85%, where the kubelet clears images whatever their age.

## A volume that only Jobs mount

With `best-effort` locality Longhorn copies the whole volume to the node of the next Job.
`defaultDataLocality` covers only new volumes whose StorageClass does not say; `longhorn-single` says `best-effort`.
Do not give such a volume the class `longhorn` instead: that one deletes the data with the claim, where `longhorn-single` keeps it.
Set it on the volume once it exists: find the volume behind the claim first (moves no data; both need the admin login). For `sharadar-data`:

```bash
v=$(kubectl get pv "$(kubectl -n sharadar get pvc sharadar-data -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.csi.volumeHandle}')
kubectl -n longhorn-system patch volumes.longhorn.io "$v" --type merge -p '{"spec":{"dataLocality":"disabled"}}'
```

The claims it is meant for on 2026-12-30: `sharadar-data`, `sharadar-rig` and `canary`, all in namespace `sharadar`.
