-- The services' logins can read which migrations have run, so a service's update can wait for the one it needs
-- (platform phase 159: the PreSync Job of a chart with a needs.yaml, docs/deploy-needs.md).
--
-- They read the names and nothing else in this schema: not the checksums or times, and not the function that
-- creates restricted schemas (021 keeps EXECUTE from everyone). They cannot write: the table's row-level security
-- (files/migrate.sh) has this one policy, for SELECT. The migration Job is a superuser, which row-level security
-- does not hold.
--
-- The logins are the services' own. Grafana's are left out: nothing on a dashboard needs this. So is rig_reader:
-- what it reads is the ranking model's data, each relation with a page in docs/schema/market, and this is not. Named
-- one by one and not PUBLIC, so a login added later reads it only if a migration says so.
SET LOCAL search_path = pg_catalog, pg_temp;

GRANT USAGE ON SCHEMA migrations TO
  marketstore, papertrader, notify, pricereader, forward_log_writer, monthly_report, headline_tagger,
  sharadar_compare;
GRANT SELECT (name) ON migrations.schema_migrations TO
  marketstore, papertrader, notify, pricereader, forward_log_writer, monthly_report, headline_tagger,
  sharadar_compare;

DROP POLICY IF EXISTS read_applied ON migrations.schema_migrations;
CREATE POLICY read_applied ON migrations.schema_migrations FOR SELECT TO
  marketstore, papertrader, notify, pricereader, forward_log_writer, monthly_report, headline_tagger,
  sharadar_compare
  USING (true);
