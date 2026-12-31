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
--   - no score on its lines or its ranking, and no number anywhere in what it says of itself (panels).
-- That a line's reference close is Schwab's is the rig's to keep, as entry_hash is (py-ranking-rig rig/forwardlog.py).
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
  OR (book = 'contribution' AND model IS DISTINCT FROM 'equal_weight_mix'
      AND NOT jsonb_path_exists(panels, 'strict $.** ? (@.type() == "number")')));

-- A ranking's score may now be missing; the trigger below asks for it wherever it was asked for before.
-- squawk-ignore ban-drop-not-null
ALTER TABLE public.forward_log_rankings ALTER COLUMN score DROP NOT NULL;

CREATE OR REPLACE FUNCTION public.forward_log_score_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  derived boolean;
BEGIN
  SELECT public.forward_log_tags_derived(e.vendor_tags, e.subscription_ids) INTO derived
    FROM public.forward_log_entries e WHERE e.entry_id = NEW.entry_id;
  IF derived AND NEW.score IS NOT NULL THEN
    RAISE EXCEPTION 'a list made of licensed data is written without scores (%, entry %)', TG_TABLE_NAME, NEW.entry_id
      USING ERRCODE = 'check_violation';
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

-- MonthlyRankingNotRecorded must still fire when only such a list was recorded: the exporter's count (034) leaves them
-- out by their tag.
GRANT SELECT (vendor_tags) ON public.forward_log_entries TO pg_monitor;
