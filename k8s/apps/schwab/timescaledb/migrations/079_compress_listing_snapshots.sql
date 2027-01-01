-- listing_snapshots becomes a compressed hypertable (market-data phase 53; measured on a full copy of the live table on
-- 2026-12-31: chalupa-brain workstreams/market-data/briefs/storage-and-wal-volume-findings.md).
-- 567,000 rows in 261 MB grow by about 8.7 million a year; compressed the same rows are 92 MB.
-- A chunk is a week, compressed by run and source, since every reader takes whole runs or a source of one. The order is
-- by symbol; the date is the same in all of a run, and TimescaleDB would add it by itself.
--
-- The key gains snapshot_date, which a hypertable's key must hold. A run's first status, which the store writes before its
-- first row, fixes its date: the guard trigger refuses a later row dated otherwise, so the key keeps out what it kept out before; rows put
-- in by hand while it has none can differ in date, now for one symbol too, and such a run can never complete.
-- Before this file: go-market-store v0.34.0, which names no key in ON CONFLICT, has to be live, or its inserts fail. An
-- older one must not come back after it.
--
-- The procedure is 071's: a new table filled beside the old, writers waiting and readers not, refused unless rows and
-- a sum of a hash of every row agree, then a change of names. What differs:
--   The view is locked by a change of it that changes nothing, not by LOCK TABLE, which would lock listing_snapshot_runs
--   as well: the store reads and writes the runs before the rows, in one transaction, so a batch that waits for this
--   file holds the runs, and the change of names could never have had them.
--   Two views of 078 read the table as well. Each is made again from its own definition, which keeps its rights and
--   comments; otherwise they would go on reading the old table.
--   Its two triggers are made on the new table, after the copy: the guard refuses rows of a run that is complete.
--   The index listing_snapshots_by_date is not made again: a chunk is a week, and the key finds a run in it.
--
-- The old table is kept as migrations.listing_snapshots_before_079, where no login but the owner can read it, until a
-- later migration has found every row of it in the new table and drops it. It holds Nasdaq Trader's rows: until then a
-- purge under Nasdaq's terms (014) deletes them from both. An empty old table (a new database) is not kept.
--
-- It can run again: on a table that is a hypertable already it copies nothing.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';
SET LOCAL timezone = 'UTC';

-- The two TimescaleDB functions take "any" arguments, so they are bound once with public out of the search path,
-- checked, run and dropped, as in 047, 060 and 063.
CREATE FUNCTION migrations.make_hypertable_079(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.create_hypertable(target, 'snapshot_date'::name, chunk_time_interval => '7 days'::interval,
    create_default_indexes => false);
END;

CREATE FUNCTION migrations.add_policy_079(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '7 days'::interval, if_not_exists => true);
END;

-- What this file would leave on the old table or lose: a view it does not know or a key on it, a trigger but its two (or one of them off), a right on one column,
-- a right one login gave another, an option of a view, row security, a foreign key, an index of another name, a publication, or a view of
-- the name that reads something else. The chart gives it none of these.
CREATE FUNCTION migrations.not_carried_079() RETURNS text
  LANGUAGE sql STABLE
  SET search_path = pg_catalog, pg_temp
AS $f$
  SELECT string_agg(what, ', ') FROM (
    SELECT DISTINCT 'more than its views hangs on it: ' || pg_describe_object(d.classid, d.objid, 0) AS what
      FROM pg_depend d
      LEFT JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid AND r.rulename = '_RETURN'
      LEFT JOIN pg_constraint c ON d.classid = 'pg_constraint'::regclass AND c.oid = d.objid
     WHERE d.refclassid = 'pg_class'::regclass AND d.refobjid = 'public.listing_snapshots'::regclass
       AND d.deptype = 'n' AND coalesce(r.ev_class, 0::oid) NOT IN ('public.listing_snapshots_latest'::regclass,
         'public.price_gaps_open'::regclass, 'public.price_series_stopped'::regclass)
       AND c.conrelid IS DISTINCT FROM 'public.listing_snapshots'::regclass
    UNION ALL SELECT 'it has the trigger ' || tgname FROM pg_trigger
     WHERE tgrelid = 'public.listing_snapshots'::regclass AND NOT (tgname, tgfoid::regproc::text, tgtype, tgenabled) IN (
         ('listing_snapshots_guard', 'public.listing_snapshots_guard', 7, 'O'), ('listing_snapshots_no_update', 'public.listing_snapshots_no_update', 19, 'O'))
    UNION ALL SELECT 'a right on its column ' || attname FROM pg_attribute
     WHERE attrelid = 'public.listing_snapshots'::regclass AND attacl IS NOT NULL
    UNION ALL SELECT 'a right given by ' || a.grantor::regrole FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.oid = 'public.listing_snapshots'::regclass AND a.grantor <> c.relowner
    UNION ALL SELECT 'its view does not read it' WHERE NOT EXISTS (
      SELECT 1 FROM pg_depend d JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid
       WHERE r.rulename = '_RETURN' AND r.ev_class = 'public.listing_snapshots_latest'::regclass AND d.refobjid = 'public.listing_snapshots'::regclass)
    UNION ALL SELECT 'the options of ' || relname FROM pg_class
     WHERE oid IN ('public.listing_snapshots_latest'::regclass, 'public.price_gaps_open'::regclass, 'public.price_series_stopped'::regclass) AND reloptions IS NOT NULL
    UNION ALL SELECT 'row security' FROM pg_class WHERE oid = 'public.listing_snapshots'::regclass AND (relrowsecurity OR relforcerowsecurity)
    UNION ALL SELECT 'the policy ' || polname FROM pg_policy WHERE polrelid = 'public.listing_snapshots'::regclass
    UNION ALL SELECT 'the key ' || conname FROM pg_constraint
     WHERE conrelid = 'public.listing_snapshots'::regclass AND contype NOT IN ('p', 'c')
    UNION ALL SELECT 'the index ' || c.relname FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
     WHERE i.indrelid = 'public.listing_snapshots'::regclass AND c.relname NOT IN ('listing_snapshots_pkey', 'listing_snapshots_by_date')
    UNION ALL SELECT 'the publication ' || b.pubname FROM pg_publication_rel l JOIN pg_publication b ON b.oid = l.prpubid
     WHERE l.prrelid = 'public.listing_snapshots'::regclass) o
$f$;

-- What the change of names has to wait for, NULL when nothing.
-- A transaction that took its snapshot before this file commits would find the new table empty (its rows are newer than
-- the snapshot). One that keeps its snapshot between statements is waited for, and any one open for 5 seconds, also when it has read nothing yet; not one this file holds up, itself or
-- through another: a second batch of a run waits for the first one's advisory lock.
-- Left open: a REPEATABLE READ transaction younger than that in the middle of a statement, or one waiting for this file, that reads the table only
-- after the change. The store has none.
-- Left open too: every transaction on the replica, where the ranking rig reads (platform phase 144a) and whose sessions this file cannot
-- see. One that took its snapshot there before the change finds no rows after it, and the rig stops. So: merge this while no ranking Job runs.
-- And while the commit has to wait for a standby, one has to be connected and hold the copy: the commit waits with the
-- readers locked out.
CREATE FUNCTION migrations.waits_for_079(copied pg_lsn) RETURNS text
  LANGUAGE sql VOLATILE
  SET search_path = pg_catalog, pg_temp
AS $f$
  SELECT pg_stat_clear_snapshot();
  WITH RECURSIVE waiting AS MATERIALIZED (
    SELECT pid, pg_blocking_pids(pid) AS behind FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'
  ), held_up AS (
    SELECT pid FROM waiting WHERE pg_backend_pid() = ANY (behind)
    UNION SELECT w.pid FROM waiting w JOIN held_up h ON h.pid = ANY (w.behind)
  )
  SELECT CASE
    WHEN EXISTS (SELECT 1 FROM pg_stat_activity a
                  WHERE a.datname = current_database() AND a.pid <> pg_backend_pid() AND a.backend_type = 'client backend'
                    AND (a.xact_start < clock_timestamp() - interval '5 seconds' OR (a.state = 'idle in transaction' AND a.backend_xmin IS NOT NULL))
                    AND a.pid NOT IN (SELECT pid FROM held_up))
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
  held     boolean := false;
  swapped  boolean := false;
  copied   pg_lsn;
  stopped  text;
  gaps     text;
  g        record;
BEGIN
  FOREACH wrapper IN ARRAY ARRAY['migrations.make_hypertable_079(regclass)', 'migrations.add_policy_079(regclass)'] LOOP
    IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
          FROM pg_depend d
          LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
          LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
         WHERE d.classid = 'pg_proc'::regclass AND d.objid = wrapper::regprocedure
           AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
      RAISE EXCEPTION '% did not resolve to the timescaledb function: refusing to run it', wrapper;
    END IF;
  END LOOP;

  IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.listing_snapshots'::regclass) <> current_user THEN
    RAISE EXCEPTION '079: public.listing_snapshots is not owned by %', current_user;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM timescaledb_information.hypertables
                  WHERE hypertable_schema = 'public' AND hypertable_name = 'listing_snapshots') THEN
    -- Writers wait from here to the end; readers do not. Asked for without waiting: two batches of one run wait for each
    -- other's advisory lock, and one of them queued behind a waiting request of this file would close a circle.
    FOR i IN 1..60 LOOP
      BEGIN
        LOCK TABLE public.listing_snapshots IN SHARE ROW EXCLUSIVE MODE NOWAIT;
        held := true;
        EXIT;
      EXCEPTION WHEN lock_not_available THEN
        PERFORM pg_sleep(1);
      END;
    END LOOP;
    IF NOT held THEN
      RAISE EXCEPTION '079: public.listing_snapshots could not be locked for a minute: run the migration again';
    END IF;

    problem := migrations.not_carried_079();
    IF problem IS NOT NULL THEN
      RAISE EXCEPTION '079: public.listing_snapshots cannot be replaced: %', problem;
    END IF;

    CREATE TABLE public.listing_snapshots_079 (LIKE public.listing_snapshots INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING COMMENTS);
    PERFORM migrations.make_hypertable_079('public.listing_snapshots_079'::regclass);
    ALTER TABLE public.listing_snapshots_079 ADD CONSTRAINT listing_snapshots_079_pkey PRIMARY KEY (run_id, source, symbol, snapshot_date);
    INSERT INTO public.listing_snapshots_079 SELECT * FROM public.listing_snapshots ORDER BY snapshot_date, run_id, source, symbol;

    SELECT count(*) || ' ' || coalesce(sum(hashtextextended(o::text, 0)::numeric), 0) INTO old_sum FROM public.listing_snapshots o;
    SELECT count(*) || ' ' || coalesce(sum(hashtextextended(w::text, 0)::numeric), 0) INTO new_sum FROM public.listing_snapshots_079 w;
    IF old_sum IS DISTINCT FROM new_sum THEN
      RAISE EXCEPTION '079: the copy differs from public.listing_snapshots: % and %', old_sum, new_sum;
    END IF;
    RAISE NOTICE '079: copied and compared, rows and hash %', new_sum;

    ALTER TABLE public.listing_snapshots_079 SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = 'run_id, source',
      timescaledb.compress_orderby = 'symbol, snapshot_date'
    );

    CREATE TRIGGER listing_snapshots_guard BEFORE INSERT ON public.listing_snapshots_079
      FOR EACH ROW EXECUTE FUNCTION public.listing_snapshots_guard();
    CREATE TRIGGER listing_snapshots_no_update BEFORE UPDATE ON public.listing_snapshots_079
      FOR EACH ROW EXECUTE FUNCTION public.listing_snapshots_no_update();

    ANALYZE public.listing_snapshots_079;

    -- A new WAL file, for its side effect: it sends out what was written so far. The last page of an open transaction
    -- otherwise stays here until something else commits, and the standby could not be seen to hold the copy.
    copied := pg_switch_wal();

    -- The table and its view, tried for a minute, each try waiting half a second at most, since later readers
    -- queue behind it. Not NOWAIT: that fails while a writer is queued for the table, and a writer is queued until this
    -- file ends; a request that waits goes before the writers this file's own lock holds up.
    -- Asked again under the locks: a try that finds something to wait for gives them back.
    FOR i IN 1..60 LOOP
      problem := migrations.waits_for_079(copied);
      IF problem IS NULL THEN
        BEGIN
          SET LOCAL lock_timeout = '500ms';
          -- What the views say, while the old table still has the name; the search path makes them say the schema too.
          -- Before any reader is held up: this locks what they read, price_fetches too, which making them again needs.
          stopped := pg_get_viewdef('public.price_series_stopped'::regclass);
          gaps := pg_get_viewdef('public.price_gaps_open'::regclass);
          -- The views first, in the order a reader takes them: who reads one holds it, and goes on to the table, which is still free to read.
          ALTER VIEW public.price_series_stopped RESET (security_barrier);
          ALTER VIEW public.price_gaps_open RESET (security_barrier);
          ALTER VIEW public.listing_snapshots_latest RESET (security_barrier);
          LOCK TABLE public.listing_snapshots IN ACCESS EXCLUSIVE MODE;
          problem := migrations.waits_for_079(copied);
          IF problem IS NOT NULL THEN
            RAISE lock_not_available;
          END IF;
          swapped := true;
          EXIT;
        EXCEPTION WHEN lock_not_available OR deadlock_detected THEN
          problem := coalesce(problem, 'it was being read');
        END;
      END IF;
      PERFORM pg_sleep(1);
    END LOOP;
    IF NOT swapped THEN
      RAISE EXCEPTION '079: public.listing_snapshots could not be taken for a minute (%): run the migration again', problem;
    END IF;
    SET LOCAL lock_timeout = '10s';

    -- Asked again now that nothing can be added to the table. A GRANT takes no lock on it, but only these files grant.
    problem := migrations.not_carried_079();
    IF problem IS NOT NULL THEN
      RAISE EXCEPTION '079: public.listing_snapshots cannot be replaced: %', problem;
    END IF;

    -- LIKE carries the columns' comments, not the table's.
    EXECUTE format('COMMENT ON TABLE public.listing_snapshots_079 IS %L', obj_description('public.listing_snapshots'::regclass, 'pg_class'));

    -- The old table's rights, and no more: 020's default privileges have given the new one some of its own.
    FOR g IN SELECT DISTINCT a.grantee FROM pg_class c, aclexplode(c.relacl) a
              WHERE c.oid = 'public.listing_snapshots_079'::regclass AND a.grantee <> c.relowner LOOP
      EXECUTE format('REVOKE ALL ON public.listing_snapshots_079 FROM %s',
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END);
    END LOOP;
    FOR g IN SELECT a.grantee, a.privilege_type, a.is_grantable FROM pg_class c, aclexplode(c.relacl) a
              WHERE c.oid = 'public.listing_snapshots'::regclass AND a.grantee <> c.relowner LOOP
      EXECUTE format('GRANT %s ON public.listing_snapshots_079 TO %s%s', g.privilege_type,
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END,
                     CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
    END LOOP;
    ALTER TABLE public.listing_snapshots RENAME CONSTRAINT listing_snapshots_pkey TO listing_snapshots_before_079_pkey;
    IF EXISTS (SELECT 1 FROM pg_index WHERE indexrelid = to_regclass('public.listing_snapshots_by_date')
                  AND indrelid = 'public.listing_snapshots'::regclass) THEN
      ALTER INDEX public.listing_snapshots_by_date RENAME TO listing_snapshots_before_079_by_date;
    END IF;
    ALTER TABLE public.listing_snapshots RENAME TO listing_snapshots_before_079;
    ALTER TABLE public.listing_snapshots_079 RENAME TO listing_snapshots;
    ALTER TABLE public.listing_snapshots RENAME CONSTRAINT listing_snapshots_079_pkey TO listing_snapshots_pkey;

    -- The same view over the new table: replacing it keeps its rights and comments.
    CREATE OR REPLACE VIEW public.listing_snapshots_latest AS
      SELECT s.*
      FROM public.listing_snapshots s
      JOIN (
        SELECT DISTINCT ON (snapshot_date) run_id, snapshot_date
        FROM public.listing_snapshot_complete_runs
        ORDER BY snapshot_date, completed_at DESC, run_id
      ) r ON r.run_id = s.run_id AND r.snapshot_date = s.snapshot_date;
    EXECUTE 'CREATE OR REPLACE VIEW public.price_gaps_open AS ' || gaps;
    EXECUTE 'CREATE OR REPLACE VIEW public.price_series_stopped AS ' || stopped;

    IF EXISTS (SELECT 1 FROM public.listing_snapshots_before_079) THEN
      FOR g IN SELECT DISTINCT a.grantee FROM pg_class c, aclexplode(c.relacl) a
                WHERE c.oid = 'public.listing_snapshots_before_079'::regclass AND a.grantee <> c.relowner LOOP
        EXECUTE format('REVOKE ALL ON public.listing_snapshots_before_079 FROM %s',
                       CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE g.grantee::regrole::text END);
      END LOOP;
      ALTER TABLE public.listing_snapshots_before_079 SET SCHEMA migrations;
    ELSE
      DROP TABLE public.listing_snapshots_before_079;
    END IF;
  ELSIF EXISTS (SELECT 1 FROM pg_index WHERE indexrelid = to_regclass('public.listing_snapshots_by_date')
                   AND indrelid = 'public.listing_snapshots'::regclass) THEN
    -- 014, run again before this file (a lost ledger), makes the index again on the new table.
    SET LOCAL lock_timeout = '1s';
    DROP INDEX public.listing_snapshots_by_date;
  END IF;

  PERFORM migrations.add_policy_079('public.listing_snapshots'::regclass);

  -- Made just now or found there: it has to be the table this file describes. add_compression_policy only warns when a
  -- policy with another interval is there already.
  SELECT string_agg(what, ', ') INTO problem FROM (
    SELECT 'its chunks' AS what WHERE (
      SELECT string_agg(concat_ws(':', column_name, time_interval, num_partitions), ',' ORDER BY dimension_number)
        FROM timescaledb_information.dimensions WHERE hypertable_schema = 'public' AND hypertable_name = 'listing_snapshots')
      IS DISTINCT FROM 'snapshot_date:7 days'
    UNION ALL SELECT 'its key' WHERE NOT EXISTS (
      SELECT 1 FROM pg_constraint WHERE conrelid = 'public.listing_snapshots'::regclass AND contype = 'p'
         AND pg_get_constraintdef(oid) = 'PRIMARY KEY (run_id, source, symbol, snapshot_date)')
    UNION ALL SELECT 'its compression' WHERE (
      SELECT string_agg(concat_ws(':', attname, coalesce('segment ' || segmentby_column_index, 'order'), orderby_asc), ',' ORDER BY segmentby_column_index, orderby_column_index)
        FROM timescaledb_information.compression_settings WHERE hypertable_schema = 'public' AND hypertable_name = 'listing_snapshots')
      IS DISTINCT FROM 'run_id:segment 1,source:segment 2,symbol:order:t,snapshot_date:order:t'
    UNION ALL SELECT 'its policy' WHERE (
      SELECT string_agg((config ->> 'compress_after') || ' ' || scheduled, ',') FROM timescaledb_information.jobs
       WHERE hypertable_schema = 'public' AND hypertable_name = 'listing_snapshots' AND proc_name = 'policy_compression')
      IS DISTINCT FROM '7 days true'
    UNION ALL SELECT 'its views' WHERE (
      SELECT count(DISTINCT r.ev_class) FROM pg_depend d JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid
       WHERE r.rulename = '_RETURN' AND d.refobjid = 'public.listing_snapshots'::regclass AND r.ev_class IN ('public.listing_snapshots_latest'::regclass,
         'public.price_gaps_open'::regclass, 'public.price_series_stopped'::regclass)) <> 3
    UNION ALL SELECT 'its triggers' WHERE (SELECT count(*) FROM pg_trigger
      WHERE tgrelid = 'public.listing_snapshots'::regclass AND (tgname, tgfoid::regproc::text, tgtype, tgenabled) IN (
        ('listing_snapshots_guard', 'public.listing_snapshots_guard', 7, 'O'), ('listing_snapshots_no_update', 'public.listing_snapshots_no_update', 19, 'O'))) <> 2
    UNION ALL SELECT 'its checks' WHERE (SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.listing_snapshots'::regclass
      AND contype = 'c' AND convalidated AND conname IN
        ('listing_snapshots_source_check', 'listing_snapshots_security_class_check', 'listing_snapshots_k1_status_check')) <> 3) w;
  IF problem IS NOT NULL THEN
    RAISE EXCEPTION '079: public.listing_snapshots is a hypertable, but not the one this file makes: %', problem;
  END IF;
END $$;

-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.make_hypertable_079(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.add_policy_079(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.not_carried_079();
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.waits_for_079(pg_lsn);
