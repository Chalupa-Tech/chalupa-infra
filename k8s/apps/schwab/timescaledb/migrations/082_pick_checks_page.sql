-- What is shown of the check of a month's picks (data-estate phase 33): pick_checks_v, for the monthly page, one row a stock of each month's newest check,
-- and pick_checks_now, for the alerts PicksNotChecked and PicksDifferFromSecondSource, one row of counts for New York's current month.
-- derived.pick_checks (081) keeps every check; a later one of a month stands in place of the ones before it.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- A check is written whole in one transaction (081), so its rows have one checked_at; the run tells two of the same moment apart.
CREATE OR REPLACE VIEW public.pick_checks_v AS
SELECT c.period, c.symbol, cardinality(c.still_open) = 0 AS checked, c.being_bought AS taken_over,
       nullif(array_to_string(c.found, '; '), '') AS found, nullif(array_to_string(c.still_open, '; '), '') AS still_open, c.checked_at
  FROM derived.pick_checks c
 WHERE c.run_id = (SELECT n.run_id FROM derived.pick_checks n WHERE n.period = c.period ORDER BY n.checked_at DESC, n.run_id DESC LIMIT 1);

CREATE OR REPLACE VIEW public.pick_checks_now AS
SELECT m.period, replace(m.period, '-', '')::integer AS period_number, public.forward_log_first_open(m.period) AS first_open,
       (SELECT count(*) FROM public.pick_checks_v v WHERE v.period = m.period)::integer AS stocks,
       (SELECT count(*) FROM derived.pick_checks c WHERE c.second_source = 'differs'
           AND c.run_id = (SELECT n.run_id FROM derived.pick_checks n WHERE n.period = m.period ORDER BY n.checked_at DESC, n.run_id DESC LIMIT 1))::integer AS differing
  FROM (SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM') AS period) m;

-- As in 068: refuse a view an application role made first, before anything is granted.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || pg_get_userbyid(c.relowner), ', ') INTO bad FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('pick_checks_v', 'pick_checks_now') AND pg_get_userbyid(c.relowner) <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '082: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

-- 020's default privileges give a new view to the store and to the main Grafana's login: neither has these.
REVOKE ALL ON public.pick_checks_v, public.pick_checks_now FROM marketstore, grafana;
GRANT SELECT ON public.pick_checks_v TO grafana_schwab_ddowell;
GRANT SELECT ON public.pick_checks_now TO pg_monitor;   -- CloudNativePG's exporter

COMMENT ON VIEW public.pick_checks_v IS
'Used for: whether the data behind each pick of a month was checked, and what was found, on the private monthly page. One row per month and stock, of the month''s newest check. No row: no check on record.';
COMMENT ON COLUMN public.pick_checks_v.period IS 'the month of the ranking, YYYY-MM';
COMMENT ON COLUMN public.pick_checks_v.symbol IS 'the stock';
COMMENT ON COLUMN public.pick_checks_v.checked IS 'whether every part of the check could be made; what it found is in found';
COMMENT ON COLUMN public.pick_checks_v.taken_over IS 'whether a reader of its headlines said that it has agreed to be bought';
COMMENT ON COLUMN public.pick_checks_v.found IS 'what is wrong or worth knowing, in plain words; NULL when nothing was found';
COMMENT ON COLUMN public.pick_checks_v.still_open IS 'what could not be settled, in plain words; NULL when nothing is open';
COMMENT ON COLUMN public.pick_checks_v.checked_at IS 'when that check was stored';
COMMENT ON VIEW public.pick_checks_now IS
'Used for: the alerts on the check of the month''s picks. One row, always: New York''s current month, and counts of its newest check. No stock is named.';
COMMENT ON COLUMN public.pick_checks_now.period IS 'New York''s current month, YYYY-MM';
COMMENT ON COLUMN public.pick_checks_now.period_number IS 'the same month as a number, YYYYMM';
COMMENT ON COLUMN public.pick_checks_now.first_open IS 'when the month''s recording closes: 9:30 AM New York on its first weekday, a holiday too';
COMMENT ON COLUMN public.pick_checks_now.stocks IS 'how many stocks the newest check looked at; 0 when the month has none';
COMMENT ON COLUMN public.pick_checks_now.differing IS 'how many of them have a price that a second source does not agree with';
