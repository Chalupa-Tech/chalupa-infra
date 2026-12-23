-- Puts back the 49 classes migration 037 corrected, for turning LISTING_TYPES_FROM_SOURCES off again (market-data phase 54a).
-- Typed by name again, each of the 49 would change kind and get a new security id. In this order:
--   1. pause the id job:  SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'assign_security_ids';
--   2. turn LISTING_TYPES_FROM_SOURCES off (listings.typesFromSources in k8s/apps/schwab/go-market-store/values.yaml),
--      merge, and check the new go-market-store pod runs with it
--   3. run this file as the superuser, in one transaction:  psql -1 -v ON_ERROR_STOP=1 -d market -f <this file>
--   4. after the next complete snapshot, before the job is turned on again, look for others the name types as another kind:
--      a security first listed while the switch was on is not among the 49.
--        WITH kind(class, k) AS (VALUES ('common', 'common'), ('fund', 'common'), ('bdc', 'common'), ('preferred', 'preferred'),
--                                       ('warrant', 'warrant'), ('unit', 'unit'), ('right', 'right'), ('adr', 'adr'))
--        SELECT y.symbol, s.security_id, s.security_class AS stored, l.security_class AS listed
--          FROM public.security_symbols y JOIN public.securities s USING (security_id)
--          JOIN public.listing_snapshots_latest l ON l.symbol = y.symbol AND l.source IN ('nasdaqlisted', 'otherlisted')
--           AND l.snapshot_date = (SELECT max(snapshot_date) FROM public.listing_snapshot_complete_runs)
--          JOIN kind a ON a.class = s.security_class JOIN kind b ON b.class = l.security_class
--         WHERE y.source = 'listing' AND y.valid_to IS NULL AND a.k <> b.k;
--   5. turn the job on again (scheduled => true)
-- It refuses while the job is on, and while a listing typed with the switch on is still to be read: the job would read it
-- after this file and give the 49 new ids. A row that no longer has the class 037 gave it is left and named in a notice.
--
-- To turn the switch on again later, 037 has to run again, and the ledger says it has: pause the job, delete its row
-- (DELETE FROM migrations.schema_migrations WHERE name = '037_security_classes_from_sources.sql'), merge the switch, sync the
-- timescaledb app, and see 037 recorded before the job is turned on.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';
DO $$
DECLARE
  other text;
  n int;
BEGIN
  IF EXISTS (SELECT 1 FROM timescaledb_information.jobs j WHERE j.proc_name = 'assign_security_ids' AND j.scheduled) THEN
    RAISE EXCEPTION 'undo 037: pause the job assign_security_ids first';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('assign_security_ids', 0));
  CREATE TEMP TABLE fix (security_id bigint PRIMARY KEY, symbol text NOT NULL, was text NOT NULL, now text NOT NULL) ON COMMIT DROP;
  -- 037's list; the migrations' database test compares the two.
  INSERT INTO fix VALUES
    (452, 'AKO.A', 'common', 'adr'), (453, 'AKO.B', 'common', 'adr'), (612, 'AMX', 'right', 'adr'), (885, 'ASR', 'common', 'adr'),
    (1215, 'BBVA', 'common', 'adr'), (1256, 'BCS', 'common', 'adr'), (1630, 'BNS', 'preferred', 'common'), (1667, 'BP', 'common', 'adr'),
    (2125, 'CCU', 'common', 'adr'), (2894, 'CYD', 'common', 'adr'), (3045, 'DEO', 'common', 'adr'), (3445, 'E', 'common', 'adr'),
    (3651, 'EMBJ', 'common', 'adr'), (4215, 'FFC', 'preferred', 'fund'), (4451, 'FMX', 'common', 'adr'), (4880, 'GGB', 'common', 'adr'),
    (5372, 'HDB', 'common', 'adr'), (5487, 'HMC', 'common', 'adr'), (5536, 'HPF', 'preferred', 'fund'), (5542, 'HPS', 'preferred', 'fund'),
    (5563, 'HSBC', 'common', 'adr'), (5778, 'IBN', 'common', 'adr'), (6036, 'ING', 'common', 'adr'), (6480, 'JPC', 'preferred', 'fund'),
    (6619, 'KEP', 'common', 'adr'), (6775, 'KT', 'common', 'adr'), (6883, 'LDP', 'preferred', 'fund'), (7815, 'MUFG', 'common', 'adr'),
    (8376, 'NVO', 'common', 'adr'), (8383, 'NVS', 'common', 'adr'), (9000, 'PFD', 'preferred', 'fund'), (9024, 'PFO', 'preferred', 'fund'),
    (9411, 'PSO', 'common', 'adr'), (9459, 'PUK', 'common', 'adr'), (9823, 'RDY', 'common', 'adr'), (9950, 'RIO', 'common', 'adr'),
    (9991, 'RLX', 'right', 'adr'), (10586, 'SID', 'common', 'adr'), (10653, 'SKM', 'common', 'adr'), (10813, 'SNN', 'common', 'adr'),
    (11021, 'SQM', 'common', 'adr'), (11118, 'STM', 'common', 'adr'), (11466, 'TGS', 'common', 'adr'), (11539, 'TKC', 'common', 'adr'),
    (11578, 'TM', 'common', 'adr'), (11871, 'TV', 'common', 'adr'), (12032, 'UMC', 'common', 'adr'), (12609, 'WDH', 'right', 'adr'),
    (12681, 'WIT', 'common', 'adr');
  SELECT string_agg(DISTINCT c.snapshot_date::text, ', ') INTO other
    FROM public.listing_snapshot_complete_runs c
   WHERE c.snapshot_date > coalesce((SELECT max(d.snapshot_date) FROM public.security_id_runs d), '-infinity'::date)
     AND EXISTS (SELECT 1 FROM public.listing_snapshots l JOIN fix f ON f.symbol = l.symbol
                  WHERE l.run_id = c.run_id AND l.source IN ('nasdaqlisted', 'otherlisted') AND l.security_class = f.now);
  IF other IS NOT NULL THEN
    RAISE EXCEPTION 'undo 037: the id job has not read the listing of % yet, which is typed with the switch on', other
      USING HINT = 'Skip each such date, the earliest first: SELECT public.assign_security_ids(NULL, jsonb_build_object(''skip'', ''YYYY-MM-DD'')).';
  END IF;
  SELECT string_agg(f.symbol || ' ' || coalesce(s.security_class, 'gone'), ', ' ORDER BY f.symbol) INTO other
    FROM fix f LEFT JOIN public.securities s USING (security_id) WHERE s.security_class IS DISTINCT FROM f.now;
  UPDATE public.securities s SET security_class = f.was FROM fix f WHERE f.security_id = s.security_id AND s.security_class = f.now;
  GET DIAGNOSTICS n = ROW_COUNT;
  RAISE NOTICE 'undo 037: % classes put back; left as they are: %', n, coalesce(other, 'none');
END $$;
