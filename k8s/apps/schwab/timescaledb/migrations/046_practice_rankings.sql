-- Practice rankings (`rig preview`, Chalupa-Tech/py-ranking-rig), kept as they are made (data-estate phase 3zl).
--
-- A practice ranking is the monthly ranking taken at a day of the caller's choice. It is never an entry of the
-- forward log (018), proves nothing about returns, and until now was only in a Job's log.
--   practice_ranking_runs    one run: the session ranked, when and with what code, and its JSON document without the scores
--   practice_ranking_lists   the run's score lists, each with its size; models that differ only in their book share one
--   practice_ranking_models  the run's models and input mixes: what each is, its list and the names its book would hold
--   practice_ranking_scores  a list's names, best first
-- No foreign key joins these to forward_log_*, and no query of the official record reads them.
--
-- A run is written whole or not at all:
--   - lists, models and scores are taken only in the transaction that inserted their run (its xmin, as 018 does);
--   - a run says how many lists and models it has and a list how many names. A place past that number is refused as it
--     arrives, a place is taken once, and at commit each number must be reached: so a list is neither short nor long;
--   - the rig rebuilds the document from the stored rows before it commits and compares the sha256 kept here.
-- Nothing is updated, deleted or truncated (018's trigger), and only free data is taken, so no purge is ever owed.
--
-- A security id is the one the symbol had on ids_as_of, a day whose listing was read for the ids. That day is the stock
-- list's the ranking used and can be after the session: ids start with the listing of 2026-12-08.
--
-- practice_ranking_writer (LOGIN, a CloudNativePG managed role): INSERT and SELECT on these four tables, nothing else.
-- practice_ranking_checker (no login) owns the check made at commit, which reads the security ids the writer cannot: these
-- four tables, security_symbols and security_id_runs, read only.
-- grafana reads them by 020's default privileges (operator, 2026-12-23: public market data); marketstore gets nothing.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- As in 018: refuse to adopt a table or function of these names that an application role made first.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE 'practice\_ranking\_%'
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'practice\_ranking\_%') o
   WHERE o.owner <> current_user AND (o.name, o.owner) <> ('practice_ranking_whole', 'practice_ranking_checker');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '046: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'practice_ranking_checker') THEN
    CREATE ROLE practice_ranking_checker NOLOGIN;
  END IF;
  -- It is given reads below: one that exists must be the role this file makes, which nobody can become.
  IF EXISTS (SELECT FROM pg_roles r WHERE r.rolname = 'practice_ranking_checker'
               AND (r.rolcanlogin OR r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls
                    OR EXISTS (SELECT FROM pg_auth_members m WHERE r.oid IN (m.member, m.roleid)))) THEN
    RAISE EXCEPTION '046: the role practice_ranking_checker can log in, has a power or a membership: it is not this file''s';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'practice_ranking_writer') THEN
    BEGIN
      CREATE ROLE practice_ranking_writer NOLOGIN;
    EXCEPTION WHEN duplicate_object OR unique_violation THEN
      NULL;   -- CloudNativePG made it between the check and the CREATE: the role this file wants
    END;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.practice_ranking_runs (
  run_id           uuid        PRIMARY KEY,
  session          date        NOT NULL,
  made_at          timestamptz NOT NULL,
  stored_at        timestamptz NOT NULL DEFAULT now(),
  code_sha         text        NOT NULL,
  image            text,
  lists            smallint    NOT NULL CHECK (lists >= 0),
  models           smallint    NOT NULL CHECK (models >= 0),
  ids_as_of        date,
  vendor_tags      text[]      NOT NULL CHECK (cardinality(vendor_tags) > 0),
  subscription_ids text[]      NOT NULL DEFAULT '{}',
  document         jsonb       NOT NULL CHECK (coalesce(jsonb_typeof(document) = 'object' AND document ->> 'kind' = 'preview'
                                               AND document -> 'practice' = 'true' AND NOT document ? 'scores', false)),
  document_sha256  bytea       NOT NULL CHECK (length(document_sha256) = 32) UNIQUE,
  CONSTRAINT practice_ranking_runs_free CHECK (public.forward_log_tags_free(vendor_tags, subscription_ids))
);

CREATE TABLE IF NOT EXISTS public.practice_ranking_lists (
  run_id  uuid     NOT NULL REFERENCES public.practice_ranking_runs (run_id),
  list_no smallint NOT NULL CHECK (list_no > 0),
  list_id text     NOT NULL,
  names   integer  NOT NULL CHECK (names > 0),
  PRIMARY KEY (run_id, list_no),
  UNIQUE (run_id, list_id)
);

CREATE TABLE IF NOT EXISTS public.practice_ranking_models (
  run_id         uuid     NOT NULL,
  place          smallint NOT NULL CHECK (place > 0),
  file           text     NOT NULL,
  mix            boolean  NOT NULL,
  model_id       text     NOT NULL,
  model          text     NOT NULL,
  horizon_months integer,
  criteria_sha   text,
  price_basis    text[]   NOT NULL,
  stock_list     date,
  list_no        smallint NOT NULL,
  names          text[]   NOT NULL,
  PRIMARY KEY (run_id, place),
  UNIQUE (run_id, file, mix),
  FOREIGN KEY (run_id, list_no) REFERENCES public.practice_ranking_lists (run_id, list_no)
);

CREATE TABLE IF NOT EXISTS public.practice_ranking_scores (
  run_id      uuid             NOT NULL,
  list_no     smallint         NOT NULL,
  rank        integer          NOT NULL CHECK (rank > 0),
  symbol      text             NOT NULL CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  security_id bigint           REFERENCES public.securities (security_id),
  score       double precision NOT NULL CHECK (score > '-Infinity' AND score < 'Infinity'),   -- NaN sorts above Infinity
  PRIMARY KEY (run_id, list_no, rank),
  UNIQUE (symbol, run_id, list_no),   -- one name's places over the runs, too
  FOREIGN KEY (run_id, list_no) REFERENCES public.practice_ranking_lists (run_id, list_no)
);

CREATE OR REPLACE FUNCTION public.practice_ranking_run_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.stored_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a practice ranking is stored at its transaction''s own time' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- A child row only with its run, and only at a place the run or the list said it has.
CREATE OR REPLACE FUNCTION public.practice_ranking_child_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  run record;
  place integer;
  places integer;
BEGIN
  SELECT r.xmin::text::bigint AS made_by, r.lists, r.models INTO run FROM public.practice_ranking_runs r WHERE r.run_id = NEW.run_id;
  IF run.made_by IS DISTINCT FROM (pg_current_xact_id()::text::numeric % 4294967296)::bigint THEN
    RAISE EXCEPTION '% rows are written with their run, in the transaction that inserted it', TG_TABLE_NAME
      USING ERRCODE = 'check_violation';
  END IF;
  CASE TG_TABLE_NAME
    WHEN 'practice_ranking_lists' THEN place := NEW.list_no; places := run.lists;
    WHEN 'practice_ranking_models' THEN place := NEW.place; places := run.models;
    ELSE
      place := NEW.rank;
      SELECT l.names INTO places FROM public.practice_ranking_lists l WHERE l.run_id = NEW.run_id AND l.list_no = NEW.list_no;
  END CASE;
  IF places IS NULL OR place > places THEN   -- no list yet: the foreign key would let one made later in the same statement pass
    RAISE EXCEPTION '%: place % of %', TG_TABLE_NAME, place, coalesce(places::text, 'a list that is not there') USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- At commit. Its owner's rights, so the writer needs none on the tables of security ids.
CREATE OR REPLACE FUNCTION public.practice_ranking_whole() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  bad text;
BEGIN
  IF (SELECT count(*) FROM public.practice_ranking_lists l WHERE l.run_id = NEW.run_id) <> NEW.lists
     OR (SELECT count(*) FROM public.practice_ranking_models m WHERE m.run_id = NEW.run_id) <> NEW.models THEN
    RAISE EXCEPTION 'a practice ranking holds another number of lists or models than it says' USING ERRCODE = 'check_violation';
  END IF;
  SELECT string_agg(l.list_id, ', ') INTO bad FROM public.practice_ranking_lists l
   WHERE l.run_id = NEW.run_id
     AND (l.names, l.names) <> (SELECT count(*)::integer, coalesce(max(s.rank), 0)::integer
                               FROM public.practice_ranking_scores s WHERE s.run_id = l.run_id AND s.list_no = l.list_no);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'a practice ranking holds another number of names than it says, in %', bad USING ERRCODE = 'check_violation';
  END IF;
  SELECT string_agg(l.list_id, ', ') INTO bad FROM public.practice_ranking_lists l
   WHERE l.run_id = NEW.run_id
     AND NOT EXISTS (SELECT 1 FROM public.practice_ranking_models m WHERE m.run_id = l.run_id AND m.list_no = l.list_no);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'a practice ranking has a list that no model ranked: %', bad USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.ids_as_of IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.security_id_runs d WHERE d.snapshot_date = NEW.ids_as_of AND NOT d.skipped) THEN
    RAISE EXCEPTION 'a practice ranking has ids as of %, whose listing was not read', NEW.ids_as_of USING ERRCODE = 'check_violation';
  END IF;
  -- With no ids_as_of nothing below matches, so any id is refused.
  SELECT string_agg(DISTINCT s.symbol, ', ') INTO bad FROM public.practice_ranking_scores s
   WHERE s.run_id = NEW.run_id AND s.security_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.security_symbols y
                      WHERE y.source = 'schwab' AND y.vendor = 'free' AND y.symbol = s.symbol AND y.security_id = s.security_id
                        AND y.valid_from <= NEW.ids_as_of AND (y.valid_to IS NULL OR y.valid_to >= NEW.ids_as_of));
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'a practice ranking gives a security id its symbol did not have on %: %', coalesce(NEW.ids_as_of::text, 'no day'), left(bad, 200)
      USING ERRCODE = 'check_violation';
  END IF;
  -- One day's ids on a list of another day would name whoever took a symbol over in between.
  SELECT string_agg(m.file, ', ') INTO bad FROM public.practice_ranking_models m
   WHERE m.run_id = NEW.run_id AND m.stock_list IS DISTINCT FROM NEW.ids_as_of
     AND m.list_no IN (SELECT i.list_no FROM public.practice_ranking_scores i WHERE i.run_id = NEW.run_id AND i.security_id IS NOT NULL);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'a practice ranking has ids of % on a list ranked from another day''s stock list, in %', NEW.ids_as_of, left(bad, 200)
      USING ERRCODE = 'check_violation';
  END IF;
  -- A name without an id is matched by its symbol. A list has ids or has none, so one left out cannot pass for one not known.
  SELECT string_agg(DISTINCT s.symbol, ', ') INTO bad FROM public.practice_ranking_scores s
    JOIN public.security_symbols y ON y.source = 'schwab' AND y.vendor = 'free' AND y.symbol = s.symbol
     AND y.valid_from <= NEW.ids_as_of AND (y.valid_to IS NULL OR y.valid_to >= NEW.ids_as_of)
   WHERE s.run_id = NEW.run_id AND s.security_id IS NULL
     AND s.list_no IN (SELECT i.list_no FROM public.practice_ranking_scores i WHERE i.run_id = NEW.run_id AND i.security_id IS NOT NULL);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'a practice ranking leaves out the security id its symbol had on %: %', NEW.ids_as_of, left(bad, 200) USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.practice_ranking_whole() FROM PUBLIC;
-- Replaced above, so it is locked: one that another role made keeps its owner and its grants through that.
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_proc p WHERE p.oid = 'public.practice_ranking_whole()'::regprocedure
               AND (pg_get_userbyid(p.proowner) NOT IN (current_user, 'practice_ranking_checker')
                    OR EXISTS (SELECT FROM aclexplode(p.proacl) g WHERE g.grantee <> p.proowner))) THEN
    RAISE EXCEPTION '046: practice_ranking_whole() was made by, or is granted to, another role';
  END IF;
END $$;
ALTER FUNCTION public.practice_ranking_whole() OWNER TO practice_ranking_checker;

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['practice_ranking_runs', 'practice_ranking_lists', 'practice_ranking_models', 'practice_ranking_scores'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS no_change ON public.%I', t);
    EXECUTE format('CREATE TRIGGER no_change BEFORE UPDATE OR DELETE OR TRUNCATE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change()', t);
    IF t <> 'practice_ranking_runs' THEN
      EXECUTE format('DROP TRIGGER IF EXISTS with_run ON public.%I', t);
      EXECUTE format('CREATE TRIGGER with_run BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.practice_ranking_child_guard()', t);
    END IF;
  END LOOP;
END $$;
DROP TRIGGER IF EXISTS stored_now ON public.practice_ranking_runs;
CREATE TRIGGER stored_now BEFORE INSERT ON public.practice_ranking_runs
  FOR EACH ROW EXECUTE FUNCTION public.practice_ranking_run_guard();
DROP TRIGGER IF EXISTS whole ON public.practice_ranking_runs;
CREATE CONSTRAINT TRIGGER whole AFTER INSERT ON public.practice_ranking_runs
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.practice_ranking_whole();

-- What changed from one run to another, a row for each pair of lists that the same criteria file ranks in both.
-- A company is the same by its security id, whatever its symbol. Where either run has no id for it, by its symbol; a symbol
-- whose two ids differ is two companies. Ranks are compared among the companies in both lists (Spearman's correlation).
CREATE OR REPLACE FUNCTION public.practice_ranking_change(from_run uuid, to_run uuid)
RETURNS TABLE (files text[], mix boolean, model text, horizon_months integer, names_from integer, names_to integer,
               in_both integer, rank_correlation double precision, kept_top_10 integer, kept_top_20 integer,
               kept_top_100 integer, joined text[], gone text[])
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp
-- The planner takes these lists for a handful of rows and compares every name with every other: 61 s for two real runs.
SET enable_nestloop = off
AS $$
  WITH pairs AS (
    SELECT a.list_no AS a_no, b.list_no AS b_no, array_agg(b.file ORDER BY b.place) AS files, b.mix, min(b.model) AS model,
           min(b.horizon_months) AS horizon_months, min(b.place) AS place
      FROM public.practice_ranking_models a JOIN public.practice_ranking_models b ON b.file = a.file AND b.mix = a.mix
     WHERE a.run_id = from_run AND b.run_id = to_run
     GROUP BY a.list_no, b.list_no, b.mix
  ),
  a AS (SELECT p.place, s.symbol, s.security_id, s.rank FROM pairs p
          JOIN public.practice_ranking_scores s ON s.run_id = from_run AND s.list_no = p.a_no),
  b AS (SELECT p.place, s.symbol, s.security_id, s.rank FROM pairs p
          JOIN public.practice_ranking_scores s ON s.run_id = to_run AND s.list_no = p.b_no),
  by_id AS (SELECT a.place, a.rank AS a_rank, b.rank AS b_rank FROM a JOIN b ON b.place = a.place AND b.security_id = a.security_id),
  same AS (
    SELECT * FROM by_id
    UNION ALL
    SELECT a.place, a.rank, b.rank FROM a JOIN b ON b.place = a.place AND b.symbol = a.symbol
     WHERE (a.security_id IS NULL OR b.security_id IS NULL)
       AND NOT EXISTS (SELECT 1 FROM by_id i WHERE i.place = a.place AND i.a_rank = a.rank)
       AND NOT EXISTS (SELECT 1 FROM by_id i WHERE i.place = b.place AND i.b_rank = b.rank)
  ),
  placed AS (
    SELECT s.*, row_number() OVER (PARTITION BY s.place ORDER BY s.a_rank) AS a_among,
           row_number() OVER (PARTITION BY s.place ORDER BY s.b_rank) AS b_among FROM same s
  ),
  counted AS (
    SELECT c.place, count(*)::integer AS n, corr(c.a_among, c.b_among) AS r,
           (count(*) FILTER (WHERE c.a_rank <= 10 AND c.b_rank <= 10))::integer AS k10,
           (count(*) FILTER (WHERE c.a_rank <= 20 AND c.b_rank <= 20))::integer AS k20,
           (count(*) FILTER (WHERE c.a_rank <= 100 AND c.b_rank <= 100))::integer AS k100
      FROM placed c GROUP BY c.place
  )
  SELECT p.files, p.mix, p.model, p.horizon_months,
         (SELECT count(*)::integer FROM a WHERE a.place = p.place), (SELECT count(*)::integer FROM b WHERE b.place = p.place),
         coalesce(c.n, 0), c.r, coalesce(c.k10, 0), coalesce(c.k20, 0), coalesce(c.k100, 0),
         ARRAY(SELECT b.symbol FROM b WHERE b.place = p.place
                  AND NOT EXISTS (SELECT 1 FROM same s WHERE s.place = b.place AND s.b_rank = b.rank) ORDER BY b.rank),
         ARRAY(SELECT a.symbol FROM a WHERE a.place = p.place
                  AND NOT EXISTS (SELECT 1 FROM same s WHERE s.place = a.place AND s.a_rank = a.rank) ORDER BY a.rank)
    FROM pairs p LEFT JOIN counted c ON c.place = p.place
   ORDER BY p.place
$$;

-- Asked again now that each exists and is locked by this transaction: one made by another role after the first look was kept as it was.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE 'practice\_ranking\_%'
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'practice\_ranking\_%') o
   WHERE o.owner <> current_user AND (o.name, o.owner) <> ('practice_ranking_whole', 'practice_ranking_checker');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '046: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

-- 020's default privileges give the store every write on a new table.
REVOKE ALL ON public.practice_ranking_runs, public.practice_ranking_lists, public.practice_ranking_models,
  public.practice_ranking_scores FROM marketstore;
GRANT USAGE ON SCHEMA public TO practice_ranking_writer, practice_ranking_checker;
GRANT SELECT ON public.practice_ranking_runs, public.practice_ranking_lists, public.practice_ranking_models,
  public.practice_ranking_scores, public.security_symbols, public.security_id_runs TO practice_ranking_checker;
GRANT SELECT, INSERT ON public.practice_ranking_runs, public.practice_ranking_lists, public.practice_ranking_models,
  public.practice_ranking_scores TO practice_ranking_writer;
ALTER ROLE practice_ranking_writer SET statement_timeout = '120s';
ALTER ROLE practice_ranking_writer SET idle_in_transaction_session_timeout = '60s';

COMMENT ON FUNCTION public.practice_ranking_change(uuid, uuid) IS
'What changed from one practice ranking to a later one: names in both lists, their rank correlation, how many of the top 10, 20 and 100 stayed, who joined and who is gone. SELECT * FROM practice_ranking_change(<from run_id>, <to run_id>).';
COMMENT ON TABLE public.practice_ranking_runs IS
'Used for: looking back at practice rankings and comparing one with the next. PRACTICE ONLY: not the forward log, and no evidence about returns.
One row per `rig preview` run: the monthly ranking taken at a session of the caller''s choice. Read document -> ''faults'' and ''notes'' before using one. Insert-only.';
COMMENT ON COLUMN public.practice_ranking_runs.run_id IS 'this run''s id';
COMMENT ON COLUMN public.practice_ranking_runs.session IS 'the session at whose close the ranking stands';
COMMENT ON COLUMN public.practice_ranking_runs.made_at IS 'when the rig made it: what it read was stored by then, and can be newer than the session';
COMMENT ON COLUMN public.practice_ranking_runs.stored_at IS 'when it was stored here: long after made_at for one imported from a Job''s log';
COMMENT ON COLUMN public.practice_ranking_runs.code_sha IS 'the rig''s commit';
COMMENT ON COLUMN public.practice_ranking_runs.image IS 'the image it ran on, or NULL when not told';
COMMENT ON COLUMN public.practice_ranking_runs.lists IS 'how many score lists it has; checked at commit';
COMMENT ON COLUMN public.practice_ranking_runs.models IS 'how many models and mixes it ranked; checked at commit';
COMMENT ON COLUMN public.practice_ranking_runs.ids_as_of IS 'the listing day its security ids were looked up on, which can be after the session (2026-12-22 for the run of 2026-11-30); NULL when it has none';
COMMENT ON COLUMN public.practice_ranking_runs.vendor_tags IS 'where its inputs came from; free sources only';
COMMENT ON COLUMN public.practice_ranking_runs.subscription_ids IS 'always empty: nothing a subscription gave is stored here';
COMMENT ON COLUMN public.practice_ranking_runs.document IS 'the rig''s JSON document without its scores: faults, notes, refusals, and per model the inputs read (panels) and any field without a column';
COMMENT ON COLUMN public.practice_ranking_runs.document_sha256 IS 'sha256 of the whole document as printed, scores included; a run is stored once';
COMMENT ON TABLE public.practice_ranking_lists IS
'Used for: finding a practice ranking''s score lists. PRACTICE ONLY. Models that differ only in their book share a list.';
COMMENT ON COLUMN public.practice_ranking_lists.run_id IS 'the run';
COMMENT ON COLUMN public.practice_ranking_lists.list_no IS 'the list''s number in its run, from 1';
COMMENT ON COLUMN public.practice_ranking_lists.list_id IS 'its key in the document: the first model that has it';
COMMENT ON COLUMN public.practice_ranking_lists.names IS 'how many names it ranks; checked at commit';
COMMENT ON TABLE public.practice_ranking_models IS
'Used for: what each model of a practice ranking would hold. PRACTICE ONLY. One row per criteria file, and one for the equal-weight mix of its inputs. A model refused altogether is only in the run''s document.';
COMMENT ON COLUMN public.practice_ranking_models.run_id IS 'the run';
COMMENT ON COLUMN public.practice_ranking_models.place IS 'its place in the document, from 1';
COMMENT ON COLUMN public.practice_ranking_models.file IS 'the criteria file, without .md';
COMMENT ON COLUMN public.practice_ranking_models.mix IS 'whether this is the equal-weight mix of the file''s inputs and not its model';
COMMENT ON COLUMN public.practice_ranking_models.model_id IS 'the trial id, or equal_weight_mix:<hash of its definition>';
COMMENT ON COLUMN public.practice_ranking_models.model IS 'the kind of model';
COMMENT ON COLUMN public.practice_ranking_models.horizon_months IS 'the months ahead it ranks for; NULL for a mix';
COMMENT ON COLUMN public.practice_ranking_models.criteria_sha IS 'the criteria file''s Git blob; NULL for a mix';
COMMENT ON COLUMN public.practice_ranking_models.price_basis IS 'the price adjustments it read';
COMMENT ON COLUMN public.practice_ranking_models.stock_list IS 'the day of the stock list it ranked';
COMMENT ON COLUMN public.practice_ranking_models.list_no IS 'its score list';
COMMENT ON COLUMN public.practice_ranking_models.names IS 'the names its book would hold, best first; not always the top of the list (a Roth book leaves some companies out)';
COMMENT ON TABLE public.practice_ranking_scores IS
'Used for: the place and score of any name in a practice ranking. PRACTICE ONLY. About 14,400 rows a run.';
COMMENT ON COLUMN public.practice_ranking_scores.run_id IS 'the run';
COMMENT ON COLUMN public.practice_ranking_scores.list_no IS 'the score list';
COMMENT ON COLUMN public.practice_ranking_scores.rank IS '1 is the best; ties go by symbol';
COMMENT ON COLUMN public.practice_ranking_scores.symbol IS 'the symbol, as the stock list writes it';
COMMENT ON COLUMN public.practice_ranking_scores.security_id IS 'our id of the security on the run''s ids_as_of; NULL when the symbol had none, and for a whole list ranked from another day''s stock list';
COMMENT ON COLUMN public.practice_ranking_scores.score IS 'the model''s score, comparable only within its list';
