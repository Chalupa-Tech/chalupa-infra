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
| `queues.py check` | read-only: each queue's leaders and copies, and that every stream, every consumer and the metadata have a leader and two current followers, and each `/healthz` is ok; exits 1 when something is wrong, such as handled messages that are left, and 2 when it could not read them |
| `queues.py steer nats-2` | makes that member, which must run 2.14, lead every work queue's stream |

## The steps

1. `queues.py check` names nothing, or nothing but handled messages that an earlier try left: the last step clears those.
2. Merge the change that moves `nats-2`. Wait until it is Ready on the new version and `queues.py check` names nothing but handled messages.
3. `queues.py steer nats-2`, then `queues.py check`.
4. The same for `nats-1`, then `nats-0`. Before each merge, run `queues.py check`; after it, `steer nats-2` again if `nats-2` no longer leads.
5. `queues.py check` once more. If it says that a member still holds handled messages, restart that member, on the version it has, and one at a time when there are more, each after the check names nothing else: a 2.14 server deletes them when it starts, and the rehearsal does the same. Do not purge the queue: nothing outside the server says which messages were handled.

A member that is not back, or a stream without three current replicas, after ten minutes: stop, do not move the next one, and see "When a member does not come up".

## The way back

Change the server alone and leave the chart as it is: set `container.image.tag` to the old version in the values (`2.12.15-alpine` before 2.14.11), with `partition: 2`.
That moves `nats-2` alone back, whatever the others run.
CI accepts that change, and rehearses it.

When the members are healthy, `steer` the lowest-numbered member on 2.14 before the change and again after each move, as long as one runs 2.14: it is the last to leave it.
Then 1 and 0 as above, and `queues.py check` at the end.

Do this only with three healthy members: this change restarts the highest one first.

## When a member does not come up

Two members hold a majority of every stream, and one does not, so nothing else may restart.
Do not touch `partition`, and do not change the version alone: with one member down, either can restart a healthy one.
With the strategy `OnDelete` no pod restarts by itself, and a pod that is deleted comes back from the newest template.
This works for any member, at any point of the move:

1. `queues.py check --without nats-N`, with the member that failed, names nothing but handled messages: the other two carry every stream, consumer and the metadata between them. If it names more, stop: a restart could take NATS down.
2. Merge one change of `k8s/platform/nats/values.yaml` that sets these, and takes the `rollingUpdate` block out. All three images are the ones from before the move, since it may be a sidecar that fails. CI renders this block. No pod restarts. When the member failed on the way back, leave the tag of the program that failed out, so that it returns on the version it came from.

   ```yaml
   nats:
     container: {image: {tag: 2.12.15-alpine}}
     reloader: {image: {tag: 0.23.0}}
     promExporter: {image: {tag: 0.20.1}}
     statefulSet: {merge: {spec: {updateStrategy: {type: OnDelete, rollingUpdate: null}}}}
   ```

3. Wait until the cluster acts on it: `kubectl -n nats get statefulset nats -o jsonpath='{.metadata.generation} {.status.observedGeneration} {.spec.updateStrategy.type} {.status.updateRevision}'` shows the same number twice, `OnDelete`, and a revision that is new. Note the revision. Sooner, the next step would make the same pod again.
4. Delete the pod that failed, and never its volume claim. It comes back with the images of step 2, on its own data.
5. `kubectl -n nats get pods -l app.kubernetes.io/component=nats -L controller-revision-hash` shows it with every container ready and the revision of step 3, and `queues.py check` names nothing but handled messages.

Then find out why.
To take the other members back as well, `steer` as above and delete their pods one at a time, each after step 5.
To try the new version again, take the three tags out first, and go through steps 3 to 5 for one pod at a time, with `steer` after each as in "The steps", and its last step at the end.
Put `rollingUpdate` back in a change of its own, and only when all three pods are ready and show the StatefulSet's `updateRevision`: one that does not would restart by itself.
