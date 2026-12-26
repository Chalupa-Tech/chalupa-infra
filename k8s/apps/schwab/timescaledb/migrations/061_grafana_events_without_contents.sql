-- The main Grafana organization's login stops reading what an event holds (market-data phase 44).
--
-- 020 gave that login every table in public. Each user of the organization can query the data source, and events holds
-- Kalshi's prices, soon with its settled trades and candles, which are for the operator's own Kalshi trading alone.
-- It keeps every other column, so a dashboard still counts events by source, type, symbol and time; the one panel on
-- them (schwab-trading, rows a day by source) reads nothing else. 052 did the same for the forward log.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

REVOKE ALL ON public.events, public.events_current FROM grafana;
GRANT SELECT (event_id, source, source_event_id, event_type, symbol, event_time, published_at, received_at, known_at,
              content_hash, supersedes)
  ON public.events, public.events_current TO grafana;

DO $$
BEGIN
  IF has_column_privilege('grafana', 'public.events', 'payload', 'SELECT')
     OR has_column_privilege('grafana', 'public.events_current', 'payload', 'SELECT') THEN
    RAISE EXCEPTION 'grafana still reads events.payload: through which role?';
  END IF;
END $$;
