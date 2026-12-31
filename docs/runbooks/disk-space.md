# Disk space on the storage nodes

Volumes, container images and the system share one 252 GB disk on dpi1, dpi2 and dpi3.
Longhorn places no new copy on a disk over 75% used, so old images and deleted data can stop a volume from being repaired.
The design, its measurements and its weak sides: chalupa-brain `workstreams/platform/briefs/2026-12-disk-space-lifecycle.md` (platform phase 199).

## What leaves by itself

| What | How | Where it is set |
|---|---|---|
| An image no container used for 8 days | the kubelet's `imageMaximumGCAge` | `ansible/roles/k3s_config`, `k3s_image_max_age` |
| A finished Job, which keeps its image on the node | `ttlSecondsAfterFinished` | each chart |
| Deleted data in `sharadar-db-1`, `timescaledb-1`, `-2` and `vmsingle-vmstack` | `trim-daily`, 10:20 UTC | `k8s/platform/longhorn/values.yaml` |
| Deleted data in the other attached volumes | `trim-weekly`, Sundays 10:00 UTC | the same |

- A kubelet restart starts every image's 8 days again, so for 8 days after one nothing leaves by age.
- Jobs of `sharadar` stay 7 days: that namespace's logs are not collected, so the finished pod is the only copy.
- Practice rankings (py-ranking-rig, `PRACTICE_TTL`) stay 30 days, and hold their image as long.
- The registry keeps every version: nodes fetch from it what they need again.

## The monthly ranking's image

The CronJob `ranking-rig/rig-image-fetch` pulls the image on dpi1, dpi2 and dpi3 at noon New York from the 28th to the end of each month, so also on the day before the 1st.
It asks the registry even when the node has the image, so a registry that is down shows up as `PodImagePullBackOff` or, after 30 minutes, `CronJobFailed`.
A new rig version that is merged after the last noon of the month is not fetched ahead. Start one by hand:

```bash
kubectl -n ranking-rig create job --from=cronjob/rig-image-fetch rig-image-fetch-by-hand
```

## When an alert fires

- **`LonghornVolumeHoldsDeletedData`**: no trim gave the space back for 26 hours.
  See whether the last `trim-daily` or `trim-weekly` Job failed (`kubectl -n longhorn-system get jobs`), then "After a trim" in [longhorn-backups.md](longhorn-backups.md).
  A trim during a replica rebuild frees nothing and still succeeds.
- **`NodeSpaceOutsideVolumes`**: over 50 GB on the node is no volume, for a day.
  Count the images (`sudo k3s crictl images | wc -l`), see when the kubelet last started, and look for finished pods that hold old versions.

## Turning the age limit on, one node at a time

The file does nothing until k3s is restarted on the node.
A merge that changes the role makes CI write it on every node but tpi1, and CI does not restart k3s.
tpi1 goes first: it holds no Longhorn volume, and a file the kubelet cannot read keeps it from starting.

Before each node: every node is Ready, every volume is healthy, no trim, backup or load is running.

```bash
cd ansible && ansible-playbook -i inventory/hosts.yml playbooks/k3s-rolling-restart.yml --vault-password-file vault-password.sh -e k3s_restart_drain=false -e k3s_restart_reboot=false --limit tpi1
kubectl get --raw /api/v1/nodes/tpi1/proxy/configz | jq .kubeletconfig.imageMaximumGCAge
```

The second command must print `"192h0m0s"`.
Then dpi1, and after it dpi2 and dpi3, each a control plane: one at a time, and only when the one before is Ready.

**To turn it off:** set `k3s_image_max_age` to `"0s"` and restart the same way.

**To see that it works:** on the day of the restart pull an image nothing uses, for example `sudo k3s crictl pull docker.io/library/hello-world:linux`.
It must still be there on day 7 and be gone on day 9.

## Clearing old images once

The age limit frees nothing for its first 8 days, so clear by hand after the restart, on one node at a time:

```bash
sudo k3s crictl rmi --prune
```

It keeps the image of every container, finished ones too.
Check first that the registry answers (`sudo k3s crictl pull` of any image of ours), and look at the node's pods before the next node.
If a pod cannot fetch its image: stop, and clear no other node.

## A volume that only Jobs mount

With `best-effort` locality Longhorn copies the whole volume to the node of the next Job.
`defaultDataLocality` covers only new volumes whose StorageClass does not say; `longhorn-single` says `best-effort`, so give such a volume the class `longhorn`.
For one that exists (moves no data; kubectl needs the admin login):

```bash
kubectl -n longhorn-system patch volumes.longhorn.io <volume> --type merge -p '{"spec":{"dataLocality":"disabled"}}'
```

Named for it on 2026-12-30: `sharadar-data`, `sharadar-rig` and `canary`, all in namespace `sharadar`.
