# ranking-rig

The chart for the ranking rig (`Chalupa-Tech/py-ranking-rig`): its namespace's service account, volume, the suspended `rig-task` CronJob that `rig_job.py` copies into Jobs, the monthly CronJob (suspended until it has arguments) and a NetworkPolicy denying all ingress and egress.
How the Jobs are run, and what each one does, is in the rig's README.

## Known limits

Carried from the 2rb reviews (stopped at round 6 by the operator), for a later phase:

- The rig pods' affinity prefers the node of other rig pods, finished ones included, rather than the node the volume is attached to; a Job placed elsewhere waits for the attach within its deadline.
- `image-check-reusable.yml`'s secret scan reads gzip layers and refuses plain zstd ones, but does not walk the OCI index by media type, so a zstd layer that opens with a skippable frame would be left unread.
- The volume is not backed up: the counted ledger's copy is in the rig's Git repository, and the cache is rebuilt from free sources.
