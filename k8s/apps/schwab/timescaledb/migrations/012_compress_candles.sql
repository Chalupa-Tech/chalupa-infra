-- Compress candles chunks older than 30 days (market-data phase 18). No data is dropped.
--
-- Why 30 days: the daily merge job rewrites 7 days of candles_1d, the hourly job 3 days and the
-- 5-minute job 1 day, so nothing of those windows may be compressed; 30 days leaves a month of slack.
-- The feed's nightly backfill reaches back to listing date (daily) and 300 days (intraday), but since
-- go-market-store v0.11.3 it sends only new or changed rows to the upsert, so an unchanged republish
-- neither locks nor decompresses a compressed chunk. A split, which re-adjusts history, does write
-- into compressed chunks (the batch is decompressed, the chunk turns partial) and the policy
-- recompresses it at its next run.
--
-- Segmentby and orderby follow the writers' and readers' predicates: the feed's upsert and the
-- warm-up reads pin symbol and frequency and a time range, and the unique index and
-- idx_candles_symbol_freq_time end in time. This is the setting the bootstrap SQL already gives a new cluster.
-- Live candles has compression switched on with no settings and no compressed chunk; settings can be
-- changed later and apply to chunks compressed afterwards.

-- A waiting ACCESS EXCLUSIVE lock makes every later reader and writer queue behind it, so give up
-- quickly: the sync then fails with nothing recorded for this file, and a new sync retries it.
SET LOCAL lock_timeout = '3s';

ALTER TABLE public.candles SET (
  timescaledb.compress,
  timescaledb.compress_segmentby = 'symbol, frequency',
  timescaledb.compress_orderby = 'time DESC'
);

-- This session is a superuser and the application roles can create in public, where the extension
-- lives. add_compression_policy takes an "any" argument, so a function of theirs with a more exact
-- signature would win a call resolved by name, whatever was checked just before. So: leave public
-- out of the search path, bind the call once in a function whose SQL body is parsed as it is
-- created, check which function it bound to, and only then run it. The wrapper is created and
-- dropped inside this file's transaction, so no other session ever sees it.
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE FUNCTION migrations.add_policy_30d(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '30 days'::interval, if_not_exists => true);
END;

DO $$
BEGIN
  -- Exactly one function is bound, and the timescaledb extension owns it.
  IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
        FROM pg_depend d
        LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
        LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
       WHERE d.classid = 'pg_proc'::regclass AND d.objid = 'migrations.add_policy_30d(regclass)'::regprocedure
         AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
    RAISE EXCEPTION 'add_compression_policy did not resolve to the timescaledb function: refusing to run it';
  END IF;
  PERFORM migrations.add_policy_30d('public.candles'::regclass);
  -- if_not_exists only warns and returns -1 when a policy with other arguments is already there, and
  -- it leaves a paused one paused, so check the result: exactly one compression job on candles, at
  -- 30 days (compared as an interval, whatever IntervalStyle wrote it), scheduled and not parked at
  -- infinity. Anything else (a stale shorter policy would compress chunks inside the 7-day window the
  -- merge jobs rewrite; a paused one would leave candles uncompressed) fails the file, and nothing is recorded.
  IF (SELECT count(*) FROM timescaledb_information.jobs
       WHERE proc_name = 'policy_compression' AND hypertable_schema = 'public' AND hypertable_name = 'candles')
     IS DISTINCT FROM 1
     OR NOT EXISTS (SELECT 1 FROM timescaledb_information.jobs
          WHERE proc_name = 'policy_compression' AND hypertable_schema = 'public' AND hypertable_name = 'candles'
            AND (config ->> 'compress_after')::interval = INTERVAL '30 days'
            AND scheduled AND next_start IS DISTINCT FROM 'infinity') THEN
    RAISE EXCEPTION 'candles must have exactly one compression policy, at 30 days and scheduled: fix it with alter_job or remove_compression_policy(''candles'') and apply this file again';
  END IF;
END $$;

DROP FUNCTION migrations.add_policy_30d(regclass);
