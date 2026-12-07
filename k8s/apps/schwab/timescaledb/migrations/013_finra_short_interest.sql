-- FINRA consolidated short interest (data-estate phase 1i5), written by go-market-store from the FINRA
-- stream; go-event-feed pulls it from FINRA's otcMarket group, dataset consolidatedShortInterest.
--
-- A separate table, with no value copied into any other table, so that a purge under FINRA's general
-- terms (clause 10.5) is one statement: DELETE FROM finra_short_interest. Stop the poller first (remove
-- the FINRA credential from go-event-feed, or POLLERS), let market-store-finra drain the FINRA stream,
-- and delete the FINRA_STATE bucket so nothing is treated as already stored. DROP TABLE needs CASCADE
-- for the view.
-- About 22,000 rows a settlement date, 24 dates a year, so roughly half a million rows a year: a plain
-- table, no hypertable. No retention policy: FINRA's window is rolling and the history cannot be re-fetched.
--
-- Every version of a row is kept. row_hash is the sha256 of the row's eight values (settlement date,
-- symbol, the three quantities, days to cover, revision flag, change percent), so a revised row has another
-- hash and is a new row; a repeat pull of an unchanged row inserts nothing (ON CONFLICT DO NOTHING).
-- received_at is when go-event-feed first got that version, not FINRA's publication date: a row first
-- pulled long after its settlement date is dated late. A backtest asks for rows with received_at <= t
-- and takes the newest per (settlement_date, symbol).
-- Known limit: a row that goes A, then B, then back to A keeps A's first received_at (the key is the
-- values' hash), so the newest-received_at rule shows B as the latest version. FINRA is not known to
-- revert a row; if it does, the key needs a sequence in it.
CREATE TABLE IF NOT EXISTS public.finra_short_interest (
  settlement_date        date        NOT NULL,
  symbol                 text        NOT NULL,   -- FINRA's symbolCode
  current_short_position  bigint,
  previous_short_position bigint,
  avg_daily_volume       bigint,
  days_to_cover          numeric,
  revision_flag          text,                   -- NULL when FINRA sent none
  change_percent         numeric,
  row_hash               text        NOT NULL,   -- 64 hex characters
  received_at            timestamptz NOT NULL,   -- first time this version reached us
  source                 text        NOT NULL,   -- finra.otcMarket.consolidatedShortInterest
  PRIMARY KEY (settlement_date, symbol, row_hash)
);

CREATE INDEX IF NOT EXISTS finra_short_interest_newest
  ON public.finra_short_interest (settlement_date, symbol, received_at DESC);

-- The current picture: the newest version of each (settlement_date, symbol). Two rows of one symbol
-- and date that arrive in one pull share received_at; the view then takes the smaller row_hash, so it
-- is stable but arbitrary (go-event-feed counts such repeats: eventfeed_finra_duplicate_rows_total).
CREATE OR REPLACE VIEW public.finra_short_interest_latest AS
  SELECT DISTINCT ON (settlement_date, symbol) *
  FROM public.finra_short_interest
  ORDER BY settlement_date, symbol, received_at DESC, row_hash;
