-- The forward log takes a month's list made of Sharadar's data: the names and their places, and nothing else of it
-- (data-estate phase 3zk; operator, 2026-12-31: "company names and their places from lists made with Sharadar's data,
-- and no Sharadar figures or scores"). Why here and not beside the licensed tables: chalupa-brain
-- workstreams/data-estate/briefs/2027-01-where-lists-made-of-sharadars-data-are-kept.md.
--
-- 018 took free data only, because an entry can never be deleted and licensed rows may have to be. A list of names in
-- order is a Derived Work under Sharadar's terms (section 4) and may be kept (section 10), so no deletion is owed.
-- Such an entry says so itself: its vendor_tags hold derived:sharadar beside free ones, and no subscription.
-- What the database holds it to:
--   - every other tag that is not free, a licensed one above all, and any subscription are refused, as before; beside
--     derived:sharadar a tag is a free source by name, in small letters, so that it holds no figure;
--   - it is a model's entry of the contribution book, never a fund, the mix, or a Roth book; its model is sharadar_<kind>
--     and its id sharadar-<name>, and no other entry has either. By that kind the exporter's count (034, 035) leaves it
--     out, so MonthlyRankingNotRecorded still fires when only such a list was recorded;
--   - its place among the month's entries is 101 to 9999, after our own models, and its stage is untested;
--   - it has no message line: names go to Discord by a decision of their own;
--   - no score on its lines or its ranking; its places are 1, 2, 3 and on, written in that order; one weight for every
--     line, 1 over the number of names held; the lines are the ranking's first names, each there or said to have no price;
--   - what it says of itself (model_id, code_sha, criteria_sha, panels) has one exact shape: short names, hashes, a time,
--     that number, and the names held without a price. A figure written as text fits none of them.
-- Left to the rig (py-ranking-rig rig/forwardlog.py), as entry_hash is: that a line's reference close is Schwab's, and
-- that a model's name, a hash and a ticker symbol are what they say they are.
--
-- forward_log_tags_free is unchanged, and the report and the page's views show names by it: such an entry reads there
-- as recorded, with its names withheld and no score, until the operator says otherwise.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.forward_log_tags_derived(p_tags text[], p_subs text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT cardinality(p_subs) = 0 AND pg_catalog.array_position(p_tags, NULL) IS NULL
     AND 'derived:sharadar' = ANY (p_tags)
     AND NOT EXISTS (SELECT 1 FROM unnest(p_tags) AS t(tag) WHERE t.tag !~ '^free:[a-z]{1,24}$' AND t.tag <> 'derived:sharadar')
$$;

-- What py-ranking-rig's places_entry writes, and nothing else. False, never NULL, on any other shape.
CREATE OR REPLACE FUNCTION public.forward_log_derived_panels(p jsonb) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  said jsonb;
  k text;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'array' THEN RETURN false; END IF;
  IF jsonb_array_length(p) <> 2 OR jsonb_typeof(p -> 0) <> 'object' OR jsonb_typeof(p -> 1) <> 'object' THEN RETURN false; END IF;
  said := p -> 0;
  IF ARRAY(SELECT x FROM jsonb_object_keys(said) AS x ORDER BY x COLLATE "C")
       <> ARRAY['book_names', 'derived_from', 'inputs_sha', 'made_of', 'mode', 'unpriced', 'version']
     OR ARRAY(SELECT x FROM jsonb_object_keys(p -> 1) AS x) <> ARRAY['prices_as_of'] THEN RETURN false; END IF;
  FOREACH k IN ARRAY ARRAY['book_names', 'derived_from', 'inputs_sha', 'mode', 'version'] LOOP
    IF jsonb_typeof(said -> k) <> 'string' THEN RETURN false; END IF;
  END LOOP;
  IF jsonb_typeof(said -> 'unpriced') <> 'array' OR jsonb_typeof(said -> 'made_of') <> 'array' OR jsonb_typeof(p -> 1 -> 'prices_as_of') <> 'string' THEN RETURN false; END IF;
  RETURN said ->> 'mode' = 'production' AND said ->> 'derived_from' = 'sharadar'
     AND said ->> 'version' ~ '^v[1-9][0-9]{0,3}$'
     AND said ->> 'inputs_sha' ~ '^[0-9a-f]{64}$'
     AND said ->> 'book_names' ~ '^[1-9][0-9]{0,2}$'   -- up to 999: 1 over it has no tie at ten places
     AND p -> 1 ->> 'prices_as_of' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{6})?[+]00:00$'
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(said -> 'made_of') AS u(x)
                      WHERE jsonb_typeof(u.x) <> 'string' OR u.x #>> '{}' !~ '^[a-z]{1,24}$')
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(said -> 'unpriced') AS u(x)
                      WHERE jsonb_typeof(u.x) <> 'string' OR u.x #>> '{}' !~ '^[A-Z][A-Z0-9.-]{0,15}$');
END;
$$;

-- A few hundred rows at most: the scans and the locks the lint warns of cost nothing.
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_free;
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE public.forward_log_entries ADD CONSTRAINT forward_log_entries_free CHECK (
  public.forward_log_tags_free(vendor_tags, subscription_ids) OR public.forward_log_tags_derived(vendor_tags, subscription_ids));
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_derived;
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE public.forward_log_entries ADD CONSTRAINT forward_log_entries_derived CHECK (
  CASE WHEN NOT public.forward_log_tags_derived(vendor_tags, subscription_ids)
  THEN COALESCE(NOT starts_with(model, 'sharadar_') AND NOT starts_with(model_id, 'sharadar-'), true)
  ELSE COALESCE(book = 'contribution' AND stage = 'untested' AND place BETWEEN 101 AND 9999 AND model ~ '^sharadar_[a-z_]{1,30}$' AND price_basis = ARRAY['not_named']
      AND model_id ~ '^sharadar-[a-z][a-z0-9_-]{0,39}$' AND code_sha ~ '^[0-9a-f]{40}$' AND criteria_sha ~ '^[0-9a-f]{64}$'
      AND public.forward_log_derived_panels(panels), false) END);

-- A ranking's score may now be missing; the trigger below asks for it wherever it was asked for before.
-- squawk-ignore ban-drop-not-null
ALTER TABLE public.forward_log_rankings ALTER COLUMN score DROP NOT NULL;

CREATE OR REPLACE FUNCTION public.forward_log_score_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  derived boolean;
  held text;
  unpriced jsonb;
BEGIN
  SELECT public.forward_log_tags_derived(e.vendor_tags, e.subscription_ids), e.panels -> 0 ->> 'book_names', e.panels -> 0 -> 'unpriced'
    INTO derived, held, unpriced FROM public.forward_log_entries e WHERE e.entry_id = NEW.entry_id;
  IF TG_TABLE_NAME = 'forward_log_message_lines' THEN
    IF derived THEN
      RAISE EXCEPTION 'a list made of licensed data has no message line (entry %)', NEW.entry_id USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
  END IF;
  IF derived AND NEW.score IS NOT NULL THEN
    RAISE EXCEPTION 'a list made of licensed data is written without scores (%, entry %)', TG_TABLE_NAME, NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  IF derived AND TG_TABLE_NAME = 'forward_log_lines' THEN   -- held is a whole number from 1: the entry's own check
    IF NEW.rank > held::integer OR NEW.weight <> round(1::numeric / held::integer, 10) OR unpriced ? NEW.symbol THEN
      RAISE EXCEPTION 'a list made of licensed data holds its first names that have a price, at one weight (entry %)', NEW.entry_id
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  IF derived AND TG_TABLE_NAME = 'forward_log_rankings' THEN   -- each row sees those before it, of its own statement too
    IF NEW.rank <> 1 + COALESCE((SELECT max(r.rank) FROM public.forward_log_rankings r WHERE r.entry_id = NEW.entry_id), 0) THEN
      RAISE EXCEPTION 'a list made of licensed data is written by its places, 1 and on (entry %)', NEW.entry_id
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  IF derived IS NOT TRUE AND NEW.score IS NULL AND TG_TABLE_NAME = 'forward_log_rankings' THEN
    RAISE EXCEPTION 'a ranking on free data is written with its scores (entry %)', NEW.entry_id
      USING ERRCODE = 'not_null_violation';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS forward_log_lines_score ON public.forward_log_lines;
CREATE TRIGGER forward_log_lines_score BEFORE INSERT ON public.forward_log_lines
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_score_guard();
DROP TRIGGER IF EXISTS forward_log_message_lines_derived ON public.forward_log_message_lines;
CREATE TRIGGER forward_log_message_lines_derived BEFORE INSERT ON public.forward_log_message_lines
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_score_guard();
DROP TRIGGER IF EXISTS forward_log_rankings_score ON public.forward_log_rankings;
CREATE TRIGGER forward_log_rankings_score BEFORE INSERT ON public.forward_log_rankings
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_score_guard();

-- The time of its prices is one near the month's first open. The book is the ranking's first names, each with its line or
-- said to have no price: checked at commit, when all are there.
CREATE OR REPLACE FUNCTION public.forward_log_derived_whole() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  held integer;
  unpriced text[];
BEGIN
  IF NOT public.forward_log_tags_derived(NEW.vendor_tags, NEW.subscription_ids) THEN RETURN NULL; END IF;
  -- A real time, near the month's first open: no other number fits. (A week after it too: a holiday can move the open.)
  IF abs(extract(epoch FROM (NEW.panels -> 1 ->> 'prices_as_of')::timestamptz - public.forward_log_first_open(NEW.period))) > 7 * 86400 THEN
    RAISE EXCEPTION 'the prices of a list made of licensed data are of the days around its first open (entry %)', NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  held := (NEW.panels -> 0 ->> 'book_names')::integer;
  unpriced := ARRAY(SELECT jsonb_array_elements_text(NEW.panels -> 0 -> 'unpriced'));
  IF (SELECT count(*) FROM public.forward_log_rankings r WHERE r.entry_id = NEW.entry_id) < held
     OR (SELECT count(*) FROM public.forward_log_lines l WHERE l.entry_id = NEW.entry_id) + cardinality(unpriced) <> held
     OR EXISTS (SELECT 1 FROM public.forward_log_rankings r WHERE r.entry_id = NEW.entry_id AND r.rank <= held
                   AND (r.symbol = ANY (unpriced)) = EXISTS (SELECT 1 FROM public.forward_log_lines l
                         WHERE l.entry_id = r.entry_id AND l.rank = r.rank AND l.symbol = r.symbol)) THEN
    RAISE EXCEPTION 'the book of a list made of licensed data is its first names, each with a line or without a price (entry %)', NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS forward_log_entries_book ON public.forward_log_entries;
CREATE CONSTRAINT TRIGGER forward_log_entries_book
  AFTER INSERT ON public.forward_log_entries
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_derived_whole();

-- As in 018, a function of these names that an application role made is not adopted. Asked here, once they are replaced:
-- replacing one keeps its owner, so this also sees one made while this file ran. A refusal undoes the whole file.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
   WHERE p.pronamespace = 'public'::regnamespace AND r.rolname <> current_user
     AND p.proname IN ('forward_log_tags_derived', 'forward_log_derived_panels', 'forward_log_score_guard', 'forward_log_derived_whole');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to replace functions not owned by %: %', current_user, bad;
  END IF;
END $$;

-- PostgreSQL's log can hold a refused row, the names of a list among it, in the statement's DETAIL and in 031's message.
-- For the writer nothing below a crash is logged, as for sharadar_compare (038): only a superuser can set this, and the
-- Job's own log says each error's kind.
ALTER ROLE forward_log_writer SET log_min_messages = 'panic';
