-- Symbols a price load asked Schwab for and did not get (market-data phase 68).
--
-- Until now one symbol without prices failed a load of 5,570, which hid what a real failure looks like. go-schwab-feed
-- sends a run's gaps in one message (prices.gaps on stream PRICES), go-market-store writes them here, and the load ends
-- well once it reads them back. Deploy order: this file, then the store, then the feed: a feed that finds no table
-- fails its load on any gap.
--
--   price_gaps            one row per symbol per run that did not get it; rows are only added
--   price_gaps_open       the gaps that still stand: listed, and no prices stored since
--   price_gaps_told       what the alerts PriceGapsOpened and PriceGapsStillOpen read
--   price_series_stopped  listed stocks Schwab answers for, whose bars ended 10 sessions or more before the others'
--
-- A gap is closed by the facts, not by a message: by a later complete fetch of its symbol, or by the symbol leaving
-- the exchanges' files.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.price_gaps (
  run_id      uuid        NOT NULL,
  source      text        NOT NULL CHECK (source <> ''),
  symbol      text        NOT NULL CHECK (symbol <> ''),
  outcome     text        NOT NULL CHECK (outcome <> ''),
  last_date   date,
  recorded_at timestamptz NOT NULL,
  stored_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (run_id, symbol)
);
CREATE INDEX IF NOT EXISTS price_gaps_by_symbol ON public.price_gaps (source, symbol, recorded_at);

CREATE OR REPLACE TRIGGER price_gaps_no_update BEFORE UPDATE ON public.price_gaps
  FOR EACH ROW EXECUTE FUNCTION public.price_no_update();
CREATE OR REPLACE TRIGGER price_gaps_no_delete BEFORE DELETE ON public.price_gaps
  FOR EACH STATEMENT EXECUTE FUNCTION public.price_no_delete();

-- A full fetch of no rows is no series (go-schwab-feed's servedFull), so it closes nothing.
-- The list is the newest complete run that holds both exchange files: a run is complete with the sources it was told to
-- read, and one without an exchange would end the gaps of its stocks.
CREATE OR REPLACE VIEW public.price_gaps_open AS
WITH list AS MATERIALIZED (
  SELECT r.run_id, r.snapshot_date FROM public.listing_snapshot_complete_runs r
   WHERE EXISTS (SELECT 1 FROM public.listing_snapshots x WHERE x.run_id = r.run_id AND x.snapshot_date = r.snapshot_date AND x.source = 'nasdaqlisted')
     AND EXISTS (SELECT 1 FROM public.listing_snapshots x WHERE x.run_id = r.run_id AND x.snapshot_date = r.snapshot_date AND x.source = 'otherlisted')
   ORDER BY r.snapshot_date DESC, r.completed_at DESC, r.run_id LIMIT 1
), latest AS (
  SELECT DISTINCT ON (g.source, g.symbol) g.source, g.symbol, g.outcome, g.last_date, g.recorded_at
    FROM public.price_gaps g ORDER BY g.source, g.symbol, g.recorded_at DESC, g.run_id
)
SELECT l.source, l.symbol, l.outcome, l.last_date, s.first_missed_at, l.recorded_at AS last_missed_at, s.runs, s.first_stored_at
  FROM latest l
  CROSS JOIN LATERAL (
    SELECT coalesce(max(f.completed_at), '-infinity') AS stored_at FROM public.price_fetches f
     WHERE f.source = l.source AND f.symbol = l.symbol AND f.status = 'complete'
       AND (f.kind = 'append' OR f.kind = 'full' AND f.row_count > 0)) p
  CROSS JOIN LATERAL (
    SELECT min(g.recorded_at) AS first_missed_at, min(g.stored_at) AS first_stored_at, count(*) AS runs FROM public.price_gaps g
     WHERE g.source = l.source AND g.symbol = l.symbol AND g.recorded_at > p.stored_at) s
 WHERE l.recorded_at > p.stored_at
   AND EXISTS (SELECT 1 FROM list JOIN public.listing_snapshots x ON x.run_id = list.run_id AND x.snapshot_date = list.snapshot_date
                WHERE x.symbol = l.symbol AND x.source IN ('nasdaqlisted', 'otherlisted'));

-- Each stage is shown for three hours and then ends, so that it is one message: Alertmanager repeats a warning that
-- stands every 4 hours. The hours count from when the row was stored, so a store that was down for a day still tells.
-- The gaps of one run are one row, and a stage without any has a row with 0, so that a missing
-- series means a broken reader.
CREATE OR REPLACE VIEW public.price_gaps_told AS
SELECT v.stage, coalesce(t.symbols, '') AS symbols, coalesce(t.n, 0) AS gaps
  FROM (VALUES ('opened', INTERVAL '0'), ('week', INTERVAL '7 days')) v(stage, after)
  LEFT JOIN LATERAL (
    SELECT count(*) AS n,
           array_to_string((array_agg(o.symbol ORDER BY o.symbol))[1:20], ', ')
             || CASE WHEN count(*) > 20 THEN ' and ' || count(*) - 20 || ' more' ELSE '' END AS symbols
      FROM public.price_gaps_open o
     WHERE o.first_stored_at <= now() - v.after AND o.first_stored_at > now() - v.after - INTERVAL '3 hours'
     GROUP BY o.first_stored_at) t ON true;

-- Against where most series end, not today: a series is brought up to date every few weeks, so between loads they all lag.
CREATE OR REPLACE VIEW public.price_series_stopped AS
WITH list AS MATERIALIZED (
  SELECT r.run_id, r.snapshot_date FROM public.listing_snapshot_complete_runs r
   WHERE EXISTS (SELECT 1 FROM public.listing_snapshots x WHERE x.run_id = r.run_id AND x.snapshot_date = r.snapshot_date AND x.source = 'nasdaqlisted')
     AND EXISTS (SELECT 1 FROM public.listing_snapshots x WHERE x.run_id = r.run_id AND x.snapshot_date = r.snapshot_date AND x.source = 'otherlisted')
   ORDER BY r.snapshot_date DESC, r.completed_at DESC, r.run_id LIMIT 1
), ends AS MATERIALIZED (
  SELECT s.symbol, f.last_date
    FROM (SELECT DISTINCT x.symbol FROM list JOIN public.listing_snapshots x ON x.run_id = list.run_id AND x.snapshot_date = list.snapshot_date
           WHERE x.source IN ('nasdaqlisted', 'otherlisted') AND x.security_class IN ('common', 'fund', 'bdc')
             AND x.is_etf IS NOT TRUE AND x.is_test_issue IS NOT TRUE) s
    CROSS JOIN LATERAL (SELECT max(f.last_date) AS last_date FROM public.price_fetches f
                         WHERE f.source = 'schwab' AND f.symbol = s.symbol AND f.status = 'complete' AND f.kind IN ('full', 'append')) f
   WHERE f.last_date IS NOT NULL
), most AS (
  SELECT percentile_disc(0.5) WITHIN GROUP (ORDER BY e.last_date) AS last_date FROM ends e
)
SELECT e.symbol, e.last_date, m.last_date AS others_last_date, n.sessions AS sessions_missing
  FROM ends e CROSS JOIN most m
  CROSS JOIN LATERAL (
    SELECT count(*) AS sessions FROM generate_series(1, m.last_date - e.last_date) i
     WHERE extract(isodow FROM e.last_date + i) < 6
       AND NOT EXISTS (SELECT 1 FROM public.nyse_closures c WHERE c.closed_on = e.last_date + i)) n
 WHERE e.last_date < m.last_date AND n.sessions >= 10
   AND NOT EXISTS (SELECT 1 FROM public.price_gaps_open o WHERE o.source = 'schwab' AND o.symbol = e.symbol);

-- A relation of one of these names made before by a role that may create here would have kept that owner.
DO $$
DECLARE bad text;
BEGIN
  SELECT string_agg(c.relname, ', ') INTO bad FROM pg_class c
   WHERE c.oid IN ('public.price_gaps'::regclass, 'public.price_gaps_open'::regclass, 'public.price_gaps_told'::regclass,
                   'public.price_series_stopped'::regclass)
     AND c.relowner <> current_user::regrole;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '078: % belongs to another role', bad;
  END IF;
END $$;

COMMENT ON TABLE public.price_gaps IS
'Used for: telling which listed stocks a price load did not get, without failing the load for them.
One row per symbol and run of `feed prices` that asked Schwab for it, twice, and took nothing. Rows are never changed. A run without gaps writes nothing. Whether a gap still stands: price_gaps_open.';
COMMENT ON COLUMN public.price_gaps.run_id IS 'the run of the load; its gaps came in one message';
COMMENT ON COLUMN public.price_gaps.source IS 'whose prices: schwab';
COMMENT ON COLUMN public.price_gaps.symbol IS 'spelled as in listing_snapshots (BRK.B)';
COMMENT ON COLUMN public.price_gaps.outcome IS 'why it was not taken, in the loader''s words: no_history, no_response, failed, short_refetch, refetch_disagrees and others';
COMMENT ON COLUMN public.price_gaps.last_date IS 'the last day its stored prices hold; null when it has none';
COMMENT ON COLUMN public.price_gaps.recorded_at IS 'when the run ended asking, by the loader''s clock';
COMMENT ON COLUMN public.price_gaps.stored_at IS 'when the database took it';
COMMENT ON VIEW public.price_gaps_open IS
'Used for: which listed stocks are without prices now, and since when.
One row per stock whose newest gap has no complete fetch after it and that is in the newest exchange files. A stock that leaves the files is no gap.';
COMMENT ON COLUMN public.price_gaps_open.outcome IS 'why the newest run did not take it';
COMMENT ON COLUMN public.price_gaps_open.last_date IS 'the last day its stored prices hold; null when it has none';
COMMENT ON COLUMN public.price_gaps_open.first_missed_at IS 'the first run that missed it since its last complete fetch';
COMMENT ON COLUMN public.price_gaps_open.last_missed_at IS 'the newest run that missed it';
COMMENT ON COLUMN public.price_gaps_open.runs IS 'how many runs missed it since its last complete fetch';
COMMENT ON COLUMN public.price_gaps_open.first_stored_at IS 'when the database took the first of them; the alerts count from it';
COMMENT ON VIEW public.price_gaps_told IS
'Used for: the alerts PriceGapsOpened and PriceGapsStillOpen: the stocks whose gap opened in the last three hours, and those whose gap opened seven days before that and still stands.';
COMMENT ON COLUMN public.price_gaps_told.stage IS 'opened, or week: seven days later';
COMMENT ON COLUMN public.price_gaps_told.symbols IS 'the stocks of one run, at most 20 by name; empty when there is none';
COMMENT ON COLUMN public.price_gaps_told.gaps IS 'how many they are';
COMMENT ON VIEW public.price_series_stopped IS
'Used for: a list to read by hand of stocks that are listed and whose prices ended, though Schwab answers for them: most are halted.
Nobody is told of these. Ended means 10 or more sessions before the day most series end on. Open gaps are not repeated here.';
COMMENT ON COLUMN public.price_series_stopped.last_date IS 'the last day its stored prices hold';
COMMENT ON COLUMN public.price_series_stopped.others_last_date IS 'the median of that day over the listed stocks, closed-end funds and business development companies that have prices';
COMMENT ON COLUMN public.price_series_stopped.sessions_missing IS 'NYSE sessions between the two';

-- 020's default privileges give the store every write. It writes prices as price_writer (migration 015), which
-- only adds; its login is a member of that role, so it can add here too, and nothing more.
REVOKE INSERT, UPDATE, DELETE ON public.price_gaps, public.price_gaps_open, public.price_gaps_told, public.price_series_stopped FROM marketstore;
GRANT SELECT, INSERT ON public.price_gaps TO price_writer;
GRANT SELECT ON public.price_gaps, public.price_gaps_open, public.price_series_stopped TO pricereader;
GRANT SELECT ON public.price_gaps_told TO pg_monitor;   -- CloudNativePG's exporter
