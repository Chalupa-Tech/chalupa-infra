-- merge_quote_candles* send only new or changed candles to the upsert (market-data phase 17).
-- Before this, every run rewrote its whole window (1, 3 and 7 days), and those rewrites were
-- the main source of the database's WAL.
-- An ON CONFLICT ... DO UPDATE ... WHERE would not be enough: PostgreSQL locks every conflicting
-- row even when the WHERE is false, and the lock is itself written to WAL. So unchanged rows are
-- removed before the insert. The window bound on c.time keeps the lookup to recent chunks.
-- The jobs, their schedules and the functions' owner are unchanged.
-- It comes before the compression files (007, 008) so that it commits on its own.

CREATE OR REPLACE FUNCTION public.merge_quote_candles(job_id integer, config jsonb)
 RETURNS void
 LANGUAGE plpgsql
AS $function$
BEGIN
  INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source)
  SELECT q.time, q.symbol, q.frequency, q.open, q.high, q.low, q.close, q.volume, q.source
  FROM candles_from_quotes q
  WHERE q.time > now() - INTERVAL '1 day'
    AND NOT EXISTS (
      SELECT 1 FROM candles c
      WHERE c.time = q.time AND c.symbol = q.symbol AND c.frequency = q.frequency AND c.source = q.source
        AND c.time > now() - INTERVAL '1 day'
        AND (c.open, c.high, c.low, c.close, c.volume)
            IS NOT DISTINCT FROM (q.open, q.high, q.low, q.close, q.volume::bigint))
  ON CONFLICT (time, symbol, frequency, source) DO UPDATE SET
    open = EXCLUDED.open, high = EXCLUDED.high, low = EXCLUDED.low,
    close = EXCLUDED.close, volume = EXCLUDED.volume;
END;
$function$;

CREATE OR REPLACE FUNCTION public.merge_quote_candles_1h(job_id integer, config jsonb)
 RETURNS void
 LANGUAGE plpgsql
AS $function$
BEGIN
  INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source)
  SELECT q.time, q.symbol, q.frequency, q.open, q.high, q.low, q.close, q.volume, q.source
  FROM candles_1h q
  WHERE q.time > now() - INTERVAL '3 days'
    AND NOT EXISTS (
      SELECT 1 FROM candles c
      WHERE c.time = q.time AND c.symbol = q.symbol AND c.frequency = q.frequency AND c.source = q.source
        AND c.time > now() - INTERVAL '3 days'
        AND (c.open, c.high, c.low, c.close, c.volume)
            IS NOT DISTINCT FROM (q.open, q.high, q.low, q.close, q.volume::bigint))
  ON CONFLICT (time, symbol, frequency, source) DO UPDATE SET
    open = EXCLUDED.open, high = EXCLUDED.high, low = EXCLUDED.low,
    close = EXCLUDED.close, volume = EXCLUDED.volume;
END;
$function$;

CREATE OR REPLACE FUNCTION public.merge_quote_candles_1d(job_id integer, config jsonb)
 RETURNS void
 LANGUAGE plpgsql
AS $function$
BEGIN
  INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source)
  SELECT q.time, q.symbol, q.frequency, q.open, q.high, q.low, q.close, q.volume, q.source
  FROM candles_1d q
  WHERE q.time > now() - INTERVAL '7 days'
    AND NOT EXISTS (
      SELECT 1 FROM candles c
      WHERE c.time = q.time AND c.symbol = q.symbol AND c.frequency = q.frequency AND c.source = q.source
        AND c.time > now() - INTERVAL '7 days'
        AND (c.open, c.high, c.low, c.close, c.volume)
            IS NOT DISTINCT FROM (q.open, q.high, q.low, q.close, q.volume::bigint))
  ON CONFLICT (time, symbol, frequency, source) DO UPDATE SET
    open = EXCLUDED.open, high = EXCLUDED.high, low = EXCLUDED.low,
    close = EXCLUDED.close, volume = EXCLUDED.volume;
END;
$function$;
