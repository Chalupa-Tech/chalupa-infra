-- How each month's recorded picks did against simply holding every stock on the list (data-estate phase 3zza), for the top of the
-- monthly page. The rows are worked out and added by `rig record`, once a month, as forward_log_writer; the page only reads them.
--
-- One row for a month, a model and a number of months held, and one for all the month's models together (model_id 'all'). Nothing is
-- updated or deleted, and nothing reads them to choose, rank or weigh a stock.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.forward_log_against_list (
  period         text        NOT NULL CHECK (period ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  book           text        NOT NULL CHECK (book IN ('contribution', 'roth_monthly')),
  model_id       text        NOT NULL CHECK (model_id ~ '\S'),
  months         smallint    NOT NULL CHECK (months BETWEEN 1 AND 36),
  models         smallint    NOT NULL CHECK (models > 0 AND (models = 1 OR model_id = 'all')),
  picks          integer     NOT NULL CHECK (picks > 0),
  picks_stopped  integer     NOT NULL CHECK (picks_stopped BETWEEN 0 AND picks),
  stopped        text[]      NOT NULL CHECK (cardinality(stopped) = picks_stopped AND array_position(stopped, NULL) IS NULL),
  listed         integer     NOT NULL CHECK (listed >= picks),
  listed_stopped integer     NOT NULL CHECK (listed_stopped BETWEEN picks_stopped AND listed),
  picks_return   numeric     NOT NULL CHECK (picks_return >= -1 AND picks_return < 'Infinity'::numeric),
  list_return    numeric     NOT NULL CHECK (list_return >= -1 AND list_return < 'Infinity'::numeric),
  code_sha       text        NOT NULL CHECK (code_sha ~ '\S'),
  recorded_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (period, book, model_id, months)
);

-- The last session of the month `of_day` is in, by the NYSE's closures (040). They end in 2030: after that a holiday counts as a session,
-- so a month whose last weekday is one is over some days late, never early.
CREATE OR REPLACE FUNCTION public.forward_log_last_session(of_day date) RETURNS date
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT max(d.day)::date
    FROM generate_series(date_trunc('month', of_day::timestamp) + INTERVAL '1 month' - INTERVAL '10 days', date_trunc('month', of_day::timestamp) + INTERVAL '1 month' - INTERVAL '1 day', INTERVAL '1 day') AS d(day)
   WHERE extract(isodow FROM d.day) < 6 AND NOT EXISTS (SELECT 1 FROM public.nyse_closures c WHERE c.closed_on = d.day::date)
$$;

CREATE OR REPLACE FUNCTION public.forward_log_against_list_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a result is recorded at its transaction''s own time' USING ERRCODE = 'check_violation';
  END IF;
  IF now() < (public.forward_log_last_session((to_date(NEW.period, 'YYYY-MM') + make_interval(months => NEW.months - 1))::date) + TIME '16:00') AT TIME ZONE 'America/New_York' THEN
    RAISE EXCEPTION 'the picks of % have not been held % months', NEW.period, NEW.months USING ERRCODE = 'check_violation';
  END IF;
  -- A list made of licensed data (075: its kind is sharadar_<name>) is no model of ours: it has no result here and no part in one.
  IF NOT EXISTS (SELECT 1 FROM public.forward_log_entries e
                  WHERE e.period = NEW.period AND e.book = NEW.book AND NOT starts_with(e.model, 'sharadar_') AND (NEW.model_id = 'all' OR e.model_id = NEW.model_id)) THEN
    RAISE EXCEPTION 'the log has no entry of % for %', NEW.model_id, NEW.period USING ERRCODE = 'check_violation';
  END IF;
  -- Each once, and a pick of that month: the page counts how they ended by these names.
  IF cardinality(NEW.stopped) <> (SELECT count(DISTINCT l.symbol) FROM public.forward_log_lines l JOIN public.forward_log_entries e ON e.entry_id = l.entry_id
                                   WHERE e.period = NEW.period AND e.book = NEW.book AND e.model IS DISTINCT FROM 'equal_weight_mix' AND NOT starts_with(e.model, 'sharadar_') AND (NEW.model_id = 'all' OR e.model_id = NEW.model_id)
                                     AND l.symbol = ANY (NEW.stopped)) THEN
    RAISE EXCEPTION 'a stopped pick is named twice, or was not picked for %', NEW.period USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- What the page shows: the average over the months recorded so far, each month counting once. A model is one kind and one number of months
-- ahead, so a model that replaces another of its kind goes on in the same line: the table has no verdict (073 has). A line with no result
-- yet is there, with 0 months.
--
-- How a stopped pick ended is known where the operator recorded it (`rig action`): a merger is a takeover, a delisting a failure. It is
-- looked up at each read, since it can be recorded long after the row. Every other one is not known: no free source says why a stock stopped.
CREATE OR REPLACE VIEW public.forward_log_against_list_v AS
WITH kinds AS (
  SELECT DISTINCT e.book, e.model_id, e.model, e.horizon_months FROM public.forward_log_entries e
   WHERE e.book = 'contribution' AND e.model <> 'equal_weight_mix' AND NOT starts_with(e.model, 'sharadar_')   -- nor a list made of licensed data (075)
), shown AS (
  SELECT 'contribution'::text AS book, 'all'::text AS model, NULL::integer AS horizon_months
  UNION
  SELECT k.book, k.model, k.horizon_months FROM kinds k
), results AS (
  SELECT a.book, coalesce(k.model, 'all') AS model, k.horizon_months, a.period, a.months, a.picks_return, a.list_return, a.picks, a.picks_stopped, a.listed, a.listed_stopped, h.taken_over, h.failed
    FROM public.forward_log_against_list a
    LEFT JOIN kinds k ON k.book = a.book AND k.model_id = a.model_id
    CROSS JOIN LATERAL (
      SELECT count(*) FILTER (WHERE x.action = 'merger') AS taken_over, count(*) FILTER (WHERE x.action = 'delisting') AS failed
        FROM unnest(a.stopped) AS s(symbol)
        CROSS JOIN LATERAL (
          SELECT c.action FROM public.corporate_actions c
           WHERE c.source = 'manual' AND c.symbol = s.symbol AND c.action IN ('merger', 'delisting')
             AND c.effective_date >= to_date(a.period, 'YYYY-MM') - 7 AND c.effective_date < to_date(a.period, 'YYYY-MM') + make_interval(months => a.months + 1)
           ORDER BY c.recorded_at DESC, c.action_id DESC LIMIT 1) x) h
   WHERE a.model_id = 'all' OR k.model_id IS NOT NULL
)
SELECT s.book, s.model, s.horizon_months, h.months AS months_held,
       avg(r.picks_return) AS picks_return, avg(r.list_return) AS list_return,
       100 * (avg(r.picks_return) - avg(r.list_return)) AS points,
       count(DISTINCT r.period)::integer AS months_behind,
       coalesce(sum(r.picks), 0)::integer AS picks, coalesce(sum(r.picks_stopped), 0)::integer AS picks_stopped,
       coalesce(sum(r.taken_over), 0)::integer AS picks_taken_over, coalesce(sum(r.failed), 0)::integer AS picks_failed,
       coalesce(sum(r.listed), 0)::integer AS listed, coalesce(sum(r.listed_stopped), 0)::integer AS listed_stopped
  FROM shown s
  CROSS JOIN (VALUES (1), (3), (12), (36)) AS h(months)
  LEFT JOIN results r ON r.book = s.book AND r.model = s.model AND r.horizon_months IS NOT DISTINCT FROM s.horizon_months AND r.months = h.months
 GROUP BY s.book, s.model, s.horizon_months, h.months;

-- As in 066: refuse to adopt what an application role made first, before anything is granted or bound to it.
LOCK TABLE public.forward_log_against_list IN ACCESS EXCLUSIVE MODE;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('forward_log_against_list', 'forward_log_against_list_v')
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('forward_log_against_list_guard', 'forward_log_last_session')) o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '069: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

DROP TRIGGER IF EXISTS no_change ON public.forward_log_against_list;
CREATE TRIGGER no_change BEFORE UPDATE OR DELETE OR TRUNCATE ON public.forward_log_against_list
  FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change();
DROP TRIGGER IF EXISTS a_writer ON public.forward_log_against_list;   -- the first by name, so the first to run
CREATE TRIGGER a_writer BEFORE INSERT ON public.forward_log_against_list
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_writer_guard('forward_log_writer');
DROP TRIGGER IF EXISTS guard ON public.forward_log_against_list;
CREATE TRIGGER guard BEFORE INSERT ON public.forward_log_against_list
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_against_list_guard();

-- 020's default privileges give both to the store and to the main Grafana's login: neither has them (052).
REVOKE ALL ON public.forward_log_against_list, public.forward_log_against_list_v FROM marketstore, grafana;
GRANT SELECT, INSERT ON public.forward_log_against_list TO forward_log_writer;
GRANT SELECT ON public.nyse_closures TO forward_log_writer;   -- the guard asks it when a month is over
GRANT SELECT ON public.forward_log_against_list_v TO grafana_schwab_ddowell;

COMMENT ON TABLE public.forward_log_against_list IS
'Used for: how a month''s recorded picks did against holding every stock the model ranked, for the monthly page. Before trading costs and tax and without ordinary dividends, on both sides. Written by rig record.';
COMMENT ON COLUMN public.forward_log_against_list.period IS 'the month the picks were recorded for, YYYY-MM';
COMMENT ON COLUMN public.forward_log_against_list.book IS 'contribution or roth_monthly; only contribution is written so far';
COMMENT ON COLUMN public.forward_log_against_list.model_id IS 'the entry''s model id; all: the picks of all the month''s models together, each stock once';
COMMENT ON COLUMN public.forward_log_against_list.months IS 'how many months the picks were held, 1 to 36';
COMMENT ON COLUMN public.forward_log_against_list.models IS 'how many models'' picks the row is of';
COMMENT ON COLUMN public.forward_log_against_list.picks IS 'how many stocks were picked';
COMMENT ON COLUMN public.forward_log_against_list.picks_stopped IS 'how many of them have no price at some point since: each is held at its last one, which is too kind after a failure';
COMMENT ON COLUMN public.forward_log_against_list.stopped IS 'their symbols, as the log has them: how each ended can be recorded later (corporate_actions, source manual)';
COMMENT ON COLUMN public.forward_log_against_list.listed IS 'how many stocks the whole list has';
COMMENT ON COLUMN public.forward_log_against_list.listed_stopped IS 'how many of the list have no price at some point since, held as above';
COMMENT ON COLUMN public.forward_log_against_list.picks_return IS 'the return of the same amount in each pick, bought at the last close before the month: 0.1 for 10%';
COMMENT ON COLUMN public.forward_log_against_list.list_return IS 'the return of the same amount in every stock on the list, bought the same day';
COMMENT ON COLUMN public.forward_log_against_list.code_sha IS 'the commit of the rig that worked it out';
COMMENT ON COLUMN public.forward_log_against_list.recorded_at IS 'when it was added';
COMMENT ON VIEW public.forward_log_against_list_v IS
'Used for: the first table of the private monthly page, and the same for each model: the average over the recorded months that have been held that long.';
COMMENT ON COLUMN public.forward_log_against_list_v.book IS 'contribution';
COMMENT ON COLUMN public.forward_log_against_list_v.model IS 'the kind of model, or all';
COMMENT ON COLUMN public.forward_log_against_list_v.horizon_months IS 'how many months ahead the model looks; NULL for all';
COMMENT ON COLUMN public.forward_log_against_list_v.months_held IS '1, 3, 12 or 36';
COMMENT ON COLUMN public.forward_log_against_list_v.picks_return IS 'the average return of the picks, 0.1 for 10%; NULL when none has been held that long';
COMMENT ON COLUMN public.forward_log_against_list_v.list_return IS 'the average return of the whole list over the same months';
COMMENT ON COLUMN public.forward_log_against_list_v.points IS 'the first less the second, in percentage points';
COMMENT ON COLUMN public.forward_log_against_list_v.months_behind IS 'how many recorded months are behind the average';
COMMENT ON COLUMN public.forward_log_against_list_v.picks IS 'how many picks, over those months: a stock picked in two months counts twice';
COMMENT ON COLUMN public.forward_log_against_list_v.picks_stopped IS 'how many of them stopped trading, and are held at their last price';
COMMENT ON COLUMN public.forward_log_against_list_v.picks_taken_over IS 'how many of the stopped were taken over, as far as the operator recorded it';
COMMENT ON COLUMN public.forward_log_against_list_v.picks_failed IS 'how many of the stopped were delisted without a buyer, as far as the operator recorded it';
COMMENT ON COLUMN public.forward_log_against_list_v.listed IS 'the stocks of the whole list, over those months';
COMMENT ON COLUMN public.forward_log_against_list_v.listed_stopped IS 'how many of them stopped trading';
