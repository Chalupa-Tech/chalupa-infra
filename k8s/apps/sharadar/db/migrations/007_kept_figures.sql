-- The monthly figures a practice run keeps for the next one (data-estate phase 3zq; operator, 2026-12-30: in this
-- database, raw and derived columns in separate tables). py-ranking-rig's rig/kept.py writes and reads them.
--
-- A set of its own, as sharadar_findings is: the login that writes here can read and write nothing else, and
-- sharadar_rig, a trial's login, stays one that only reads.
--
-- Unlogged: every row can be made again from the schema `sharadar`, so a crash that empties these tables costs one
-- slower run, and a set of some three million rows writes no WAL beside the nightly update. All of them are, so
-- none is emptied alone.
--
-- `raw_` tables hold the vendor's values, or next to them. The others hold what we compute from them. Sharadar's
-- answer of 2026-12-11 does not name monthly returns or these features, so nothing here is open to a session: that
-- is a decision of its own, a table at a time (chalupa-brain 2026-12-sharadar-derived-data.md, section 6).

-- CloudNativePG's managed roles make it; its reconcile may not have run yet.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'sharadar_figures') THEN
    CREATE ROLE sharadar_figures LOGIN;
  END IF;
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO sharadar_figures', current_database());
END $$;

SELECT migrations.create_restricted_schema('sharadar_figures', 'sharadar_figures_owner',
  ARRAY[]::name[], ARRAY['sharadar_figures']::name[]);
SET LOCAL ROLE sharadar_figures_owner;
-- A set is written once and deleted whole, never changed.
ALTER DEFAULT PRIVILEGES IN SCHEMA sharadar_figures REVOKE UPDATE ON TABLES FROM sharadar_figures;

-- One row per kept set, in the same transaction as its rows in the tables below. They have no foreign key to it,
-- since checking one for each of three million rows would cost more than writing them: the trigger at the end
-- deletes them with their set.
CREATE UNLOGGED TABLE IF NOT EXISTS sharadar_figures.sets (
  set_no         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  kind           text NOT NULL CHECK (kind IN ('figures', 'endings')),
  content_sha256 text NOT NULL CHECK (content_sha256 ~ '^[0-9a-f]{64}$'),   -- of the rows: the same ones are kept once
  made_at        timestamptz NOT NULL DEFAULT now(),
  UNIQUE (kind, content_sha256)
);
-- What a run may be served a set for. One set has several: a trial files its figures under the pulls' list and under its pin.
CREATE UNLOGGED TABLE IF NOT EXISTS sharadar_figures.lookups (
  kind          text NOT NULL CHECK (kind IN ('figures', 'endings')),
  lookup_sha256 text NOT NULL CHECK (lookup_sha256 ~ '^[0-9a-f]{64}$'),   -- of what was asked, of which pulls, by which code
  set_no        bigint NOT NULL REFERENCES sharadar_figures.sets ON DELETE CASCADE,
  body          jsonb NOT NULL CHECK (jsonb_typeof(body) = 'object'),      -- that, and the hash each table's rows must give
  made_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (kind, lookup_sha256)
);
CREATE INDEX IF NOT EXISTS lookups_by_set ON sharadar_figures.lookups (set_no);
-- `row_no` is a row's place in its table, so the rows come back in the order they were hashed in.
CREATE UNLOGGED TABLE IF NOT EXISTS sharadar_figures.raw_month_levels (
  set_no bigint NOT NULL, row_no integer NOT NULL, symbol text, date date,
  median_dv double precision, last_close double precision, market_cap double precision, bad boolean, left_out boolean,
  level_at timestamptz, known_at timestamptz,
  PRIMARY KEY (set_no, row_no)
);
-- The one feature that is next to raw, apart from the rest of its row in `month_features` (the same set_no and row_no).
CREATE UNLOGGED TABLE IF NOT EXISTS sharadar_figures.raw_month_dollar_volume (
  set_no bigint NOT NULL, row_no integer NOT NULL, dollar_volume double precision,
  PRIMARY KEY (set_no, row_no)
);
CREATE UNLOGGED TABLE IF NOT EXISTS sharadar_figures.raw_delistings (
  set_no bigint NOT NULL, row_no integer NOT NULL, symbol text, day date, kind text, exchange text, paid double precision,
  PRIMARY KEY (set_no, row_no)
);
CREATE UNLOGGED TABLE IF NOT EXISTS sharadar_figures.month_returns (
  set_no bigint NOT NULL, row_no integer NOT NULL, symbol text, date date, series_at timestamptz, series_id text,
  ret double precision, known_at timestamptz,
  PRIMARY KEY (set_no, row_no)
);
CREATE UNLOGGED TABLE IF NOT EXISTS sharadar_figures.month_features (
  set_no bigint NOT NULL, row_no integer NOT NULL, symbol text, date date, series_at timestamptz, series_id text,
  momentum_12_1 double precision, high_52w double precision, volatility_1m double precision, illiquidity_12m double precision,
  book_to_market double precision, gross_profitability double precision, earnings_to_price double precision,
  cash_flow_to_price double precision, asset_growth double precision, net_share_issuance double precision,
  accruals double precision, operating_profitability double precision, known_at timestamptz,
  PRIMARY KEY (set_no, row_no)
);

-- Runs with the rights of whoever deletes the set.
CREATE OR REPLACE FUNCTION sharadar_figures.delete_rows_of_set() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
  DELETE FROM sharadar_figures.raw_month_levels WHERE set_no = OLD.set_no;
  DELETE FROM sharadar_figures.raw_month_dollar_volume WHERE set_no = OLD.set_no;
  DELETE FROM sharadar_figures.raw_delistings WHERE set_no = OLD.set_no;
  DELETE FROM sharadar_figures.month_returns WHERE set_no = OLD.set_no;
  DELETE FROM sharadar_figures.month_features WHERE set_no = OLD.set_no;
  RETURN NULL;
END $fn$;
CREATE OR REPLACE TRIGGER rows_go_with_their_set AFTER DELETE ON sharadar_figures.sets
  FOR EACH ROW EXECUTE FUNCTION sharadar_figures.delete_rows_of_set();
RESET ROLE;
