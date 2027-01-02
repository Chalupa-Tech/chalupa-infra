-- A month's simple list (data-estate phases 11 and 3zza): companies in order by three fixed ideas, with no model and no training, for the
-- private monthly page (the operator, 2027-01-01: "the company names and their order on my private January page").
--
-- It is made of Sharadar's data. What may leave that data is the names and their places, and no figure, score or return: there is no column for one.
-- The names of such a list belong in the forward log (075). This table is for a list that was made after the log had closed for its month,
-- so it says when it was made, and it proves nothing about the log. Nothing reads it to choose, rank or weigh a stock, and nothing sends it to Discord.
--
-- Left to the rig, which alone can check it: that the fingerprint is the one recorded when the list was made, and that these are its names.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.simple_list_names (
  list        text        NOT NULL CHECK (list = 'three_ideas'),
  period      text        NOT NULL CHECK (period ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  ranked_on   date        NOT NULL,
  made_at     timestamptz NOT NULL,
  place       integer     NOT NULL,
  symbol      text        NOT NULL CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  held        integer     NOT NULL CHECK (held BETWEEN 1 AND 500),
  fingerprint text        NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{64}$'),
  recorded_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (list, period, place),
  UNIQUE (list, period, symbol),
  CHECK (place BETWEEN 1 AND held),
  CHECK (made_at <= recorded_at),
  -- The last session before the month, so one to ten days before its first. A period that is no month is for the rule on it to refuse: make_date would fail first.
  CHECK (CASE WHEN period ~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
    ranked_on BETWEEN make_date(left(period, 4)::integer, right(period, 2)::integer, 1) - 10 AND make_date(left(period, 4)::integer, right(period, 2)::integer, 1) - 1 END)
);

CREATE OR REPLACE FUNCTION public.simple_list_names_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a list is recorded at its transaction''s own time' USING ERRCODE = 'check_violation';
  END IF;
  -- Before the rule that a symbol stands once: its error would tell the writer, which may not read a name, whether a name it tries is on the list.
  -- An older snapshot would not see the month that the rule sees (as 031).
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'a list is written at read committed' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('simple_list_names'));
  IF EXISTS (SELECT 1 FROM public.simple_list_names n WHERE n.list = NEW.list AND n.period = NEW.period AND n.recorded_at <> now()) THEN
    RAISE EXCEPTION 'the month has its list' USING ERRCODE = 'check_violation';
  END IF;
  -- So the page may say of every list here that it came after the log's deadline (018). A month that is none is for the table's own rule.
  IF NEW.period ~ '^\d{4}-(0[1-9]|1[0-2])$' AND NEW.made_at < public.forward_log_first_open(NEW.period) THEN
    RAISE EXCEPTION 'a list made before the forward log closed for its month belongs in the log' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- At commit. No place is above `held` and none is there twice, so as many rows as `held` are the places 1 to `held`.
CREATE OR REPLACE FUNCTION public.simple_list_names_whole() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (SELECT count(*) <> max(n.held) OR count(DISTINCT (n.held, n.ranked_on, n.made_at, n.fingerprint)) <> 1
        FROM public.simple_list_names n WHERE n.list = NEW.list AND n.period = NEW.period) THEN
    RAISE EXCEPTION 'a list is written whole: a name for each place, and one day, one time and one fingerprint' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;

-- What the page shows. The company is the one the symbol named on the day of the list, by its newest name in the listing, without the kind of share (as 068).
-- before_trading: the list was made before the month's first session opened, so no price of the month was known.
-- It is not known for a month that the calendar of closures (040) does not reach past.
CREATE OR REPLACE VIEW public.simple_list_v AS
SELECT n.list, n.period, n.place, n.symbol,
       nullif(btrim(regexp_replace(y.name, '\s*(\s-\s.*|\(?(Class|Series) [A-Z]\M.*|(Common|Ordinary|Capital|Voting) (Stock|Shares?)\M.*|(American|Global) Depositary.*|Depositary (Shares?|Receipts?)\M.*)$', '', 'i'), ' ,-'), '') AS company,
       n.ranked_on, n.made_at,
       CASE WHEN EXISTS (SELECT 1 FROM public.nyse_closures c WHERE c.closed_on >= to_date(n.period, 'YYYY-MM') + 14) THEN
         n.made_at < ((SELECT min(d.day)::date FROM generate_series(to_date(n.period, 'YYYY-MM')::timestamp, to_date(n.period, 'YYYY-MM') + INTERVAL '13 days', INTERVAL '1 day') d(day)
                        WHERE extract(isodow FROM d.day) < 6 AND NOT EXISTS (SELECT 1 FROM public.nyse_closures c WHERE c.closed_on = d.day::date)) + TIME '09:30') AT TIME ZONE 'America/New_York' END AS before_trading
  FROM public.simple_list_names n
  LEFT JOIN public.security_symbols s ON s.source = 'listing' AND s.vendor = 'free' AND s.symbol = n.symbol
                                     AND s.valid_from <= n.ranked_on AND coalesce(s.valid_to, n.ranked_on) >= n.ranked_on
  LEFT JOIN public.securities y ON y.security_id = s.security_id;

-- As in 066: refuse to adopt what an application role made first, before anything is granted or bound to it.
LOCK TABLE public.simple_list_names IN ACCESS EXCLUSIVE MODE;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('simple_list_names', 'simple_list_v')
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'simple\_list\_names%') o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '083: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
END $$;

DROP TRIGGER IF EXISTS no_change ON public.simple_list_names;
CREATE TRIGGER no_change BEFORE UPDATE OR DELETE OR TRUNCATE ON public.simple_list_names
  FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change();
DROP TRIGGER IF EXISTS a_writer ON public.simple_list_names;   -- the first by name, so the first to run
CREATE TRIGGER a_writer BEFORE INSERT ON public.simple_list_names
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_writer_guard('forward_log_writer');
DROP TRIGGER IF EXISTS guard ON public.simple_list_names;
CREATE TRIGGER guard BEFORE INSERT ON public.simple_list_names
  FOR EACH ROW EXECUTE FUNCTION public.simple_list_names_guard();
DROP TRIGGER IF EXISTS whole ON public.simple_list_names;
CREATE CONSTRAINT TRIGGER whole AFTER INSERT ON public.simple_list_names
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.simple_list_names_whole();

-- 020's default privileges give a new table and view to the store and to the main Grafana's login: neither has these (052). The writer may see that
-- a month is there already, and every column but the symbol: its login is also the ranking rig's, which has no use for these names. The page's login has the view alone.
REVOKE ALL ON public.simple_list_names, public.simple_list_v FROM marketstore, grafana;
GRANT INSERT ON public.simple_list_names TO forward_log_writer;
GRANT SELECT (list, period, ranked_on, made_at, place, held, fingerprint, recorded_at) ON public.simple_list_names TO forward_log_writer;
GRANT SELECT ON public.simple_list_v TO grafana_schwab_ddowell;

COMMENT ON TABLE public.simple_list_names IS
'Used for: a month''s simple list on the private monthly page: names and their places, made of licensed data by fixed rules, after the forward log had closed for the month. No figure, no score. Insert-only, a list whole or not at all.';
COMMENT ON COLUMN public.simple_list_names.list IS 'three_ideas: profitable, cheap and few new shares, a third each';
COMMENT ON COLUMN public.simple_list_names.period IS 'the month, YYYY-MM, the page shows it under';
COMMENT ON COLUMN public.simple_list_names.ranked_on IS 'the session whose prices it was made from, the last before the month';
COMMENT ON COLUMN public.simple_list_names.made_at IS 'when the list was made and its fingerprint recorded; its names may be written here later';
COMMENT ON COLUMN public.simple_list_names.place IS '1 the best, with no gap';
COMMENT ON COLUMN public.simple_list_names.symbol IS 'the symbol on that day, in the form the forward log uses';
COMMENT ON COLUMN public.simple_list_names.held IS 'how many names the list has, the same on every row';
COMMENT ON COLUMN public.simple_list_names.fingerprint IS 'sha256 the rig recorded when it made the list, before anyone saw a name; the same on every row';
COMMENT ON COLUMN public.simple_list_names.recorded_at IS 'when the names were written here';
COMMENT ON VIEW public.simple_list_v IS
'Used for: what the private monthly page shows of simple_list_names, with each company''s name from the exchanges'' listing.';
COMMENT ON COLUMN public.simple_list_v.list IS 'simple_list_names.list';
COMMENT ON COLUMN public.simple_list_v.period IS 'the month, YYYY-MM';
COMMENT ON COLUMN public.simple_list_v.place IS '1 the best';
COMMENT ON COLUMN public.simple_list_v.symbol IS 'the symbol on the day of the list';
COMMENT ON COLUMN public.simple_list_v.company IS 'the newest name in the listing of the company that symbol named that day; NULL when it is not known';
COMMENT ON COLUMN public.simple_list_v.ranked_on IS 'the session whose prices it was made from';
COMMENT ON COLUMN public.simple_list_v.made_at IS 'when it was made';
COMMENT ON COLUMN public.simple_list_v.before_trading IS 'whether that was before the month''s first session opened; NULL where nyse_closures does not reach past the month''s first two weeks';
