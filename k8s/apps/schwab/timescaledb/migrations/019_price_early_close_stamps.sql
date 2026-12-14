-- Early-close stamps (market-data phase 37): a full fetch's price_daily row on an early-close day is
-- assumed known at that day's close, 13:00 New York (14:00 on the 1990 to 1992 exceptions), not 16:00.
-- go-market-store's models.CloseOf stamps new rows so from its phase-37 release; this file re-stamps the rows stored
-- before it, so py-ranking-rig's cutoff (exchange.cutoff, CUTOFF_RULE /2: an early close is cut at its
-- close) still sees an early-closing month's own bar (the Friday after Thanksgiving in 2008, 2013, 2019
-- and 2024). Apply it after the store's release is deployed: a row an older store writes later keeps 16:00.
--
-- Only assumed_known_at changes, and only on rows of a `full` fetch whose trade date is an early close
-- below and whose stamp is still that date's 16:00 New York; nothing is deleted, no other column or
-- table changes. Measured before writing (2026-12-14, read-only): 30,634 such rows, source schwab,
-- 977 symbols, 78 dates from 1990-12-24 to 2026-11-27; no append or raw_daily row on those dates.
-- append and raw_daily rows carry their receipt time and are not touched.
--
-- price_daily is never updated otherwise: price_daily_no_update (and price_daily_guard) sit on the
-- hypertable and on every chunk, so the update runs with session_replication_role = replica, set
-- LOCAL: every trigger is off for this transaction only, and on again at its commit or rollback.
-- An UPDATE on a compressed chunk decompresses the batches it touches (TimescaleDB 2.19); the
-- compression policy compresses them again.
--
-- The dates are py-ranking-rig's exchange.early_close sessions from 1990 to 2030, the same as
-- go-market-store's models.CloseHour (both repos test against one golden file, session_closes.csv).

SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '10s';

CREATE TEMPORARY TABLE early_closes (trade_date date PRIMARY KEY, close_hour integer NOT NULL) ON COMMIT DROP;
INSERT INTO early_closes (trade_date, close_hour) VALUES
  (DATE '1990-12-24', 14), (DATE '1991-12-24', 14), (DATE '1992-11-27', 14), (DATE '1992-12-24', 14),
  (DATE '1993-11-26', 13), (DATE '1994-11-25', 13), (DATE '1995-07-03', 13), (DATE '1995-11-24', 13),
  (DATE '1996-07-05', 13), (DATE '1996-11-29', 13), (DATE '1996-12-24', 13), (DATE '1997-07-03', 13),
  (DATE '1997-11-28', 13), (DATE '1997-12-24', 13), (DATE '1997-12-26', 13), (DATE '1998-11-27', 13),
  (DATE '1998-12-24', 13), (DATE '1999-11-26', 13), (DATE '1999-12-31', 13), (DATE '2000-07-03', 13),
  (DATE '2000-11-24', 13), (DATE '2001-07-03', 13), (DATE '2001-11-23', 13), (DATE '2001-12-24', 13),
  (DATE '2002-07-05', 13), (DATE '2002-11-29', 13), (DATE '2002-12-24', 13), (DATE '2003-07-03', 13),
  (DATE '2003-11-28', 13), (DATE '2003-12-24', 13), (DATE '2003-12-26', 13), (DATE '2004-11-26', 13),
  (DATE '2005-11-25', 13), (DATE '2006-07-03', 13), (DATE '2006-11-24', 13), (DATE '2007-07-03', 13),
  (DATE '2007-11-23', 13), (DATE '2007-12-24', 13), (DATE '2008-07-03', 13), (DATE '2008-11-28', 13),
  (DATE '2008-12-24', 13), (DATE '2009-11-27', 13), (DATE '2009-12-24', 13), (DATE '2010-11-26', 13),
  (DATE '2011-11-25', 13), (DATE '2012-07-03', 13), (DATE '2012-11-23', 13), (DATE '2012-12-24', 13),
  (DATE '2013-07-03', 13), (DATE '2013-11-29', 13), (DATE '2013-12-24', 13), (DATE '2014-07-03', 13),
  (DATE '2014-11-28', 13), (DATE '2014-12-24', 13), (DATE '2015-11-27', 13), (DATE '2015-12-24', 13),
  (DATE '2016-11-25', 13), (DATE '2017-07-03', 13), (DATE '2017-11-24', 13), (DATE '2018-07-03', 13),
  (DATE '2018-11-23', 13), (DATE '2018-12-24', 13), (DATE '2019-07-03', 13), (DATE '2019-11-29', 13),
  (DATE '2019-12-24', 13), (DATE '2020-11-27', 13), (DATE '2020-12-24', 13), (DATE '2021-11-26', 13),
  (DATE '2022-11-25', 13), (DATE '2023-07-03', 13), (DATE '2023-11-24', 13), (DATE '2024-07-03', 13),
  (DATE '2024-11-29', 13), (DATE '2024-12-24', 13), (DATE '2025-07-03', 13), (DATE '2025-11-28', 13),
  (DATE '2025-12-24', 13), (DATE '2026-11-27', 13), (DATE '2026-12-24', 13), (DATE '2027-11-26', 13),
  (DATE '2028-07-03', 13), (DATE '2028-11-24', 13), (DATE '2029-07-03', 13), (DATE '2029-11-23', 13),
  (DATE '2029-12-24', 13), (DATE '2030-07-03', 13), (DATE '2030-11-29', 13), (DATE '2030-12-24', 13)
;

DO $$
DECLARE
  n bigint;
BEGIN
  IF (SELECT count(*) FROM early_closes) <> 88 THEN
    RAISE EXCEPTION '019: expected the 88 early closes of 1990 to 2030';
  END IF;

  SET LOCAL session_replication_role = replica;
  UPDATE public.price_daily d
     SET assumed_known_at = (e.trade_date + make_time(e.close_hour, 0, 0)) AT TIME ZONE 'America/New_York'
    FROM early_closes e
   WHERE d.trade_date = e.trade_date
     AND d.assumed_known_at = (e.trade_date + TIME '16:00') AT TIME ZONE 'America/New_York'
     AND d.fetch_id IN (SELECT f.fetch_id FROM public.price_fetches f WHERE f.kind = 'full');
  GET DIAGNOSTICS n = ROW_COUNT;
  SET LOCAL session_replication_role = origin;

  IF EXISTS (SELECT 1 FROM public.price_daily d JOIN early_closes e USING (trade_date)
              WHERE d.assumed_known_at = (e.trade_date + TIME '16:00') AT TIME ZONE 'America/New_York'
                AND d.fetch_id IN (SELECT f.fetch_id FROM public.price_fetches f WHERE f.kind = 'full')) THEN
    RAISE EXCEPTION '019: a full-fetch row on an early close is still stamped 16:00';
  END IF;
  RAISE NOTICE '019: re-stamped % full-fetch rows on early-close dates', n;
END
$$;
