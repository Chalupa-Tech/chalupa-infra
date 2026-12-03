-- Compress paper_equity chunks older than 7 days (market-data phase 17). No data is dropped.
-- Its routine writer appends current rows; the manual backfill-equity tool can still write into
-- compressed chunks (ON CONFLICT DO NOTHING), and the policy recompresses what it touches.
--
-- paper_equity is created by go-paper-trader's own schema, so a fresh cluster does not have it yet
-- when this runs. There it is skipped, and this file is still recorded as applied: the trader's
-- schema has to add the policy for a fresh cluster.

-- A waiting ACCESS EXCLUSIVE lock makes every later reader and writer queue behind it, so give up
-- quickly: the sync then fails with nothing recorded for this file, and a new sync retries it.
SET LOCAL lock_timeout = '3s';

-- This session is a superuser and the application roles can create in public, where the extension
-- lives. add_compression_policy takes an "any" argument, so a function of theirs with a more exact
-- signature would win a call resolved by name, whatever was checked just before. So: leave public
-- out of the search path, bind the call once in a function whose SQL body is parsed as it is
-- created, check which function it bound to, and only then run it. The wrapper is created and
-- dropped inside this file's transaction, so no other session ever sees it.
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE FUNCTION migrations.add_policy_7d(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '7 days'::interval, if_not_exists => true);
END;

DO $$
BEGIN
  -- Exactly one function is bound, and the timescaledb extension owns it.
  IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
        FROM pg_depend d
        LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
        LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
       WHERE d.classid = 'pg_proc'::regclass AND d.objid = 'migrations.add_policy_7d(regclass)'::regprocedure
         AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
    RAISE EXCEPTION 'add_compression_policy did not resolve to the timescaledb function: refusing to run it';
  END IF;
  IF to_regclass('public.paper_equity') IS NULL THEN
    RAISE NOTICE 'paper_equity does not exist yet: not compressed';
    RETURN;
  END IF;
  IF NOT (SELECT compression_enabled FROM timescaledb_information.hypertables
           WHERE hypertable_schema = 'public' AND hypertable_name = 'paper_equity') THEN
    ALTER TABLE public.paper_equity SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = 'book_id',
      timescaledb.compress_orderby = 'time DESC'
    );
  END IF;
  PERFORM migrations.add_policy_7d('public.paper_equity'::regclass);
END $$;

DROP FUNCTION migrations.add_policy_7d(regclass);
