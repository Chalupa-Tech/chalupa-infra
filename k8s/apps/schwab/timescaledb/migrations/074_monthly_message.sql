-- What the monthly Discord message says (data-estate phase 3zza): monthly_message_v, the month's picks for new money, one row a stock, each with
-- its company, how many models pick it, the main reason for it and against it, and whether it was picked the month before. The rest is on the
-- private monthly page, which the message links to.
--
-- The message reads this and forward_log_final_test_v (073), which says only whether the final test was opened. Of a stock's figures there is one word, its risk.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- Only names the rig's gate let through to Discord: those in forward_log_message_lines (018). A month recorded with none of them has one row
-- without a symbol, so that the message can tell it from a month that was not recorded, which has no row.
CREATE OR REPLACE VIEW public.monthly_message_v AS
WITH models AS (
  SELECT m.period, m.number, m.entry_id,
         EXISTS (SELECT 1 FROM public.forward_log_message_lines s WHERE s.entry_id = m.entry_id AND s.section = 'ranked') AS told,
         EXISTS (SELECT 1 FROM public.forward_log_reasons r WHERE r.entry_id = m.entry_id AND r.why_none IS NULL) AS explained
    FROM public.forward_log_models_v m
    JOIN public.forward_log_entries e ON e.entry_id = m.entry_id
   WHERE m.book = 'contribution' AND e.model <> 'equal_weight_mix'
), picks AS (
  SELECT m.period, m.number, p.symbol, p.company, p.rank, p.counted_for LIKE 'no reasons%' AS silent, p.counted_for, p.counted_against, p.fifth, p.reasons_later
    FROM models m
    JOIN public.forward_log_picks_v p ON p.period = m.period AND p.book = 'contribution' AND p.number = m.number
   -- A model counts once for a stock, on however many lines of its message the stock is.
   WHERE EXISTS (SELECT 1 FROM public.forward_log_message_lines s WHERE s.entry_id = m.entry_id AND s.section = 'ranked' AND s.symbol = p.symbol)
), months AS (
  SELECT m.period, count(*)::integer AS models, (count(*) FILTER (WHERE NOT m.told))::integer AS models_withheld,
         (count(*) FILTER (WHERE m.explained))::integer AS models_explained,
         to_char(to_date(m.period, 'YYYY-MM') - INTERVAL '1 month', 'YYYY-MM') AS before
    FROM models m GROUP BY m.period
), stocks AS (
  -- The reasons of the model that places the stock highest, of those that have reasons, as on the page.
  SELECT DISTINCT ON (p.period, p.symbol) p.period, p.symbol, p.company, p.rank, p.reasons_later, (count(*) OVER (PARTITION BY p.period, p.symbol))::integer AS picked_by,
         CASE WHEN NOT p.silent THEN split_part(p.counted_for, '; ', 1) END AS main_for,
         CASE WHEN NOT p.silent THEN split_part(p.counted_against, '; ', 1) END AS main_against,
         (ARRAY['calmest', 'calm', 'average', 'bumpy', 'bumpiest'])[p.fifth] AS risk   -- as the page says it
    FROM picks p ORDER BY p.period, p.symbol, p.silent, p.rank, p.number
)
SELECT o.period, o.models, o.models_withheld, o.models_explained, s.symbol, s.company, s.picked_by, s.rank, s.main_for, s.main_against, s.risk, 
       -- Of the reasons the message shows: those of the stocks two models or more pick.
       (SELECT max(k.reasons_later) FROM stocks k WHERE k.period = o.period AND k.picked_by > 1) AS explained_later,
       -- Not known beside a month of fewer models, or of which a model's picks are withheld: that model may have picked it.
       CASE WHEN s.symbol IS NOT NULL AND EXISTS (SELECT 1 FROM months b WHERE b.period = o.before AND b.models_withheld = 0 AND b.models >= o.models)
            THEN NOT EXISTS (SELECT 1 FROM public.forward_log_picks_v b JOIN models m ON m.period = b.period AND m.number = b.number   -- told then or not
                              WHERE b.book = 'contribution' AND b.period = o.before AND b.symbol = s.symbol) END AS is_new
  FROM months o LEFT JOIN stocks s ON s.period = o.period;

-- As in 068: refuse a view an application role made first, before anything is granted.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || pg_get_userbyid(c.relowner), ', ') INTO bad FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname = 'monthly_message_v' AND pg_get_userbyid(c.relowner) <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '074: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

REVOKE ALL ON public.monthly_message_v FROM marketstore, grafana;
GRANT SELECT ON public.monthly_message_v TO monthly_report;
-- Whether the final test was opened, and not how it went (a second look says that the first did not pass): that is worked out from licensed data, and nothing of it may go to Discord.
REVOKE ALL ON public.forward_log_final_test_v FROM monthly_report;
GRANT SELECT (opened) ON public.forward_log_final_test_v TO monthly_report;

COMMENT ON VIEW public.monthly_message_v IS
'Used for: the monthly Discord message. One row for each stock picked for new money in a month; one without a symbol for a month whose names may not go to Discord. Names the rig''s gate let through only.';
COMMENT ON COLUMN public.monthly_message_v.period IS 'the month, YYYY-MM';
COMMENT ON COLUMN public.monthly_message_v.models IS 'how many models recorded picks for new money that month, the equal mix left out';
COMMENT ON COLUMN public.monthly_message_v.models_withheld IS 'how many of them have picks that may not go to Discord: those are counted here and nowhere else';
COMMENT ON COLUMN public.monthly_message_v.models_explained IS 'how many of them have their reasons, which are written after every entry of the month: as many as models once the recording is done; one whose reasons could not be worked out is not counted';
COMMENT ON COLUMN public.monthly_message_v.symbol IS 'the symbol; NULL when none of the month''s may be named';
COMMENT ON COLUMN public.monthly_message_v.company IS 'forward_log_picks_v.company: the company''s newest name in the listing; NULL when it is not known';
COMMENT ON COLUMN public.monthly_message_v.picked_by IS 'how many of the models pick it';
COMMENT ON COLUMN public.monthly_message_v.rank IS 'its best place in a whole ranking, 1 the best, of a model that has reasons for it where one has';
COMMENT ON COLUMN public.monthly_message_v.main_for IS 'what raised its score most, in words; nothing stands out; NULL when no reasons were recorded';
COMMENT ON COLUMN public.monthly_message_v.main_against IS 'what lowered its score most, in words; NULL when nothing stands out, and when no reasons were recorded';
COMMENT ON COLUMN public.monthly_message_v.risk IS 'how much its price swung last month against the rest of the list, in five words from calmest to bumpiest; NULL when it is not known';
COMMENT ON COLUMN public.monthly_message_v.explained_later IS 'the last day on which the reasons shown for a stock that two models or more pick were recorded later (forward_log_picks_v.reasons_later); NULL when none were';
COMMENT ON COLUMN public.monthly_message_v.is_new IS 'whether no model picked it the month before; NULL when that month was not recorded, has fewer models than this one, or has a model whose picks are withheld';
