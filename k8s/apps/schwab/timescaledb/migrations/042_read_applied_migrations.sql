-- go-market-store's login can read which migrations have run, so that service's update can wait for the ones it needs
-- (platform phase 159: the PreSync Job of a chart with a needs.yaml, docs/deploy-needs.md).
--
-- It reads the names and nothing else in this schema: not the checksums or times, and not the function that creates
-- restricted schemas (021 keeps EXECUTE from everyone). It cannot write: the table's row-level security
-- (files/migrate.sh) has this one policy, for SELECT. The migration Job is a superuser, which row-level security
-- does not hold.
--
-- One login and not all of them: the others have narrow grants on purpose and nothing of theirs waits yet. The
-- migration that comes with a service's first needs file adds its login, to the grants and to the policy.
SET LOCAL search_path = pg_catalog, pg_temp;

GRANT USAGE ON SCHEMA migrations TO marketstore;
GRANT SELECT (name) ON migrations.schema_migrations TO marketstore;

DROP POLICY IF EXISTS read_applied ON migrations.schema_migrations;
CREATE POLICY read_applied ON migrations.schema_migrations FOR SELECT TO marketstore USING (true);
