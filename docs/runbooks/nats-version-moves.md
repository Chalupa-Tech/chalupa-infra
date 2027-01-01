# Moving the NATS servers to another version

The three members move one at a time, each by a merge that lowers `partition` in `k8s/platform/nats/values.yaml`: 2 moves `nats-2`, 1 moves `nats-1`, 0 moves `nats-0`.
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
| `before nats-2 --image <tag>` | `YES` when `nats-2` may be restarted now: the other two carry everything, and its pod would come back on that version |
| `after nats-2 --image <tag>` | `YES` when it is back: ready, from the newest template, on that version, and everything is on three members |
| `steer nats-2` | makes that member, which must run 2.14, lead every work queue's stream |

`before` and `after` print handled messages that are left, and say `YES` all the same.
No restart without the `YES` of `after` for the one before it.
Ten minutes without that `YES`: stop, and go to "The way back".

## The way there

1. `check` finds nothing, or nothing but handled messages that an earlier try left.
2. Merge the change that moves `nats-2`. Then `after nats-2 --image 2.14.11-alpine`, and `steer nats-2`.
3. The same with `partition: 1` for `nats-1`, then `partition: 0` for `nats-0`. After each, `steer nats-2` again.
4. `check` once more. If a member still holds handled messages: `before` for it, delete its pod, `after`. A 2.14 server deletes them when it starts, and the rehearsal does the same. Do not purge the queue: nothing outside the server says which messages were handled.

## The way back

It is the same for one member that does not come up, at any point, and for all three.
With the strategy `OnDelete` no pod restarts by itself, and a deleted one comes back from the newest template.
While a member is down, change neither `partition` nor the version alone: either can restart a healthy one.

1. Merge one change of `k8s/platform/nats/values.yaml` that sets these, in place of the `rollingUpdate` block. All three images are the ones from before the move, since it may be a sidecar that fails. CI renders this block.

   ```yaml
   nats:
     container: {image: {tag: 2.12.15-alpine}}
     reloader: {image: {tag: 0.23.0}}
     promExporter: {image: {tag: 0.20.1}}
     statefulSet: {merge: {spec: {updateStrategy: {type: OnDelete, rollingUpdate: null}}}}
   ```

2. For the member that failed, or else for `nats-2`: `before nats-2 --image 2.12.15-alpine`, then at once delete its pod, never its volume claim, then `after` with the same words.
3. To take the others back too, one at a time, `nats-2` first and `nats-0` last, step 2 for each. Before each, `steer` the lowest-numbered member on 2.14, if the member about to move is not the last one there.

A member that does not start on 2.12.15 goes forward again: set the server's tag to `2.14.11-alpine` in the same place, and step 2 with that version.
To go on in either direction later, set the tag to where you are going, and step 2 for each member that is not there; on the way to 2.14, `steer` and the last step of "The way there" as well.
`before` says no while the tag is not the version you name.

Put `rollingUpdate` back in a change of its own, and only when `after` says `YES` for all three: a pod that is not from the newest template would restart by itself.
