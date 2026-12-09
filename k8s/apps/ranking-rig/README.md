# ranking-rig

The chart for the ranking rig (`Chalupa-Tech/py-ranking-rig`): its namespace's service account, volume, the suspended `rig-task` CronJob that `rig_job.py` copies into Jobs, the monthly CronJob (suspended until it has arguments), and a NetworkPolicy allowing no ingress and egress only to the market database and DNS.

## The database credential (news-signals phase 2s)

Rig pods read the market database as `rig_reader` (migration 016 in the timescaledb chart: SELECT on the price and listing tables only), from `PGHOST` and the rest in the Job template and `PGPASSWORD` from the Secret `rig-reader-db`.
That Secret comes from the SecretStore `openbao-rig`, which logs in to OpenBao as this namespace's `ranking-rig` service account through the Kubernetes auth role `ranking-rig-role`, whose policy `ranking-rig-reader-policy` reads one path, `secret/data/schwab-ddowell/timescaledb/rig_reader`; the timescaledb chart gives CloudNativePG the same value for the managed role.
The policy and role are in `ansible/roles/openbao_setup/tasks/platform_setup.yml`.
The password is seeded once, by hand, before the timescaledb chart first syncs the role (a managed role whose Secret is missing stalls CloudNativePG's role reconcile):

```
openssl rand -hex 24 | tr -d "\n" | bao kv put secret/schwab-ddowell/timescaledb/rig_reader password=-
```

`PGPASSWORD` is optional in the pod, so a Job that reads no database dataset starts without it.
How the Jobs are run, and what each one does, is in the rig's README.

## Known limits

Carried from the 2rb reviews (stopped at round 6 by the operator), for a later phase:

- The rig pods' affinity prefers the node of other rig pods, finished ones included, rather than the node the volume is attached to; a Job placed elsewhere waits for the attach within its deadline.
- `image-check-reusable.yml`'s secret scan reads gzip layers and refuses plain zstd ones, but does not walk the OCI index by media type, so a zstd layer that opens with a skippable frame would be left unread.
- The NetworkPolicy is not enforced: the K3s servers run with `disable-network-policy` (`ansible/roles/k3s_config/templates/config.yaml.j2`, since #168), and in the 2rb live check a rig pod resolved DNS and connected out. Phase 2s gave the rig its first credential (`rig_reader`, read-only, free price and listing data) before enforcement, by the operator's choice (2026-12-09); the egress rule is written for when policies are enforced, a cluster-wide change for its own prompt, needed before licensed data reaches the cluster.
- The volume is not backed up: the counted ledger's copy is in the rig's Git repository, and the cache is rebuilt from free sources.
