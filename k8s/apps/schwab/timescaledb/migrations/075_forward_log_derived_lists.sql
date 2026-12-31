-- The forward log takes a month's list made of Sharadar's data: the names and their places, and nothing else of it
-- (data-estate phase 3zk; operator, 2026-12-31: "company names and their places from lists made with Sharadar's data,
-- and no Sharadar figures or scores"). Why here and not beside the licensed tables: chalupa-brain
-- workstreams/data-estate/briefs/2027-01-where-lists-made-of-sharadars-data-are-kept.md.
--
-- 018 took free data only, because an entry can never be deleted and licensed rows may have to be. A list of names in
-- order is a Derived Work under Sharadar's terms (section 4) and may be kept (section 10), so no deletion is owed.
-- Such an entry says so itself: its vendor_tags hold derived:sharadar beside free ones, and no subscription.
-- What the database holds it to:
--   - every other tag that is not free, a licensed one above all, and any subscription are refused, as before;
--   - it is a model's entry of the contribution book: never a fund, the mix, or a Roth book;
--   - no score on its lines or its ranking; its places are 1, 2, 3 and on, written in that order; one weight for every
--     line, 1 over the number of names held;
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
     AND NOT EXISTS (SELECT 1 FROM unnest(p_tags) AS t(tag) WHERE t.tag NOT LIKE 'free:_%' AND t.tag <> 'derived:sharadar')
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
       <> ARRAY['book_names', 'derived_from', 'inputs_sha', 'mode', 'unpriced', 'version']
     OR ARRAY(SELECT x FROM jsonb_object_keys(p -> 1) AS x) <> ARRAY['prices_as_of'] THEN RETURN false; END IF;
  FOREACH k IN ARRAY ARRAY['book_names', 'derived_from', 'inputs_sha', 'mode', 'version'] LOOP
    IF jsonb_typeof(said -> k) <> 'string' THEN RETURN false; END IF;
  END LOOP;
  IF jsonb_typeof(said -> 'unpriced') <> 'array' OR jsonb_typeof(p -> 1 -> 'prices_as_of') <> 'string' THEN RETURN false; END IF;
  RETURN said ->> 'mode' = 'production' AND said ->> 'derived_from' = 'sharadar'
     AND said ->> 'version' ~ '^v[1-9][0-9]{0,3}$'
     AND said ->> 'inputs_sha' ~ '^[0-9a-f]{64}$'
     AND said ->> 'book_names' ~ '^[1-9][0-9]{0,2}$'   -- up to 999: 1 over it has no tie at ten places
     AND p -> 1 ->> 'prices_as_of' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{6})?[+]00:00$'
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
  NOT public.forward_log_tags_derived(vendor_tags, subscription_ids)
  OR COALESCE(book = 'contribution' AND model <> 'equal_weight_mix' AND price_basis = ARRAY['not_named']
      AND model_id ~ '^sharadar-[a-z][a-z0-9_-]{0,39}$' AND code_sha ~ '^[0-9a-f]{40}$' AND criteria_sha ~ '^[0-9a-f]{64}$'
      AND public.forward_log_derived_panels(panels), false));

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
BEGIN
  SELECT public.forward_log_tags_derived(e.vendor_tags, e.subscription_ids), e.panels -> 0 ->> 'book_names' INTO derived, held
    FROM public.forward_log_entries e WHERE e.entry_id = NEW.entry_id;
  IF derived AND NEW.score IS NOT NULL THEN
    RAISE EXCEPTION 'a list made of licensed data is written without scores (%, entry %)', TG_TABLE_NAME, NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  IF derived AND TG_TABLE_NAME = 'forward_log_lines' THEN   -- held is a whole number from 1: the entry's own check
    IF NEW.rank > held::integer OR NEW.weight <> round(1::numeric / held::integer, 10) THEN
      RAISE EXCEPTION 'a list made of licensed data holds its first names at one weight (entry %)', NEW.entry_id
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
DROP TRIGGER IF EXISTS forward_log_rankings_score ON public.forward_log_rankings;
CREATE TRIGGER forward_log_rankings_score BEFORE INSERT ON public.forward_log_rankings
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_score_guard();

-- 031's check of a row's security id, as it was, but that it names no stock of such a list: its message is an error's first
-- line, which is logged and handed on. For every other entry the message is word for word 031's.
CREATE OR REPLACE FUNCTION public.forward_log_security_id_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
  on_day date;
  last_day date;
  want bigint;
  who text;
BEGIN
  SELECT min(l.ref_close_date), max(l.ref_close_date) INTO on_day, last_day FROM public.forward_log_lines l WHERE l.entry_id = NEW.entry_id;
  IF on_day <> last_day AND (EXISTS (SELECT 1 FROM public.forward_log_lines l WHERE l.entry_id = NEW.entry_id AND l.security_id IS NOT NULL)
                             OR EXISTS (SELECT 1 FROM public.forward_log_rankings k WHERE k.entry_id = NEW.entry_id AND k.security_id IS NOT NULL)) THEN
    RAISE EXCEPTION '%: entry % has security ids and closes of two dates, % and %', TG_TABLE_NAME, NEW.entry_id, on_day, last_day
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.security_id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT CASE WHEN public.forward_log_tags_derived(e.vendor_tags, e.subscription_ids) THEN 'a name of a list made of licensed data'
              ELSE NEW.symbol || ' is written with security id ' || NEW.security_id END INTO who
    FROM public.forward_log_entries e WHERE e.entry_id = NEW.entry_id;
  IF NOT EXISTS (SELECT 1 FROM public.security_id_runs d WHERE d.snapshot_date = on_day AND NOT d.skipped) THEN
    RAISE EXCEPTION '%: %, and the listing of % was not read', TG_TABLE_NAME, who, coalesce(on_day::text, 'no known date') USING ERRCODE = 'check_violation';
  END IF;
  SELECT y.security_id INTO want FROM public.security_symbols y
   WHERE y.source = 'schwab' AND y.vendor = 'free' AND y.symbol = NEW.symbol AND y.valid_from <= on_day AND (y.valid_to IS NULL OR y.valid_to >= on_day);
  IF NEW.security_id IS DISTINCT FROM want AND who LIKE 'a name of %' THEN
    RAISE EXCEPTION '%: %, and it is not written with the security id it had on %', TG_TABLE_NAME, who, on_day USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.security_id IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: %, and on % it had %', TG_TABLE_NAME, who, on_day, coalesce(want::text, 'none') USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$function$;

-- MonthlyRankingNotRecorded must still fire when only such a list was recorded: the exporter's count (034) leaves them
-- out by their tag.
GRANT SELECT (vendor_tags) ON public.forward_log_entries TO pg_monitor;

-- A refused row's own text goes to the server's log as DETAIL, names and all: the writer's errors are logged without it.
ALTER ROLE forward_log_writer SET log_error_verbosity = 'terse';
