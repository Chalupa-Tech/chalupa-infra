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

-- This session is a superuser, and the application roles can create in public, where the extension
-- lives. add_compression_policy takes an "any" argument, so a function of theirs with the same name
-- and a more exact signature would win even a fully typed call and run as this superuser.
-- The lock on pg_proc stops one being created between the check and the call.
DO $$
BEGIN
  IF pg_catalog.to_regclass('public.paper_equity') IS NULL THEN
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
  LOCK TABLE pg_catalog.pg_proc IN SHARE MODE;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
              WHERE p.proname = 'add_compression_policy'
                AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                                 WHERE d.classid = 'pg_catalog.pg_proc'::pg_catalog.regclass
                                   AND d.objid = p.oid AND d.deptype = 'e')) THEN
    RAISE EXCEPTION 'a function named add_compression_policy that no extension owns exists: refusing to call that name';
  END IF;
  PERFORM public.add_compression_policy('public.paper_equity', INTERVAL '7 days', if_not_exists => true);
END $$;
