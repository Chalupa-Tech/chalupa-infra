-- Explicit grants for grafana and marketstore in schema public, so their predefined read-all and
-- write-all roles can be removed without either losing a relation it uses (data-boundaries phase 2;
-- chalupa-brain workstreams/data-boundaries/briefs/2026-12-restricted-data-rule.md).
--
-- pg_read_all_data and pg_write_all_data reach every schema, so a restricted schema with explicit
-- grants would still be read by both logins. This file adds, in public only, what those two roles give
-- them today; a later migration and cluster.yaml remove the memberships. Until then this changes nothing
-- either login can do. scripts/ci-tests/timescaledb-migrations-db-test.sh checks that, with the
-- memberships gone, each holds exactly what a role with only read-all (grafana) or read-all and
-- write-all (marketstore) holds on every relation and sequence in public, less the private rows below.
--
-- Left out, from both: the forward log's private rows (migration 018). Row-level security with no
-- policy for either login already gives them no rows; revoking the grant states it twice.
--   kalshi_trade_log, kalshi_trade_results, operator_pick_entries, operator_pick_lines
--
-- Objects created later: the default privileges below cover tables and sequences created in public by
-- postgres (every migration), papertrader (EnsureSchema) and marketstore. A migration that creates an
-- object in public under another role's SET ROLE grants it explicitly.
-- A table created in a restricted schema gets none of them.

-- The predefined roles give USAGE on every schema whatever its ACL; public's USAGE for PUBLIC is not assumed.
GRANT USAGE ON SCHEMA public TO marketstore, grafana;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO marketstore;
-- pg_write_all_data gives UPDATE on sequences (enough for nextval) and pg_read_all_data SELECT; not USAGE.
GRANT SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO marketstore;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO grafana;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO grafana;

REVOKE ALL ON public.kalshi_trade_log, public.kalshi_trade_results, public.operator_pick_entries,
  public.operator_pick_lines FROM marketstore, grafana;

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO marketstore;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT SELECT, UPDATE ON SEQUENCES TO marketstore;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT ON TABLES TO grafana;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT ON SEQUENCES TO grafana;
-- The two roles that create objects in public at run time (papertrader's EnsureSchema, marketstore):
-- the same as postgres's, so a table either makes later is reached as read-all reached it.
ALTER DEFAULT PRIVILEGES FOR ROLE papertrader IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO marketstore;
ALTER DEFAULT PRIVILEGES FOR ROLE papertrader IN SCHEMA public GRANT SELECT, UPDATE ON SEQUENCES TO marketstore;
ALTER DEFAULT PRIVILEGES FOR ROLE papertrader IN SCHEMA public GRANT SELECT ON TABLES TO grafana;
ALTER DEFAULT PRIVILEGES FOR ROLE papertrader IN SCHEMA public GRANT SELECT ON SEQUENCES TO grafana;
ALTER DEFAULT PRIVILEGES FOR ROLE marketstore IN SCHEMA public GRANT SELECT ON TABLES TO grafana;
ALTER DEFAULT PRIVILEGES FOR ROLE marketstore IN SCHEMA public GRANT SELECT ON SEQUENCES TO grafana;
