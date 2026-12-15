-- grafana and marketstore lose pg_read_all_data and pg_write_all_data (data-boundaries phase 2; chalupa-brain
-- workstreams/data-boundaries/briefs/2026-12-restricted-data-rule.md, section 4).
--
-- Those predefined roles give SELECT, and INSERT, UPDATE and DELETE, on every table and USAGE on every schema,
-- so a restricted schema with explicit grants would still be read by both logins. Migration 020 granted each
-- login, in public, exactly what the two roles gave it there, existing objects and later ones, less the forward
-- log's four private relations; scripts/ci-tests/timescaledb-migrations-db-test.sh checks that.
--
-- cluster.yaml no longer lists them in either login's inRoles, so CloudNativePG revokes them on its next
-- reconcile; this file revokes them too, so the order of the two does not matter. REVOKE of a membership that
-- is not held only warns.
REVOKE pg_read_all_data FROM grafana;
REVOKE pg_read_all_data, pg_write_all_data FROM marketstore;
