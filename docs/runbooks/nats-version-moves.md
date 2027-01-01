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

`scripts/nats-upgrade-rehearsal/queues.py` deals with it, and the rehearsal runs the same script:

| Command | What it does |
|---|---|
| `queues.py check` | read-only: each queue's leaders and copies, and that every stream and consumer has a leader and two current followers; exits 1 when something is wrong, such as handled messages that are left, and 2 when it could not read them |
| `queues.py steer nats-2` | makes that member, which must run 2.14, lead every work queue's stream |

## The steps

1. `queues.py check` exits 0.
2. Merge the change that moves `nats-2`. Wait until it is Ready on the new version and `queues.py check` names nothing but handled messages.
3. `queues.py steer nats-2`, then `queues.py check`.
4. The same for `nats-1`, then `nats-0`. Before each merge, run `queues.py check`; after it, `steer nats-2` again if `nats-2` no longer leads.
5. `queues.py check` once more. If it says that a member still holds handled messages, restart that member alone, on the version it has: a 2.14 server deletes them when it starts, and the rehearsal does the same. Do not purge the queue: nothing outside the server says which messages were handled.

A member that is not back, or a stream without three current replicas, after ten minutes: stop, do not move the next one, and see "When a member does not come up".

## The way back

Change the server alone and leave the chart as it is: set `container.image.tag` to the old version in the values (`2.12.15-alpine` before 2.14.11), with `partition: 2`.
That moves `nats-2` alone back, whatever the others run.
CI accepts that change, and rehearses it.

When the members are healthy, `steer` the lowest-numbered member on 2.14 before the change and again after each move, as long as one runs 2.14: it is the last to leave it.
Then 1 and 0 as above, and `queues.py check` at the end.

Do this only with three healthy members: a change of the template restarts the highest one first.

## When a member does not come up

Two members hold a majority of every stream, and one does not, so nothing else may restart.
Do not change the template: with one member down, that would restart a healthy one.

The StatefulSet still knows the version it is leaving (`status.currentRevision`) until all three members are Ready on the new one, and makes a pod below `partition` from it.
So, when `nats-N` is the one that failed:

1. Merge `partition: N+1` and nothing else (3 for `nats-2`, 2 for `nats-1`, 1 for `nats-0`). No pod restarts.
2. Wait until the cluster has it: `kubectl -n nats get statefulset nats -o jsonpath='{.spec.updateStrategy.rollingUpdate.partition} {.status.currentRevision} {.status.updateRevision}'` shows N+1 and two different revisions. Sooner, or with one revision, the next step would make the same pod again.
3. Delete the pod `nats-N`, and never its volume claim. It comes back on the old version, on its own data.
4. `queues.py check` exits 0.

Then find out why before the next try.
Members that moved before it stay on the new version; to take them back as well, go through "The way back".
