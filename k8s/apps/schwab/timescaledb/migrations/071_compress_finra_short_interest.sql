-- finra_short_interest becomes a compressed hypertable (market-data phase 53; measured on a full copy of the
-- live table on 2026-12-31: chalupa-brain workstreams/market-data/briefs/storage-and-wal-volume-findings.md).
-- 4.1 million rows in 1.8 GB, half of it indexes, grow by half a million a year; compressed they are about 0.4 GB.
-- One settlement date and one stock's history read as fast or faster; a revision of an old date is slower (0.1 s for 500).
--
-- A plain table cannot be compressed, and turning it into a hypertable where it stands would hold every reader for the
-- whole copy. So a new table is filled beside it: writers wait (the collector's messages are delivered again), readers
-- go on, and only the change of names at the end takes the table from readers, for a moment. The file refuses to
-- finish unless the new table has the old one's rows, by count and by a sum of a hash of every row. Every row and
-- revision keeps its received_at. The key, the checks, the comments and every login's rights are the old table's.
-- The index finra_short_interest_newest is not made again: the measured reads need only the key.
-- Nothing is compressed here: the policy's job does that chunk by chunk, each in a transaction of its own.
--
-- The old table is kept as migrations.finra_short_interest_before_071, where no login but the owner
-- can read it, until a later migration has found every row of it in the new table and drops it. It holds FINRA's rows:
-- until then a purge under FINRA's terms empties both. An empty old table (a new database) is not kept.
--
-- It can run again: on a table that is a hypertable already it copies nothing.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';
SET LOCAL timezone = 'UTC';

-- The two TimescaleDB functions take "any" arguments, so they are bound once with public out of the search path,
-- checked, run and dropped, as in 047, 060 and 063.
CREATE FUNCTION migrations.make_hypertable_071(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.create_hypertable(target, 'settlement_date'::name, chunk_time_interval => '90 days'::interval,
    create_default_indexes => false);
END;

CREATE FUNCTION migrations.add_policy_071(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '30 days'::interval, if_not_exists => true);
END;

-- What this file would leave on the old table or lose: another view or key on it, a trigger, a right on one column,
-- a right one login gave another, row security, a foreign key, an index of another name, a publication, or a view of
-- the name that reads something else. The chart gives it none of these.
CREATE FUNCTION migrations.not_carried_071() RETURNS text
  LANGUAGE sql STABLE
  SET search_path = pg_catalog, pg_temp
AS $f$
  SELECT string_agg(what, ', ') FROM (
    SELECT DISTINCT 'more than its view hangs on it: ' || pg_describe_object(d.classid, d.objid, 0) AS what
      FROM pg_depend d
      LEFT JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid
      LEFT JOIN pg_constraint c ON d.classid = 'pg_constraint'::regclass AND c.oid = d.objid
     WHERE d.refclassid = 'pg_class'::regclass AND d.refobjid = 'public.finra_short_interest'::regclass
       AND d.deptype = 'n' AND r.ev_class IS DISTINCT FROM 'public.finra_short_interest_latest'::regclass
       AND c.conrelid IS DISTINCT FROM 'public.finra_short_interest'::regclass
    UNION ALL SELECT 'it has the trigger ' || tgname FROM pg_trigger WHERE tgrelid = 'public.finra_short_interest'::regclass
    UNION ALL SELECT 'a right on its column ' || attname FROM pg_attribute
     WHERE attrelid = 'public.finra_short_interest'::regclass AND attacl IS NOT NULL
    UNION ALL SELECT 'a right given by ' || a.grantor::regrole FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.oid = 'public.finra_short_interest'::regclass AND a.grantor <> c.relowner
    UNION ALL SELECT 'its view does not read it' WHERE NOT EXISTS (
      SELECT 1 FROM pg_depend d JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid
       WHERE r.ev_class = 'public.finra_short_interest_latest'::regclass AND d.refobjid = 'public.finra_short_interest'::regclass)
    UNION ALL SELECT 'row security' FROM pg_class WHERE oid = 'public.finra_short_interest'::regclass AND (relrowsecurity OR relforcerowsecurity)
    UNION ALL SELECT 'the policy ' || polname FROM pg_policy WHERE polrelid = 'public.finra_short_interest'::regclass
    UNION ALL SELECT 'the key ' || conname FROM pg_constraint
     WHERE conrelid = 'public.finra_short_interest'::regclass AND contype NOT IN ('p', 'c')
    UNION ALL SELECT 'the index ' || c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
     WHERE i.indrelid = 'public.finra_short_interest'::regclass AND c.relname NOT IN ('finra_short_interest_pkey', 'finra_short_interest_newest')
    UNION ALL SELECT 'the publication ' || b.pubname FROM pg_publication_rel l JOIN pg_publication b ON b.oid = l.prpubid
     WHERE l.prrelid = 'public.finra_short_interest'::regclass) o
$f$;

-- What the change of names has to wait for, NULL when nothing.
-- A transaction that took its snapshot before this file commits would find the new table empty (its rows are newer than
-- the snapshot). One open for 5 seconds is waited for, also when it has read nothing yet; not one this file holds up.
-- Left open: a REPEATABLE READ transaction younger than that, or one waiting for this file, that reads the table only
-- after the change. The readers with such transactions (the ranking rig, a dump) run for minutes; the store has none.
-- And while the commit has to wait for a standby, one has to be connected and hold the copy: the commit waits with the
-- readers locked out.
CREATE FUNCTION migrations.waits_for_071(copied pg_lsn) RETURNS text
  LANGUAGE sql VOLATILE
  SET search_path = pg_catalog, pg_temp
AS $f$
  SELECT pg_stat_clear_snapshot();
  SELECT CASE
    WHEN EXISTS (SELECT 1 FROM pg_stat_activity a
                  WHERE a.datname = current_database() AND a.pid <> pg_backend_pid() AND a.backend_type = 'client backend'
                    AND a.xact_start < clock_timestamp() - interval '5 seconds'
                    AND NOT pg_backend_pid() = ANY (pg_blocking_pids(a.pid)))
      THEN 'a transaction that began before the change is still open'
    WHEN current_setting('synchronous_standby_names') <> '' AND NOT EXISTS (
      SELECT 1 FROM pg_stat_replication WHERE sync_state IN ('sync', 'quorum') AND flush_lsn >= copied)
      THEN 'the standby has not stored the copy yet'
  END
$f$;

DO $$
DECLARE
  wrapper  text;
  old_sum  text;
  new_sum  text;
  problem  text;
  swapped  boolean := false;
  copied   pg_lsn;
  g        record;
BEGIN
  FOREACH wrapper IN ARRAY ARRAY['migrations.make_hypertable_071(regclass)', 'migrations.add_policy_071(regclass)'] LOOP
    IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
          FROM pg_depend d
          LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
          LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
         WHERE d.classid = 'pg_proc'::regclass AND d.objid = wrapper::regprocedure
           AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
      RAISE EXCEPTION '% did not resolve to the timescaledb function: refusing to run it', wrapper;
    END IF;
  END LOOP;

  IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.finra_short_interest'::regclass) <> current_user THEN
    RAISE EXCEPTION '071: public.finra_short_interest is not owned by %', current_user;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM timescaledb_information.hypertables
                  WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_interest') THEN
    -- Writers wait from here to the end; readers do not.
    LOCK TABLE public.finra_short_interest IN SHARE ROW EXCLUSIVE MODE;

    problem := migrations.not_carried_071();
    IF problem IS NOT NULL THEN
      RAISE EXCEPTION '071: public.finra_short_interest cannot be replaced: %', problem;
    END IF;

    CREATE TABLE public.finra_short_interest_071 (LIKE public.finra_short_interest INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING COMMENTS);
    PERFORM migrations.make_hypertable_071('public.finra_short_interest_071'::regclass);
    ALTER TABLE public.finra_short_interest_071 ADD CONSTRAINT finra_short_interest_071_pkey PRIMARY KEY (settlement_date, symbol, row_hash);
    INSERT INTO public.finra_short_interest_071 SELECT * FROM public.finra_short_interest ORDER BY settlement_date, symbol;

    SELECT count(*) || ' ' || coalesce(sum(hashtextextended(o::text, 0)::numeric), 0) INTO old_sum FROM public.finra_short_interest o;
    SELECT count(*) || ' ' || coalesce(sum(hashtextextended(w::text, 0)::numeric), 0) INTO new_sum FROM public.finra_short_interest_071 w;
    IF old_sum IS DISTINCT FROM new_sum THEN
      RAISE EXCEPTION '071: the copy differs from public.finra_short_interest: % and %', old_sum, new_sum;
    END IF;
    RAISE NOTICE '071: copied and compared, rows and hash %', new_sum;

    ALTER TABLE public.finra_short_interest_071 SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = '',
      timescaledb.compress_orderby = 'settlement_date, symbol'
    );

    ANALYZE public.finra_short_interest_071;

    -- A new WAL file, for its side effect: it sends out what was written so far. The last page of an open transaction
    -- otherwise stays here until something else commits, and the standby could not be seen to hold the copy.
    copied := pg_switch_wal();

    -- The table and its view, tried for a minute, each try waiting half a second at most, since later readers
    -- queue behind it. Not NOWAIT: that fails while a writer is queued for the table, and a writer is queued until this
    -- file ends; a request that waits goes before the writers this file's own lock holds up.
    -- Asked again under the locks: a try that finds something to wait for gives them back.
    FOR i IN 1..60 LOOP
      problem := migrations.waits_for_071(copied);
      IF problem IS NULL THEN
        BEGIN
          SET LOCAL lock_timeout = '500ms';
          LOCK TABLE public.finra_short_interest, public.finra_short_interest_latest IN ACCESS EXCLUSIVE MODE;
          problem := migrations.waits_for_071(copied);
          IF problem IS NOT NULL THEN
            RAISE lock_not_available;
          END IF;
          swapped := true;
          EXIT;
        EXCEPTION WHEN lock_not_available THEN
          problem := coalesce(problem, 'it was being read');
        END;
      END IF;
      PERFORM pg_sleep(1);
    END LOOP;
    IF NOT swapped THEN
      RAISE EXCEPTION '071: public.finra_short_interest could not be taken for a minute (%): run the migration again', problem;
    END IF;
    SET LOCAL lock_timeout = '10s';

    -- Asked again now that nothing can be added to the table. A GRANT takes no lock on it, but only these files grant.
    problem := migrations.not_carried_071();
    IF problem IS NOT NULL THEN
      RAISE EXCEPTION '071: public.finra_short_interest cannot be replaced: %', problem;
    END IF;

    -- LIKE carries the columns' comments, not the table's.
    EXECUTE format('COMMENT ON TABLE public.finra_short_interest_071 IS %L', obj_description('public.finra_short_interest'::regclass, 'pg_class'));

    -- The old table's rights, and no more: 020's default privileges have given the new one some of its own.
    FOR g IN SELECT DISTINCT a.grantee FROM pg_class c, aclexplode(c.relacl) a
              WHERE c.oid = 'public.finra_short_interest_071'::regclass AND a.grantee <> c.relowner LOOP
      EXECUTE format('REVOKE ALL ON public.finra_short_interest_071 FROM %s',
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END);
    END LOOP;
    FOR g IN SELECT a.grantee, a.privilege_type, a.is_grantable FROM pg_class c, aclexplode(c.relacl) a
              WHERE c.oid = 'public.finra_short_interest'::regclass AND a.grantee <> c.relowner LOOP
      EXECUTE format('GRANT %s ON public.finra_short_interest_071 TO %s%s', g.privilege_type,
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END,
                     CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
    END LOOP;
    ALTER TABLE public.finra_short_interest RENAME CONSTRAINT finra_short_interest_pkey TO finra_short_interest_before_071_pkey;
    IF EXISTS (SELECT 1 FROM pg_index WHERE indexrelid = to_regclass('public.finra_short_interest_newest')
                  AND indrelid = 'public.finra_short_interest'::regclass) THEN
      ALTER INDEX public.finra_short_interest_newest RENAME TO finra_short_interest_before_071_newest;
    END IF;
    ALTER TABLE public.finra_short_interest RENAME TO finra_short_interest_before_071;
    ALTER TABLE public.finra_short_interest_071 RENAME TO finra_short_interest;
    ALTER TABLE public.finra_short_interest RENAME CONSTRAINT finra_short_interest_071_pkey TO finra_short_interest_pkey;

    -- The same view over the new table: replacing it keeps its rights and comments.
    CREATE OR REPLACE VIEW public.finra_short_interest_latest AS
      SELECT DISTINCT ON (settlement_date, symbol) *
      FROM public.finra_short_interest
      ORDER BY settlement_date, symbol, received_at DESC, row_hash;

    IF EXISTS (SELECT 1 FROM public.finra_short_interest_before_071) THEN
      FOR g IN SELECT DISTINCT a.grantee FROM pg_class c, aclexplode(c.relacl) a
                WHERE c.oid = 'public.finra_short_interest_before_071'::regclass AND a.grantee <> c.relowner LOOP
        EXECUTE format('REVOKE ALL ON public.finra_short_interest_before_071 FROM %s',
                       CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END);
      END LOOP;
      ALTER TABLE public.finra_short_interest_before_071 SET SCHEMA migrations;
    ELSE
      DROP TABLE public.finra_short_interest_before_071;
    END IF;
  ELSIF EXISTS (SELECT 1 FROM pg_index WHERE indexrelid = to_regclass('public.finra_short_interest_newest')
                   AND indrelid = 'public.finra_short_interest'::regclass) THEN
    -- 013, run again before this file (a lost ledger), makes the index again on the new table.
    SET LOCAL lock_timeout = '1s';
    DROP INDEX public.finra_short_interest_newest;
  END IF;

  PERFORM migrations.add_policy_071('public.finra_short_interest'::regclass);

  -- Made just now or found there: it has to be the table this file describes. add_compression_policy only warns when a
  -- policy with another interval is there already.
  SELECT string_agg(what, ', ') INTO problem FROM (
    SELECT 'its chunks' AS what WHERE (
      SELECT string_agg(concat_ws(':', column_name, time_interval, num_partitions), ',' ORDER BY dimension_number)
        FROM timescaledb_information.dimensions WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_interest')
      IS DISTINCT FROM 'settlement_date:90 days'
    UNION ALL SELECT 'its key' WHERE NOT EXISTS (
      SELECT 1 FROM pg_constraint WHERE conrelid = 'public.finra_short_interest'::regclass AND contype = 'p'
         AND pg_get_constraintdef(oid) = 'PRIMARY KEY (settlement_date, symbol, row_hash)')
    UNION ALL SELECT 'its compression' WHERE (
      SELECT string_agg(concat_ws(':', attname, coalesce('segment ' || segmentby_column_index, 'order'), orderby_asc), ',' ORDER BY segmentby_column_index, orderby_column_index)
        FROM timescaledb_information.compression_settings WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_interest')
      IS DISTINCT FROM 'settlement_date:order:t,symbol:order:t'
    UNION ALL SELECT 'its policy' WHERE (
      SELECT string_agg((config ->> 'compress_after') || ' ' || scheduled, ',') FROM timescaledb_information.jobs
       WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_interest' AND proc_name = 'policy_compression')
      IS DISTINCT FROM '30 days true') w;
  IF problem IS NOT NULL THEN
    RAISE EXCEPTION '071: public.finra_short_interest is a hypertable, but not the one this file makes: %', problem;
  END IF;
END $$;

-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.make_hypertable_071(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.add_policy_071(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.not_carried_071();
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.waits_for_071(pg_lsn);
