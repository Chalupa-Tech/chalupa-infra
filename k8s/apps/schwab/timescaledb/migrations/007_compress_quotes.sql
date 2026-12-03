-- Compress quotes chunks older than 7 days (market-data phase 17). No data is dropped.
-- Its only routine writer appends current rows.
-- candles deliberately gets no policy: the feed backfill upserts history back to listing date every night.
-- quotes and paper_equity are separate files so that the lock on one is never held while waiting for the other.

-- This session is a superuser, and the application roles can create in public, where the extension
-- lives. add_compression_policy takes an "any" argument, so a function of theirs with the same name
-- and a more exact signature would win even a fully typed call and run as this superuser.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
              WHERE p.proname = 'add_compression_policy'
                AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
                                 WHERE d.classid = 'pg_catalog.pg_proc'::pg_catalog.regclass
                                   AND d.objid = p.oid AND d.deptype = 'e')) THEN
    RAISE EXCEPTION 'a function named add_compression_policy that no extension owns exists: refusing to call that name';
  END IF;
END $$;

-- quotes had compression switched on with no segmentby or orderby. No chunk is compressed yet.
ALTER TABLE public.quotes SET (
  timescaledb.compress,
  timescaledb.compress_segmentby = 'symbol',
  timescaledb.compress_orderby = 'time DESC'
);
SELECT public.add_compression_policy('public.quotes', INTERVAL '7 days', if_not_exists => true);
