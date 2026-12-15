# Grafana's database password

The `grafana` role's password on the `market` database, and how Grafana's TimescaleDB datasource gets it.
Set up in platform phase-131; before it, the datasource held the value as a literal in git (chalupa-infra #296), so the value in that history is dead and `lint/check_datasource_secrets.py` fails a build that puts one back.

## Where it lives

- OpenBao `secret/data/schwab-ddowell/timescaledb/grafana`, property `password`.
  Its own path: a policy grants a path, and the parent path also holds `app_password`.
- Two readers, one value:
  - the timescaledb chart (`vault.grafanaSecretPath`): ExternalSecret `timescaledb-grafana-secret` in `schwab-ddowell`, which CloudNativePG's managed role for `grafana` reads (label `cnpg.io/reload`);
  - Grafana: SecretStore `grafana-timescaledb-store` and ExternalSecret `grafana-timescaledb-secret` in `observability`, read by the Grafana pod's own service account through `grafana-timescaledb-reader-role` (Ansible, `openbao_setup`).
- Grafana reads the Secret as the environment variable `GRAFANA_TIMESCALEDB_PASSWORD` (`grafana.envValueFrom`), and the datasource file says `password: ${GRAFANA_TIMESCALEDB_PASSWORD}`; Grafana expands it when it provisions the datasource.

## Rotate

A rotation needs a restart of Grafana.
Measured on 2026-12-15: after the value changed in OpenBao, both ExternalSecrets refreshed and the role took the new value, but the running Grafana pod kept the old one in its environment and failed to connect as soon as it opened a new connection.
(An open connection survives a password change, so a health check that passes straight after the change proves nothing.)
Nothing here restarts it for you: stakater/reloader is not deployed, and a Helm checksum cannot see a value that lives in OpenBao.

1. Write a new value (the operator; it prints nothing but the version):

   ```bash
   bash -c 'export BAO_ADDR=https://openbao.chalupatech.com; openssl rand -hex 24 | tr -d "\n" | bao kv put secret/schwab-ddowell/timescaledb/grafana password=- >/dev/null; bao kv metadata get secret/schwab-ddowell/timescaledb/grafana | grep -E "current_version|updated_time"'
   ```

2. Refresh both ExternalSecrets (otherwise within the hour):

   ```bash
   ts=$(date +%s)
   kubectl -n schwab-ddowell annotate externalsecret timescaledb-grafana-secret timescaledb-init-roles force-sync=$ts --overwrite
   kubectl -n observability annotate externalsecret grafana-timescaledb-secret force-sync=$ts --overwrite
   ```

3. Restart Grafana: `kubectl -n observability rollout restart deploy/observability-grafana`.
   It has a ReadWriteOnce volume and the `Recreate` strategy, so it is down for about a minute.
   Argo CD's `selfHeal` does not revert the restart annotation.
4. Check, without printing either value: the two Secrets have the same length and compare equal, `psql -U grafana` against the database accepts the new value and refuses the old, and `POST /api/datasources/uid/timescaledb/health` from inside the Grafana pod answers `Database Connection OK` after the restart.

The value of a role's password is the OpenBao value alone; a manual `ALTER ROLE` is overwritten by the managed role at its next reconcile.

## First seed (or a rebuilt OpenBao)

The Ansible role writes the policy and role, never the value.
Write the value before the observability app syncs: its ExternalSecret is sync-wave `-2`, so a missing value or role stops the sync with the old pod still running, and Argo CD stops retrying after five failures: refresh and start a sync by hand once the value is in.

## Known leftover

`secret/data/schwab-ddowell/timescaledb` still has a `grafana_password` property from before the move.
Nothing reads it, and its value stopped working with the 2026-12-15 rotation; removing it needs a read-modify-write of that path (`bao kv patch` cannot delete a key), which risks the other properties, so it is left in place.
