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

Taking the access away is not a revert: CloudNativePG stops managing a role whose declaration is removed and leaves it as it was, the migration's grants stay, and the OpenBao policy and role are Ansible's. In this order:

1. Set the managed role to `ensure: absent` in the timescaledb chart (CloudNativePG drops the login), or `login: false`, and let it sync.
2. `SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'rig_reader';` as the database owner.
3. A new migration revoking the grants (`REVOKE ALL ON ... FROM rig_reader`), if the role is kept.
4. Delete `ranking-rig-role` and `ranking-rig-reader-policy` in OpenBao and remove them from `platform_setup.yml`, then `bao kv metadata delete secret/schwab-ddowell/timescaledb/rig_reader`.
5. Remove the ExternalSecrets and the SecretStore from the charts.
How the Jobs are run, and what each one does, is in the rig's README.

## Known limits

- `rig_reader` holds what every login role in the database holds by default (PUBLIC): it can read TimescaleDB's job views (`timescaledb_information.job_errors` lists failed background jobs' error text) and, in a transaction it sets read-write, create large objects; its default read-only transaction is not a privilege. It reads no account, order or position table (the migrations DB test checks the six relations it can SELECT). Revoking PUBLIC defaults is a change for every role, not this chart's.
- The rig's SecretStore reaches OpenBao by its in-cluster HTTP service and the rig connects with `sslmode=require` (encrypted, server not verified), as every other SecretStore and database client in the cluster does; verifying both is a platform change.

Carried from the 2rb reviews (stopped at round 6 by the operator), for a later phase:

- The rig pods' affinity prefers the node of other rig pods, finished ones included, rather than the node the volume is attached to; a Job placed elsewhere waits for the attach within its deadline.
- `image-check-reusable.yml`'s secret scan reads gzip layers and refuses plain zstd ones, but does not walk the OCI index by media type, so a zstd layer that opens with a skippable frame would be left unread.
- The NetworkPolicy is not enforced: the K3s servers run with `disable-network-policy` (`ansible/roles/k3s_config/templates/config.yaml.j2`, since #168), and in the 2rb live check a rig pod resolved DNS and connected out. Phase 2s gave the rig its first credential (`rig_reader`, read-only, free price and listing data) before enforcement, by the operator's choice (2026-12-09); the egress rule is written for when policies are enforced, a cluster-wide change for its own prompt, needed before licensed data reaches the cluster.
- The volume is not backed up: the counted ledger's copy is in the rig's Git repository, and the cache is rebuilt from free sources.
