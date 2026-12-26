-- The main Grafana organization's login stops reading the payload of events (market-data phase 44).
--
-- 020 gave that login every table in public. Each user of the organization can query the data source, and events holds
-- Kalshi's prices, soon with its settled trades and candles, which are for the operator's own Kalshi trading alone.
-- It keeps every other column, so a dashboard still counts events by source, type, symbol and time; the one panel on
-- them (schwab-trading, rows a day by source) reads nothing else. 052 did the same for the forward log.
-- headlines_tagged (023) stays as it is: it holds Finnhub's headlines and nothing of Kalshi's.
-- The lock keeps out inserts, as in 033: a chunk one of them is making would copy the old grant and be missed by the
-- revoke. As in 045 the table and its chunks are locked at once or not at all, so a wait never stops the live events.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  FOR i IN 1..60 LOOP
    BEGIN
      LOCK TABLE public.events IN SHARE ROW EXCLUSIVE MODE NOWAIT;
      RETURN;
    EXCEPTION WHEN lock_not_available THEN
      PERFORM pg_sleep(1);
    END;
  END LOOP;
  RAISE EXCEPTION '061: events was in use for a minute: run the migration again';
END $$;

REVOKE ALL ON public.events, public.events_current FROM grafana;
GRANT SELECT (event_id, source, source_event_id, event_type, symbol, event_time, published_at, received_at, known_at,
              content_hash, supersedes)
  ON public.events, public.events_current TO grafana;

DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(r.t::text, ', ') INTO bad
    FROM (SELECT 'public.events'::regclass AS t UNION ALL SELECT 'public.events_current'::regclass
          UNION ALL SELECT public.show_chunks('public.events'::regclass)) r
   WHERE has_column_privilege('grafana', r.t, 'payload', 'SELECT');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'grafana still reads the payload of %: through which role?', bad;
  END IF;
END $$;
