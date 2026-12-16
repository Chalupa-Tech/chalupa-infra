-- FINRA daily short-sale volume (market-data phase 43), written by go-market-store from the FINRA stream
-- (subject finra.short_volume); go-event-feed pulls it from FINRA's otcMarket group, dataset regShoDaily,
-- with the credential that serves consolidatedShortInterest (013).
--
-- FINRA's API serves a rolling year of trade dates (2025-12-16 to 2026-12-15 when read on 2026-12-16), so
-- every trading day not pulled leaves the API for good; the monthly files on finra.org go back further.
-- About 28,000 rows a trade date (one per symbol and reporting facility), 6,971,278 rows in the year read:
-- at finra_short_interest's 450 bytes a row that is about 3 GB a year. The hash is bytea and there is no
-- second index, to keep it smaller.
--
-- A separate table, with no value copied into any other table, so that a purge under FINRA's general
-- terms (clause 10.5) is one statement on the live table: DELETE FROM finra_short_volume (CNPG backups,
-- archived WAL and the B2 copy keep earlier rows until they expire, so a restore to a time before the purge
-- needs the DELETE again before the database serves). Stop the dataset first (set
-- feed.finraShortVolume false in go-event-feed's values, which sets FINRA_SHORT_VOLUME=false, and check
-- the pod that ran it is gone) and let market-store-finra drain the FINRA stream. To pull it all again
-- later, delete the regsho.* keys of the FINRA_STATE bucket and restart go-event-feed (it remembers recent
-- row versions in memory) before turning the dataset on.
--
-- Every version of a row is kept. row_hash is the sha256 of the row's seven values as FINRA sent them
-- (trade report date, symbol, short, short-exempt and total quantity, market code, reporting facility), so a
-- revised row has another hash and is a new row; a repeat pull of an unchanged row inserts nothing.
-- received_at is when go-event-feed first got that version, not FINRA's publication time: the first run
-- stamps a year of history with one run's times. A backtest asks for rows with received_at <= t.
-- A version is its content: a row that returns to values it held before is the earlier version again,
-- so it inserts nothing and keeps its first received_at; the view then still shows the newer values.
-- IF NOT EXISTS and OR REPLACE, so the file can run again on a database that has its relations (the
-- migration suite replays migrations after clearing the ledger). Ownership is checked after the DDL, in
-- the same transaction, so a relation of either name that another role made, before or while this runs,
-- aborts the file and records nothing rather than being adopted.
-- Names and operators resolve in pg_catalog only (as 007 and 008), so nothing a role that may create in
-- public has made can run with this migration's rights; every relation below is named with its schema.
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE TABLE IF NOT EXISTS public.finra_short_volume (
  trade_report_date   date        NOT NULL,
  symbol              text        NOT NULL,
  short_volume        numeric,
  short_exempt_volume numeric,
  total_volume        numeric,
  market_code         text,
  reporting_facility  text,
  row_hash            bytea       NOT NULL CHECK (length(row_hash) = 32),
  received_at         timestamptz NOT NULL,
  source              text        NOT NULL,
  PRIMARY KEY (trade_report_date, symbol, row_hash)
);

COMMENT ON TABLE public.finra_short_volume IS
  'FINRA Reg SHO daily short-sale volume (otcMarket/regShoDaily), one row per version of a symbol and reporting facility per trade date; append-only, every revision kept. Read the newest version through finra_short_volume_latest.';
COMMENT ON COLUMN public.finra_short_volume.trade_report_date IS 'tradeReportDate: the trading day the volume was executed (a New York date)';
COMMENT ON COLUMN public.finra_short_volume.symbol IS 'securitiesInformationProcessorSymbolIdentifier: the symbol as the SIP prints it';
COMMENT ON COLUMN public.finra_short_volume.short_volume IS 'shortParQuantity, shares: short sale and short sale exempt volume executed in regular hours, as FINRA sent it (six decimal places)';
COMMENT ON COLUMN public.finra_short_volume.short_exempt_volume IS 'shortExemptParQuantity, shares: short sale exempt volume executed in regular hours';
COMMENT ON COLUMN public.finra_short_volume.total_volume IS 'totalParQuantity, shares: all volume executed in regular hours reported to this facility';
COMMENT ON COLUMN public.finra_short_volume.market_code IS 'marketCode as FINRA sent it; NULL when it sent none';
COMMENT ON COLUMN public.finra_short_volume.reporting_facility IS 'reportingFacilityCode: NQTRF, NCTRF, NYTRF, ADF and the like; NULL when FINRA sent none';
COMMENT ON COLUMN public.finra_short_volume.row_hash IS 'sha256 of the seven values as FINRA sent them, joined with |; a revised row has another hash';
COMMENT ON COLUMN public.finra_short_volume.received_at IS 'first time go-event-feed received this version of the row; the value is known no earlier';
COMMENT ON COLUMN public.finra_short_volume.source IS 'finra.otcMarket.regShoDaily';

-- The newest version first seen of each symbol, facility and market code of a trade date. Two
-- rows of one key in one pull share received_at; the view then takes the smaller hash (stable, arbitrary).
CREATE OR REPLACE VIEW public.finra_short_volume_latest AS
  SELECT DISTINCT ON (trade_report_date, symbol, reporting_facility, market_code) *
  FROM public.finra_short_volume
  ORDER BY trade_report_date, symbol, reporting_facility, market_code, received_at DESC, row_hash;

COMMENT ON VIEW public.finra_short_volume_latest IS
  'Newest version, by when it was first received, of each (trade_report_date, symbol, reporting_facility, market_code) in finra_short_volume; a return to earlier values is not seen';

DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace
     AND r.rolname <> current_user
     AND c.relname IN ('finra_short_volume', 'finra_short_volume_latest');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
END $$;

-- 020's default privileges give the store every write and grafana SELECT; the store only appends.
REVOKE UPDATE, DELETE ON public.finra_short_volume FROM marketstore;
REVOKE INSERT, UPDATE, DELETE ON public.finra_short_volume_latest FROM marketstore;
