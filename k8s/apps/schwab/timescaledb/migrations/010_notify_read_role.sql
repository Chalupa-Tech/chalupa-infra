-- go-notify's read-only role (notifications phase 2): SELECT on the five tables its morning message and
-- close summary read, and nothing else. No pg_read_all_data, no views, no write, no CREATE.
--   events             earnings dates, moved dates and results
--   orders             fills for the close summary
--   position_snapshots holdings (migration 009)
--   account_snapshots  account value, for each holding's weight (migration 009)
--   quotes             the previous trading day, from SPY's regular-session quote cadence
-- A grant on a hypertable covers its existing and future chunks.
--
-- CloudNativePG's managed role `notify` (cluster.yaml) sets LOGIN and the password. This file may run
-- before or after that reconcile, so it creates the role without LOGIN if it is missing; CloudNativePG
-- then adopts it.
-- CloudNativePG can create it between the check and the CREATE; that is the role this file wants.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'notify') THEN
    CREATE ROLE notify NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

GRANT SELECT ON public.events, public.orders, public.position_snapshots, public.account_snapshots, public.quotes TO notify;

-- A run is a few small queries; nothing it does should hold the 1Gi database for long.
ALTER ROLE notify SET statement_timeout = '30s';
