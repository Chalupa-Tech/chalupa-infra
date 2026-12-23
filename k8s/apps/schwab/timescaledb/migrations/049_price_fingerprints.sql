-- Price fingerprints, computed once (data-estate phase 3zm; chalupa-brain data-estate brief
-- 2026-12-stored-price-fingerprints).
--
-- The rig (Chalupa-Tech/py-ranking-rig, rig/dbbackend.py) names every price fetch it reads by the sha256 of its
-- rows' text, and recomputed each one on every read: 24.8 million rows that can no longer change. A complete
-- fetch takes no row and loses none (015's triggers), and what else the fingerprint covers is final by then too:
-- the completion of the fetch and of its series, and whether it is its symbol's first full fetch, since
-- completions are taken in order under the series' lock.
--   price_fetch_fingerprints  a fetch's fingerprint, and what the rig counts with it
--   price_superseded_days     a replaced fetch and the full fetch that replaced it: the days only the older holds
--   price_fingerprint_store   computes and stores one fetch's; a full fetch's pairs are stored with it, so a full
--                             fetch that has a fingerprint has its pairs
--   price_fingerprints_fill   the job, every 5 minutes: fetches that have none, each in its own transaction
--   price_series_fetches      which fetches price_series reads; taken out of it, so that the rig can ask
--
-- The formula is _PRICE_ROW, _PRICE_KNOWN, _FETCH_META and _digest of rig/dbbackend.py, and is named by `rule`. A
-- changed formula is a new rule, never a new value under this one. raw_daily fetches are left out: they have no one
-- symbol, and the rig computes theirs itself, as it does for any fetch with no row here.
--
-- A fetch whose rows, or those of the fetch it replaced, are not the number declared gets no row here, and a warning in the server's log each time
-- it is tried. The job takes the missing ones in random order, so such fetches cannot keep the others waiting.
--
-- Pause:  SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'price_fingerprints_fill';
-- Resume: the same with true. A run under way goes on to its end: pg_cancel_backend stops it, and what it stored stays.
--
-- A purge of a source deletes its rows here too, under SET price.allow_delete = on (docs/timescaledb-migrations.md). It
-- locks price_fetches whole, which the store function reads first: no fingerprint can be written behind the purge.
-- A migration that changes a complete fetch's rows, as 019 did, deletes all of that symbol's rows here: a pair comes
-- back only with the newer fetch's fingerprint. The job then computes them again.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.price_fetch_fingerprints (
  fetch_id        uuid        NOT NULL,
  rule            text        NOT NULL,
  source          text        NOT NULL,
  symbol          text        NOT NULL,
  digest          text        NOT NULL CHECK (digest ~ '^[0-9a-f]{64}$'),
  row_count       bigint      NOT NULL CHECK (row_count > 0),
  first_date      date        NOT NULL,
  last_date       date        NOT NULL,
  vendors         text[]      NOT NULL,
  latest_known_at timestamptz NOT NULL,
  computed_at     timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (fetch_id, rule)
);

CREATE TABLE IF NOT EXISTS public.price_superseded_days (
  older_fetch_id uuid        NOT NULL,
  newer_fetch_id uuid        NOT NULL,
  source         text        NOT NULL,
  symbol         text        NOT NULL,
  days           date[]      NOT NULL,
  computed_at    timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (older_fetch_id, newer_fetch_id)
);

-- The settings are the rig's SESSION: the rows' text cannot vary with the caller. Every read of price_daily names
-- the source and the symbol, or every chunk is read whole.
CREATE OR REPLACE FUNCTION public.price_fingerprint_store(p_fetch_id uuid) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
SET TimeZone = 'UTC'
SET DateStyle = 'ISO, YMD'
SET IntervalStyle = 'postgres'
AS $$
DECLARE
  f         public.price_fetches%ROWTYPE;
  series_id uuid;
  series_at timestamptz;
  backdated boolean;
  got       record;
  older     uuid;
  members   uuid[];
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN   -- as 015's guards: an older snapshot could still see what a purge took
    RAISE EXCEPTION 'price fingerprints need READ COMMITTED' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  SELECT * INTO f FROM public.price_fetches p
   WHERE p.fetch_id = p_fetch_id AND p.status = 'complete' AND p.kind IN ('full', 'append') AND p.row_count > 0;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'price fetch % is not a complete full or append fetch with rows', p_fetch_id
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  series_id := coalesce(f.base_fetch_id, f.fetch_id);
  SELECT b.completed_at INTO series_at FROM public.price_fetches b WHERE b.fetch_id = series_id AND b.status = 'complete';
  backdated := f.kind = 'full' AND NOT EXISTS (
    SELECT 1 FROM public.price_fetches e
     WHERE e.status = 'complete' AND e.source = f.source AND e.symbol = f.symbol AND e.kind = 'full' AND e.row_count > 0
       AND (e.completed_at, e.fetch_id) < (f.completed_at, f.fetch_id));

  SELECT count(*) AS n, min(d.trade_date) AS first_date, max(d.trade_date) AS last_date,
         array_agg(DISTINCT ARRAY[d.vendor, coalesce(d.subscription_id, '')]) AS vendors,
         max(CASE WHEN backdated THEN d.assumed_known_at ELSE greatest(d.assumed_known_at, f.completed_at) END) AS latest_known_at,
         encode(sha256(string_agg(sha256(convert_to(
           ROW(d.symbol, d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, series_id, series_at,
               CASE WHEN backdated THEN d.assumed_known_at ELSE greatest(d.assumed_known_at, f.completed_at) END,
               d.vendor, d.subscription_id)::text, 'UTF8')), ''::bytea ORDER BY d.symbol, d.trade_date)), 'hex') AS digest
    INTO got
    FROM public.price_daily d
   WHERE d.source = f.source AND d.symbol = f.symbol AND d.fetch_id = f.fetch_id;
  IF got.n <> f.row_count THEN
    RAISE EXCEPTION 'price fetch % holds % rows of the % it declared: no fingerprint is stored', f.fetch_id, got.n, f.row_count
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  INSERT INTO public.price_fetch_fingerprints
    (fetch_id, rule, source, symbol, digest, row_count, first_date, last_date, vendors, latest_known_at)
  VALUES (f.fetch_id, 'price-row/1', f.source, f.symbol, got.digest, got.n, got.first_date, got.last_date, got.vendors, got.latest_known_at)
  ON CONFLICT DO NOTHING;

  IF f.kind <> 'full' OR backdated THEN
    RETURN;
  END IF;
  -- The full fetch this one replaced, and its appends: no append joins a replaced fetch, so both sides are final.
  SELECT e.fetch_id INTO older FROM public.price_fetches e
   WHERE e.status = 'complete' AND e.source = f.source AND e.symbol = f.symbol AND e.kind = 'full' AND e.row_count > 0
     AND (e.completed_at, e.fetch_id) < (f.completed_at, f.fetch_id)
   ORDER BY e.completed_at DESC, e.fetch_id DESC LIMIT 1;
  members := older || ARRAY(SELECT a.fetch_id FROM public.price_fetches a
                             WHERE a.status = 'complete' AND a.kind = 'append' AND a.base_fetch_id = older);
  IF (SELECT count(*) FROM public.price_daily d WHERE d.source = f.source AND d.symbol = f.symbol AND d.fetch_id = ANY (members))
     <> (SELECT sum(m.row_count) FROM public.price_fetches m WHERE m.status = 'complete' AND m.fetch_id = ANY (members)) THEN
    RAISE EXCEPTION 'price fetch % replaced one that lost rows since it completed: nothing is stored', f.fetch_id
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  INSERT INTO public.price_superseded_days (older_fetch_id, newer_fetch_id, source, symbol, days)
  SELECT m.id, f.fetch_id, f.source, f.symbol, coalesce(array_agg(o.trade_date ORDER BY o.trade_date) FILTER (WHERE o.trade_date IS NOT NULL), '{}')
    FROM unnest(members) AS m(id)
    LEFT JOIN (SELECT d.fetch_id, d.trade_date FROM public.price_daily d
                WHERE d.source = f.source AND d.symbol = f.symbol AND d.fetch_id = ANY (members)
                  AND NOT EXISTS (SELECT 1 FROM public.price_daily n
                                   WHERE n.source = f.source AND n.symbol = f.symbol AND n.fetch_id = f.fetch_id
                                     AND n.trade_date = d.trade_date)) o ON o.fetch_id = m.id
   GROUP BY m.id
  ON CONFLICT DO NOTHING;
END;
$$;

-- A procedure that commits cannot carry SET clauses, so each of its transactions sets the search path first. A fetch
-- behind a lock (a chunk being compressed) is left for a later run after 5 seconds, and a run ends after 4 minutes.
CREATE OR REPLACE PROCEDURE public.price_fingerprints_fill(job_id integer, config jsonb)
LANGUAGE plpgsql
AS $$
DECLARE
  missing uuid[];
  id      uuid;
  ends    timestamptz;
BEGIN
  SET LOCAL search_path = pg_catalog, pg_temp;
  SET LOCAL lock_timeout = '5s';
  ends := clock_timestamp() + INTERVAL '4 minutes';
  missing := ARRAY(
    SELECT f.fetch_id FROM public.price_fetches f
     WHERE f.status = 'complete' AND f.kind IN ('full', 'append') AND f.row_count > 0
       AND NOT EXISTS (SELECT 1 FROM public.price_fetch_fingerprints p WHERE p.fetch_id = f.fetch_id AND p.rule = 'price-row/1')
     ORDER BY random() LIMIT coalesce((config ->> 'fetches')::integer, 2000));
  COMMIT;
  FOREACH id IN ARRAY missing LOOP
    SET LOCAL search_path = pg_catalog, pg_temp;
    SET LOCAL lock_timeout = '5s';
    EXIT WHEN clock_timestamp() > ends;
    BEGIN
      PERFORM public.price_fingerprint_store(id);
    EXCEPTION WHEN OTHERS THEN   -- a cancelled run is not caught: it stops
      RAISE WARNING 'price fetch % has no fingerprint: %', id, SQLERRM;
    END;
    COMMIT;
  END LOOP;
END;
$$;

-- 015's rule, in one place. by_row: before the symbol's first complete fetch, only the rows of it that were known by
-- then. Runs with its caller's rights, and price_series calls it as its own caller, so PUBLIC keeps EXECUTE.
CREATE OR REPLACE FUNCTION public.price_series_fetches(p_symbol text, p_as_of timestamptz, p_source text DEFAULT 'schwab')
RETURNS TABLE (fetch_id uuid, series_fetch_id uuid, by_row boolean)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  base uuid;
BEGIN
  SELECT f.fetch_id INTO base FROM public.price_fetches f
   WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.kind = 'full'
     AND f.row_count > 0 AND f.completed_at <= p_as_of
   ORDER BY f.completed_at DESC, f.fetch_id DESC LIMIT 1;
  IF base IS NOT NULL THEN
    RETURN QUERY
      SELECT base, base, false
      UNION ALL
      SELECT a.fetch_id, base, false FROM public.price_fetches a
       WHERE a.status = 'complete' AND a.kind = 'append' AND a.base_fetch_id = base
         AND a.source = p_source AND a.symbol = p_symbol AND a.completed_at <= p_as_of;
    RETURN;
  END IF;
  RETURN QUERY
    SELECT f.fetch_id, f.fetch_id, true FROM public.price_fetches f
     WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.kind = 'full'
       AND f.row_count > 0
     ORDER BY f.completed_at, f.fetch_id LIMIT 1;
END;
$$;

CREATE OR REPLACE FUNCTION public.price_series(p_symbol text, p_as_of timestamptz, p_source text DEFAULT 'schwab')
RETURNS TABLE (
  trade_date       date,
  open             numeric,
  high             numeric,
  low              numeric,
  close            numeric,
  volume           bigint,
  adjustment       text,
  fetch_id         uuid,
  series_fetch_id  uuid,
  assumed_known_at timestamptz
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  ids    uuid[];
  base   uuid;
  by_row boolean;
BEGIN
  SELECT array_agg(c.fetch_id), (array_agg(c.series_fetch_id))[1], bool_or(c.by_row) INTO ids, base, by_row
    FROM public.price_series_fetches(p_symbol, p_as_of, p_source) c;
  IF by_row THEN
    RETURN QUERY
      SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, base, d.assumed_known_at
        FROM public.price_daily d
       WHERE d.source = p_source AND d.symbol = p_symbol AND d.fetch_id = base AND d.assumed_known_at <= p_as_of
       ORDER BY d.trade_date;
  ELSIF base IS NOT NULL THEN
    RETURN QUERY
      SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, base, d.assumed_known_at
        FROM public.price_daily d
       WHERE d.source = p_source AND d.symbol = p_symbol AND d.fetch_id = ANY (ids)
       ORDER BY d.trade_date;
  END IF;
END;
$$;

-- As in 015: the application roles can create in public, and CREATE ... IF NOT EXISTS and OR REPLACE keep the owner of
-- what one of them made first. Asked now that each exists and is locked by this transaction, and before any is run.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('price_fetch_fingerprints', 'price_superseded_days')
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace
       AND p.proname IN ('price_fingerprint_store', 'price_fingerprints_fill', 'price_series_fetches', 'price_series',
                         'price_no_delete', 'price_no_update')) o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '049: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

DROP TRIGGER IF EXISTS price_fetch_fingerprints_no_update ON public.price_fetch_fingerprints;
CREATE TRIGGER price_fetch_fingerprints_no_update BEFORE UPDATE ON public.price_fetch_fingerprints
  FOR EACH ROW EXECUTE FUNCTION public.price_no_update();
DROP TRIGGER IF EXISTS price_fetch_fingerprints_no_delete ON public.price_fetch_fingerprints;
CREATE TRIGGER price_fetch_fingerprints_no_delete BEFORE DELETE OR TRUNCATE ON public.price_fetch_fingerprints
  FOR EACH STATEMENT EXECUTE FUNCTION public.price_no_delete();
DROP TRIGGER IF EXISTS price_superseded_days_no_update ON public.price_superseded_days;
CREATE TRIGGER price_superseded_days_no_update BEFORE UPDATE ON public.price_superseded_days
  FOR EACH ROW EXECUTE FUNCTION public.price_no_update();
DROP TRIGGER IF EXISTS price_superseded_days_no_delete ON public.price_superseded_days;
CREATE TRIGGER price_superseded_days_no_delete BEFORE DELETE OR TRUNCATE ON public.price_superseded_days
  FOR EACH STATEMENT EXECUTE FUNCTION public.price_no_delete();

-- 020's default privileges give the store every write on a new table; only the job writes these, as their owner.
REVOKE ALL ON public.price_fetch_fingerprints, public.price_superseded_days FROM marketstore;
GRANT SELECT ON public.price_fetch_fingerprints, public.price_superseded_days TO rig_reader;
GRANT EXECUTE ON FUNCTION public.price_series_fetches(text, timestamptz, text) TO rig_reader;
REVOKE ALL ON FUNCTION public.price_fingerprint_store(uuid) FROM PUBLIC;
REVOKE ALL ON PROCEDURE public.price_fingerprints_fill(integer, jsonb) FROM PUBLIC;

-- add_job is bound once in a function parsed here, and run only if it bound to the extension's (007's pattern).
CREATE FUNCTION migrations.price_fingerprints_job(p_proc regproc) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_job(p_proc, INTERVAL '5 minutes', '{"fetches": 2000}'::jsonb, NULL::timestamptz, true, NULL::regproc, true, NULL::text);
END;
DO $$
DECLARE
  n_jobs int;
BEGIN
  IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
        FROM pg_depend d
        LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
        LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
       WHERE d.classid = 'pg_proc'::regclass AND d.objid = 'migrations.price_fingerprints_job(regproc)'::regprocedure
         AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
    RAISE EXCEPTION '049: add_job did not resolve to the timescaledb function: refusing to run it';
  END IF;
  -- One that is there is checked and never altered (002). Paused or slowed is accepted: someone paused it on purpose.
  SELECT count(*) INTO n_jobs FROM timescaledb_information.jobs j WHERE j.proc_name = 'price_fingerprints_fill';
  IF n_jobs = 0 THEN
    PERFORM migrations.price_fingerprints_job('public.price_fingerprints_fill'::regproc);
  ELSIF n_jobs > 1 OR NOT EXISTS (SELECT 1 FROM timescaledb_information.jobs j
                                   WHERE j.proc_name = 'price_fingerprints_fill' AND j.proc_schema = 'public'
                                     AND j.owner::text = current_user) THEN
    RAISE EXCEPTION '049: price_fingerprints_fill has another job than this file''s (one, owned by %)', current_user;
  END IF;
END $$;
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.price_fingerprints_job(regproc);

COMMENT ON FUNCTION public.price_series_fetches(text, timestamptz, text) IS
'The fetches price_series(symbol, as_of, source) reads: the full fetch current at as_of and its appends completed by then. by_row: as_of is before the symbol''s first complete fetch, and only its rows with assumed_known_at <= as_of are read.';
COMMENT ON TABLE public.price_fetch_fingerprints IS
'Used for: proving that a price fetch still holds the rows a pin names, without reading them.
One row per complete full or append fetch and rule, stored within minutes of the fetch by the job price_fingerprints_fill. No row means not computed yet, or rows that are not the number declared: compute it from price_daily. Never updated.';
COMMENT ON COLUMN public.price_fetch_fingerprints.fetch_id IS 'the fetch (price_fetches)';
COMMENT ON COLUMN public.price_fetch_fingerprints.rule IS 'the formula: price-row/1 is _PRICE_ROW and _digest of py-ranking-rig rig/dbbackend.py as of 2026-12-23';
COMMENT ON COLUMN public.price_fetch_fingerprints.source IS 'the fetch''s source; a purge deletes by it';
COMMENT ON COLUMN public.price_fetch_fingerprints.symbol IS 'the fetch''s symbol';
COMMENT ON COLUMN public.price_fetch_fingerprints.digest IS 'sha256, in hex, over the sha256 of each row''s text in date order';
COMMENT ON COLUMN public.price_fetch_fingerprints.row_count IS 'rows counted when it was computed; equal to the number the fetch declared';
COMMENT ON COLUMN public.price_fetch_fingerprints.first_date IS 'the first trade date of its rows';
COMMENT ON COLUMN public.price_fetch_fingerprints.last_date IS 'the last trade date of its rows';
COMMENT ON COLUMN public.price_fetch_fingerprints.vendors IS 'the distinct pairs of vendor and subscription id among its rows; an empty string for no subscription';
COMMENT ON COLUMN public.price_fetch_fingerprints.latest_known_at IS 'the latest time any of its rows was known, as the rig reads it: at or before a cutoff, every row is visible then';
COMMENT ON COLUMN public.price_fetch_fingerprints.computed_at IS 'when it was computed';
COMMENT ON TABLE public.price_superseded_days IS
'Used for: finding days that a symbol''s newer full price fetch lacks and an older one holds.
One row per replaced fetch (a full fetch, or an append on it) and the full fetch that replaced it, stored with the newer one''s fingerprint: a newer fetch with a fingerprint has all its rows here. Never updated.';
COMMENT ON COLUMN public.price_superseded_days.older_fetch_id IS 'the replaced fetch';
COMMENT ON COLUMN public.price_superseded_days.newer_fetch_id IS 'the symbol''s next full fetch with rows';
COMMENT ON COLUMN public.price_superseded_days.source IS 'the source of both; a purge deletes by it';
COMMENT ON COLUMN public.price_superseded_days.symbol IS 'the symbol of both';
COMMENT ON COLUMN public.price_superseded_days.days IS 'every date with a row in the older and none in the newer, days the exchange was closed included; empty when there is none';
COMMENT ON COLUMN public.price_superseded_days.computed_at IS 'when it was computed';
