-- Compress quotes and paper_equity chunks older than 7 days (market-data phase 17). No data is dropped.
-- Every routine writer of the two tables appends current rows; the manual backfill-equity tool can still
-- write into compressed chunks (ON CONFLICT DO NOTHING), and the policy recompresses what it touches.
-- candles deliberately gets no policy: the feed backfill upserts history back to listing date every night.

-- quotes had compression switched on with no segmentby or orderby. No chunk is compressed yet.
ALTER TABLE quotes SET (
  timescaledb.compress,
  timescaledb.compress_segmentby = 'symbol',
  timescaledb.compress_orderby = 'time DESC'
);
SELECT add_compression_policy('quotes', INTERVAL '7 days', if_not_exists => true);

-- paper_equity is created by go-paper-trader's own schema, so a fresh cluster does not have it yet
-- when this runs. There it is skipped, and this file is still recorded as applied.
DO $$
BEGIN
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
  PERFORM public.add_compression_policy('public.paper_equity', INTERVAL '7 days', if_not_exists => true);
END $$;
