# Moving the NATS servers to another version

The StatefulSet has the strategy `OnDelete`: a merge restarts no member, and a pod that is deleted comes back from the newest template.
So one merge changes the version, and then the three pods are evicted one at a time.
Do it outside market hours with no large load running, and move all three in one sitting.

## Rehearse first

A pull request that changes the server's version runs the "NATS Upgrade Rehearsal" check: three real members with our configuration, our streams and a load on them, moved to the new version and back.
By hand, on a machine with docker: `scripts/nats-upgrade-rehearsal/run.sh origin/main best`.

## What 2.12 to 2.14 does to the work queues

An acknowledged message of a work queue is deleted when one member proposes it.
Up to 2.12 that is the leader of the consumer, from 2.14 the leader of the stream.
While a 2.12 member leads the stream and a 2.14 member the consumer, nobody proposes it, and messages that were handled stay.
No message is lost, but a queue counts them against its limits, and refuses new ones when it is full.
Some can stay on one member's copy after all three run 2.14.

## The script

`scripts/nats-upgrade-rehearsal/queues.py` checks everything a restart depends on, and the rehearsal uses it too.
Only `steer` changes anything.

| Command | What it does |
|---|---|
| `check` | every stream, every consumer and the metadata are current on three members, each `/healthz` is ok, and no queue holds handled messages; exits 1 when not, and 2 when it could not read them |
| `before nats-2 --image <tag>` | `YES` when `nats-2` may be restarted now: the other two are ready and carry everything, and its pod would come back on that version |
| `after nats-2 --image <tag>` | `YES` when it is back: ready, from the newest template, on that version, and everything is on three members |
| `steer nats-2` | makes that member, which must run 2.14, lead every work queue's stream |

`before` and `after` print handled messages that are left and queues in use, and say `YES` all the same.
Evict a pod only at once after the `YES` of `before`, and never delete its volume claim:

```bash
echo '{"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"name": "nats-2", "namespace": "nats"}}' | kubectl create --raw /api/v1/namespaces/nats/pods/nats-2/eviction -f -
```

Unlike `kubectl delete pod`, Kubernetes refuses that while another member is down, for instance when its node is being drained. Then start again at `before`.
Touch no other member until `after` says `YES` for the last one.
Ten minutes without that `YES`: stop, and go to "The way back".

## The way there

1. `check` finds nothing, or nothing but queues in use and handled messages that an earlier try left.
2. Merge the change of version. Nothing restarts.
3. `before nats-2 --image 2.14.11-alpine`, evict `nats-2`, `after nats-2 --image 2.14.11-alpine`, `steer nats-2`.
4. The same for `nats-1`, then `nats-0`, with `steer nats-2` after each.
5. `check` once more. If a member still holds handled messages, do step 3 for it without `steer`: a 2.14 server deletes them when it starts, and the rehearsal does the same. Do not purge the queue: nothing outside the server says which messages were handled.

## The way back

It is the same for one member that does not come up, at any point, and for all three.

1. Merge these three tags into `k8s/platform/nats/values.yaml`. They are the ones from before the move, all of them since it may be a sidecar that fails. CI renders this block.

   ```yaml
   nats:
     container: {image: {tag: 2.12.15-alpine}}
     reloader: {image: {tag: 0.23.0}}
     promExporter: {image: {tag: 0.20.1}}
   ```

2. For the member that failed, or else for `nats-2`: `before`, evict, `after`, with `--image 2.12.15-alpine`.
3. To take the others back too, step 2 for each, `nats-2` first and `nats-0` last. Before each, `steer` the lowest-numbered member on 2.14, unless the one about to move is the last there.
4. `check` at the end. In the rehearsal the last move back clears every handled message. If some stay, the queue has less room and no message is lost; the way there clears them.

A member that does not start on 2.12.15 goes forward again: take all three tags out again, and step 2 with `--image 2.14.11-alpine`.
To go on in either direction later, set the three tags, or take them out, and step 2 for each member that is not there; on the way to 2.14, `steer` and the last step of "The way there" as well.
`before` says no while the template has another version than the one you name.
