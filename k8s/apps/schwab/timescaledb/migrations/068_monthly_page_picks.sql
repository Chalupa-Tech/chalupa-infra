-- What the monthly page says beside each pick (data-estate phase 3zza): forward_log_picks_v, a month's picks, the names a model
-- would hold, each with why the model placed it there, in words (066), and its fifth of volatility. The page puts the history of
-- that fifth beside it (067).
--
-- Nothing reads any of it to choose, rank or weigh a stock.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- A view reads its tables with its owner's rights, so the page's login gets no right on them. As in 052, an entry with a tag
-- that is not free gives no name.
CREATE OR REPLACE VIEW public.forward_log_picks_v AS
SELECT m.period, m.book, m.number, m.name, e.model, e.horizon_months, k.rank, l.symbol,
       -- The listing's name without what kind of share it is: 'Apple Inc. - Common Stock' and 'Agilent Technologies, Inc. Common Stock'.
       nullif(btrim(regexp_replace(y.name, '\s*(\s-\s.*|\(?(Class|Series) [A-Z]\M.*|(Common|Ordinary|Capital|Voting) (Stock|Shares?)\M.*|(American|Global) Depositary.*|Depositary (Shares?|Receipts?)\M.*)$', '', 'i'), ' ,-'), '') AS company,
       CASE WHEN n.entry_id IS NULL THEN 'no reasons recorded'
            WHEN r.why_none IS NOT NULL THEN 'no reasons: ' || r.why_none
            WHEN cardinality(n.in_favour) = 0 THEN 'nothing stands out'
            ELSE array_to_string(n.in_favour, '; ') END AS counted_for,
       n.against AS counted_against,   -- empty where nothing stands out (operator, 2026-12-31)
       n.apart, n.fifth, CASE WHEN n.entry_id IS NOT NULL AND r.why_none IS NULL THEN d.later END AS reasons_later,
       nullif(concat_ws('; ',
         CASE WHEN k.entry_id IS NULL THEN 'not in the recorded ranking' END,
         CASE WHEN n.entry_id IS NOT NULL AND r.why_none IS NULL THEN 'reasons recorded later, on ' || to_char(d.later, 'YYYY-MM-DD') END,
         CASE WHEN n.entry_id IS NOT NULL AND n.fifth IS NULL THEN
           CASE WHEN EXISTS (SELECT 1 FROM public.forward_log_reason_names o WHERE o.entry_id = r.entry_id AND o.fifth IS NOT NULL)
                THEN 'no fifth recorded for this stock' ELSE 'no fifths recorded for this model' END END), '') AS note
  FROM public.forward_log_models_v m
  JOIN public.forward_log_entries e ON e.entry_id = m.entry_id
  JOIN public.forward_log_lines l ON l.entry_id = m.entry_id
  LEFT JOIN public.securities y ON y.security_id = l.security_id
  LEFT JOIN public.forward_log_rankings k ON k.entry_id = l.entry_id AND k.symbol = l.symbol
  LEFT JOIN public.forward_log_reasons r ON r.entry_id = m.entry_id
  LEFT JOIN public.forward_log_reason_names n ON n.entry_id = m.entry_id AND n.symbol = l.symbol
  -- Later is more than a day after the ranking, or from the month's first open on (018's forward_log_first_open, which the page's login may not run).
  LEFT JOIN LATERAL (SELECT (r.recorded_at AT TIME ZONE 'America/New_York')::date AS later FROM (SELECT to_date(m.period, 'YYYY-MM') AS first) f
                      WHERE r.recorded_at > m.recorded_at + INTERVAL '1 day'
                         OR r.recorded_at >= (f.first + CASE extract(isodow FROM f.first) WHEN 6 THEN 2 WHEN 7 THEN 1 ELSE 0 END + TIME '09:30') AT TIME ZONE 'America/New_York') d ON true
 WHERE m.names_shown;

-- The history the page shows: the result made last (067 keeps every one), and only the figures.
CREATE OR REPLACE VIEW public.volatility_fifth_history_v AS
SELECT h.fifth, h.months, h.doubled, h.lost_half, h.middle, h.average
  FROM public.volatility_fifth_outcomes h
 WHERE h.source = (SELECT n.source FROM public.volatility_fifth_outcomes n ORDER BY n.made_at DESC, n.source DESC LIMIT 1);

-- Refuse a view an application role made first. Asked once both are replaced, and so locked, and before anything is granted.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || pg_get_userbyid(c.relowner), ', ') INTO bad FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('forward_log_picks_v', 'volatility_fifth_history_v')
     AND pg_get_userbyid(c.relowner) <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '068: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

-- 020's default privileges give a new view to the store and to the main Grafana's login: neither has these (052).
REVOKE ALL ON public.forward_log_picks_v, public.volatility_fifth_history_v FROM marketstore, grafana;
GRANT SELECT ON public.forward_log_picks_v, public.volatility_fifth_history_v TO grafana_schwab_ddowell;

COMMENT ON VIEW public.forward_log_picks_v IS
'Used for: why each pick of a month is where it is, in words, on the private monthly page. One row per model and name it would hold. Entries on free data only.';
COMMENT ON COLUMN public.forward_log_picks_v.period IS 'the month, YYYY-MM';
COMMENT ON COLUMN public.forward_log_picks_v.book IS 'contribution or roth_monthly';
COMMENT ON COLUMN public.forward_log_picks_v.number IS 'the model''s number in the book that month (forward_log_models_v)';
COMMENT ON COLUMN public.forward_log_picks_v.name IS 'the model as the page writes it (forward_log_models_v)';
COMMENT ON COLUMN public.forward_log_picks_v.model IS 'the kind of model, or equal_weight_mix';
COMMENT ON COLUMN public.forward_log_picks_v.horizon_months IS 'how many months ahead it looks; NULL for a mix';
COMMENT ON COLUMN public.forward_log_picks_v.rank IS 'its place in the model''s whole ranking, 1 the best (forward_log_ranking_v): places of names it would not hold are left out; NULL when the ranking lacks the name, which note says';
COMMENT ON COLUMN public.forward_log_picks_v.symbol IS 'the symbol';
COMMENT ON COLUMN public.forward_log_picks_v.company IS 'the company''s newest name in the listing (securities), without the kind of share; NULL when the pick has no security id or its name was never listed';
COMMENT ON COLUMN public.forward_log_picks_v.counted_for IS 'what raised its score most, in words, the largest first; or why there are no reasons';
COMMENT ON COLUMN public.forward_log_picks_v.counted_against IS 'what lowered its score most, in words; NULL when nothing stands out, and when the name has no reasons';
COMMENT ON COLUMN public.forward_log_picks_v.apart IS 'the two inputs of trading, each by itself (forward_log_reason_names.apart)';
COMMENT ON COLUMN public.forward_log_picks_v.fifth IS 'its fifth of volatility: 1 the calmest, 5 the most volatile; NULL when it has none, which note says, and when the entry has no reasons';
COMMENT ON COLUMN public.forward_log_picks_v.reasons_later IS 'the day its reasons were recorded, when that was more than a day after the ranking or after the month''s first open; NULL otherwise, and when it has none';
COMMENT ON COLUMN public.forward_log_picks_v.note IS 'that the ranking lacks the name, the day the reasons were recorded, when that was later (reasons_later), and that a name or a model whose reasons were recorded has no fifth; NULL when there is nothing to say';
COMMENT ON VIEW public.volatility_fifth_history_v IS
'Used for: how the stocks of each fifth of volatility turned out, on the private monthly page: the newest result of volatility_fifth_outcomes.';
COMMENT ON COLUMN public.volatility_fifth_history_v.fifth IS '1 the calmest, 5 the most volatile';
COMMENT ON COLUMN public.volatility_fifth_history_v.months IS '12 or 36: how long the stocks were held';
COMMENT ON COLUMN public.volatility_fifth_history_v.doubled IS 'the share that doubled or more, 0 to 1';
COMMENT ON COLUMN public.volatility_fifth_history_v.lost_half IS 'the share that lost half or more, 0 to 1';
COMMENT ON COLUMN public.volatility_fifth_history_v.middle IS 'the return of the middle stocks, 0.1 for 10%';
COMMENT ON COLUMN public.volatility_fifth_history_v.average IS 'the average return, 0.1 for 10%';
