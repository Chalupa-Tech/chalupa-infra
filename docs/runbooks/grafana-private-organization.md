# The private Grafana organization for account data

Grafana's main organization must not show the live account: in Grafana OSS any member of an organization, a Viewer included, can send any query to any datasource in it.
So the account's dashboard and the datasource behind it are in an organization of their own, `schwab-ddowell` (data-boundaries phase 5; the design and its sources are in chalupa-brain, `workstreams/data-boundaries/briefs/2026-12-grafana-account-data.md`).

## What is there

- Database login `grafana_schwab_ddowell` (timescaledb chart, `database.grafanaAccountUser`; migration 028): SELECT on `account_snapshots`, `position_snapshots`, `order_status_history`, `account_message_rejects`, `orders` and `transactions`, and nothing else.
- Its password: OpenBao `secret/data/schwab-ddowell/timescaledb/grafana_schwab_ddowell`, property `password`.
  Two readers: ExternalSecret `timescaledb-grafana-account-secret` in `schwab-ddowell` (CloudNativePG's managed role), and the Job below through `grafana-private-org-role` (Ansible, `openbao_setup`).
- Job `grafana-private-org-schwab-ddowell` in `observability`, after each Argo CD sync (`templates/grafana-private-org.yaml`, script `files/grafana-private-org.sh`).
  It creates or updates the organization, its datasource `schwab-account`, its dashboard and its home page through Grafana's API, and fails if the datasource cannot connect.
- The dashboard is generated: `scripts/dashboards/internal/schwabaccount` to `files/private-orgs/schwab-account.json`.
  A change made in Grafana is overwritten by the next sync.

The Job exists because the organization cannot be provisioned from files: Grafana's provisioning returns an error when a file names an organization that does not exist, so a Grafana that lost its volume could not start.

## First seed (or a rebuilt OpenBao)

Write the value **before** the change reaches `main`: a managed role whose Secret is missing stops CloudNativePG's reconcile of every role.
It prints nothing but the version:

```bash
bash -c 'set -o pipefail; export BAO_ADDR=https://openbao.chalupatech.com; openssl rand -hex 24 | tr -d "\n" | bao kv put secret/schwab-ddowell/timescaledb/grafana_schwab_ddowell password=- >/dev/null && bao kv metadata get secret/schwab-ddowell/timescaledb/grafana_schwab_ddowell | grep -E "current_version|updated_time"'
```

## Rotate

1. Run the seed command again.
2. Refresh the database's copy (otherwise within the hour):

   ```bash
   kubectl -n schwab-ddowell annotate externalsecret timescaledb-grafana-account-secret force-sync=$(date +%s) --overwrite
   ```

3. Sync the `observability` application in Argo CD: the Job writes the new value to the datasource and waits until it connects.
   Grafana needs no restart.

## When the Job fails

`kubectl -n observability logs job/grafana-private-org-schwab-ddowell` ends with `FAIL:` and the reason; no secret is printed.

- `the OpenBao role ... not ready`: `deploy-infra` has not written the role yet; sync again when it has finished.
- `HTTP 401`: the admin password in OpenBao is not the one in Grafana's database.
- `has id N, but org_mapping and ORG_ID say M`: Grafana was rebuilt and numbered the organization differently; correct `grafanaPrivateOrg.id` and `org_mapping` together.
