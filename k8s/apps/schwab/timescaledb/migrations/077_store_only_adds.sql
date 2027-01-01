-- What we knew on a past day stays as it was stored, and we hear when earnings or sales forecasts stop coming (data-estate phase 28).
--
-- 1. The store's login could change and delete rows of eleven tables that its code only adds to, by the default privileges
--    of 020: tables made since 024 never gave it that. Of listing_snapshots a trigger refused the change, not the delete,
--    and of listing_snapshot_runs the delete only until the session says SET listing.allow_delete = on. (The price and
--    forward log tables refuse this login both; candles, orders, transactions and statement_concepts are updated.)
--    A test of a past day reads these rows as they were known then, so a changed row would change the answer without a
--    sign. events_current and listing_snapshot_complete_runs let it through as well: a view as simple as those takes an
--    UPDATE, and runs it with the rights of its owner.
--    The lock keeps out inserts, as in 061: a chunk one of them is making would copy the old grant and be missed by the
--    revoke. The tables are locked at once or not at all, so a wait never stops the live rows.
-- 2. Finnhub's calendar is the only place we store analysts' earnings and sales forecasts from, and it can lose a field
--    without a failed request: its poller would go on succeeding. It gives the present forecast only, so one missed is lost.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  FOR i IN 1..60 LOOP
    BEGIN
      LOCK TABLE public.events, public.option_snapshots, public.quotes, public.movers, public.finra_short_interest,
                 public.listing_snapshots, public.listing_snapshot_runs, public.account_snapshots, public.position_snapshots,
                 public.order_status_history, public.account_message_rejects
        IN SHARE ROW EXCLUSIVE MODE NOWAIT;
      RETURN;
    EXCEPTION WHEN lock_not_available THEN
      PERFORM pg_sleep(1);
    END;
  END LOOP;
  RAISE EXCEPTION '077: one of the tables was in use for a minute: run the migration again';
END $$;

REVOKE UPDATE, DELETE, TRUNCATE ON public.events, public.option_snapshots, public.quotes, public.movers, public.finra_short_interest,
  public.listing_snapshots, public.listing_snapshot_runs, public.account_snapshots, public.position_snapshots, public.order_status_history,
  public.account_message_rejects FROM marketstore;
REVOKE INSERT, UPDATE, DELETE ON public.events_current, public.finra_short_interest_latest, public.listing_snapshot_complete_runs FROM marketstore;

DO $$
DECLARE
  bad text;
  added regclass[] := ARRAY['public.events', 'public.option_snapshots', 'public.quotes', 'public.movers', 'public.finra_short_interest',
                            'public.listing_snapshots', 'public.listing_snapshot_runs', 'public.account_snapshots', 'public.position_snapshots',
                            'public.order_status_history', 'public.account_message_rejects'];
BEGIN
  SELECT string_agg(DISTINCT r.t::text, ', ') INTO bad
    FROM (SELECT unnest(added || ARRAY['public.events_current', 'public.finra_short_interest_latest', 'public.listing_snapshot_complete_runs']::regclass[]) AS t
          UNION ALL
          SELECT i.inhrelid::regclass FROM pg_inherits i WHERE i.inhparent = ANY (added)
          UNION ALL      -- where a compressed chunk keeps its rows: no child of anything
          SELECT s.compress_relid::regclass FROM pg_inherits i JOIN _timescaledb_catalog.compression_settings s ON s.relid = i.inhrelid
           WHERE i.inhparent = ANY (added) AND s.compress_relid IS NOT NULL) r
    JOIN pg_roles o ON pg_has_role('marketstore', o.oid, 'SET')      -- itself, and each role it can become
   WHERE has_any_column_privilege(o.oid, r.t, 'UPDATE') OR has_table_privilege(o.oid, r.t, 'DELETE, TRUNCATE');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '077: marketstore still changes rows of %: through which role?', bad;
  END IF;
END $$;

-- For EarningsForecastsStopped: how long since a calendar row with an earnings forecast, or one with a sales forecast,
-- whichever is longer ago. The FILTER keeps the read on (source, source_event_id): written as a WHERE, max() walks back
-- through 14 days of all events until it meets a forecast, seconds of reading at each scrape once they have stopped.
CREATE OR REPLACE VIEW public.earnings_forecast_age AS
SELECT extract(epoch FROM now() - least(coalesce(f.earnings_at, now() - INTERVAL '14 days'),
                                         coalesce(f.sales_at, now() - INTERVAL '14 days')))::float AS age_seconds,
       f.earnings_at, f.sales_at, f.row_at
  FROM (SELECT max(e.received_at) FILTER (WHERE jsonb_typeof(e.payload -> 'epsEstimate') = 'number') AS earnings_at,
               max(e.received_at) FILTER (WHERE jsonb_typeof(e.payload -> 'revenueEstimate') = 'number') AS sales_at,
               max(e.received_at) AS row_at
          FROM public.events e
         WHERE e.source = 'finnhub' AND e.event_type = 'earnings_scheduled'
           AND e.source_event_id >= 'earnings:' AND e.source_event_id < 'earnings;'
           AND e.received_at > now() - INTERVAL '14 days') f;

-- A view of this name made before by a role that may create here would have kept that owner.
DO $$
BEGIN
  IF (SELECT c.relowner FROM pg_class c WHERE c.oid = 'public.earnings_forecast_age'::regclass) <> current_user::regrole THEN
    RAISE EXCEPTION '077: public.earnings_forecast_age belongs to another role';
  END IF;
END $$;

COMMENT ON VIEW public.earnings_forecast_age IS
'Used for: the alert EarningsForecastsStopped: how long since a new or changed row of Finnhub''s calendar held an earnings forecast, or a sales forecast, whichever is longer ago (the forecast in it need not have changed: the question is whether Finnhub still gives it; one only inside payload.rows is not seen); 14 days when there was none in 14 days.';
COMMENT ON COLUMN public.earnings_forecast_age.age_seconds IS 'seconds since the older of the two; at most 14 days';
COMMENT ON COLUMN public.earnings_forecast_age.earnings_at IS 'when the newest row with an earnings forecast came; null when none did in 14 days';
COMMENT ON COLUMN public.earnings_forecast_age.sales_at IS 'when the newest row with a sales forecast came; null when none did in 14 days';
COMMENT ON COLUMN public.earnings_forecast_age.row_at IS 'when the newest calendar row came, with a forecast or without; null when none did in 14 days';

REVOKE INSERT, UPDATE, DELETE ON public.earnings_forecast_age FROM marketstore;
GRANT SELECT ON public.earnings_forecast_age TO pg_monitor;
