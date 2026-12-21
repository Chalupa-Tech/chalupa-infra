-- What the weekly comparison with Sharadar counts (data-estate phase 3m; chalupa-brain data-estate brief
-- 2026-12-schwab-sharadar-reconciliation). 037 is market-data phase 54a's.
--
-- `derived` holds what has been released from a licensed set (data-boundaries brief 2026-12-restricted-data-rule,
-- section 6). It is not a restricted schema: what is in it may be read here. Its first table holds counts and nothing
-- that names a stock: the Job in namespace sharadar (py-ranking-rig scripts/sharadar_reconcile) reads both databases,
-- writes its counts here and its names beside the Sharadar data.
--
-- sharadar_compare is that Job's login here: the way counts leave the Sharadar boundary. It reads the two relations
-- the first two checks need and inserts into one table without a say in when a row was recorded. CloudNativePG's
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

-- Run again (a lost ledger), both statements find what they made. What another role made under these names is refused, and
-- so is a table without one of its rules: by name, since a later migration may have widened the word list.
CREATE SCHEMA IF NOT EXISTS derived;
REVOKE ALL ON SCHEMA derived FROM PUBLIC;
COMMENT ON SCHEMA derived IS 'Released from licensed sets: counts and statistics that name no stock.';

CREATE TABLE IF NOT EXISTS derived.sharadar_checks (
  run_id       uuid        NOT NULL,
  check_name   text        NOT NULL,
  measure      text        NOT NULL,
  grouping     jsonb       NOT NULL,                    -- what the securities counted have in common
  value        bigint      NOT NULL,
  -- Securities the count is over, as the program states it. At least 10: the derived-data brief, section 3.2 rule 2.
  population   bigint      NOT NULL,
  pull         integer     NOT NULL CONSTRAINT sharadar_checks_pull CHECK (pull > 0),   -- the newest verified Sharadar pull read
  compared_on  date        NOT NULL,                    -- the day both sides are compared as of
  code_version text        NOT NULL CONSTRAINT sharadar_checks_version CHECK (code_version ~ '^([0-9a-f]{40}|unknown)$'),
  recorded_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sharadar_checks_pkey PRIMARY KEY (run_id, measure, grouping),
  CONSTRAINT sharadar_checks_value CHECK (value BETWEEN 0 AND population),
  -- Above any number of securities either side lists, and below Sharadar's six-digit ids.
  CONSTRAINT sharadar_checks_population CHECK (population BETWEEN 10 AND 99999),
  -- Every text here but the commit is one of these words, so no ticker or name can be written, by a fault of the program or by hand.
  -- They are py-ranking-rig scripts/sharadar_reconcile/compare.py's VOCABULARY and measures: a new word is a migration.
  -- `fund` and `bdc` are market-data phase 54b's types, not live yet; a type of ours not listed is counted as `unknown`.
  CONSTRAINT sharadar_checks_words CHECK (
    check_name IN ('types', 'sp500')
    AND measure IN ('listed', 'joined', 'ambiguous', 'pair', 'type_differs', 'ours_only', 'sharadar_only',
                    'sharadar_ambiguous', 'on_both', 'watchlist_not_compared')
    AND jsonb_typeof(grouping) = 'object' AND grouping - ARRAY['types', 'ours', 'category', 'exchange', 'withheld'] = '{}'
    AND coalesce(grouping -> 'withheld' = 'true', true)
    AND coalesce(grouping ->> 'types' IN ('live', 'proposed'), NOT grouping ? 'types')
    AND coalesce(grouping ->> 'ours' IN ('common', 'preferred', 'warrant', 'unit', 'right', 'adr', 'etf', 'fund', 'bdc', 'other', 'unknown'), NOT grouping ? 'ours')
    AND coalesce(grouping ->> 'exchange' IN ('NYSE', 'NASDAQ', 'NYSEMKT', 'NYSEARCA', 'BATS', 'OTC', 'unknown'), NOT grouping ? 'exchange')
    AND coalesce(grouping ->> 'category' IN (
                               'Domestic Common Stock', 'Domestic Common Stock Primary Class',
                               'Domestic Common Stock Secondary Class', 'Domestic Common Stock Warrant',
                               'Domestic Preferred Stock', 'Canadian Common Stock',
                               'Canadian Common Stock Primary Class', 'Canadian Common Stock Secondary Class',
                               'Canadian Common Stock Warrant', 'Canadian Preferred Stock', 'ADR Common Stock',
                               'ADR Common Stock Primary Class', 'ADR Common Stock Secondary Class',
                               'ADR Common Stock Warrant', 'ADR Preferred Stock', 'ETF', 'CEF', 'ETN', 'ETD',
                               'ETMF', 'unknown'), NOT grouping ? 'category'))
);
CREATE INDEX IF NOT EXISTS sharadar_checks_by_check ON derived.sharadar_checks (check_name, recorded_at DESC);
DO $$ BEGIN
  IF EXISTS (SELECT FROM pg_namespace WHERE nspname = 'derived' AND pg_get_userbyid(nspowner) <> current_user)
     OR EXISTS (SELECT FROM pg_class WHERE oid = 'derived.sharadar_checks'::regclass AND pg_get_userbyid(relowner) <> current_user) THEN
    RAISE EXCEPTION '038: schema derived or its table sharadar_checks belongs to another role than %', current_user;
  END IF;
  IF (SELECT count(*) FROM pg_constraint WHERE conrelid = 'derived.sharadar_checks'::regclass AND convalidated AND conname IN (
        'sharadar_checks_pkey', 'sharadar_checks_value', 'sharadar_checks_population', 'sharadar_checks_pull', 'sharadar_checks_version',
        'sharadar_checks_words')) <> 6 THEN
    RAISE EXCEPTION '038: derived.sharadar_checks exists without the rules on what it holds';
  END IF;
END $$;
COMMENT ON TABLE derived.sharadar_checks IS
  'Counts of the weekly comparison of our data with Sharadar''s. One run_id is one run of one check, written in one transaction. Names are in the Sharadar database.';

GRANT USAGE ON SCHEMA derived TO sharadar_compare;
GRANT INSERT (run_id, check_name, measure, grouping, value, population, pull, compared_on, code_version)
  ON derived.sharadar_checks TO sharadar_compare;

GRANT SELECT ON public.listing_snapshots_latest, public.option_snapshots TO sharadar_compare;
-- A large object is storage any login could write, outside every table's rules. This database has none (2026-12-20), and the
-- Sharadar database is made without the right (its cluster.yaml).
REVOKE EXECUTE ON FUNCTION pg_catalog.lo_creat(integer), pg_catalog.lo_create(oid), pg_catalog.lo_from_bytea(oid, bytea) FROM PUBLIC;

-- PostgreSQL logs a refused row's values and the statement, and sessions read this database's log. For this login it logs
-- neither; only a superuser can set these two, so the Job cannot turn them back on.
ALTER ROLE sharadar_compare SET log_error_verbosity = 'terse';
ALTER ROLE sharadar_compare SET log_min_error_statement = 'panic';
ALTER ROLE sharadar_compare SET log_min_duration_statement = -1;
ALTER ROLE sharadar_compare SET log_statement = 'none';
-- The same bounds as rig_reader's (016), without read-only: it writes one table.
ALTER ROLE sharadar_compare SET statement_timeout = '300s';
ALTER ROLE sharadar_compare SET idle_in_transaction_session_timeout = '300s';
