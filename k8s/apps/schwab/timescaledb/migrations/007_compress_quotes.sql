-- Compress quotes chunks older than 7 days (market-data phase 17). No data is dropped.
-- Its only routine writer appends current rows.
-- candles deliberately gets no policy: the feed backfill upserts history back to listing date every night.
-- quotes and paper_equity are separate files so that the lock on one is never held while waiting for the other.

-- A waiting ACCESS EXCLUSIVE lock makes every later reader and writer queue behind it, so give up
-- quickly: the sync then fails with nothing recorded for this file, and a new sync retries it.
SET LOCAL lock_timeout = '3s';

-- quotes had compression switched on with no segmentby or orderby. No chunk is compressed yet.
ALTER TABLE public.quotes SET (
  timescaledb.compress,
  timescaledb.compress_segmentby = 'symbol',
  timescaledb.compress_orderby = 'time DESC'
);

-- This session is a superuser, and the application roles can create in public, where the extension
-- lives. add_compression_policy takes an "any" argument, so a function of theirs with the same name
-- and a more exact signature would win even a fully typed call and run as this superuser.
-- The lock on pg_proc stops one being created between the check and the call.
DO $$
BEGIN
  LOCK TABLE pg_catalog.pg_proc IN SHARE MODE;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
              WHERE p.proname = 'add_compression_policy'
                AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                                 WHERE d.classid = 'pg_catalog.pg_proc'::pg_catalog.regclass
                                   AND d.objid = p.oid AND d.deptype = 'e')) THEN
    RAISE EXCEPTION 'a function named add_compression_policy that no extension owns exists: refusing to call that name';
  END IF;
  PERFORM public.add_compression_policy('public.quotes', INTERVAL '7 days', if_not_exists => true);
END $$;
