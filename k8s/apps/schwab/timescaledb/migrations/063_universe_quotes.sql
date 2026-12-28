-- The bid and ask of every listed stock through the regular session (market-data phase 60): the price universe
-- (common stocks, closed-end funds, business development companies; no ADRs or preferred shares) and the watchlist. Written by
-- go-market-store's market-store-universe-quotes from stream QUOTES, which go-schwab-feed fills while its
-- UNIVERSE_QUOTES_INTERVAL is set. Schwab serves no quote history, so a pass not recorded is lost.
-- Contract: chalupa-brain workstreams/market-data/briefs/2026-12-quotes-for-every-stock.md.
--
--   universe_quotes        one stock's quote in one pass
--   universe_quote_passes  one pass over every listed stock, with its counts. In a whole pass whose rows (same
--                          pass_at and started_at) are as many as its published, a stock without a row had
--                          no quote that could be read
--
-- A table of its own and not public.quotes: that one has no key, holds the watchlist's 10-second rows, and is
-- read whole by the paper trader's start-up and the quote-to-candle jobs.
-- IF NOT EXISTS, so the file can run again (the migration suite replays migrations after clearing the ledger).
-- Deploy go-market-store's phase-60 release after this file and set the feed's interval after that.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.universe_quotes (
  symbol      text             NOT NULL,
  pass_at     timestamptz      NOT NULL,
  started_at  timestamptz      NOT NULL,
  bid         double precision,
  ask         double precision,
  bid_size    bigint,
  ask_size    bigint,
  last        double precision,
  volume      bigint,
  quote_time  timestamptz,
  trade_time  timestamptz,
  bid_mic     text,
  ask_mic     text,
  status      text,
  realtime    boolean,
  received_at timestamptz      NOT NULL,
  source      text             NOT NULL,
  PRIMARY KEY (symbol, pass_at, started_at)
);

CREATE TABLE IF NOT EXISTS public.universe_quote_passes (
  pass_at         timestamptz NOT NULL,
  source          text        NOT NULL,
  started_at      timestamptz NOT NULL,
  ended_at        timestamptz NOT NULL,
  asked           integer     NOT NULL,
  answered        integer     NOT NULL,
  published       integer     NOT NULL,
  requests        integer     NOT NULL,
  failed_requests integer     NOT NULL,
  whole           boolean     NOT NULL,
  stored_at       timestamptz NOT NULL,
  PRIMARY KEY (pass_at, started_at),
  CHECK (ended_at >= started_at),
  CHECK (published >= 0 AND answered >= published AND asked >= answered),
  CHECK (failed_requests >= 0 AND requests >= failed_requests),
  CHECK (NOT whole OR (failed_requests = 0 AND published = answered))
);

DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || pg_get_userbyid(c.relowner), ', ') INTO bad
    FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('universe_quotes', 'universe_quote_passes')
     AND pg_get_userbyid(c.relowner) <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
  -- The store's inserts need these keys for their ON CONFLICT.
  SELECT string_agg(k.tbl || ' without ' || k.def, ', ') INTO bad
    FROM (VALUES ('public.universe_quotes', 'PRIMARY KEY (symbol, pass_at, started_at)'),
                 ('public.universe_quote_passes', 'PRIMARY KEY (pass_at, started_at)')) k(tbl, def)
   WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c
                      WHERE c.conrelid = k.tbl::regclass AND c.contype = 'p' AND pg_get_constraintdef(c.oid) = k.def);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'a table is there without its key: %', bad;
  END IF;
END $$;

-- Compressed by stock. The two TimescaleDB functions take "any" arguments, so they are bound once with public
-- out of the search path, checked, run and dropped, as in 047 and 060.
CREATE FUNCTION migrations.make_hypertable_063(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.create_hypertable(target, 'pass_at'::name, chunk_time_interval => '7 days'::interval,
    create_default_indexes => false, if_not_exists => true);
END;

CREATE FUNCTION migrations.add_policy_063(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '3 days'::interval, if_not_exists => true);
END;

DO $$
DECLARE
  wrapper text;
BEGIN
  FOREACH wrapper IN ARRAY ARRAY['migrations.make_hypertable_063(regclass)', 'migrations.add_policy_063(regclass)'] LOOP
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
                  WHERE hypertable_schema = 'public' AND hypertable_name = 'universe_quotes') THEN
    PERFORM migrations.make_hypertable_063('public.universe_quotes'::regclass);
  END IF;
  -- A re-run must not try to change settings under compressed chunks.
  IF NOT (SELECT compression_enabled FROM timescaledb_information.hypertables
           WHERE hypertable_schema = 'public' AND hypertable_name = 'universe_quotes') THEN
    ALTER TABLE public.universe_quotes SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = 'symbol',
      timescaledb.compress_orderby = 'pass_at, started_at'
    );
  END IF;
  PERFORM migrations.add_policy_063('public.universe_quotes'::regclass);
END $$;

-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.make_hypertable_063(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.add_policy_063(regclass);

-- 020's default privileges give the store every write; it only appends. grafana keeps its SELECT.
REVOKE UPDATE, DELETE ON public.universe_quotes, public.universe_quote_passes FROM marketstore;

COMMENT ON TABLE public.universe_quotes IS
'Used for: what trading a stock costs (its bid-ask spread) by size of company and time of day; no reader yet.
The best bid and ask of one listed stock in one pass over all of them, in regular hours. Append-only; one row a stock a pass. Two copies of the feed can each take one pass during a release (two started_at): for one row a stock read DISTINCT ON (symbol, pass_at) ordered by started_at. The stocks are the price universe (no ADRs or preferred shares) and the watchlist. A stock missing from a whole pass (universe_quote_passes) had no quote that could be read, if that pass has as many rows here (by pass_at and started_at) as its published. Values are Schwab''s as sent: NULL is not sent, and a bid, ask or size of 0 is Schwab''s own 0 (nobody quoting). A quote can be old: compare quote_time with received_at. The spread is ask - bid only where both are above 0 and ask is not below bid.';
COMMENT ON COLUMN public.universe_quotes.symbol IS 'the stock, spelled as in listing_snapshots (BRK.B)';
COMMENT ON COLUMN public.universe_quotes.pass_at IS 'the pass''s own time on the clock, the same for every stock; the quote itself was read up to a minute or so later (received_at)';
COMMENT ON COLUMN public.universe_quotes.started_at IS 'when its pass started, as in universe_quote_passes: with pass_at it names the pass';
COMMENT ON COLUMN public.universe_quotes.bid IS 'best bid across exchanges, dollars; 0 is no bid';
COMMENT ON COLUMN public.universe_quotes.ask IS 'best ask across exchanges, dollars; 0 is no ask';
COMMENT ON COLUMN public.universe_quotes.bid_size IS 'shares wanted at the bid';
COMMENT ON COLUMN public.universe_quotes.ask_size IS 'shares offered at the ask';
COMMENT ON COLUMN public.universe_quotes.last IS 'last trade price, dollars';
COMMENT ON COLUMN public.universe_quotes.volume IS 'shares traded so far that day';
COMMENT ON COLUMN public.universe_quotes.quote_time IS 'when the bid or ask last changed, by Schwab';
COMMENT ON COLUMN public.universe_quotes.trade_time IS 'when the last trade was, by Schwab';
COMMENT ON COLUMN public.universe_quotes.bid_mic IS 'the exchange with the best bid (market identifier code)';
COMMENT ON COLUMN public.universe_quotes.ask_mic IS 'the exchange with the best ask';
COMMENT ON COLUMN public.universe_quotes.status IS 'Schwab''s word for the stock''s trading: Normal, Halted';
COMMENT ON COLUMN public.universe_quotes.realtime IS 'whether Schwab says the quote is real-time and not delayed';
COMMENT ON COLUMN public.universe_quotes.received_at IS 'when go-schwab-feed had Schwab''s answer; a value is known from then';
COMMENT ON COLUMN public.universe_quotes.source IS 'the Schwab registration it was read under';
COMMENT ON TABLE public.universe_quote_passes IS
'Used for: telling a stock that did not answer from a pass that did not run.
One pass over every listed stock. Append-only. Two rows with one pass_at are two copies of the feed during a release, each asking for every stock; started_at tells their quotes apart. The counts are what go-schwab-feed sent, not what was stored: compare published with the rows of universe_quotes that have its pass_at and started_at. No row for a time means nobody looked, or its message was lost.';
COMMENT ON COLUMN public.universe_quote_passes.pass_at IS 'the pass''s own time on the clock';
COMMENT ON COLUMN public.universe_quote_passes.source IS 'the Schwab registration it ran under';
COMMENT ON COLUMN public.universe_quote_passes.started_at IS 'when it started; its first request follows at once';
COMMENT ON COLUMN public.universe_quote_passes.ended_at IS 'when its last answer was handled';
COMMENT ON COLUMN public.universe_quote_passes.asked IS 'stocks asked for';
COMMENT ON COLUMN public.universe_quote_passes.answered IS 'stocks Schwab sent a quote for';
COMMENT ON COLUMN public.universe_quote_passes.published IS 'quotes sent to the store';
COMMENT ON COLUMN public.universe_quote_passes.requests IS 'requests the pass takes, a second try not counted';
COMMENT ON COLUMN public.universe_quote_passes.failed_requests IS 'of those, without a good answer: failed twice, answered for under 90% of its stocks twice, or not sent before the next pass was due or the session was over';
COMMENT ON COLUMN public.universe_quote_passes.whole IS 'no request failed and every quote received was sent to the store; stocks without a quote do not make it false';
COMMENT ON COLUMN public.universe_quote_passes.stored_at IS 'when go-market-store stored the row';
