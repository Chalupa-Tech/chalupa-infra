# The private Grafana organization for account data

Grafana's main organization must not show the live account: in Grafana OSS any member of an organization, a Viewer included, can send any query to any datasource in it.
So the account's dashboard and the datasource behind it are in an organization of their own, `schwab-ddowell` (data-boundaries phase 5; the design and its sources are in chalupa-brain, `workstreams/data-boundaries/briefs/2026-12-grafana-account-data.md`).

## What is there

- Database login `grafana_schwab_ddowell` (timescaledb chart, `database.grafanaAccountUser`; migration 028): SELECT on `account_snapshots`, `position_snapshots`, `order_status_history`, `account_message_rejects`, `orders` and `transactions`, and (migration 032) on `candles` and `movers`, so that the account can be seen beside its market data, and (migration 052) on the monthly page's views `forward_log_models_v`, `forward_log_ranking_v`, `forward_log_head_v` and `forward_log_record_v`, which leaves the operator's picks out, and (migrations 068, 069 and 073) on `forward_log_picks_v` and `volatility_fifth_history_v`, why each pick is where it is and how the stocks of its fifth of volatility turned out, on `forward_log_against_list_v` and `forward_log_page_against_list_v`, how the picks did against the whole list, on `forward_log_final_test_v`, where the final test stands, and on `forward_log_chance_v`, how far lists picked by chance strayed, and (migration 082) on `pick_checks_v`, whether the data behind each pick was checked, and (migration 083) on `simple_list_v`, a month's simple list, names and places. Nothing else.
- Its password: OpenBao `secret/data/schwab-ddowell/timescaledb/grafana_schwab_ddowell`, property `password`.
  Two readers: ExternalSecret `timescaledb-grafana-account-secret` in `schwab-ddowell` (CloudNativePG's managed role), and the Job below through `grafana-private-org-role` (Ansible, `openbao_setup`).
- Job `grafana-private-org-schwab-ddowell` in `observability`, after each Argo CD sync (`templates/grafana-private-org.yaml`, script `files/grafana-private-org.sh`).
  It creates or updates the organization, its two datasources (`schwab-account`, and the metrics store as `VictoriaMetrics`), its dashboards and its home page through Grafana's API, and fails if the datasource's login lacks SELECT on a table or view they read.
- The dashboards are generated: `scripts/dashboards/internal/schwabaccount` to `files/private-orgs/schwab-account.json` (the home page), and `scripts/dashboards/internal/monthlyranking` to `files/private-orgs/monthly-ranking.json`.
  The second is the page go-notify's monthly message links to (`monthly.pageUrl` in its chart, which names this organization's id): the month's whole ranking and the record, from the forward log.
  The main organization's login lost the forward log in migration 052.
  A change made in Grafana is overwritten by the next sync.

The Job exists because the organization cannot be provisioned from files: Grafana's provisioning returns an error when a file names an organization that does not exist, so a Grafana that lost its volume could not start.

## Who gets in, and as what

Grafana takes both from the login's OpenBao groups at each login (`org_mapping` in `k8s/platform/observability/values.yaml`):

| Group | Organization | Role | Members |
|---|---|---|---|
| `grafana-admin` | main (id 1) | Admin | ddowell, tbigelow |
| `grafana-schwab-ddowell` | `schwab-ddowell` (id 2) | Admin | ddowell |

A login in neither group is refused.
Members are the `login_groups` of `managed_users` in `ansible/inventory/group_vars/all/vars.yml`.
To add a group, merge the Ansible half first and the Grafana half when `deploy-infra` has finished: Argo CD applies Grafana's settings minutes after a merge, before the group exists.
A change takes effect at the next login; sign out of Grafana to get it.
To open the account's dashboard, switch organization in the menu at the top left.

**If nobody can log in:** open `https://grafana.chalupatech.com/login?disableAutoLogin=true` and log in as Grafana's own admin, whose name and password are at OpenBao `secret/platform/grafana/admin-password`.
The Job below logs in with the same password on every sync, so a password that has drifted shows there as `HTTP 401`; then reset Grafana's copy to OpenBao's, which a restart does not do: `grafana cli admin reset-admin-password` in the Grafana pod.
Then correct `org_mapping` or the groups.
Do not go back to `role_attribute_path: grafana_role`: it made every OpenBao login an Admin of the main organization, and OpenBao no longer sends that claim.

**To take someone's access away**, removing the group is not enough: a login that is refused changes nothing in Grafana, and open sessions go on.
After `deploy-infra` has run, log in as Grafana's own admin, open the user under Administration, Users and access, Users, remove the organization there and choose "Force logout from all devices".

## Who can read the account's data

- Members of the organization, through Grafana.
- Whoever holds Grafana's admin password: that login made the organization and is in it.
  OpenBao gives the password to the Grafana pod, to the `grafana-sa-mint-*` Jobs and to this Job, each by its service account, so whoever can create a pod in `observability` can have it too.
- Every pod in `schwab-ddowell`: its `default` service account reads `secret/data/schwab-ddowell/*` in OpenBao, this password included.
  Inside the tenant's namespace a login separates what can be done in the database, not who holds the passwords.
- Members of the main organization no longer see it in a dashboard, a metric or a table, since migration 033 and the drop rule on the feed's scrape (`k8s/apps/schwab/go-schwab-feed/templates/vmservicescrape.yaml`).
  The metrics store keeps 14 days, so values scraped before that change can be queried until two weeks after its merge.
  The feed's `/metrics` page still lists the figures inside the cluster, so an Admin of the main organization could read them by adding a datasource that fetches it: the main organization does not show the account, but its Admins are not locked out until the feed stops exporting it.
  The quote metrics name every symbol the feed follows, the held ones among them, without amounts.

## First seed (or a rebuilt OpenBao)

Write the value **before** the change reaches `main`: until it exists the timescaledb application's sync stops at the missing Secret, and nothing after it (the database, its logins, its migrations) is applied.
From a checkout of this repository, with your own `bao login`; it prints the length and the version, never the value:

```bash
python3 scripts/openbao/secret.py save secret/schwab-ddowell/timescaledb/grafana_schwab_ddowell password --generate
```

## Rotate

1. Run the seed command again with `--replace` added.
2. Refresh the database's copy (otherwise within the hour):

   ```bash
   kubectl -n schwab-ddowell annotate externalsecret timescaledb-grafana-account-secret force-sync=$(date +%s) --overwrite
   ```

3. Wait until the database has the new password: these two numbers are equal.

   ```bash
   kubectl -n schwab-ddowell get secret timescaledb-grafana-account-secret -o jsonpath='{.metadata.resourceVersion}{"\n"}'
   kubectl -n schwab-ddowell get cluster timescaledb -o jsonpath='{.status.managedRolesStatus.passwordStatus.grafana_schwab_ddowell.resourceVersion}{"\n"}'
   ```

   The old password has stopped working by then, so the dashboard is down until the next step has run.
4. Sync the `observability` application in Argo CD: the Job writes the new value to the datasource and waits until it can read the tables.
   Grafana needs no restart.

## When the Job fails

`kubectl -n observability logs job/grafana-private-org-schwab-ddowell` ends with `FAIL:` and the reason; no secret is printed.

- `the OpenBao role ... not ready`: `deploy-infra` has not written the role yet; sync again when it has finished.
- `the database login ... to read its tables: not ready`: a grant is missing, most often because a migration (028, 032, 052) has not run; no dashboard was updated. Look at the `timescaledb` application first, then sync `observability` again.
- `HTTP 401`: the admin password in OpenBao is not the one in Grafana's database.
- `has id N, but ORG_ID says M`: Grafana was rebuilt and numbered the organization differently; correct `grafanaPrivateOrg.id`, `org_mapping` and go-notify's `monthly.pageUrl` together.
  Do it before anyone logs in: until then `org_mapping` gives `grafana-schwab-ddowell` whatever organization has id M.
