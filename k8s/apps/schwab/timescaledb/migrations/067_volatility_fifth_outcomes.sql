-- How the stocks of each fifth of volatility turned out in the past (data-estate phase 3zza), one row per fifth and holding
-- period, for the monthly page (068). Figures of a whole group over many months, none of one stock.
--
-- The rows are not here: `rig record` copies them from the rig's own saved result, whole and once, as forward_log_writer. A new
-- count is a new result beside the old one, under its own source, and the page shows the one made last, whichever was copied last. Nothing is updated or deleted.
-- Nothing reads them to choose, rank or weigh a stock.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.volatility_fifth_outcomes (
  source      text        NOT NULL CHECK (source ~ '\S'),
  made_at     timestamptz NOT NULL,
  fifth       smallint    NOT NULL CHECK (fifth BETWEEN 1 AND 5),
  months      smallint    NOT NULL CHECK (months IN (12, 36)),
  first_month text        NOT NULL CHECK (first_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  last_month  text        NOT NULL CHECK (last_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  doubled     numeric     NOT NULL CHECK (doubled BETWEEN 0 AND 1),
  lost_half   numeric     NOT NULL CHECK (lost_half BETWEEN 0 AND 1),
  middle      numeric     NOT NULL CHECK (middle >= -1 AND middle < 'Infinity'::numeric),
  average     numeric     NOT NULL CHECK (average >= -1 AND average < 'Infinity'::numeric),
  recorded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (source, fifth, months),
  CHECK (first_month <= last_month AND doubled + lost_half <= 1),
  CHECK (made_at <= recorded_at)   -- 'infinity' too: it would be the newest for ever
);

CREATE OR REPLACE FUNCTION public.volatility_fifth_outcomes_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a result is recorded at its transaction''s own time' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- At commit. The page shows the newest result alone, so half of one would blank the rest.
CREATE OR REPLACE FUNCTION public.volatility_fifth_outcomes_whole() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (SELECT count(*) <> 10 OR min(o.made_at) <> max(o.made_at) FROM public.volatility_fifth_outcomes o WHERE o.source = NEW.source) THEN
    RAISE EXCEPTION 'a result has five fifths at 12 and at 36 months, all made at one time' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;

-- As in 066: refuse to adopt what an application role made first, before anything is granted or bound to it.
LOCK TABLE public.volatility_fifth_outcomes IN ACCESS EXCLUSIVE MODE;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname = 'volatility_fifth_outcomes'
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'volatility\_fifth\_outcomes%') o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '067: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

DROP TRIGGER IF EXISTS no_change ON public.volatility_fifth_outcomes;
CREATE TRIGGER no_change BEFORE UPDATE OR DELETE OR TRUNCATE ON public.volatility_fifth_outcomes
  FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change();
DROP TRIGGER IF EXISTS a_writer ON public.volatility_fifth_outcomes;   -- the first by name, so the first to run
CREATE TRIGGER a_writer BEFORE INSERT ON public.volatility_fifth_outcomes
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_writer_guard('forward_log_writer');
DROP TRIGGER IF EXISTS guard ON public.volatility_fifth_outcomes;
CREATE TRIGGER guard BEFORE INSERT ON public.volatility_fifth_outcomes
  FOR EACH ROW EXECUTE FUNCTION public.volatility_fifth_outcomes_guard();
DROP TRIGGER IF EXISTS whole ON public.volatility_fifth_outcomes;
CREATE CONSTRAINT TRIGGER whole AFTER INSERT ON public.volatility_fifth_outcomes
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.volatility_fifth_outcomes_whole();

-- 020's default privileges give a new table to the store and to the main Grafana's login: neither has this one (052).
REVOKE ALL ON public.volatility_fifth_outcomes FROM marketstore, grafana;
GRANT SELECT, INSERT ON public.volatility_fifth_outcomes TO forward_log_writer;

COMMENT ON TABLE public.volatility_fifth_outcomes IS
'Used for: how the stocks of each fifth of volatility turned out, beside a pick on the private monthly page. Figures of a whole group over many months, none of one stock; history, not a forecast.';
COMMENT ON COLUMN public.volatility_fifth_outcomes.made_at IS 'when the rig''s run that made the result started; the page shows the result made last';
COMMENT ON COLUMN public.volatility_fifth_outcomes.fifth IS '1 the calmest fifth of the month''s list, 5 the most volatile, as forward_log_reason_names.fifth';
COMMENT ON COLUMN public.volatility_fifth_outcomes.months IS 'how long each stock was held: 12 or 36 months';
COMMENT ON COLUMN public.volatility_fifth_outcomes.first_month IS 'the first month the stocks were placed in fifths, YYYY-MM';
COMMENT ON COLUMN public.volatility_fifth_outcomes.last_month IS 'the last month they were, YYYY-MM; the holding period runs on after it';
COMMENT ON COLUMN public.volatility_fifth_outcomes.doubled IS 'the share that doubled or more, from 0 to 1';
COMMENT ON COLUMN public.volatility_fifth_outcomes.lost_half IS 'the share that lost half or more, from 0 to 1';
COMMENT ON COLUMN public.volatility_fifth_outcomes.middle IS 'the average return of the middle twentieth, 0.1 for 10%: a typical stock, where the average is pulled up by a few large gains';
COMMENT ON COLUMN public.volatility_fifth_outcomes.average IS 'the average return, 0.1 for 10%';
COMMENT ON COLUMN public.volatility_fifth_outcomes.source IS 'the rig''s saved result the row was copied from: its file in py-ranking-rig''s practice folder';
COMMENT ON COLUMN public.volatility_fifth_outcomes.recorded_at IS 'when the result was copied here';
