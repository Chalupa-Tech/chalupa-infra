-- Three things the monthly page says that the forward log cannot yet (data-estate phase 3zza; operator, 2026-12-31):
--
--   forward_log_past_against_list  what its first table would have shown in the past, worked out afterwards. Shown, and marked as not live,
--                                  until a year of live results is there
--   forward_log_final_test         what each look of the final test found. The page's top line is made of it alone
--   forward_log_chance             how far lists of stocks picked by chance strayed from the whole list, in the past: for the line under that table
--
-- No figure is here. `rig record` copies the past ones from the rig's own saved results, whole and once. The run that opens the final test, and
-- each yearly look after it, adds its own finding in the same run, so the page says it the same day. Both as forward_log_writer. Nothing is
-- updated or deleted, and nothing reads either to choose, rank or weigh a stock.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.forward_log_past_against_list (
  source                    text        NOT NULL CHECK (source ~ '\S'),
  made_at                   timestamptz NOT NULL,
  model                     text        NOT NULL CHECK (model ~ '\S'),
  horizon_months            smallint    NOT NULL CHECK (horizon_months BETWEEN 0 AND 36 AND (horizon_months = 0) = (model = 'all')),
  months_held               smallint    NOT NULL CHECK (months_held IN (1, 3, 12, 36)),
  first_month               text        NOT NULL CHECK (first_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  last_month                text        NOT NULL CHECK (last_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  months_behind             integer     NOT NULL CHECK (months_behind > 0),
  picks_return              numeric     NOT NULL CHECK (picks_return >= -1 AND picks_return < 'Infinity'::numeric),
  list_return               numeric     NOT NULL CHECK (list_return >= -1 AND list_return < 'Infinity'::numeric),
  picks_stopped             numeric     CHECK (picks_stopped BETWEEN 0 AND 1),
  listed_stopped            numeric     CHECK (listed_stopped BETWEEN 0 AND 1),
  picks_taken_over          numeric     CHECK (picks_taken_over BETWEEN 0 AND 1),
  picks_failed              numeric     CHECK (picks_failed BETWEEN 0 AND 1),
  picks_taken_over_at_least numeric     CHECK (picks_taken_over_at_least BETWEEN 0 AND 1),
  recorded_at               timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (source, model, horizon_months, months_held),
  CHECK (first_month <= last_month),
  CHECK (made_at <= recorded_at),   -- 'infinity' too: it would be the newest for ever
  CHECK ((picks_taken_over IS NULL) = (picks_failed IS NULL) AND (picks_taken_over IS NULL OR picks_taken_over + picks_failed <= 1.0001))   -- each rounded by itself
);

CREATE TABLE IF NOT EXISTS public.forward_log_final_test (
  finding     text        NOT NULL CHECK (finding IN ('look', 'live_year')),
  look        smallint    CHECK (look BETWEEN 0 AND 5),
  found_on    date        NOT NULL,
  read_to     date        NOT NULL CHECK (extract(day FROM read_to + 1) = 1),   -- a month's last day
  model_id    text        NOT NULL CHECK (model_id ~ '\S'),
  passed      boolean     NOT NULL,
  source      text        NOT NULL CHECK (source ~ '\S'),
  recorded_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (look),
  CHECK ((finding = 'look') = (look IS NOT NULL))
);

-- One row a result, so a result is whole. A share is of the lists that did better than the whole list; a tenth is how far ahead the best tenth of them were.
CREATE TABLE IF NOT EXISTS public.forward_log_chance (
  source           text        PRIMARY KEY CHECK (source ~ '\S'),
  made_at          timestamptz NOT NULL,
  stocks           smallint    NOT NULL CHECK (stocks > 0),
  first_month      text        NOT NULL CHECK (first_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  until_month      text        NOT NULL CHECK (until_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  ahead_month      numeric     NOT NULL CHECK (ahead_month BETWEEN 0 AND 1),
  tenth_month      numeric     NOT NULL CHECK (tenth_month > -1 AND tenth_month < 'Infinity'::numeric),
  ahead_year       numeric     NOT NULL CHECK (ahead_year BETWEEN 0 AND 1),
  tenth_year       numeric     NOT NULL CHECK (tenth_year > -1 AND tenth_year < 'Infinity'::numeric),
  tenth_12_month   numeric     NOT NULL CHECK (tenth_12_month > -1 AND tenth_12_month < 'Infinity'::numeric),
  tenth_12_year    numeric     NOT NULL CHECK (tenth_12_year > -1 AND tenth_12_year < 'Infinity'::numeric),
  tenth_12_year_kept numeric   NOT NULL CHECK (tenth_12_year_kept > -1 AND tenth_12_year_kept < 'Infinity'::numeric),
  recorded_at      timestamptz NOT NULL DEFAULT now(),
  CHECK (first_month < until_month),
  CHECK (made_at <= recorded_at)
);

-- Of both tables of saved results.
CREATE OR REPLACE FUNCTION public.forward_log_past_against_list_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a result is recorded at its transaction''s own time' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- At commit. The page shows the newest result alone, so half of one would blank the rest: it has all that any before it has.
CREATE OR REPLACE FUNCTION public.forward_log_past_against_list_whole() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (SELECT count(*) FILTER (WHERE p.model = 'all') <> 4 OR count(DISTINCT p.model) < 2 OR count(*) <> 4 * count(DISTINCT (p.model, p.horizon_months)) OR min(p.made_at) <> max(p.made_at)
        FROM public.forward_log_past_against_list p WHERE p.source = NEW.source)
     OR EXISTS (SELECT 1 FROM public.forward_log_past_against_list q
                 WHERE NOT EXISTS (SELECT 1 FROM public.forward_log_past_against_list p WHERE p.source = NEW.source AND p.model = q.model AND p.horizon_months = q.horizon_months)) THEN
    RAISE EXCEPTION 'a past result has all the models together, and every model of the results before it, at 1, 3, 12 and 36 months, all made at one time' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;

-- The test is one: the opening (look 0), then five yearly looks, of one model, until a look is passed (operator, 2026-12-30,
-- chalupa-brain workstreams/data-estate/briefs/2027-01-telling-real-results-from-luck.md, rule 2). Yearly look k reads up to 12k months after what the
-- opening read, once those months are over, so none can be taken early. live_year: whether the first 12 live months, or more, lay in the range
-- the test predicts; it is asked again until they do.
CREATE OR REPLACE FUNCTION public.forward_log_final_test_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  looks integer;
  won boolean;
  last_on date;
  tested text;
  opened_to date;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('public.forward_log_final_test'));   -- two findings at once would each miss the other
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a finding is recorded at its transaction''s own time' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.found_on > (now() AT TIME ZONE 'America/New_York')::date THEN
    RAISE EXCEPTION 'a finding of a day to come' USING ERRCODE = 'check_violation';
  END IF;
  SELECT count(t.look), coalesce(bool_or(t.passed) FILTER (WHERE t.finding = 'look'), false), max(t.found_on), min(t.model_id), min(t.read_to) FILTER (WHERE t.look = 0)
    INTO looks, won, last_on, tested, opened_to FROM public.forward_log_final_test t;
  IF tested IS NOT NULL AND tested <> NEW.model_id THEN
    RAISE EXCEPTION 'the final test is of one model: %', tested USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.found_on < last_on THEN
    RAISE EXCEPTION 'a finding older than the last' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.finding = 'look' AND (won OR NEW.look <> looks) THEN
    RAISE EXCEPTION 'the looks are taken in turn, and none after one that was passed' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.finding = 'live_year' AND NOT won THEN
    RAISE EXCEPTION 'the live months are held against a test that was passed' USING ERRCODE = 'check_violation';
  END IF;
  IF now() < (public.forward_log_last_session(NEW.read_to) + TIME '16:00') AT TIME ZONE 'America/New_York' OR NEW.found_on < public.forward_log_last_session(NEW.read_to) THEN
    RAISE EXCEPTION 'the month to % was not over', NEW.read_to USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.look > 0 AND NEW.read_to <> (date_trunc('month', opened_to::timestamp) + make_interval(months => 12 * NEW.look + 1) - INTERVAL '1 day')::date THEN
    RAISE EXCEPTION 'yearly look % reads up to % months after what the opening read', NEW.look, 12 * NEW.look USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.finding = 'live_year' AND 12 > (SELECT count(DISTINCT e.period) FROM public.forward_log_entries e
                                          WHERE e.model_id = NEW.model_id AND e.period <= to_char(NEW.read_to, 'YYYY-MM')) THEN
    RAISE EXCEPTION 'the log has fewer than 12 months of picks of % up to %', NEW.model_id, NEW.read_to USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- The first table of the page: `part` is live or past. The past lines are there until all the models together have a live result a year old;
-- a live line is there once it has a result, and without any beside it when nothing of the past is.
CREATE OR REPLACE VIEW public.forward_log_page_against_list_v AS
WITH newest AS (
  SELECT p.* FROM public.forward_log_past_against_list p
   WHERE p.source = (SELECT n.source FROM public.forward_log_past_against_list n ORDER BY n.made_at DESC, n.source DESC LIMIT 1)
     AND NOT EXISTS (SELECT 1 FROM public.forward_log_against_list_v v WHERE v.model = 'all' AND v.months_held = 12 AND v.months_behind > 0)
)
SELECT 'past'::text AS part, n.first_month, n.last_month, n.model, nullif(n.horizon_months, 0)::integer AS horizon_months, n.months_held::integer AS months_held,
       n.picks_return, n.list_return, 100 * (n.picks_return - n.list_return) AS points, n.months_behind,
       NULL::integer AS picks, NULL::integer AS listed, n.picks_stopped, n.listed_stopped, n.picks_taken_over, n.picks_failed, n.picks_taken_over_at_least
  FROM newest n
UNION ALL
SELECT 'live', NULL, NULL, v.model, v.horizon_months, v.months_held, v.picks_return, v.list_return, v.points, v.months_behind,
       v.picks, v.listed, v.picks_stopped, v.listed_stopped, v.picks_taken_over, v.picks_failed, NULL
  FROM public.forward_log_against_list_v v
 WHERE v.months_behind > 0 OR NOT EXISTS (SELECT 1 FROM newest);

-- The line under that table: there with the table's first figure, and of the result made last.
CREATE OR REPLACE VIEW public.forward_log_chance_v AS
SELECT c.stocks, c.first_month, c.until_month, c.ahead_month, c.tenth_month, c.ahead_year, c.tenth_year, c.tenth_12_month, c.tenth_12_year, c.tenth_12_year_kept
  FROM public.forward_log_chance c
 WHERE EXISTS (SELECT 1 FROM public.forward_log_page_against_list_v p WHERE p.months_behind > 0)
 ORDER BY c.made_at DESC, c.source DESC LIMIT 1;

-- What the top line is made of: always one row.
CREATE OR REPLACE VIEW public.forward_log_final_test_v AS
SELECT CASE WHEN s.looks = 0 THEN 'not opened'
            WHEN s.won AND s.live THEN 'yes'
            WHEN s.won THEN 'passed'
            WHEN s.looks = 6 THEN 'no'
            ELSE 'missed' END AS state,
       s.looks, s.opened_on, s.last_look_on
  FROM (SELECT count(t.look)::integer AS looks, coalesce(bool_or(t.passed) FILTER (WHERE t.finding = 'look'), false) AS won,
               coalesce(bool_or(t.passed) FILTER (WHERE t.finding = 'live_year'), false) AS live,
               min(t.found_on) FILTER (WHERE t.look = 0) AS opened_on, max(t.found_on) FILTER (WHERE t.finding = 'look') AS last_look_on
          FROM public.forward_log_final_test t) s;

-- As in 066: refuse to adopt what an application role made first, before anything is granted or bound to it.
LOCK TABLE public.forward_log_past_against_list, public.forward_log_final_test, public.forward_log_chance IN ACCESS EXCLUSIVE MODE;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace
       AND c.relname IN ('forward_log_past_against_list', 'forward_log_final_test', 'forward_log_page_against_list_v', 'forward_log_final_test_v', 'forward_log_chance', 'forward_log_chance_v')
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace
       AND p.proname IN ('forward_log_past_against_list_guard', 'forward_log_past_against_list_whole', 'forward_log_final_test_guard')) o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '073: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['forward_log_past_against_list', 'forward_log_final_test', 'forward_log_chance'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS no_change ON public.%I', t);
    EXECUTE format('CREATE TRIGGER no_change BEFORE UPDATE OR DELETE OR TRUNCATE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change()', t);
    EXECUTE format('DROP TRIGGER IF EXISTS a_writer ON public.%I', t);   -- the first by name, so the first to run
    EXECUTE format('CREATE TRIGGER a_writer BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.forward_log_writer_guard(%L)', t, 'forward_log_writer');
    EXECUTE format('DROP TRIGGER IF EXISTS guard ON public.%I', t);
    EXECUTE format('CREATE TRIGGER guard BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.%I()', t, CASE t WHEN 'forward_log_final_test' THEN 'forward_log_final_test_guard' ELSE 'forward_log_past_against_list_guard' END);
  END LOOP;
END $$;
DROP TRIGGER IF EXISTS whole ON public.forward_log_past_against_list;
CREATE CONSTRAINT TRIGGER whole AFTER INSERT ON public.forward_log_past_against_list
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.forward_log_past_against_list_whole();

-- 020's default privileges give each to the store and to the main Grafana's login: neither has them (052).
REVOKE ALL ON public.forward_log_past_against_list, public.forward_log_final_test, public.forward_log_chance, public.forward_log_chance_v, public.forward_log_page_against_list_v, public.forward_log_final_test_v FROM marketstore, grafana;
GRANT SELECT, INSERT ON public.forward_log_past_against_list, public.forward_log_final_test, public.forward_log_chance TO forward_log_writer;
GRANT SELECT ON public.forward_log_page_against_list_v, public.forward_log_final_test_v, public.forward_log_chance_v TO grafana_schwab_ddowell;

COMMENT ON TABLE public.forward_log_past_against_list IS
'Used for: what the monthly page''s first table would have shown in the past, marked there as not live. Averages over many months of whole groups of stocks, none of one stock.';
COMMENT ON COLUMN public.forward_log_past_against_list.source IS 'the rig''s saved results the row was copied from: their files in py-ranking-rig''s practice folder';
COMMENT ON COLUMN public.forward_log_past_against_list.made_at IS 'when the newest of those runs started; the page shows the result made last';
COMMENT ON COLUMN public.forward_log_past_against_list.model IS 'the kind of model, or all: the picks of all of them together, each stock once';
COMMENT ON COLUMN public.forward_log_past_against_list.horizon_months IS 'how many months ahead the model looks; 0 for all';
COMMENT ON COLUMN public.forward_log_past_against_list.months_held IS '1, 3, 12 or 36';
COMMENT ON COLUMN public.forward_log_past_against_list.first_month IS 'the month end of the first purchase, YYYY-MM';
COMMENT ON COLUMN public.forward_log_past_against_list.last_month IS 'the month end of the last one; the holding period runs on after it';
COMMENT ON COLUMN public.forward_log_past_against_list.months_behind IS 'how many monthly purchases are behind the averages';
COMMENT ON COLUMN public.forward_log_past_against_list.picks_return IS 'the average return of the picks, 0.1 for 10%, before trading costs and tax and with dividends; a stock that failed has an assumed loss';
COMMENT ON COLUMN public.forward_log_past_against_list.list_return IS 'the same of every stock on the list';
COMMENT ON COLUMN public.forward_log_past_against_list.picks_stopped IS 'the share of the picks that stopped trading while held, 0 to 1; NULL where it would tell of a few companies, as every share here';
COMMENT ON COLUMN public.forward_log_past_against_list.listed_stopped IS 'the same share of the whole list';
COMMENT ON COLUMN public.forward_log_past_against_list.picks_taken_over IS 'of the picks that stopped, the share that was taken over';
COMMENT ON COLUMN public.forward_log_past_against_list.picks_failed IS 'of the picks that stopped, the share that failed; what is left of the two ended otherwise, or it is not known how';
COMMENT ON COLUMN public.forward_log_past_against_list.picks_taken_over_at_least IS 'the share that was taken over, said down to its twentieth: for where the exact shares are NULL';
COMMENT ON COLUMN public.forward_log_past_against_list.recorded_at IS 'when it was copied here';
COMMENT ON TABLE public.forward_log_final_test IS
'Used for: the monthly page''s top line. One row for each look of the final test on years no model has seen, the opening and up to five yearly ones, and for whether a year of live picks lay in the range it predicts.';
COMMENT ON COLUMN public.forward_log_final_test.finding IS 'look: a look of the test; live_year: whether 12 live months or more lay in the range the test predicts';
COMMENT ON COLUMN public.forward_log_final_test.look IS '0 the opening, 1 to 5 the yearly looks; NULL for live_year';
COMMENT ON COLUMN public.forward_log_final_test.found_on IS 'the day it was found, New York''s';
COMMENT ON COLUMN public.forward_log_final_test.read_to IS 'the last day of the last month it read; yearly look k reads up to 12k months after the opening';
COMMENT ON COLUMN public.forward_log_final_test.model_id IS 'the one model the test is of, by its id in the forward log';
COMMENT ON COLUMN public.forward_log_final_test.passed IS 'whether it passed';
COMMENT ON COLUMN public.forward_log_final_test.source IS 'the run''s own record';
COMMENT ON COLUMN public.forward_log_final_test.recorded_at IS 'when it was added';
COMMENT ON TABLE public.forward_log_chance IS
'Used for: the monthly page''s line on how far chance alone can go: lists of stocks picked by chance against the whole list, in the past. No figure of one stock or list.';
COMMENT ON COLUMN public.forward_log_chance.source IS 'the rig''s saved result it was copied from: its file in py-ranking-rig''s practice folder';
COMMENT ON COLUMN public.forward_log_chance.made_at IS 'when that run started; the page shows the result made last';
COMMENT ON COLUMN public.forward_log_chance.stocks IS 'how many stocks a list picked by chance has';
COMMENT ON COLUMN public.forward_log_chance.first_month IS 'the month end of the first purchase, YYYY-MM';
COMMENT ON COLUMN public.forward_log_chance.until_month IS 'the month the last holding period ended';
COMMENT ON COLUMN public.forward_log_chance.ahead_month IS 'of the lists held a month, those that did better than the whole list: share, 0 to 1';
COMMENT ON COLUMN public.forward_log_chance.tenth_month IS 'how far ahead of the whole list the best tenth of them were, at least: 0.1 for 10 points';
COMMENT ON COLUMN public.forward_log_chance.ahead_year IS 'of the lists held a year, those that did better: share, 0 to 1';
COMMENT ON COLUMN public.forward_log_chance.tenth_year IS 'how far ahead the best tenth of them were, at least';
COMMENT ON COLUMN public.forward_log_chance.tenth_12_month IS 'the same of the average of 12 monthly lists, each held a month';
COMMENT ON COLUMN public.forward_log_chance.tenth_12_year IS 'the same of 12 monthly lists held a year each, every list with new names';
COMMENT ON COLUMN public.forward_log_chance.tenth_12_year_kept IS 'the same where many names stay from one list to the next';
COMMENT ON COLUMN public.forward_log_chance.recorded_at IS 'when it was copied here';
COMMENT ON VIEW public.forward_log_chance_v IS
'Used for: the line on chance under the first table of the private monthly page. One row, or none before that table has a figure.';
COMMENT ON COLUMN public.forward_log_chance_v.stocks IS 'forward_log_chance.stocks';
COMMENT ON COLUMN public.forward_log_chance_v.first_month IS 'forward_log_chance.first_month';
COMMENT ON COLUMN public.forward_log_chance_v.until_month IS 'forward_log_chance.until_month';
COMMENT ON COLUMN public.forward_log_chance_v.ahead_month IS 'forward_log_chance.ahead_month';
COMMENT ON COLUMN public.forward_log_chance_v.tenth_month IS 'forward_log_chance.tenth_month';
COMMENT ON COLUMN public.forward_log_chance_v.ahead_year IS 'forward_log_chance.ahead_year';
COMMENT ON COLUMN public.forward_log_chance_v.tenth_year IS 'forward_log_chance.tenth_year';
COMMENT ON COLUMN public.forward_log_chance_v.tenth_12_month IS 'forward_log_chance.tenth_12_month';
COMMENT ON COLUMN public.forward_log_chance_v.tenth_12_year IS 'forward_log_chance.tenth_12_year';
COMMENT ON COLUMN public.forward_log_chance_v.tenth_12_year_kept IS 'forward_log_chance.tenth_12_year_kept';
COMMENT ON VIEW public.forward_log_page_against_list_v IS
'Used for: the first table of the private monthly page, and the same for each model: the live results, and the past ones until a live result is a year old.';
COMMENT ON COLUMN public.forward_log_page_against_list_v.part IS 'live, or past: worked out afterwards';
COMMENT ON COLUMN public.forward_log_page_against_list_v.first_month IS 'of a past line: forward_log_past_against_list.first_month';
COMMENT ON COLUMN public.forward_log_page_against_list_v.last_month IS 'of a past line: forward_log_past_against_list.last_month';
COMMENT ON COLUMN public.forward_log_page_against_list_v.model IS 'the kind of model, or all';
COMMENT ON COLUMN public.forward_log_page_against_list_v.horizon_months IS 'how many months ahead the model looks; NULL for all';
COMMENT ON COLUMN public.forward_log_page_against_list_v.months_held IS '1, 3, 12 or 36';
COMMENT ON COLUMN public.forward_log_page_against_list_v.picks_return IS 'the average return of the picks, 0.1 for 10%';
COMMENT ON COLUMN public.forward_log_page_against_list_v.list_return IS 'the average return of the whole list';
COMMENT ON COLUMN public.forward_log_page_against_list_v.points IS 'the first less the second, in percentage points';
COMMENT ON COLUMN public.forward_log_page_against_list_v.months_behind IS 'how many months are behind the averages';
COMMENT ON COLUMN public.forward_log_page_against_list_v.picks IS 'of a live line: how many picks';
COMMENT ON COLUMN public.forward_log_page_against_list_v.listed IS 'of a live line: how many stocks of the list';
COMMENT ON COLUMN public.forward_log_page_against_list_v.picks_stopped IS 'the picks that stopped trading: a count of a live line, a share of a past one, as the three below';
COMMENT ON COLUMN public.forward_log_page_against_list_v.listed_stopped IS 'the same of the whole list';
COMMENT ON COLUMN public.forward_log_page_against_list_v.picks_taken_over IS 'how many of the picks that stopped were taken over, as far as it is known';
COMMENT ON COLUMN public.forward_log_page_against_list_v.picks_failed IS 'how many of them failed, as far as it is known';
COMMENT ON COLUMN public.forward_log_page_against_list_v.picks_taken_over_at_least IS 'of a past line: forward_log_past_against_list.picks_taken_over_at_least';
COMMENT ON VIEW public.forward_log_final_test_v IS
'Used for: the top line of the private monthly page. Always one row: where the final test stands.';
COMMENT ON COLUMN public.forward_log_final_test_v.state IS 'not opened; missed: not passed so far, looks to come; passed: and no year of live picks in its range yet; yes: and one is; no: not passed at any of the six looks';
COMMENT ON COLUMN public.forward_log_final_test_v.looks IS 'how many of the six looks were taken';
COMMENT ON COLUMN public.forward_log_final_test_v.opened_on IS 'the day of the first; NULL before it';
COMMENT ON COLUMN public.forward_log_final_test_v.last_look_on IS 'the day of the last so far';
