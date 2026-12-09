-- The ranking rig's read-only role (news-signals phase 2s; chalupa-brain data-estate brief
-- 2026-12-recommendation-system-design, sections 4.1, 4.2 and 4.5).
--
-- rig_reader is the login of the rig's database backend (Chalupa-Tech/py-ranking-rig, rig/dbbackend.py),
-- run as cluster Jobs in namespace ranking-rig. It reads exactly the tables that backend reads:
--   price_daily, price_fetches       price_series(symbol, as_of) runs as its caller, so it reads both
--   price_fetches_complete           the backend's view of complete fetches
--   corporate_actions
--   listing_snapshots                with listing_snapshot_complete_runs (complete runs only; the view
--   listing_snapshot_complete_runs   reads listing_snapshot_runs with its owner's rights)
-- and nothing else: no account, order, position, quote, event or forward-log table, no operator-pick
-- table, no *_latest or *_current view (the reader never reads them; brief 4.1), no pg_read_all_data,
-- no write, no CREATE. Account tables are never readable by rig_reader (brief 4.5); chalupa-infra's
-- scripts/ci-tests/timescaledb-migrations-db-test.sh checks the role's grants are exactly these.
--
-- What the role does not do: it separates the rig from account data, it does not keep a session out
-- (sessions can read every login's secret with the operator's token; brief 4.5).
--
-- CloudNativePG's managed role `rig_reader` (cluster.yaml) sets LOGIN, the connection limit and the
-- password; as in 010 and 015, this file creates the role without LOGIN if the reconcile has not yet.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'rig_reader') THEN
    CREATE ROLE rig_reader NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

GRANT SELECT ON public.price_daily, public.price_fetches, public.price_fetches_complete, public.corporate_actions,
  public.listing_snapshots, public.listing_snapshot_complete_runs TO rig_reader;

-- Reads only, whatever a client asks. A full-universe read of prices is the longest statement the rig
-- makes (one batch of 50 fetches' digests, or one stream of their rows); five minutes bounds a stuck one
-- on the 1Gi database, and an idle open transaction is closed after a minute.
ALTER ROLE rig_reader SET default_transaction_read_only = on;
ALTER ROLE rig_reader SET statement_timeout = '300s';
ALTER ROLE rig_reader SET idle_in_transaction_session_timeout = '60s';
