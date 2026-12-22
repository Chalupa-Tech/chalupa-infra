-- Two layout flaws measured on the loaded database (data-estate phase 3w; chalupa-brain
-- workstreams/data-estate/briefs/2026-12-sharadar-database-audit.md). No row changes.
-- Apply it while no load and no comparison runs: the index build blocks writes to `actions`, and each chunk of
-- `metrics` is locked while it is rewritten. A lock not had in 30 s undoes all of it, and the Job tries again.

-- The rig reads `actions` for 50 securities at a time, and the key starts with the date: each read scanned the whole table.
CREATE INDEX actions_sec_id_date_idx ON sharadar.actions (sec_id, date);

-- `metrics` has one row a security a pull, so batches by security held one row each and made the table four
-- times larger. Batches now run across securities, as those of `fundamentals` do.
ALTER TABLE sharadar.metrics SET (timescaledb.compress, timescaledb.compress_segmentby = '',
  timescaledb.compress_orderby = 'sec_id, date');
-- A chunk keeps the settings it was compressed with until it is compressed again.
DO $$
DECLARE
  chunks regclass[] := ARRAY(
    SELECT format('%I.%I', chunk_schema, chunk_name)::regclass FROM timescaledb_information.chunks
    WHERE hypertable_schema = 'sharadar' AND hypertable_name = 'metrics' ORDER BY range_start);
  c regclass;
  before text := (SELECT count(*) || ':' || coalesce(sum(hashtextextended(m::text, 0)::numeric), 0) FROM sharadar.metrics m);
BEGIN
  FOREACH c IN ARRAY chunks LOOP
    PERFORM public.decompress_chunk(c, if_compressed => true);
    PERFORM public.compress_chunk(c);
  END LOOP;
  IF (SELECT count(*) || ':' || coalesce(sum(hashtextextended(m::text, 0)::numeric), 0) FROM sharadar.metrics m) <> before THEN
    RAISE EXCEPTION 'metrics: the rows changed';
  END IF;
END $$;
