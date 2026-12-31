-- finra_short_volume becomes a compressed hypertable (market-data phase 53; measured on a full copy of the
-- live table on 2026-12-31: chalupa-brain workstreams/market-data/briefs/storage-and-wal-volume-findings.md).
-- 7.3 million rows in 1.8 GB, almost half of it the key, grow by 7 million a year; compressed they are about 0.5 GB.
-- One trade date and one stock's history read as fast or faster; a revision of an old date is slower (0.1 s for 500).
--
-- A plain table cannot be compressed, and turning it into a hypertable where it stands would hold every reader for the
-- whole copy. So a new table is filled beside it: writers wait (the collector's messages are delivered again), readers
-- go on, and only the change of names at the end takes the table from readers, for a moment. The file refuses to
-- finish unless the new table has the old one's rows, by count and by a sum of a hash of every row. Every row and
-- revision keeps its received_at. The key, the checks, the comments and every login's rights are the old table's.
-- It had no index but its key.
-- Nothing is compressed here: the policy's job does that chunk by chunk, each in a transaction of its own.
--
-- The old table is kept as migrations.finra_short_volume_before_072, where no login but the owner
-- can read it, until a later migration has found every row of it in the new table and drops it. It holds FINRA's rows:
-- until then a purge under FINRA's terms empties both. An empty old table (a new database) is not kept.
--
-- It can run again: on a table that is a hypertable already it copies nothing.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';
SET LOCAL timezone = 'UTC';

-- The two TimescaleDB functions take "any" arguments, so they are bound once with public out of the search path,
-- checked, run and dropped, as in 047, 060 and 063.
CREATE FUNCTION migrations.make_hypertable_072(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.create_hypertable(target, 'trade_report_date'::name, chunk_time_interval => '30 days'::interval,
    create_default_indexes => false);
END;

CREATE FUNCTION migrations.add_policy_072(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '7 days'::interval, if_not_exists => true);
END;

-- What this file would leave on the old table or lose: another view or key on it, a trigger, a right on one column,
-- row security, a foreign key, an index of another name, a publication. The chart gives it none of these.
CREATE FUNCTION migrations.not_carried_072() RETURNS text
  LANGUAGE sql STABLE
  SET search_path = pg_catalog, pg_temp
AS $f$
  SELECT string_agg(what, ', ') FROM (
    SELECT DISTINCT 'more than its view hangs on it: ' || pg_describe_object(d.classid, d.objid, 0) AS what
      FROM pg_depend d
      LEFT JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid
      LEFT JOIN pg_constraint c ON d.classid = 'pg_constraint'::regclass AND c.oid = d.objid
     WHERE d.refclassid = 'pg_class'::regclass AND d.refobjid = 'public.finra_short_volume'::regclass
       AND d.deptype = 'n' AND r.ev_class IS DISTINCT FROM 'public.finra_short_volume_latest'::regclass
       AND c.conrelid IS DISTINCT FROM 'public.finra_short_volume'::regclass
    UNION ALL SELECT 'it has the trigger ' || tgname FROM pg_trigger WHERE tgrelid = 'public.finra_short_volume'::regclass
    UNION ALL SELECT 'a right on its column ' || attname FROM pg_attribute
     WHERE attrelid = 'public.finra_short_volume'::regclass AND attacl IS NOT NULL
    UNION ALL SELECT 'row security' FROM pg_class WHERE oid = 'public.finra_short_volume'::regclass AND (relrowsecurity OR relforcerowsecurity)
    UNION ALL SELECT 'the policy ' || polname FROM pg_policy WHERE polrelid = 'public.finra_short_volume'::regclass
    UNION ALL SELECT 'the key ' || conname FROM pg_constraint
     WHERE conrelid = 'public.finra_short_volume'::regclass AND contype NOT IN ('p', 'c')
    UNION ALL SELECT 'the index ' || c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
     WHERE i.indrelid = 'public.finra_short_volume'::regclass AND c.relname NOT IN ('finra_short_volume_pkey')
    UNION ALL SELECT 'the publication ' || b.pubname FROM pg_publication_rel l JOIN pg_publication b ON b.oid = l.prpubid
     WHERE l.prrelid = 'public.finra_short_volume'::regclass) o
$f$;

DO $$
DECLARE
  wrapper  text;
  old_sum  text;
  new_sum  text;
  problem  text;
  swapped  boolean := false;
  g        record;
BEGIN
  FOREACH wrapper IN ARRAY ARRAY['migrations.make_hypertable_072(regclass)', 'migrations.add_policy_072(regclass)'] LOOP
    IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
          FROM pg_depend d
          LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
          LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
         WHERE d.classid = 'pg_proc'::regclass AND d.objid = wrapper::regprocedure
           AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
      RAISE EXCEPTION '% did not resolve to the timescaledb function: refusing to run it', wrapper;
    END IF;
  END LOOP;

  IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.finra_short_volume'::regclass) <> current_user THEN
    RAISE EXCEPTION '072: public.finra_short_volume is not owned by %', current_user;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM timescaledb_information.hypertables
                  WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_volume') THEN
    -- Writers wait from here to the end; readers do not.
    LOCK TABLE public.finra_short_volume IN SHARE ROW EXCLUSIVE MODE;

    problem := migrations.not_carried_072();
    IF problem IS NOT NULL THEN
      RAISE EXCEPTION '072: public.finra_short_volume cannot be replaced: %', problem;
    END IF;

    CREATE TABLE public.finra_short_volume_072 (LIKE public.finra_short_volume INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING COMMENTS);
    PERFORM migrations.make_hypertable_072('public.finra_short_volume_072'::regclass);
    ALTER TABLE public.finra_short_volume_072 ADD CONSTRAINT finra_short_volume_072_pkey PRIMARY KEY (trade_report_date, symbol, row_hash);
    INSERT INTO public.finra_short_volume_072 SELECT * FROM public.finra_short_volume ORDER BY trade_report_date, symbol;

    SELECT count(*) || ' ' || coalesce(sum(hashtextextended(o::text, 0)::numeric), 0) INTO old_sum FROM public.finra_short_volume o;
    SELECT count(*) || ' ' || coalesce(sum(hashtextextended(w::text, 0)::numeric), 0) INTO new_sum FROM public.finra_short_volume_072 w;
    IF old_sum IS DISTINCT FROM new_sum THEN
      RAISE EXCEPTION '072: the copy differs from public.finra_short_volume: % and %', old_sum, new_sum;
    END IF;
    RAISE NOTICE '072: copied and compared, rows and hash %', new_sum;

    ALTER TABLE public.finra_short_volume_072 SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = '',
      timescaledb.compress_orderby = 'trade_report_date, symbol'
    );

    ANALYZE public.finra_short_volume_072;

    -- The view and the table under it, tried for a minute, each try waiting half a second at most, since later readers
    -- queue behind it. Not NOWAIT: that fails while a writer is queued for the table, and a writer is queued until this
    -- file ends; a request that waits goes before the writers this file's own lock holds up.
    -- A transaction that took its snapshot before this one commits would find the new table empty (its rows are newer
    -- than the snapshot), so one that has been open for 5 seconds is waited for as well; not one this file holds up.
    -- Left open: a REPEATABLE READ transaction younger than that, or one waiting for this file, that reads the table only
    -- after the change. The readers with such transactions (the ranking rig, a dump) run for minutes; the store has none.
    FOR i IN 1..60 LOOP
      IF EXISTS (SELECT 1 FROM pg_stat_activity a
                  WHERE a.datname = current_database() AND a.pid <> pg_backend_pid() AND a.backend_type = 'client backend'
                    AND a.backend_xmin IS NOT NULL AND a.xact_start < clock_timestamp() - interval '5 seconds'
                    AND NOT pg_backend_pid() = ANY (pg_blocking_pids(a.pid))) THEN
        problem := 'a transaction that began before the change is still open';
        PERFORM pg_sleep(1), pg_stat_clear_snapshot();
        CONTINUE;
      END IF;
      BEGIN
        SET LOCAL lock_timeout = '500ms';
        LOCK TABLE public.finra_short_volume_latest IN ACCESS EXCLUSIVE MODE;
        swapped := true;
        EXIT;
      EXCEPTION WHEN lock_not_available THEN
        problem := 'it was being read';
        PERFORM pg_sleep(1), pg_stat_clear_snapshot();
      END;
    END LOOP;
    IF NOT swapped THEN
      RAISE EXCEPTION '072: public.finra_short_volume could not be taken for a minute (%): run the migration again', problem;
    END IF;
    SET LOCAL lock_timeout = '10s';

    -- Asked again now that nothing can be added to the table. A GRANT takes no lock on it, but only these files grant.
    problem := migrations.not_carried_072();
    IF problem IS NOT NULL THEN
      RAISE EXCEPTION '072: public.finra_short_volume cannot be replaced: %', problem;
    END IF;

    -- LIKE carries the columns' comments, not the table's.
    EXECUTE format('COMMENT ON TABLE public.finra_short_volume_072 IS %L', obj_description('public.finra_short_volume'::regclass, 'pg_class'));

    -- The old table's rights, and no more: 020's default privileges have given the new one some of its own.
    FOR g IN SELECT DISTINCT a.grantee FROM pg_class c, aclexplode(c.relacl) a
              WHERE c.oid = 'public.finra_short_volume_072'::regclass AND a.grantee <> c.relowner LOOP
      EXECUTE format('REVOKE ALL ON public.finra_short_volume_072 FROM %s',
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END);
    END LOOP;
    FOR g IN SELECT a.grantee, a.privilege_type, a.is_grantable FROM pg_class c, aclexplode(c.relacl) a
              WHERE c.oid = 'public.finra_short_volume'::regclass AND a.grantee <> c.relowner LOOP
      EXECUTE format('GRANT %s ON public.finra_short_volume_072 TO %s%s', g.privilege_type,
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END,
                     CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
    END LOOP;
    ALTER TABLE public.finra_short_volume RENAME CONSTRAINT finra_short_volume_pkey TO finra_short_volume_before_072_pkey;
    ALTER TABLE public.finra_short_volume RENAME TO finra_short_volume_before_072;
    ALTER TABLE public.finra_short_volume_072 RENAME TO finra_short_volume;
    ALTER TABLE public.finra_short_volume RENAME CONSTRAINT finra_short_volume_072_pkey TO finra_short_volume_pkey;

    -- The same view over the new table: replacing it keeps its rights and comments.
    CREATE OR REPLACE VIEW public.finra_short_volume_latest AS
      SELECT DISTINCT ON (trade_report_date, symbol, reporting_facility, market_code) *
      FROM public.finra_short_volume
      ORDER BY trade_report_date, symbol, reporting_facility, market_code, received_at DESC, row_hash;

    IF EXISTS (SELECT 1 FROM public.finra_short_volume_before_072) THEN
      FOR g IN SELECT DISTINCT a.grantee FROM pg_class c, aclexplode(c.relacl) a
                WHERE c.oid = 'public.finra_short_volume_before_072'::regclass AND a.grantee <> c.relowner LOOP
        EXECUTE format('REVOKE ALL ON public.finra_short_volume_before_072 FROM %s',
                       CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END);
      END LOOP;
      ALTER TABLE public.finra_short_volume_before_072 SET SCHEMA migrations;
  ELSE
    DROP TABLE public.finra_short_volume_before_072;
  END IF;
  END IF;

  PERFORM migrations.add_policy_072('public.finra_short_volume'::regclass);

  -- Made just now or found there: it has to be the table this file describes. add_compression_policy only warns when a
  -- policy with another interval is there already.
  SELECT string_agg(what, ', ') INTO problem FROM (
    SELECT 'its chunks' AS what WHERE NOT EXISTS (
      SELECT 1 FROM timescaledb_information.dimensions WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_volume'
         AND column_name = 'trade_report_date' AND time_interval = interval '30 days' AND num_partitions IS NULL)
    UNION ALL SELECT 'its key' WHERE NOT EXISTS (
      SELECT 1 FROM pg_constraint WHERE conrelid = 'public.finra_short_volume'::regclass AND contype = 'p'
         AND pg_get_constraintdef(oid) = 'PRIMARY KEY (trade_report_date, symbol, row_hash)')
    UNION ALL SELECT 'its compression' WHERE (
      SELECT string_agg(attname || ':' || coalesce(segmentby_column_index::text, '-') || ':' || orderby_asc, ',' ORDER BY orderby_column_index)
        FROM timescaledb_information.compression_settings WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_volume')
      IS DISTINCT FROM 'trade_report_date:-:true,symbol:-:true'
    UNION ALL SELECT 'its policy' WHERE (
      SELECT string_agg((config ->> 'compress_after') || ' ' || scheduled, ',') FROM timescaledb_information.jobs
       WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_volume' AND proc_name = 'policy_compression')
      IS DISTINCT FROM '7 days true') w;
  IF problem IS NOT NULL THEN
    RAISE EXCEPTION '072: public.finra_short_volume is a hypertable, but not the one this file makes: %', problem;
  END IF;
END $$;

-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.make_hypertable_072(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.add_policy_072(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.not_carried_072();
