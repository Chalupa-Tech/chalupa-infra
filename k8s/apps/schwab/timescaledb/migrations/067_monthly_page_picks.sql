-- What the monthly page says beside each pick (data-estate phase 3zza): why the model placed it there, its fifth of
-- volatility, and how the stocks of that fifth turned out in the past.
--
--   volatility_fifth_outcomes  the history: one row per fifth and holding period, of the whole group and never of one stock
--   forward_log_picks_v        a month's picks, the names a model would hold, each with its reasons in words and its fifth
--
-- The history is shown beside a pick. Nothing reads it, or the reasons, to choose, rank or weigh one.
-- It has no rows here: this repository is public, and whether the figures are published in it is the operator's to say.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.volatility_fifth_outcomes (
  fifth       smallint NOT NULL CHECK (fifth BETWEEN 1 AND 5),
  months      smallint NOT NULL CHECK (months IN (12, 36)),
  first_month text     NOT NULL CHECK (first_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  last_month  text     NOT NULL CHECK (last_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  doubled     numeric  NOT NULL CHECK (doubled BETWEEN 0 AND 1),
  lost_half   numeric  NOT NULL CHECK (lost_half BETWEEN 0 AND 1),
  middle      numeric  NOT NULL CHECK (middle >= -1 AND middle < 'Infinity'::numeric),
  average     numeric  NOT NULL CHECK (average >= -1 AND average < 'Infinity'::numeric),
  source      text     NOT NULL CHECK (source ~ '\S'),
  PRIMARY KEY (fifth, months),
  CHECK (first_month <= last_month AND doubled + lost_half <= 1)
);
LOCK TABLE public.volatility_fifth_outcomes IN ACCESS EXCLUSIVE MODE;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || pg_get_userbyid(c.relowner), ', ') INTO bad FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('volatility_fifth_outcomes', 'forward_log_picks_v')
     AND pg_get_userbyid(c.relowner) <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '067: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

-- A view reads its tables with its owner's rights, so the page's login gets no right on them. As in 052, an entry with a tag
-- that is not free gives no name.
CREATE OR REPLACE VIEW public.forward_log_picks_v AS
SELECT m.period, m.book, m.number, m.name, k.rank, l.symbol,
       CASE WHEN n.entry_id IS NULL THEN 'no reasons recorded'
            WHEN r.why_none IS NOT NULL THEN 'no reasons: ' || r.why_none
            WHEN cardinality(n.in_favour) = 0 THEN 'nothing stands out'
            ELSE array_to_string(n.in_favour, '; ') END AS counted_for,
       CASE WHEN r.why_none IS NULL AND n.entry_id IS NOT NULL THEN coalesce(n.against, 'nothing stands out') END AS counted_against,
       n.fifth,
       nullif(concat_ws('; ',
         CASE WHEN k.entry_id IS NULL THEN 'not in the recorded ranking' END,
         CASE WHEN n.entry_id IS NOT NULL AND r.recorded_at > m.recorded_at + INTERVAL '1 day' THEN 'reasons recorded later, on ' || to_char(r.recorded_at AT TIME ZONE 'America/New_York', 'YYYY-MM-DD') END,
         CASE WHEN r.entry_id IS NOT NULL AND n.fifth IS NULL THEN
           CASE WHEN EXISTS (SELECT 1 FROM public.forward_log_reason_names o WHERE o.entry_id = r.entry_id AND o.fifth IS NOT NULL)
                THEN 'no fifth recorded for this stock' ELSE 'no fifths recorded for this model' END END), '') AS note
  FROM public.forward_log_models_v m
  JOIN public.forward_log_lines l ON l.entry_id = m.entry_id
  LEFT JOIN public.forward_log_rankings k ON k.entry_id = l.entry_id AND k.symbol = l.symbol
  LEFT JOIN public.forward_log_reasons r ON r.entry_id = m.entry_id
  LEFT JOIN public.forward_log_reason_names n ON n.entry_id = m.entry_id AND n.symbol = l.symbol
 WHERE m.names_shown;

-- 020's default privileges give a new table or view to the store and to the main Grafana's login: neither has these (052).
REVOKE ALL ON public.volatility_fifth_outcomes, public.forward_log_picks_v FROM marketstore, grafana;
GRANT SELECT ON public.volatility_fifth_outcomes, public.forward_log_picks_v TO grafana_schwab_ddowell;

COMMENT ON TABLE public.volatility_fifth_outcomes IS
'Used for: how the stocks of each fifth of volatility turned out, beside a pick on the private monthly page. Figures of a whole group over many months, none of one stock; history, not a forecast.';
COMMENT ON COLUMN public.volatility_fifth_outcomes.fifth IS '1 the calmest fifth of the month''s list, 5 the most volatile, as forward_log_reason_names.fifth';
COMMENT ON COLUMN public.volatility_fifth_outcomes.months IS 'how long each stock was held: 12 or 36 months';
COMMENT ON COLUMN public.volatility_fifth_outcomes.first_month IS 'the first month the stocks were placed in fifths, YYYY-MM';
COMMENT ON COLUMN public.volatility_fifth_outcomes.last_month IS 'the last month they were, YYYY-MM; the holding period runs on after it';
COMMENT ON COLUMN public.volatility_fifth_outcomes.doubled IS 'the share that doubled or more, from 0 to 1';
COMMENT ON COLUMN public.volatility_fifth_outcomes.lost_half IS 'the share that lost half or more, from 0 to 1';
COMMENT ON COLUMN public.volatility_fifth_outcomes.middle IS 'the average return of the middle twentieth, 0.1 for 10%: a typical stock, where the average is pulled up by a few large gains';
COMMENT ON COLUMN public.volatility_fifth_outcomes.average IS 'the average return, 0.1 for 10%';
COMMENT ON COLUMN public.volatility_fifth_outcomes.source IS 'the published result the row was copied from';
COMMENT ON VIEW public.forward_log_picks_v IS
'Used for: why each pick of a month is where it is, in words, on the private monthly page. One row per model and name it would hold. Entries on free data only.';
COMMENT ON COLUMN public.forward_log_picks_v.period IS 'the month, YYYY-MM';
COMMENT ON COLUMN public.forward_log_picks_v.book IS 'contribution or roth_monthly';
COMMENT ON COLUMN public.forward_log_picks_v.number IS 'the model''s number in the book that month (forward_log_models_v)';
COMMENT ON COLUMN public.forward_log_picks_v.name IS 'the model as the page writes it (forward_log_models_v)';
COMMENT ON COLUMN public.forward_log_picks_v.rank IS 'its place in the model''s whole ranking, 1 the best (forward_log_ranking_v): places of names it would not hold are left out; NULL when the ranking lacks the name, which note says';
COMMENT ON COLUMN public.forward_log_picks_v.symbol IS 'the symbol';
COMMENT ON COLUMN public.forward_log_picks_v.counted_for IS 'what raised its score most, in words, the largest first; or why there are no reasons';
COMMENT ON COLUMN public.forward_log_picks_v.counted_against IS 'what lowered its score most, in words; NULL when the name has no reasons';
COMMENT ON COLUMN public.forward_log_picks_v.fifth IS 'its fifth of volatility: 1 the calmest, 5 the most volatile; NULL when it has none, which note says, and when the entry has no reasons';
COMMENT ON COLUMN public.forward_log_picks_v.note IS 'that the ranking lacks the name, the day the reasons were recorded, when it is more than a day after the ranking, and that a name or a model whose reasons were recorded has no fifth; NULL when there is nothing to say';
