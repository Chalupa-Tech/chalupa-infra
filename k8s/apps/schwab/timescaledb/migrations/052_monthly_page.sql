-- The page behind the monthly message (data-estate phase 1zu; operator, 2026-12-24): the private Grafana
-- organization's login reads a month's rankings and record, and the main organization's login stops reading the
-- forward log, which 020 gave it with every other table in public.
--
-- Four views, each only what the page shows:
--   forward_log_models_v   what each month recorded: one row per model or mix
--   forward_log_ranking_v  every name a model ranked that month
--   forward_log_head_v     the number of entries and the chain's newest hash
--   forward_log_record_v   the record of each model, mix and fund: monthly_report_v's without the operator's picks.
--                          It computes every score on each read, so the page reads it once.
-- A view reads its tables with its owner's rights, so the login gets no right on the tables. As in 018's report,
-- an entry with a tag that is not free shows as recorded and gives no name.
-- The operator's trades (kalshi_trade_log) and picks (operator_pick_*) stay closed to both logins, and so
-- do the picks' scores: the page's login may run neither the report nor its view, only the record's own function.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE VIEW public.forward_log_models_v AS
SELECT e.period, e.book, n.number, e.model_id,
       n.number || ': ' || coalesce(e.horizon_months || 'm ', '') || replace(e.model, '_', ' ') AS name,
       e.stage, e.counted, e.recorded_at,
       public.forward_log_tags_free(e.vendor_tags, e.subscription_ids) AS names_shown,
       (SELECT count(*) FROM public.forward_log_lines l WHERE l.entry_id = e.entry_id) AS picks,
       (SELECT count(*) FROM public.forward_log_rankings r WHERE r.entry_id = e.entry_id) AS ranked,
       e.entry_id
  FROM public.forward_log_entries e
  JOIN (SELECT x.entry_id, row_number() OVER (PARTITION BY x.period, x.book ORDER BY x.place, x.model_id) AS number
          FROM public.forward_log_entries x WHERE x.book <> 'comparator') n ON n.entry_id = e.entry_id;

CREATE OR REPLACE VIEW public.forward_log_ranking_v AS
SELECT m.period, m.book, m.number, m.name, r.rank, r.symbol, r.score
  FROM public.forward_log_models_v m
  JOIN public.forward_log_rankings r ON r.entry_id = m.entry_id
 WHERE m.names_shown;

CREATE OR REPLACE VIEW public.forward_log_head_v AS
SELECT (SELECT count(*) FROM public.forward_log_entries) AS entries,
       (SELECT max(e.recorded_at) FROM public.forward_log_entries e) AS newest,
       (SELECT encode(e.entry_hash, 'hex') FROM public.forward_log_entries e
         WHERE NOT EXISTS (SELECT 1 FROM public.forward_log_entries x WHERE x.prev_hash = e.entry_hash)
         ORDER BY e.recorded_at DESC LIMIT 1) AS head;

-- Runs as forward_log_scorer, as the report does: a view's functions run with the rights of whoever reads it, and
-- the right to run the report would give the picks' scores.
CREATE OR REPLACE FUNCTION public.forward_log_record()
RETURNS TABLE (book text, label text, stage text, horizon_months integer, points numeric, entries integer, status text, note text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT r.book, r.label, r.stage, r.horizon_months, r.points, r.entries, r.status, r.note
    FROM public.forward_log_report() r
   WHERE r.section = 'record' AND r.book IN ('contribution', 'roth_monthly', 'comparator');
$$;
REVOKE ALL ON FUNCTION public.forward_log_record() FROM PUBLIC;
ALTER FUNCTION public.forward_log_record() OWNER TO forward_log_scorer;

CREATE OR REPLACE VIEW public.forward_log_record_v AS
SELECT book, label, stage, horizon_months, points, entries, status, note FROM public.forward_log_record();

COMMENT ON VIEW public.forward_log_record_v IS
'Used for: the record of each model, mix and fund after tax against the S&P 500 fund, on the private monthly page. The operator''s picks are left out.';
COMMENT ON COLUMN public.forward_log_record_v.book IS 'contribution, roth_monthly or comparator';
COMMENT ON COLUMN public.forward_log_record_v.label IS 'the model id, or the fund''s symbol';
COMMENT ON COLUMN public.forward_log_record_v.stage IS 'untested until a stage has passed; NULL for a fund';
COMMENT ON COLUMN public.forward_log_record_v.horizon_months IS 'the age scored: 1, 3, 6, 12, 24 or 36 months';
COMMENT ON COLUMN public.forward_log_record_v.points IS 'the average over the entries that have reached that age; NULL when none has, or when one cannot be scored';
COMMENT ON COLUMN public.forward_log_record_v.entries IS 'how many entries have reached that age';
COMMENT ON COLUMN public.forward_log_record_v.status IS 'ok, pending (no entry has reached that age) or incomplete (a close, or what a stopped pick paid out, is missing)';
COMMENT ON COLUMN public.forward_log_record_v.note IS 'when the record starts, or when the fund closed';
COMMENT ON VIEW public.forward_log_models_v IS
'Used for: which models recorded a ranking in a month, on the private monthly page. One row per model or mix; the comparator funds are left out.';
COMMENT ON COLUMN public.forward_log_models_v.period IS 'the month, YYYY-MM';
COMMENT ON COLUMN public.forward_log_models_v.book IS 'contribution or roth_monthly';
COMMENT ON COLUMN public.forward_log_models_v.number IS 'its number in the book that month, from 1: by place, then model id, so two entries never share one';
COMMENT ON COLUMN public.forward_log_models_v.model_id IS 'the trial id, or equal_weight_mix:<hash of its definition>';
COMMENT ON COLUMN public.forward_log_models_v.name IS 'number, months ahead and kind of model, as the page writes it; unique in a book and month';
COMMENT ON COLUMN public.forward_log_models_v.stage IS 'untested until a stage has passed';
COMMENT ON COLUMN public.forward_log_models_v.counted IS 'whether the model is a counted trial';
COMMENT ON COLUMN public.forward_log_models_v.recorded_at IS 'when the entry was recorded';
COMMENT ON COLUMN public.forward_log_models_v.names_shown IS 'whether its names may be shown: every data tag is free';
COMMENT ON COLUMN public.forward_log_models_v.picks IS 'how many names it would hold';
COMMENT ON COLUMN public.forward_log_models_v.ranked IS 'how many names it ranked';
COMMENT ON COLUMN public.forward_log_models_v.entry_id IS 'its forward_log_entries row';
COMMENT ON VIEW public.forward_log_ranking_v IS
'Used for: a month''s whole ranking per model, on the private monthly page. Entries on free data only.';
COMMENT ON COLUMN public.forward_log_ranking_v.period IS 'the month, YYYY-MM';
COMMENT ON COLUMN public.forward_log_ranking_v.book IS 'contribution or roth_monthly';
COMMENT ON COLUMN public.forward_log_ranking_v.number IS 'the model''s number in the book that month (forward_log_models_v)';
COMMENT ON COLUMN public.forward_log_ranking_v.name IS 'the model as the page writes it (forward_log_models_v)';
COMMENT ON COLUMN public.forward_log_ranking_v.rank IS '1 is the best';
COMMENT ON COLUMN public.forward_log_ranking_v.symbol IS 'the symbol';
COMMENT ON COLUMN public.forward_log_ranking_v.score IS 'the model''s score, comparable only within one ranking';
COMMENT ON VIEW public.forward_log_head_v IS
'Used for: comparing the forward log''s newest hash with the one in the monthly message. One row, also when the log is empty.';
COMMENT ON COLUMN public.forward_log_head_v.entries IS 'how many entries the log holds, the funds'' included';
COMMENT ON COLUMN public.forward_log_head_v.newest IS 'when the newest was recorded; NULL when there is none';
COMMENT ON COLUMN public.forward_log_head_v.head IS 'the chain''s newest hash, 64 hex digits; NULL when there is none';

-- 020's default privileges give each new view to the store and to the main Grafana's login.
REVOKE ALL ON public.forward_log_models_v, public.forward_log_ranking_v, public.forward_log_head_v,
  public.forward_log_record_v FROM marketstore, grafana;
REVOKE ALL ON public.forward_log_entries, public.forward_log_lines, public.forward_log_rankings,
  public.forward_log_message_lines, public.forward_log_events, public.monthly_report_v FROM grafana;

GRANT SELECT ON public.forward_log_models_v, public.forward_log_ranking_v, public.forward_log_head_v,
  public.forward_log_record_v TO grafana_schwab_ddowell;
GRANT EXECUTE ON FUNCTION public.forward_log_record() TO grafana_schwab_ddowell;
