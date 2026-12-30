-- Order books of open Kalshi company markets (market-data phase 44), written by go-market-store's
-- market-store-kalshi from stream KALSHI, which go-event-feed fills every 5 minutes. Kalshi serves no book
-- once a market has settled, so a book not recorded while it is open is lost.
-- Contract: chalupa-brain workstreams/market-data/briefs/2026-12-phase-44-kalshi-books-and-history.md.
--
--   kalshi_books        one saved book: saved when a best price moved, else hourly if anything in it changed
--   kalshi_book_sweeps  one look at every open market, whether or not a book was saved; without it a gap in
--                       the polling would read as "nothing changed"
--
-- For the operator's own Kalshi trading and nothing else (Kalshi's terms), so neither a model's role nor the
-- main Grafana reads them.
-- About 210,000 rows and 85 MB a day before compression (estimated from 7,950 books on 2026-12-26).
-- IF NOT EXISTS, so the file can run again (the migration suite replays migrations after clearing the ledger).
-- Deploy go-market-store's phase-44 release after this file and go-event-feed's KALSHI_BOOKS=true after that.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.kalshi_books (
  market_ticker text        NOT NULL,
  observed_at   timestamptz NOT NULL,
  sweep_id      uuid        NOT NULL,
  reason        text        NOT NULL CHECK (reason IN ('first', 'best_price', 'hourly')),
  yes_dollars   jsonb       NOT NULL CHECK (jsonb_typeof(yes_dollars) = 'array'),
  no_dollars    jsonb       NOT NULL CHECK (jsonb_typeof(no_dollars) = 'array'),
  received_at   timestamptz NOT NULL,
  PRIMARY KEY (market_ticker, observed_at)
);

CREATE TABLE IF NOT EXISTS public.kalshi_book_sweeps (
  sweep_id    uuid        PRIMARY KEY,
  started_at  timestamptz NOT NULL,
  ended_at    timestamptz NOT NULL,
  asked       integer     NOT NULL,
  returned    integer     NOT NULL,
  saved       integer     NOT NULL,
  whole       boolean     NOT NULL,
  received_at timestamptz NOT NULL,
  CHECK (ended_at >= started_at),
  CHECK (saved >= 0 AND returned >= saved AND asked >= returned),
  CHECK (NOT whole OR returned = asked)
);
CREATE INDEX IF NOT EXISTS kalshi_book_sweeps_started_idx ON public.kalshi_book_sweeps (started_at);

DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || pg_get_userbyid(c.relowner), ', ') INTO bad
    FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('kalshi_books', 'kalshi_book_sweeps')
     AND pg_get_userbyid(c.relowner) <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
  -- The store's inserts need these keys for their ON CONFLICT.
  SELECT string_agg(k.tbl || ' without ' || k.def, ', ') INTO bad
    FROM (VALUES ('public.kalshi_books', 'PRIMARY KEY (market_ticker, observed_at)'),
                 ('public.kalshi_book_sweeps', 'PRIMARY KEY (sweep_id)')) k(tbl, def)
   WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c
                      WHERE c.conrelid = k.tbl::regclass AND c.contype = 'p' AND pg_get_constraintdef(c.oid) = k.def);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'a table is there without its key: %', bad;
  END IF;
END $$;

-- Compressed by market: three days hold some 80 rows of each. The two TimescaleDB functions take "any"
-- arguments, so they are bound once with public out of the search path, checked, run and dropped, as in 047.
CREATE FUNCTION migrations.make_hypertable_060(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.create_hypertable(target, 'observed_at'::name, chunk_time_interval => '3 days'::interval,
    create_default_indexes => false, if_not_exists => true);
END;

CREATE FUNCTION migrations.add_policy_060(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '3 days'::interval, if_not_exists => true);
END;

DO $$
DECLARE
  wrapper text;
BEGIN
  FOREACH wrapper IN ARRAY ARRAY['migrations.make_hypertable_060(regclass)', 'migrations.add_policy_060(regclass)'] LOOP
    IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
          FROM pg_depend d
          LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
          LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
         WHERE d.classid = 'pg_proc'::regclass AND d.objid = wrapper::regprocedure
           AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
      RAISE EXCEPTION '% did not resolve to the timescaledb function: refusing to run it', wrapper;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM timescaledb_information.hypertables
                  WHERE hypertable_schema = 'public' AND hypertable_name = 'kalshi_books') THEN
    PERFORM migrations.make_hypertable_060('public.kalshi_books'::regclass);
  END IF;
  -- A re-run must not try to change settings under compressed chunks.
  IF NOT (SELECT compression_enabled FROM timescaledb_information.hypertables
           WHERE hypertable_schema = 'public' AND hypertable_name = 'kalshi_books') THEN
    ALTER TABLE public.kalshi_books SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = 'market_ticker',
      timescaledb.compress_orderby = 'observed_at'
    );
  END IF;
  PERFORM migrations.add_policy_060('public.kalshi_books'::regclass);
END $$;

-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.make_hypertable_060(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.add_policy_060(regclass);

-- 020's default privileges give the store every write and grafana SELECT; the store only appends.
REVOKE UPDATE, DELETE ON public.kalshi_books, public.kalshi_book_sweeps FROM marketstore;
REVOKE ALL ON public.kalshi_books, public.kalshi_book_sweeps FROM grafana;

COMMENT ON TABLE public.kalshi_books IS
'Used for: judging the operator''s own Kalshi trades (what depth was there); no reader yet, and no other use is allowed by Kalshi''s terms.
One order book of one open Kalshi company market, looked at every 5 minutes and saved when a best price moved, else hourly if anything in it changed. Append-only. The best prices of a market did not move between two of its rows if every look between them is whole (kalshi_book_sweeps) and all their books arrived: count the rows of each sweep_id against saved. Its deeper levels may have. A book with no bids can mean the market has closed: Kalshi then sends an empty book, and the list of open markets is up to an hour old.';
COMMENT ON COLUMN public.kalshi_books.market_ticker IS 'Kalshi''s market ticker (KXNVDAEPS-26Q4-1.25); the events table has its prices under the same ticker';
COMMENT ON COLUMN public.kalshi_books.observed_at IS 'when go-event-feed received the book from Kalshi';
COMMENT ON COLUMN public.kalshi_books.sweep_id IS 'the look it was read in (kalshi_book_sweeps)';
COMMENT ON COLUMN public.kalshi_books.reason IS 'why it was saved: first (first look since the feed started), best_price (a best bid moved), hourly (something else changed, and an hour had passed)';
COMMENT ON COLUMN public.kalshi_books.yes_dollars IS 'bids for yes: [price, contracts] pairs as Kalshi sent them, decimal text; an ask for yes is a bid for no at 1 minus its price';
COMMENT ON COLUMN public.kalshi_books.no_dollars IS 'bids for no, in the same form';
COMMENT ON COLUMN public.kalshi_books.received_at IS 'when go-market-store handled the message';
COMMENT ON TABLE public.kalshi_book_sweeps IS
'Used for: knowing whether a quiet stretch in kalshi_books was quiet or not looked at.
One look at the books of every open Kalshi company market, about every 5 minutes. Append-only. The counts are what go-event-feed sent, not what was stored. No row for a time means it is not known whether anybody looked.';
COMMENT ON COLUMN public.kalshi_book_sweeps.sweep_id IS 'the look''s id';
COMMENT ON COLUMN public.kalshi_book_sweeps.started_at IS 'when its first request was sent';
COMMENT ON COLUMN public.kalshi_book_sweeps.ended_at IS 'when its last answer was handled';
COMMENT ON COLUMN public.kalshi_book_sweeps.asked IS 'markets asked for';
COMMENT ON COLUMN public.kalshi_book_sweeps.returned IS 'markets whose book came back';
COMMENT ON COLUMN public.kalshi_book_sweeps.saved IS 'books go-event-feed sent from it; kalshi_books holds as many rows of this sweep_id unless one was refused';
COMMENT ON COLUMN public.kalshi_book_sweeps.whole IS 'every open market we knew of was asked for and came back, and the list of open markets was itself whole';
COMMENT ON COLUMN public.kalshi_book_sweeps.received_at IS 'when go-market-store handled the message';
