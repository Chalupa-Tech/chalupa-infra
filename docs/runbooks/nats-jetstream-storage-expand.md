# Expand NATS JetStream storage

JetStream reserves each stream's `max_bytes` out of `max_file_store` when the stream is declared, whatever it holds.
When the reservations reach the limit, declaring a new stream or key-value bucket fails with `insufficient storage resources available` (err_code 10047), and a service that declares one at start crash-loops (session 387, go-event-feed v0.5.0, 2026-12-09).
Check the headroom before shipping a service that adds a stream:

```bash
kubectl -n nats exec nats-0 -c nats -- wget -qO- "http://localhost:8222/jsz?streams=true&config=true"
# config.max_storage minus reserved_storage is what a new stream can have
```

## Expand (1Gi to 5Gi, limit 1Gi to 4Gi)

`volumeClaimTemplates` of a StatefulSet cannot change, so the claims are grown by hand and the StatefulSet is recreated from git.
Longhorn (v1.7.2, `allowVolumeExpansion: true`) grows an attached volume online.
The order matters: claims first, then the merge, then the StatefulSet.

1. Grow the three claims (pods keep running):

```bash
bash -c 'for i in 0 1 2; do kubectl -n nats patch pvc nats-js-nats-$i -p "{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"5Gi\"}}}}"; done 2>&1 | tee /tmp/claude/nats-pvc-patch.log; echo "exit=${PIPESTATUS[0]}" >> /tmp/claude/nats-pvc-patch.log'
```

2. Wait until the Longhorn volumes show 5368709120 bytes (`kubectl -n longhorn-system get volumes.longhorn.io`).
   The claims keep `capacity: 1Gi` and the condition `FileSystemResizePending` until each pod restarts: the file system grows when the pod mounts the volume again, which step 4's roll does.
3. Merge the PR that sets `size: 5Gi` and `maxSize: 4Gi` in `k8s/platform/nats/values.yaml`.
   ArgoCD applies the config map and then reports the StatefulSet as out of sync (an immutable field): that is expected until step 4.
4. Recreate the StatefulSet from git, leaving the pods running:

```bash
bash -c 'kubectl -n nats delete sts nats --cascade=orphan 2>&1 | tee /tmp/claude/nats-sts-orphan.log; echo "exit=${PIPESTATUS[0]}" >> /tmp/claude/nats-sts-orphan.log'
```

   ArgoCD recreates it with the new template, adopts the pods and rolls them one at a time for the new limit.
5. Check: all three pods Ready, `kubectl -n nats get pvc` shows 5Gi, `df -h /data` in each pod shows about 4.9G, `max_storage` is 4294967296 in `/jsz`, and `kubectl -n nats exec nats-0 -c nats -- wget -qO- "http://localhost:8222/healthz?js-enabled-only=true"` is ok.

A claim cannot shrink, so this has no rollback; the old limit can be set again without touching the volumes.
