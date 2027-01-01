-- Why a model placed each stock of a month's ranking where it did, and the stock's fifth of volatility (data-estate phase 3zza).
--
--   forward_log_reasons       one row per model entry that has them: the inputs, and the base their parts are added to
--   forward_log_reason_names  one row per ranked name: its fifth, the part of each input, where it stands on each, and the same in words
--
-- They explain a ranking and are no part of it: the entry and its hash (018) do not cover them, and nothing reads them to
-- choose, rank or weigh a stock. `rig record` writes them in a transaction of its own after the entry's, because an entry can
-- never be recorded again: whatever goes wrong here costs the reasons alone. So recorded_at is their own time. The
-- rig writes them in the run that wrote the entry, after the last entry of that run, and has no command that adds them later.
--
-- What the triggers and checks hold:
--   - a name's parts and the set's base add up to its recorded score within 1e-8 (each is kept to ten decimal places). That is
--     all the database can check: which part belongs to which input is the rig's to get right, and its tests'. A set without
--     a split says why, and its names have their fifth alone;
--   - a set is written whole, once, and only after its entry's transaction, when the ranking can grow no more: its names in the transaction that inserted it, one for every ranked name at commit;
--   - nothing is updated, deleted or truncated (018's trigger), and only forward_log_writer or the owner writes (018's guard).
-- An entry holds free data only (018), and these are made of what it read, so no purge is ever owed.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.forward_log_reasons (
  entry_id    uuid        PRIMARY KEY REFERENCES public.forward_log_entries (entry_id),
  inputs      text[]      NOT NULL CHECK (array_position(inputs, NULL) IS NULL AND array_position(inputs, '') IS NULL),
  base        numeric     CHECK (base > '-Infinity'::numeric AND base < 'Infinity'::numeric),   -- finite
  why_none    text        CHECK (why_none ~ '\S'),
  code_sha    text        NOT NULL CHECK (code_sha ~ '\S'),
  recorded_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT forward_log_reasons_split CHECK ((why_none IS NULL) = (base IS NOT NULL) AND (why_none IS NULL) = (cardinality(inputs) > 0))
);

CREATE TABLE IF NOT EXISTS public.forward_log_reason_names (
  entry_id  uuid      NOT NULL REFERENCES public.forward_log_reasons (entry_id),
  symbol    text      NOT NULL,
  fifth     smallint  CHECK (fifth BETWEEN 1 AND 5),
  parts     numeric[],
  standings numeric[] CHECK (0 <= ALL (standings) AND 1 >= ALL (standings)),
  in_favour text[]    CHECK (cardinality(in_favour) <= 3 AND array_position(in_favour, NULL) IS NULL AND array_position(in_favour, '') IS NULL),
  against   text      CHECK (against ~ '\S'),
  apart     text      CHECK (apart ~ '\S'),
  PRIMARY KEY (entry_id, symbol),
  FOREIGN KEY (entry_id, symbol) REFERENCES public.forward_log_rankings (entry_id, symbol)
);

CREATE OR REPLACE FUNCTION public.forward_log_reasons_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'reasons are recorded at their transaction''s own time' USING ERRCODE = 'check_violation';
  END IF;
  -- An entry's ranking can grow until its transaction ends (018), and its recorded_at is that transaction's time. An entry not
  -- there yet, one the same statement is still to insert, is refused too.
  IF NOT EXISTS (SELECT 1 FROM public.forward_log_entries e WHERE e.entry_id = NEW.entry_id AND e.recorded_at < now()) THEN
    RAISE EXCEPTION 'reasons are written after their entry''s own transaction' USING ERRCODE = 'check_violation';
  END IF;
  -- A list made of licensed data (075: its kind is sharadar_<name>) is kept as names and places alone.
  IF EXISTS (SELECT 1 FROM public.forward_log_entries e WHERE e.entry_id = NEW.entry_id AND starts_with(e.model, 'sharadar_')) THEN
    RAISE EXCEPTION 'a list made of licensed data has no reasons' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.forward_log_reason_names_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  of record;
  recorded numeric;
BEGIN
  SELECT r.xmin::text::bigint AS made_by, r.base, cardinality(r.inputs) AS inputs INTO of FROM public.forward_log_reasons r WHERE r.entry_id = NEW.entry_id;
  IF of.made_by IS DISTINCT FROM (pg_current_xact_id()::text::numeric % 4294967296)::bigint THEN
    RAISE EXCEPTION 'the reasons of a name are written with their set, in the transaction that inserted it' USING ERRCODE = 'check_violation';
  END IF;
  IF of.base IS NULL THEN
    IF num_nonnulls(NEW.parts, NEW.standings, NEW.in_favour, NEW.against, NEW.apart) > 0 THEN
      RAISE EXCEPTION 'a set without a split gives a name its fifth alone' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.in_favour IS NULL OR cardinality(NEW.parts) IS DISTINCT FROM of.inputs OR cardinality(NEW.standings) IS DISTINCT FROM of.inputs
     OR array_position(NEW.parts, NULL) IS NOT NULL OR array_position(NEW.standings, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'a name has a part and a standing for each input' USING ERRCODE = 'check_violation';
  END IF;
  SELECT k.score INTO recorded FROM public.forward_log_rankings k WHERE k.entry_id = NEW.entry_id AND k.symbol = NEW.symbol;
  -- A name that was not ranked has no score here, and NaN is above every number: both are refused.
  IF (abs(of.base + (SELECT sum(p) FROM unnest(NEW.parts) AS p) - recorded) <= 0.00000001) IS NOT TRUE THEN
    RAISE EXCEPTION 'the parts of a name''s score do not add up to the score recorded' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- At commit.
CREATE OR REPLACE FUNCTION public.forward_log_reasons_whole() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (SELECT count(*) FROM public.forward_log_reason_names n WHERE n.entry_id = NEW.entry_id)
     <> (SELECT count(*) FROM public.forward_log_rankings k WHERE k.entry_id = NEW.entry_id)
     OR NOT EXISTS (SELECT 1 FROM public.forward_log_rankings k WHERE k.entry_id = NEW.entry_id) THEN
    RAISE EXCEPTION 'reasons are of every name a model ranked' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;

-- As in 018: refuse to adopt a table or function of these names that an application role made first. Asked once they are all
-- there, and before anything is granted or bound to one. The tables are locked first, since IF NOT EXISTS locks nothing it skips,
-- and the functions are this transaction's own rows by now: until it ends nobody else can drop, rename or replace any of them.
LOCK TABLE public.forward_log_reasons, public.forward_log_reason_names IN ACCESS EXCLUSIVE MODE;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE 'forward\_log\_reason%'
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'forward\_log\_reason%') o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '066: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['forward_log_reasons', 'forward_log_reason_names'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS no_change ON public.%I', t);
    EXECUTE format('CREATE TRIGGER no_change BEFORE UPDATE OR DELETE OR TRUNCATE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change()', t);
    EXECUTE format('DROP TRIGGER IF EXISTS a_writer ON public.%I', t);   -- the first by name, so the first to run
    EXECUTE format('CREATE TRIGGER a_writer BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.forward_log_writer_guard(%L)', t, 'forward_log_writer');
    EXECUTE format('DROP TRIGGER IF EXISTS guard ON public.%I', t);
    EXECUTE format('CREATE TRIGGER guard BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.%I()', t, t || '_guard');
  END LOOP;
END $$;
DROP TRIGGER IF EXISTS whole ON public.forward_log_reasons;
CREATE CONSTRAINT TRIGGER whole AFTER INSERT ON public.forward_log_reasons
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.forward_log_reasons_whole();

-- 020's default privileges give a new table to the store and to the main Grafana's login: as the rest of the log, neither has it (052).
REVOKE ALL ON public.forward_log_reasons, public.forward_log_reason_names FROM marketstore, grafana;
GRANT SELECT, INSERT ON public.forward_log_reasons, public.forward_log_reason_names TO forward_log_writer;

COMMENT ON TABLE public.forward_log_reasons IS
'Used for: showing why a model placed a stock where it did, beside the month''s picks. One row per model entry of the forward log that has them. It explains the ranking, is not a forecast, and nothing reads it to choose a stock.';
COMMENT ON COLUMN public.forward_log_reasons.entry_id IS 'the forward log''s entry';
COMMENT ON COLUMN public.forward_log_reasons.inputs IS 'the model''s inputs, by the rig''s name of each feature: the order of every parts and standings below; empty without a split';
COMMENT ON COLUMN public.forward_log_reasons.base IS 'what a name''s parts are added to; the same for every name of the entry; NULL without a split';
COMMENT ON COLUMN public.forward_log_reasons.why_none IS 'why the scores have no split into the inputs, or NULL when they have';
COMMENT ON COLUMN public.forward_log_reasons.code_sha IS 'the rig''s commit that made them';
COMMENT ON COLUMN public.forward_log_reasons.recorded_at IS 'when they were written: in the run that wrote the entry, after its last entry';
COMMENT ON TABLE public.forward_log_reason_names IS
'Used for: the reasons and the fifth of volatility of any ranked name. One row per name of an entry''s ranking, about 29,000 a month.';
COMMENT ON COLUMN public.forward_log_reason_names.entry_id IS 'the forward log''s entry';
COMMENT ON COLUMN public.forward_log_reason_names.symbol IS 'the symbol, as the ranking has it';
COMMENT ON COLUMN public.forward_log_reason_names.fifth IS 'its fifth, by the last month''s daily volatility, of every stock on the month''s list that has one, ranked by the model or not: 1 the calmest, 5 the most volatile; NULL when no volatility was read for the model, or there is none for this stock that month';
COMMENT ON COLUMN public.forward_log_reason_names.parts IS 'how much each input raised (above 0) or lowered its score; with the base they add up to it; NULL without a split';
COMMENT ON COLUMN public.forward_log_reason_names.standings IS 'where it stands on each input: the share of the names the model scored below it, a tie counted half; NULL without a split';
COMMENT ON COLUMN public.forward_log_reason_names.in_favour IS 'the largest parts above 0 in words, the largest first, three at most; empty when none of them is large enough to name; NULL without a split';
COMMENT ON COLUMN public.forward_log_reason_names.against IS 'the largest part below 0 in words; NULL when none is large enough to name, and without a split';
COMMENT ON COLUMN public.forward_log_reason_names.apart IS 'the two inputs of trading, each by itself, in words and on the side it counted. in_favour and against have their sum, once; NULL where the model has not both, and without a split';
