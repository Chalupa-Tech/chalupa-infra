-- What the weekly comparison with Sharadar counts (data-estate phase 3m; chalupa-brain data-estate brief
-- 2026-12-schwab-sharadar-reconciliation). 037 is market-data phase 54a's.
--
-- `derived` holds what has been released from a licensed set (data-boundaries brief 2026-12-restricted-data-rule,
-- section 6). It is not a restricted schema: what is in it may be read here. Its first table holds counts and nothing
-- that names a stock: the Job in namespace sharadar (py-ranking-rig scripts/sharadar_reconcile) reads both databases,
-- writes its counts here and its names beside the Sharadar data.
--
-- sharadar_compare is that Job's login here: the way counts leave the Sharadar boundary. It reads the tables the
-- comparison needs, no account table, and inserts into one table without a say in when a row was recorded. CloudNativePG's
-- managed role (cluster.yaml) sets LOGIN, the connection limit and the password; as in 016, this file creates the role
-- without LOGIN if that reconcile has not run yet.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'sharadar_compare') THEN
    CREATE ROLE sharadar_compare NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

-- No IF NOT EXISTS: a schema or table of these names that something else made is refused, not adopted.
CREATE SCHEMA derived;
REVOKE ALL ON SCHEMA derived FROM PUBLIC;
COMMENT ON SCHEMA derived IS 'Released from licensed sets: counts and statistics that name no stock.';

CREATE TABLE derived.sharadar_checks (
  run_id       uuid        NOT NULL,
  check_name   text        NOT NULL CHECK (check_name ~ '^[a-z][a-z0-9_]{0,31}$'),
  measure      text        NOT NULL CHECK (measure ~ '^[a-z][a-z0-9_]{0,63}$'),
  -- The group counted, from the program's fixed words: a key it could name a stock under is refused here.
  grouping     jsonb       NOT NULL CHECK (jsonb_typeof(grouping) = 'object' AND grouping - ARRAY[
                             'types', 'ours', 'category', 'exchange', 'month', 'price_band', 'action', 'withheld'] = '{}'),
  value        bigint      NOT NULL,
  -- Securities the count is over. At least 10: the derived-data brief, section 3.2 rule 2.
  population   bigint      NOT NULL CHECK (population >= 10),
  pull         integer     NOT NULL CHECK (pull > 0),   -- the newest verified Sharadar pull read
  compared_on  date        NOT NULL,                    -- the day both sides are compared as of
  code_version text        NOT NULL CHECK (code_version ~ '^([0-9a-f]{40}|unknown)$'),
  recorded_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (run_id, measure, grouping),
  CONSTRAINT sharadar_checks_value CHECK (value >= 0)
);
CREATE INDEX sharadar_checks_by_check ON derived.sharadar_checks (check_name, recorded_at DESC);
COMMENT ON TABLE derived.sharadar_checks IS
  'Counts of the weekly comparison of our data with Sharadar''s. One run_id is one run of one check, written whole. Names are in the Sharadar database.';

GRANT USAGE ON SCHEMA derived TO sharadar_compare;
GRANT SELECT, INSERT (run_id, check_name, measure, grouping, value, population, pull, compared_on, code_version)
  ON derived.sharadar_checks TO sharadar_compare;

GRANT SELECT ON public.price_daily, public.price_fetches, public.price_fetches_complete, public.corporate_actions,
  public.listing_snapshots, public.listing_snapshot_complete_runs, public.securities, public.security_symbols,
  public.option_snapshots TO sharadar_compare;

-- The same bounds as rig_reader's (016), without read-only: it writes one table.
ALTER ROLE sharadar_compare SET statement_timeout = '300s';
ALTER ROLE sharadar_compare SET idle_in_transaction_session_timeout = '300s';
