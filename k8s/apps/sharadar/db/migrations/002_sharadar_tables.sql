-- The licensed Sharadar tables (data-estate phase 3f; chalupa-brain
-- workstreams/data-estate/briefs/2026-12-sharadar-storage-design.md, section 3).
--
-- The table part is printed by py-ranking-rig's scripts/sharadar_load/tables.py, whose header explains
-- the shape (versions, retirements, sec_id, known-by columns). The loader there refuses a database whose
-- columns differ from that file.

-- CloudNativePG's managed roles make these; on a first sync its reconcile may not have run yet.
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['sharadar_loader', 'sharadar_checks', 'sharadar_derived'] LOOP
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('CREATE ROLE %I LOGIN', r);
    END IF;
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO %I', current_database(), r);
  END LOOP;
  -- The loader stages an update in temporary tables.
  EXECUTE format('GRANT TEMPORARY ON DATABASE %I TO sharadar_loader', current_database());
END $$;

SELECT migrations.create_restricted_schema('sharadar', 'sharadar_owner',
  ARRAY['sharadar_checks', 'sharadar_derived']::name[], ARRAY['sharadar_loader']::name[]);
-- The TimescaleDB extension's functions are in public, which PUBLIC may not use in this database
-- (templates/cluster.yaml); the owner calls create_hypertable below and compress_chunk at each load.
GRANT USAGE ON SCHEMA public TO sharadar_owner;
SET LOCAL ROLE sharadar_owner;
-- The set is append-only: a later table gives the loader SELECT and INSERT, not the function's
-- UPDATE and DELETE (the end of this file takes them off the tables made here).
ALTER DEFAULT PRIVILEGES IN SCHEMA sharadar REVOKE UPDATE, DELETE ON TABLES FROM sharadar_loader;

-- One row per pull, in the order loaded. `pull_no` is what every version's first_pull names.
CREATE TABLE sharadar.pulls (
  pull_no      integer PRIMARY KEY CHECK (pull_no > 0),
  pull         text NOT NULL UNIQUE,
  received_at  timestamptz NOT NULL,          -- the pull's download time, from its manifest
  tickers_pull text NOT NULL,                 -- the pull whose `tickers` mapped this one's symbols
  tickers_sha256 text NOT NULL,               -- that `tickers` file: one pull is never mapped by two
  manifest_sha256 text NOT NULL,
  files        jsonb NOT NULL CHECK (jsonb_typeof(files) = 'object' AND files <> '{}'),  -- {table: sha256} of every file it records
  verified_at  timestamptz                    -- set once every table of the pull is loaded; read no pull without it
);
-- One row per table loaded from a pull, written in the same transaction as its rows.
CREATE TABLE sharadar.pull_tables (
  pull_no     integer NOT NULL REFERENCES sharadar.pulls,
  table_name  text NOT NULL,
  file_sha256 text NOT NULL,
  file_rows   bigint NOT NULL,
  added       bigint NOT NULL,
  retired     bigint NOT NULL,
  unresolved  bigint NOT NULL,                -- rows whose ticker names no permaticker
  diff_sha256 text,                           -- the diff file's hash; null for a table's first load
  loaded_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (pull_no, table_name)
);
-- An order-free digest of each (security, year) as it stands after the last pull, for the large tables:
-- the next pull compares row by row only the groups whose digest changed.
CREATE TABLE sharadar.group_digests (
  table_name text NOT NULL,
  sec_id     bigint NOT NULL,
  year       smallint NOT NULL,
  rows       integer NOT NULL,
  digest     bytea NOT NULL,
  PRIMARY KEY (table_name, sec_id, year)
);

CREATE TABLE sharadar.tickers (
  "table" text NOT NULL,
  "permaticker" bigint NOT NULL,
  "ticker" text NOT NULL,
  "name" text,
  "exchange" text,
  "isdelisted" text,
  "category" text,
  "cusips" text,
  "siccode" bigint,
  "sicsector" text,
  "sicindustry" text,
  "famaindustry" text,
  "sector" text,
  "industry" text,
  "scalemarketcap" text,
  "scalerevenue" text,
  "relatedtickers" text,
  "currency" text,
  "location" text,
  "firstadded" date,
  "firstpricedate" date,
  "firstquarter" text,
  "secfilings" text,
  "companysite" text,
  "figi" text,
  "lastupdated" date,
  "lastpricedate" date,
  "lastquarter" text,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("table", "permaticker", "ticker", "first_pull")
);
CREATE TABLE sharadar.tickers_retired (
  "table" text NOT NULL,
  "permaticker" bigint NOT NULL,
  "ticker" text NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("table", "permaticker", "ticker", "first_pull")
);

CREATE TABLE sharadar.stocks (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "open" numeric,
  "high" numeric,
  "low" numeric,
  "close" numeric,
  "volume" numeric,
  "closeunadj" numeric,
  "vendor_updated" date,
  "known_at" timestamptz,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "date", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
SELECT create_hypertable('sharadar.stocks', 'date', chunk_time_interval => INTERVAL '1 year',
                         create_default_indexes => false);
COMMENT ON COLUMN sharadar.stocks.known_at IS 'The close of the trade date''s session in New York.';
CREATE TABLE sharadar.stocks_retired (
  "sec_id" bigint NOT NULL,
  "date" date NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "date", "first_pull")
);

CREATE TABLE sharadar.funds (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "open" numeric,
  "high" numeric,
  "low" numeric,
  "close" numeric,
  "volume" numeric,
  "closeunadj" numeric,
  "vendor_updated" date,
  "known_at" timestamptz,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "date", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
SELECT create_hypertable('sharadar.funds', 'date', chunk_time_interval => INTERVAL '1 year',
                         create_default_indexes => false);
COMMENT ON COLUMN sharadar.funds.known_at IS 'The close of the trade date''s session in New York.';
CREATE TABLE sharadar.funds_retired (
  "sec_id" bigint NOT NULL,
  "date" date NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "date", "first_pull")
);

CREATE TABLE sharadar.daily (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "ev" numeric,
  "evebit" numeric,
  "evebitda" numeric,
  "marketcap" numeric,
  "pb" numeric,
  "pe" numeric,
  "ps" numeric,
  "vendor_updated" date,
  "known_at" timestamptz,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "date", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
SELECT create_hypertable('sharadar.daily', 'date', chunk_time_interval => INTERVAL '1 year',
                         create_default_indexes => false);
COMMENT ON COLUMN sharadar.daily.known_at IS 'The close of the trade date''s session in New York.';
CREATE TABLE sharadar.daily_retired (
  "sec_id" bigint NOT NULL,
  "date" date NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "date", "first_pull")
);

CREATE TABLE sharadar.fundamentals (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "dimension" text NOT NULL,
  "date" date NOT NULL,
  "reportperiod" date NOT NULL,
  "calendardate" date,
  "fiscalperiod" text,
  "accoci" bigint,
  "assets" bigint,
  "assetsavg" bigint,
  "assetsc" bigint,
  "assetsnc" bigint,
  "assetturnover" numeric,
  "bvps" numeric,
  "capex" bigint,
  "cashneq" bigint,
  "cashnequsd" bigint,
  "cor" bigint,
  "consolinc" bigint,
  "currentratio" numeric,
  "de" numeric,
  "debt" bigint,
  "debtc" bigint,
  "debtnc" bigint,
  "debtusd" bigint,
  "deferredrev" bigint,
  "depamor" bigint,
  "deposits" bigint,
  "divyield" numeric,
  "dps" numeric,
  "ebit" bigint,
  "ebitda" bigint,
  "ebitdamargin" numeric,
  "ebitdausd" bigint,
  "ebitusd" bigint,
  "ebt" bigint,
  "eps" numeric,
  "epsdil" numeric,
  "epsusd" numeric,
  "equity" bigint,
  "equityavg" bigint,
  "equityusd" bigint,
  "ev" bigint,
  "evebit" bigint,
  "evebitda" numeric,
  "fcf" bigint,
  "fcfps" numeric,
  "fxusd" numeric,
  "gp" bigint,
  "grossmargin" numeric,
  "intangibles" bigint,
  "intexp" bigint,
  "invcap" bigint,
  "invcapavg" bigint,
  "inventory" bigint,
  "investments" bigint,
  "investmentsc" bigint,
  "investmentsnc" bigint,
  "liabilities" bigint,
  "liabilitiesc" bigint,
  "liabilitiesnc" bigint,
  "marketcap" bigint,
  "ncf" bigint,
  "ncfbus" bigint,
  "ncfcommon" bigint,
  "ncfdebt" bigint,
  "ncfdiv" bigint,
  "ncff" bigint,
  "ncfi" bigint,
  "ncfinv" bigint,
  "ncfo" bigint,
  "ncfx" bigint,
  "netinc" bigint,
  "netinccmn" bigint,
  "netinccmnusd" bigint,
  "netincdis" bigint,
  "netincnci" bigint,
  "netmargin" numeric,
  "opex" bigint,
  "opinc" bigint,
  "payables" bigint,
  "payoutratio" numeric,
  "pb" numeric,
  "pe" numeric,
  "pe1" numeric,
  "ppnenet" bigint,
  "prefdivis" bigint,
  "price" numeric,
  "ps" numeric,
  "ps1" numeric,
  "receivables" bigint,
  "retearn" bigint,
  "revenue" bigint,
  "revenueusd" bigint,
  "rnd" bigint,
  "roa" numeric,
  "roe" numeric,
  "roic" numeric,
  "ros" numeric,
  "sbcomp" bigint,
  "sgna" bigint,
  "sharefactor" numeric,
  "sharesbas" bigint,
  "shareswa" bigint,
  "shareswadil" bigint,
  "sps" numeric,
  "tangibles" bigint,
  "taxassets" bigint,
  "taxexp" bigint,
  "taxliabilities" bigint,
  "tbvps" numeric,
  "workingcapital" bigint,
  "vendor_updated" date,
  "known_on" date,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "dimension", "date", "reportperiod", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
SELECT create_hypertable('sharadar.fundamentals', 'date', chunk_time_interval => INTERVAL '10 years',
                         create_default_indexes => false);
COMMENT ON COLUMN sharadar.fundamentals.known_on IS 'The first session after the filing date (a filing may be accepted after the close). Null where the row has no known-by date.';
CREATE TABLE sharadar.fundamentals_retired (
  "sec_id" bigint NOT NULL,
  "dimension" text NOT NULL,
  "date" date NOT NULL,
  "reportperiod" date NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "dimension", "date", "reportperiod", "first_pull")
);

CREATE TABLE sharadar.actions (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "action" text NOT NULL,
  "name" text NOT NULL,
  "contraticker" text NOT NULL,
  "contraname" text NOT NULL,
  "value" numeric,
  "known_on" date,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("date", "action", "sec_id", "name", "contraticker", "contraname", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
COMMENT ON COLUMN sharadar.actions.known_on IS 'The effective date. Not an announcement date: when it was public is not known.';
CREATE TABLE sharadar.actions_retired (
  "date" date NOT NULL,
  "action" text NOT NULL,
  "sec_id" bigint NOT NULL,
  "name" text NOT NULL,
  "contraticker" text NOT NULL,
  "contraname" text NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("date", "action", "sec_id", "name", "contraticker", "contraname", "first_pull")
);

CREATE TABLE sharadar.sp500 (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "action" text NOT NULL,
  "name" text,
  "contraticker" text,
  "contraname" text,
  "note" text,
  "known_on" date,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("date", "action", "sec_id", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
COMMENT ON COLUMN sharadar.sp500.known_on IS 'The effective date. Not an announcement date: when it was public is not known.';
CREATE TABLE sharadar.sp500_retired (
  "date" date NOT NULL,
  "action" text NOT NULL,
  "sec_id" bigint NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("date", "action", "sec_id", "first_pull")
);

CREATE TABLE sharadar.events (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "eventcodes" text,
  "known_on" date,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "date", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
COMMENT ON COLUMN sharadar.events.known_on IS 'The first session after the filing date (a filing may be accepted after the close). Null where the row has no known-by date.';
CREATE TABLE sharadar.events_retired (
  "sec_id" bigint NOT NULL,
  "date" date NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "date", "first_pull")
);

CREATE TABLE sharadar.insiders (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "formtype" text NOT NULL,
  "ownername" text NOT NULL,
  "rownum" bigint NOT NULL,
  "officertitle" text,
  "isdirector" text,
  "isofficer" text,
  "istenpercentowner" text,
  "transactiondate" date,
  "securityadcode" text,
  "transactioncode" text,
  "sharesownedbeforetransaction" bigint,
  "transactionshares" bigint,
  "sharesownedfollowingtransaction" bigint,
  "transactionpricepershare" numeric,
  "transactionvalue" bigint,
  "securitytitle" text,
  "directorindirect" text,
  "natureofownership" text,
  "dateexercisable" date,
  "priceexercisable" numeric,
  "expirationdate" date,
  "known_on" date,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "date", "formtype", "ownername", "rownum", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
SELECT create_hypertable('sharadar.insiders', 'date', chunk_time_interval => INTERVAL '1 year',
                         create_default_indexes => false);
COMMENT ON COLUMN sharadar.insiders.known_on IS 'The first session after the filing date (a filing may be accepted after the close). Null where the row has no known-by date.';
CREATE TABLE sharadar.insiders_retired (
  "sec_id" bigint NOT NULL,
  "date" date NOT NULL,
  "formtype" text NOT NULL,
  "ownername" text NOT NULL,
  "rownum" bigint NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "date", "formtype", "ownername", "rownum", "first_pull")
);

CREATE TABLE sharadar.descriptions (
  "table" text NOT NULL,
  "indicator" text NOT NULL,
  "isfilter" text,
  "isprimarykey" text,
  "title" text,
  "description" text,
  "unittype" text,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("table", "indicator", "first_pull")
);
CREATE TABLE sharadar.descriptions_retired (
  "table" text NOT NULL,
  "indicator" text NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("table", "indicator", "first_pull")
);

CREATE TABLE sharadar.metrics (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" date NOT NULL,
  "beta1y" numeric,
  "beta5y" numeric,
  "dividendyieldforward" numeric,
  "dividendyieldtrailing" numeric,
  "high52w" numeric,
  "high5y" numeric,
  "low52w" numeric,
  "low5y" numeric,
  "ma200d" numeric,
  "ma200w" numeric,
  "ma50d" numeric,
  "ma50w" numeric,
  "price" numeric,
  "return1y" numeric,
  "return5y" numeric,
  "returnytd" numeric,
  "volume" bigint,
  "volumeavg1m" bigint,
  "volumeavg3m" bigint,
  "vendor_updated" date,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "date", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
SELECT create_hypertable('sharadar.metrics', 'date', chunk_time_interval => INTERVAL '1 year',
                         create_default_indexes => false);
CREATE TABLE sharadar.metrics_retired (
  "sec_id" bigint NOT NULL,
  "date" date NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "date", "first_pull")
);

CREATE TABLE sharadar.holdings (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "investorid" text NOT NULL,
  "securitytype" text NOT NULL,
  "date" date NOT NULL,
  "value" numeric,
  "units" numeric,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("sec_id", "investorid", "securitytype", "date", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
SELECT create_hypertable('sharadar.holdings', 'date', chunk_time_interval => INTERVAL '1 year',
                         create_default_indexes => false);
CREATE TABLE sharadar.holdings_retired (
  "sec_id" bigint NOT NULL,
  "investorid" text NOT NULL,
  "securitytype" text NOT NULL,
  "date" date NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("sec_id", "investorid", "securitytype", "date", "first_pull")
);

CREATE TABLE sharadar.holdings_ticker (
  "sec_id" bigint NOT NULL,
  "permaticker" bigint,
  "ticker" text NOT NULL,
  "date" text NOT NULL,
  "name" text,
  "shrholders" bigint,
  "cllholders" bigint,
  "putholders" bigint,
  "wntholders" bigint,
  "dbtholders" bigint,
  "prfholders" bigint,
  "fndholders" bigint,
  "undholders" bigint,
  "shrunits" numeric,
  "cllunits" numeric,
  "putunits" numeric,
  "wntunits" numeric,
  "dbtunits" numeric,
  "prfunits" numeric,
  "fndunits" numeric,
  "undunits" numeric,
  "shrvalue" numeric,
  "cllvalue" numeric,
  "putvalue" numeric,
  "wntvalue" numeric,
  "dbtvalue" numeric,
  "prfvalue" numeric,
  "fndvalue" numeric,
  "undvalue" numeric,
  "totalvalue" numeric,
  "percentoftotal" numeric,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("date", "sec_id", "first_pull"),
  CHECK (CASE WHEN permaticker IS NULL THEN sec_id < 0 ELSE sec_id = permaticker END)
);
CREATE TABLE sharadar.holdings_ticker_retired (
  "date" text NOT NULL,
  "sec_id" bigint NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("date", "sec_id", "first_pull")
);

CREATE TABLE sharadar.holdings_investor (
  "date" text NOT NULL,
  "investorid" text NOT NULL,
  "investorname" text,
  "shrholdings" bigint,
  "cllholdings" bigint,
  "putholdings" bigint,
  "wntholdings" bigint,
  "dbtholdings" bigint,
  "prfholdings" bigint,
  "fndholdings" bigint,
  "undholdings" bigint,
  "shrunits" numeric,
  "cllunits" numeric,
  "putunits" numeric,
  "wntunits" numeric,
  "dbtunits" numeric,
  "prfunits" numeric,
  "fndunits" numeric,
  "undunits" numeric,
  "shrvalue" numeric,
  "cllvalue" numeric,
  "putvalue" numeric,
  "wntvalue" numeric,
  "dbtvalue" numeric,
  "prfvalue" numeric,
  "fndvalue" numeric,
  "undvalue" numeric,
  "totalvalue" numeric,
  "percentoftotal" numeric,
  "received_at" timestamptz NOT NULL,
  "first_pull" integer NOT NULL,
  PRIMARY KEY ("date", "investorid", "first_pull")
);
CREATE TABLE sharadar.holdings_investor_retired (
  "date" text NOT NULL,
  "investorid" text NOT NULL,
  first_pull integer NOT NULL,
  retired_pull integer NOT NULL CHECK (retired_pull > first_pull),
  PRIMARY KEY ("date", "investorid", "first_pull")
);

-- The four `tickers` columns that move by design: a change in them alone is a row here, not a version.
CREATE TABLE sharadar.tickers_moving (
  "table" text NOT NULL,
  "permaticker" bigint NOT NULL,
  "ticker" text NOT NULL,
  "figi" text,
  "lastupdated" date,
  "lastpricedate" date,
  "lastquarter" text,
  pull integer NOT NULL,
  PRIMARY KEY ("table", "permaticker", "ticker", "pull")
);

RESET ROLE;

ALTER TABLE sharadar.stocks SET (timescaledb.compress, timescaledb.compress_segmentby = 'sec_id',
  timescaledb.compress_orderby = 'date');
ALTER TABLE sharadar.funds SET (timescaledb.compress, timescaledb.compress_segmentby = 'sec_id',
  timescaledb.compress_orderby = 'date');
ALTER TABLE sharadar.daily SET (timescaledb.compress, timescaledb.compress_segmentby = 'sec_id',
  timescaledb.compress_orderby = 'date');
ALTER TABLE sharadar.fundamentals SET (timescaledb.compress, timescaledb.compress_segmentby = '',
  timescaledb.compress_orderby = 'sec_id, dimension, reportperiod, date');
ALTER TABLE sharadar.insiders SET (timescaledb.compress, timescaledb.compress_segmentby = 'sec_id',
  timescaledb.compress_orderby = 'date, rownum');
ALTER TABLE sharadar.metrics SET (timescaledb.compress, timescaledb.compress_segmentby = 'sec_id',
  timescaledb.compress_orderby = 'date');
ALTER TABLE sharadar.holdings SET (timescaledb.compress, timescaledb.compress_segmentby = 'sec_id',
  timescaledb.compress_orderby = 'investorid, securitytype, date');

-- The loader compresses each year it has finished and, after an update, the chunks it touched. Only the
-- owner may compress, and no role may act as the owner, so this runs as the owner for the loader alone.
-- It compresses the chunks of one of the set's hypertables that end on or before p_before, and returns
-- how many it changed. There is no compression policy: the loader is the only writer.
CREATE FUNCTION sharadar.compress_before(p_table name, p_before date) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  -- The list first, so no chunk changes while the catalog is still being read.
  -- Status bits: 1 compressed, 2 unordered, 8 partial (rows written since).
  chunks regclass[] := ARRAY(
    SELECT s.chunk
    FROM (SELECT format('%I.%I', chunk_schema, chunk_name)::regclass AS chunk, range_start
          FROM timescaledb_information.chunks
          WHERE hypertable_schema = 'sharadar' AND hypertable_name = p_table
            AND range_end <= p_before::timestamptz) s
    CROSS JOIN LATERAL _timescaledb_functions.chunk_status(s.chunk) AS st(bits)
    WHERE st.bits & 1 = 0 OR st.bits & 10 <> 0
    ORDER BY s.range_start);
  c regclass;
BEGIN
  FOREACH c IN ARRAY chunks LOOP
    PERFORM public.compress_chunk(c);
  END LOOP;
  RETURN cardinality(chunks);
END
$fn$;
ALTER FUNCTION sharadar.compress_before(name, date) OWNER TO sharadar_owner;
REVOKE ALL ON FUNCTION sharadar.compress_before(name, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sharadar.compress_before(name, date) TO sharadar_loader;

-- Pulls are loaded one at a time, whole. The next one starts only when the last is verified, a verified
-- pull takes no more tables, and a pull is verified once every file its manifest records is loaded: what
-- the set answers as of a verified pull is then fixed, and numbers run on with no gap, so a rebuild gives
-- each pull its own again. The version tables carry no such trigger (200 million rows a load): the loader
-- counts each table's current rows against the file before it commits.
-- Every step takes one lock first, held to the commit. Only under READ COMMITTED does the statement after
-- the lock see what was committed before it, so no other isolation is let in.
CREATE FUNCTION sharadar.pull_lock() RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'pulls are written under READ COMMITTED only' USING ERRCODE = 'invalid_transaction_state';
  END IF;
  PERFORM pg_advisory_xact_lock(529004);
END $fn$;
CREATE FUNCTION sharadar.pull_is_next() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
  PERFORM sharadar.pull_lock();
  IF EXISTS (SELECT FROM sharadar.pulls WHERE verified_at IS NULL) THEN
    RAISE EXCEPTION 'the last pull is not verified' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.verified_at IS NOT NULL OR NEW.pull_no <> (SELECT coalesce(max(pull_no), 0) + 1 FROM sharadar.pulls) THEN
    RAISE EXCEPTION 'not the next pull' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $fn$;
CREATE TRIGGER pull_is_next BEFORE INSERT ON sharadar.pulls FOR EACH ROW EXECUTE FUNCTION sharadar.pull_is_next();
CREATE FUNCTION sharadar.pull_is_open() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
  PERFORM sharadar.pull_lock();
  IF NOT EXISTS (SELECT FROM sharadar.pulls WHERE pull_no = NEW.pull_no AND verified_at IS NULL
                 AND files ->> NEW.table_name = NEW.file_sha256) THEN
    RAISE EXCEPTION 'the pull is closed, or does not record this file' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $fn$;
CREATE TRIGGER pull_is_open BEFORE INSERT ON sharadar.pull_tables FOR EACH ROW EXECUTE FUNCTION sharadar.pull_is_open();
-- Marks a pull verified, and never back; the loader has no UPDATE on `pulls`. A pull verified already
-- stays as it is. The trigger above lets in only files the pull records, one row each (the key), so an
-- equal count is every one of them.
CREATE FUNCTION sharadar.verify_pull(p_pull_no integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
  PERFORM sharadar.pull_lock();
  IF EXISTS (SELECT FROM sharadar.pulls WHERE pull_no = p_pull_no AND verified_at IS NOT NULL) THEN
    RETURN;
  END IF;
  UPDATE sharadar.pulls p SET verified_at = now()
  WHERE pull_no = p_pull_no
    AND (SELECT count(*) FROM jsonb_object_keys(files)) = (SELECT count(*) FROM sharadar.pull_tables t WHERE t.pull_no = p.pull_no);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'the pull is not complete' USING ERRCODE = 'check_violation';
  END IF;
END $fn$;
REVOKE ALL ON FUNCTION sharadar.pull_lock(), sharadar.verify_pull(integer), sharadar.pull_is_next(), sharadar.pull_is_open() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sharadar.pull_lock(), sharadar.verify_pull(integer) TO sharadar_loader;

-- A version, a retirement and a load record are never changed or removed: the writer keeps INSERT and
-- SELECT everywhere, UPDATE and DELETE only on its own bookkeeping.
REVOKE UPDATE, DELETE ON ALL TABLES IN SCHEMA sharadar FROM sharadar_loader;
GRANT UPDATE, DELETE ON sharadar.group_digests TO sharadar_loader;
