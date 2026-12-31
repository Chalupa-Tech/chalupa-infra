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
  SELECT public.create_hypertable(target, 'settlement_date'::name, chunk_time_interval => '3 months'::interval,
    create_default_indexes => false);
END;

CREATE FUNCTION migrations.add_policy_071(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '30 days'::interval, if_not_exists => true);
END;

DO $$
DECLARE
  wrapper  text;
  old_sum  text;
  new_sum  text;
  others   text;
  table_comment text := obj_description('public.finra_short_interest'::regclass, 'pg_class');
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

  IF EXISTS (SELECT 1 FROM timescaledb_information.hypertables
              WHERE hypertable_schema = 'public' AND hypertable_name = 'finra_short_interest') THEN
    PERFORM migrations.add_policy_071('public.finra_short_interest'::regclass);
    RETURN;
  END IF;
  IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.finra_short_interest'::regclass) <> current_user THEN
    RAISE EXCEPTION '071: public.finra_short_interest is not owned by %', current_user;
  END IF;

  -- Writers wait from here to the end; readers do not.
  LOCK TABLE public.finra_short_interest IN SHARE ROW EXCLUSIVE MODE;

  -- Only the view made again below may hang on the table: anything else would go on reading the old one.
  SELECT string_agg(DISTINCT pg_describe_object(d.classid, d.objid, 0), ', ') INTO others
    FROM pg_depend d
    LEFT JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid
    LEFT JOIN pg_constraint c ON d.classid = 'pg_constraint'::regclass AND c.oid = d.objid
   WHERE d.refclassid = 'pg_class'::regclass AND d.refobjid = 'public.finra_short_interest'::regclass
     AND d.deptype = 'n' AND r.ev_class IS DISTINCT FROM 'public.finra_short_interest_latest'::regclass
     AND c.conrelid IS DISTINCT FROM 'public.finra_short_interest'::regclass;
  IF others IS NOT NULL THEN
    RAISE EXCEPTION '071: more than its view hangs on public.finra_short_interest: %', others;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.finra_short_interest'::regclass) THEN
    RAISE EXCEPTION '071: public.finra_short_interest has a trigger, which this file does not carry over';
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
  IF EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.finra_short_interest'::regclass AND attacl IS NOT NULL) THEN
    RAISE EXCEPTION '071: a column of public.finra_short_interest has a right of its own, which this file does not carry over';
  END IF;

  -- The view and the table under it, at once or not at all, tried for a minute: a waiting lock would hold every later
  -- reader behind it.
  FOR i IN 1..60 LOOP
    BEGIN
      LOCK TABLE public.finra_short_interest_latest IN ACCESS EXCLUSIVE MODE NOWAIT;
      EXIT;
    EXCEPTION WHEN lock_not_available THEN
      IF i = 60 THEN
        RAISE EXCEPTION '071: public.finra_short_interest was being read for a minute: run the migration again';
      END IF;
      PERFORM pg_sleep(1);
    END;
  END LOOP;

  ALTER TABLE public.finra_short_interest RENAME CONSTRAINT finra_short_interest_pkey TO finra_short_interest_before_071_pkey;
  ALTER INDEX IF EXISTS public.finra_short_interest_newest RENAME TO finra_short_interest_before_071_newest;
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

  -- LIKE carries the columns' comments, not the table's.
  EXECUTE format('COMMENT ON TABLE public.finra_short_interest IS %L', table_comment);
  ANALYZE public.finra_short_interest;
  PERFORM migrations.add_policy_071('public.finra_short_interest'::regclass);
END $$;

-- 013, run again after this file (a lost ledger), makes it on the new table.
-- Otherwise there is no such index here, so nothing is dropped and no lock is held.
-- squawk-ignore require-concurrent-index-deletion
DROP INDEX IF EXISTS public.finra_short_interest_newest;

-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.make_hypertable_071(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.add_policy_071(regclass);
