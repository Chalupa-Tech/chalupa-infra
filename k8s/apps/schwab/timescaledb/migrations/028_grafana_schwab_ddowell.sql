-- The private Grafana organization's login (data-boundaries phase 5; chalupa-brain
-- workstreams/data-boundaries/briefs/2026-12-restricted-data-rule.md, section 7): SELECT on the live
-- account's six tables, and nothing else. Grafana's main organization queries as `grafana`, which loses
-- these tables in a later migration, once no dashboard there reads them.
-- A grant on a hypertable covers its existing and future chunks.
--
-- CloudNativePG's managed role (cluster.yaml) sets LOGIN and the password. This file may run before or
-- after that reconcile, so it creates the role without LOGIN if it is missing; CloudNativePG then adopts it.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'grafana_schwab_ddowell') THEN
    CREATE ROLE grafana_schwab_ddowell NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

GRANT USAGE ON SCHEMA public TO grafana_schwab_ddowell;
GRANT SELECT ON public.account_snapshots, public.position_snapshots, public.order_status_history,
  public.account_message_rejects, public.orders, public.transactions TO grafana_schwab_ddowell;

-- A dashboard query must not run away with the database; the same limit as `grafana`.
ALTER ROLE grafana_schwab_ddowell SET statement_timeout = '30s';
ALTER ROLE grafana_schwab_ddowell SET default_transaction_read_only = on;
