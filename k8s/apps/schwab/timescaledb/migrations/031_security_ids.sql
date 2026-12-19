-- Our own id for a security, and the symbol each source uses for it (data-estate phase 1zj; chalupa-brain
-- data-estate brief 2026-12-model-data-readiness, sections 3 and 6.4, and the prompt's addendum of
-- 2026-12-11: one id, minted here and nowhere else).
--
-- A ticker is not an identity: it is renamed, and it is given to other companies. `securities` holds one row
-- per security and its id; `security_symbols` holds one row per source and security with the dates the
-- symbol held, so a join on (source, symbol, date) gives the id. Ids are minted only from the free daily
-- listing snapshot (014) and the SEC's company number in it. A vendor's symbol is added later as more rows
-- of security_symbols, tagged with its vendor and subscription: deleting a subscription's rows removes what
-- the vendor gave and no id. No vendor's loader mints one, or writes a row of the four free sources.
--
-- assign_security_ids() reads each date's newest complete listing run once, oldest first, test issues
-- dropped, and compares it with the run before:
--   * a symbol in both runs keeps its id. A new company number alone does not change it: on 2026-12-18 Sysco
--     became a holding company, with the same ticker and name and another number. A new number and a new
--     name on the same day are another company: the symbol is closed and a new id minted (handed_over). So are
--     a class that changes from one kind to another (common to adr; `other` is a failed guess and says nothing),
--     and a new number while the old one is on a symbol that is new that day.
--   * a symbol that is new while another is gone is the same security renamed when the two have the same
--     class and either the same name or the same company number (the number only when that company had one
--     security of the class, since a fund trust has hundreds), no number contradicts it, and the pair is the
--     only one for both. The SEC's file can lag a rename by days (AOMC, GVAI and NTAQ had no number on
--     the day they appeared), which is why the name counts.
--   * a symbol that comes back takes the id it had, under the same class and the same name or number.
--   * anything else is a new id. What matched more than one way, renames and returns together, is minted and
--     counted (ambiguous).
-- Measured on the 11 runs of 2026-12-08 to 2026-12-18: 6 share and fund renames, 1 symbol back after a day,
-- 1 new number on an unchanged name, no handover.
--
-- What it cannot say: anything before the first snapshot. The id starts on 2026-12-08, and a symbol's older
-- prices can belong to another company (prices are read in stretches for that reason, not by id).
--
-- Symbols by source: listing (Nasdaq Trader's, BRK.B), schwab (the same form: prices are requested with
-- it), sec (BRK-B), finra (no punctuation, BRKB). Only plain symbols and class shares get the last three
-- by rule; where two listed symbols lose their punctuation to one (NE.A and NEA), neither gets a FINRA row.
--
-- A list that drops more than 300 symbols (the most in a day so far is 31), loses the SEC's number of more than 300
-- (0 so far) or lacks a source is refused, and the job fails every hour until someone looks: nothing alerts on it, but
-- `rig record` says when the listing of its entries' date was not read. When the drop is real:
-- SELECT public.assign_security_ids(NULL, '{"allow_gone": 5000, "run": "<the run the refusal names>"}'), for that run
-- only: sent again, it allows nothing more. To pass over
-- a bad date, or one whose rows were purged before it was read: SELECT public.assign_security_ids(NULL, '{"skip": "YYYY-MM-DD"}'), which reads the dates
-- before it, records it as skipped and stops there. A date whose run completes after a later date was read is never read:
-- what changed on it is dated to the later one.
--
-- When in doubt, two ids: a company split in two loses history, two companies under one id are joined prices.
-- The SEC's file can lag the lists, so a symbol's new name can arrive days before its new number. A number that
-- changes within 30 days of the name is another company from the day the number arrives (until then its days are
-- dated to the old id), and so is a name that changes within 30 days of the number, unless both names start with the same distinctive word: that is a company under a new
-- parent, as Sysco Corporation became Sysco Holdings Corporation on 2026-12-18, the one case in the first 11 days.
-- A symbol matched to an id by its name alone, without the number that id has, is checked when the number comes:
-- another number is another company from that day (matched_by_name_on).
--
-- A date is read once, so the ids of a date that was read never change; the forward log takes ids of such dates only.
--
-- Names, classes, fund flags and listing symbols come from Nasdaq Trader (personal, non-commercial use; 014).
-- A purge of its rows there stops this job (no list to read), so pause it first with alter_job, then also run
--   BEGIN;
--   SELECT pg_advisory_xact_lock(hashtextextended('assign_security_ids', 0));
--   UPDATE public.securities SET name = NULL, former_name = NULL, is_etf = NULL, security_class = 'other';
--   DELETE FROM public.security_symbols WHERE source = 'listing';
--   COMMIT;
-- in one transaction, the one that deletes the rows there or an earlier one (these are copies of them, and half of it
-- would leave symbols to compare with and no names). Every id stays, and so do the
-- symbols we ask the other sources for. The job then refuses to read another list, which it could only take for a
-- first one. To go on, put back the listing symbols the other sources' rows give,
-- read one list, and turn the job on again with alter_job. A symbol no other source uses (a preferred share, a
-- warrant, a unit) starts a new id, and a rename or a change of company on the day of that list is not seen:
--   INSERT INTO public.security_symbols (security_id, source, symbol, valid_from)
--     SELECT security_id, 'listing', symbol, valid_from FROM public.security_symbols WHERE source = 'schwab' AND valid_to IS NULL;
--
-- IF NOT EXISTS and OR REPLACE, ownership checked after the DDL, and names resolved in pg_catalog only, as 024.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- The job runs this function as this session's role. CREATE OR REPLACE keeps an existing function's owner,
-- who could then change what the job runs, so one another role made first is refused (as 015 and 018).
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('assign_security_ids', 'forward_log_security_id_guard', 'security_symbols_no_overlap') AND r.rolname <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt functions not owned by %: %', current_user, bad;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.securities (
  security_id    bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name           text,
  former_name    text,
  name_changed_on date,
  matched_by_name_on date,
  cik_changed_on date,
  security_class text        NOT NULL,
  is_etf         boolean,
  cik            bigint,
  first_seen     date        NOT NULL,
  first_run_id   uuid        NOT NULL,
  minted_for     text        NOT NULL CHECK (minted_for IN ('first_run', 'new_symbol', 'handed_over')),
  recorded_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.security_symbols (
  security_id     bigint      NOT NULL REFERENCES public.securities (security_id),
  source          text        NOT NULL CHECK (source <> ''),
  symbol          text        NOT NULL CHECK (symbol <> ''),
  valid_from      date        NOT NULL,
  valid_to        date,
  source_key      text,
  vendor          text        NOT NULL DEFAULT 'free' CHECK (vendor <> ''),
  subscription_id text,
  recorded_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (source, symbol, valid_from),
  CONSTRAINT security_symbols_dates CHECK (valid_to >= valid_from),
  CONSTRAINT security_symbols_tag CHECK ((vendor = 'free') = (subscription_id IS NULL)),
  -- Ids and the forward log's are made from these four, and neither is ever deleted: no licensed row is one of them, and
  -- a row of any other source names the licence it came under.
  CONSTRAINT security_symbols_free_sources CHECK ((vendor = 'free') = (source IN ('listing', 'schwab', 'sec', 'finra')))
);
CREATE UNIQUE INDEX IF NOT EXISTS security_symbols_one_open ON public.security_symbols (source, symbol) WHERE valid_to IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS security_symbols_one_listing ON public.security_symbols (security_id) WHERE source = 'listing' AND valid_to IS NULL;
CREATE INDEX IF NOT EXISTS security_symbols_by_id ON public.security_symbols (security_id, source);

-- One symbol of a source names one security on a date, whoever writes the row. (An exclusion constraint would
-- need an extension, btree_gist; two open rows at once are stopped by the unique index above.)
CREATE OR REPLACE FUNCTION public.security_symbols_no_overlap() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'security_symbols is written at read committed: at % the check below would not see another writer''s rows', current_setting('transaction_isolation');
  END IF;
  -- One writer at a time, or two transactions would not see each other's rows. The check below reads after the lock is held.
  PERFORM pg_advisory_xact_lock(hashtextextended('security_symbols', 0));
  IF EXISTS (SELECT 1 FROM public.security_symbols y
              WHERE y.source = NEW.source AND y.symbol = NEW.symbol AND (y.valid_from <> NEW.valid_from OR y.security_id <> NEW.security_id)
                AND daterange(y.valid_from, y.valid_to, '[]') && daterange(NEW.valid_from, NEW.valid_to, '[]')) THEN
    RAISE EXCEPTION 'security_symbols: % in % already names a security between % and %', NEW.symbol, NEW.source,
      NEW.valid_from, coalesce(NEW.valid_to::text, 'now') USING ERRCODE = 'exclusion_violation';
  END IF;
  RETURN NULL;
END;
$function$;
REVOKE ALL ON FUNCTION public.security_symbols_no_overlap() FROM PUBLIC;
DROP TRIGGER IF EXISTS security_symbols_one_at_a_time ON public.security_symbols;
CREATE TRIGGER security_symbols_one_at_a_time AFTER INSERT OR UPDATE OF source, symbol, valid_from, valid_to ON public.security_symbols
  FOR EACH ROW EXECUTE FUNCTION public.security_symbols_no_overlap();

CREATE TABLE IF NOT EXISTS public.security_id_runs (
  snapshot_date date        PRIMARY KEY,
  run_id        uuid        NOT NULL UNIQUE,
  listed        integer     NOT NULL,
  minted        integer     NOT NULL,
  renamed       integer     NOT NULL,
  returned      integer     NOT NULL,
  gone          integer     NOT NULL,
  new_number    integer     NOT NULL,
  handed_over   integer     NOT NULL,
  ambiguous     integer     NOT NULL,
  skipped       boolean     NOT NULL DEFAULT false,
  processed_at  timestamptz NOT NULL DEFAULT now()
);

-- A TimescaleDB job passes (job_id, config); by hand: SELECT public.assign_security_ids(NULL, NULL).
-- config: allow_gone (symbols that may go in a day) with run (the listing run it is for), skip (a date to pass over),
-- first_min (the fewest symbols each source of the first list of all may hold: a small one would make every later
-- symbol a new listing. On 2026-12-08 they held 5589, 7682 and 10338).
CREATE OR REPLACE FUNCTION public.assign_security_ids(job_id integer, config jsonb) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
  r record;
  prev date;
  held jsonb;
  bad text;
  n_read int := 0;
  n_rows int;
  n_least int;
  n_unnumbered int;
  allowed int;
  skip_date date := (config ->> 'skip')::date;
  n_listed int; n_minted int; n_renamed int; n_returned int; n_gone int; n_number int; n_handed int; n_ambiguous int;
BEGIN
  IF config - ARRAY['skip', 'allow_gone', 'run', 'first_min'] <> '{}' THEN   -- a mistyped skip would take the date in
    RAISE EXCEPTION 'unknown option in %: skip, allow_gone, run and first_min are known', config;
  END IF;
  IF (config ? 'allow_gone') <> (config ? 'run') THEN
    RAISE EXCEPTION 'allow_gone and run go together: the allowance is for the one listing run someone looked at';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('assign_security_ids', 0));
  CREATE TEMP TABLE IF NOT EXISTS sid_now (symbol text PRIMARY KEY, name text, cls text, etf boolean, cik bigint, sec_symbol text, fresh boolean) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS sid_was (symbol text PRIMARY KEY, security_id bigint, name text, cls text, cik bigint, former_name text, name_changed_on date, matched_by_name_on date, cik_changed_on date, freed boolean) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS sid_pair (symbol text, security_id bigint, renamed boolean, by_name boolean, alone boolean) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS sid_want (security_id bigint, source text, symbol text, PRIMARY KEY (source, symbol)) ON COMMIT DROP;

  FOR r IN
    SELECT DISTINCT ON (c.snapshot_date) c.snapshot_date, c.run_id, c.row_counts
      FROM public.listing_snapshot_complete_runs c
     WHERE c.snapshot_date > coalesce((SELECT max(d.snapshot_date) FROM public.security_id_runs d), '-infinity'::date)
     ORDER BY c.snapshot_date, c.completed_at DESC, c.run_id
  LOOP
    IF r.snapshot_date = skip_date THEN
      INSERT INTO public.security_id_runs (snapshot_date, run_id, listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous, skipped)
        VALUES (r.snapshot_date, r.run_id, 0, 0, 0, 0, 0, 0, 0, 0, true);
      RETURN;   -- the skip stands whatever the dates after it hold: the next call reads them
    END IF;
    SELECT max(d.snapshot_date) INTO prev FROM public.security_id_runs d WHERE NOT d.skipped;   -- the last date read
    TRUNCATE sid_now, sid_was, sid_pair, sid_want;

    INSERT INTO sid_now
      SELECT DISTINCT ON (l.symbol) l.symbol, nullif(btrim(l.name), ''), l.security_class, l.is_etf, s.cik, s.symbol, true
        FROM public.listing_snapshots l
        LEFT JOIN (SELECT replace(x.symbol, '-', '.') AS dotted, min(x.symbol) AS symbol, min(x.cik) AS cik
                     FROM public.listing_snapshots x
                    WHERE x.run_id = r.run_id AND x.source = 'sec_company_tickers'
                    GROUP BY 1 HAVING count(DISTINCT x.cik) = 1) s ON s.dotted = l.symbol
       WHERE l.run_id = r.run_id AND l.source IN ('nasdaqlisted', 'otherlisted') AND NOT coalesce(l.is_test_issue, false)
       ORDER BY l.symbol, l.source;
    GET DIAGNOSTICS n_listed = ROW_COUNT;
    SELECT count(*) INTO n_rows FROM public.listing_snapshots l
     WHERE l.run_id = r.run_id AND l.source IN ('nasdaqlisted', 'otherlisted') AND NOT coalesce(l.is_test_issue, false);
    INSERT INTO sid_was
      SELECT y.symbol, y.security_id, s.name, s.security_class, s.cik, s.former_name, s.name_changed_on, s.matched_by_name_on, s.cik_changed_on, true
        FROM public.security_symbols y JOIN public.securities s USING (security_id)
       WHERE y.source = 'listing' AND y.valid_to IS NULL;

    -- A list cut short would close many symbols at once: about ten times the most that went in a day (31).
    SELECT count(*) INTO n_gone FROM sid_was w WHERE NOT EXISTS (SELECT 1 FROM sid_now n WHERE n.symbol = w.symbol);
    -- Without the numbers a rename found by its number, and a change of company, would pass unseen. An operator's
    -- allowance is for the run they looked at.
    SELECT count(*) INTO n_unnumbered FROM sid_now n JOIN sid_was w USING (symbol) WHERE n.cik IS NULL AND w.cik IS NOT NULL AND w.matched_by_name_on IS NULL;
    allowed := CASE WHEN r.run_id = (config ->> 'run')::uuid THEN coalesce((config ->> 'allow_gone')::int, 300) ELSE 300 END;
    SELECT min(c.n) INTO n_least FROM (
      SELECT count(*) FILTER (WHERE l.source = u.source AND NOT coalesce(l.is_test_issue, false)) AS n
        FROM unnest(ARRAY['nasdaqlisted', 'otherlisted', 'sec_company_tickers']) u(source)
        LEFT JOIN public.listing_snapshots l ON l.run_id = r.run_id AND l.source = u.source GROUP BY u.source) c;
    -- And the run's rows must still be the ones it declared when it completed, both exchange lists and the SEC's file among them.
    SELECT coalesce(jsonb_object_agg(c.source, c.n), '{}'::jsonb) INTO held
      FROM (SELECT l.source, count(*) AS n FROM public.listing_snapshots l WHERE l.run_id = r.run_id GROUP BY l.source) c;
    bad := CASE
      WHEN held IS DISTINCT FROM r.row_counts OR NOT held ?& ARRAY['nasdaqlisted', 'otherlisted', 'sec_company_tickers']
        THEN format('holds rows %s and declared %s', held, r.row_counts)
      WHEN n_unnumbered > allowed
        THEN format('has no company number for %s symbols that had one', n_unnumbered)
      WHEN n_rows <> n_listed
        THEN format('lists %s symbols in %s rows', n_listed, n_rows)
      WHEN prev IS NOT NULL AND NOT EXISTS (SELECT 1 FROM sid_was)
        THEN 'has no listing symbols before it to compare with (a purge)'
      WHEN n_listed = 0 OR n_gone > allowed
        THEN format('lists %s symbols and drops %s of the last run''s', n_listed, n_gone)
      WHEN prev IS NULL AND n_least < coalesce((config ->> 'first_min')::int, 4000)
        THEN format('is the first and one of its sources holds %s symbols', n_least)
      END;
    IF bad IS NOT NULL THEN
      bad := format('listing run %s of %s %s: not taken as the market', r.run_id, r.snapshot_date, bad);
      IF n_read > 0 AND skip_date IS NULL THEN   -- keep the dates read before it in this call; the next call starts at this one and fails
        RAISE WARNING '%', bad;
        RETURN;
      END IF;
      RAISE EXCEPTION '%', bad;
    END IF;

    SELECT count(*) INTO n_number FROM sid_now n JOIN sid_was w USING (symbol) WHERE n.cik <> w.cik;
    -- `fresh`: a symbol in need of an id; `freed`: a security without its symbol.
    -- The same symbol keeps its id unless another company has it: its name and its number both changed (the name
    -- up to 30 days before or after the number, and to one that starts otherwise), or its number did or is missing under a new name
    -- and the old number is on a symbol that is new today, or the id was matched by name alone and its number turns out
    -- to be another. A security of another kind is another security.
    UPDATE sid_now n SET fresh = false FROM sid_was w
     WHERE w.symbol = n.symbol
       AND (n.cls = w.cls OR 'other' IN (n.cls, w.cls))
       AND NOT coalesce(n.cik <> w.cik AND w.matched_by_name_on IS NOT NULL, false)
       AND NOT coalesce((n.cik <> w.cik OR (n.name <> w.name AND w.cik_changed_on >= r.snapshot_date - 30)) AND EXISTS (
             SELECT 1 FROM (SELECT CASE WHEN w.name_changed_on >= r.snapshot_date - 30 THEN coalesce(w.former_name, w.name) ELSE w.name END AS old_name) o
              CROSS JOIN LATERAL (SELECT regexp_replace(lower(split_part(n.name, ' ', 1)), '[^a-z0-9]', '', 'g') AS new_word,
                                         regexp_replace(lower(split_part(o.old_name, ' ', 1)), '[^a-z0-9]', '', 'g') AS old_word) f
              WHERE o.old_name <> n.name
                AND (f.new_word <> f.old_word OR length(f.new_word) < 3
                     OR f.new_word IN ('the', 'new', 'first', 'american', 'united', 'national', 'general', 'global', 'international'))), false)
       AND NOT (coalesce(n.cik <> w.cik, n.name <> w.name, false)   -- a number is missing: the name decides, where both are known
                AND EXISTS (SELECT 1 FROM sid_now m WHERE m.cik = w.cik AND (m.cls = w.cls OR 'other' IN (m.cls, w.cls))
                                                      AND NOT EXISTS (SELECT 1 FROM sid_was x WHERE x.symbol = m.symbol)));
    -- Nor does it keep it where its old name is on a symbol that is new today (one trust's fund moved, another in its place).
    UPDATE sid_now n SET fresh = true FROM sid_was w JOIN sid_now m ON m.name = w.name AND m.cik = w.cik
     WHERE w.symbol = n.symbol AND n.name <> w.name AND NOT EXISTS (SELECT 1 FROM sid_was x WHERE x.symbol = m.symbol);
    UPDATE sid_was w SET freed = false FROM sid_now n WHERE n.symbol = w.symbol AND NOT n.fresh;
    -- Where the new company's name came first, the old one gets back the name it was written over.
    UPDATE sid_was w SET name = w.former_name, former_name = NULL, name_changed_on = NULL FROM sid_now n
     WHERE n.symbol = w.symbol AND n.fresh AND n.cik <> w.cik AND n.name = w.name
       AND w.name_changed_on >= r.snapshot_date - 30 AND w.former_name IS NOT NULL AND w.matched_by_name_on IS NULL;
    UPDATE public.securities s SET name = w.name, former_name = NULL, name_changed_on = NULL FROM sid_was w
     WHERE s.security_id = w.security_id AND w.freed AND s.name IS DISTINCT FROM w.name;
    SELECT count(*) INTO n_handed FROM sid_now n JOIN sid_was w USING (symbol) WHERE n.fresh;

    -- A fresh symbol's candidates: a security freed today (renamed; a company can take a symbol on the day its holder
    -- moves to another, so a symbol handed over counts on both sides), and any that held the symbol before and whose
    -- id is free (back after an absence). A number alone says so only where the company has one such security.
    -- One candidate for the symbol and one symbol for the candidate, or no match at all.
    INSERT INTO sid_pair
      SELECT c.symbol, c.security_id, bool_or(c.renamed), bool_and(c.by_name), NULL
        FROM (SELECT n.symbol, w.security_id, true AS renamed, n.cik IS NULL AND w.cik IS NOT NULL AS by_name
                FROM sid_now n JOIN sid_was w ON (w.cls = n.cls AND w.cik = n.cik)
                                              OR (w.name = n.name AND (w.cls = n.cls OR 'other' IN (w.cls, n.cls)))
               WHERE n.fresh AND w.freed AND w.symbol <> n.symbol   -- never the id it was just found not to have
                 AND NOT coalesce(w.cik <> n.cik, false)
                 AND (w.name = n.name OR ((SELECT count(*) FROM sid_was x WHERE x.cik = w.cik AND x.cls = w.cls) = 1
                                            AND (SELECT count(*) FROM sid_now x WHERE x.cik = w.cik AND x.cls = w.cls) = 1))
              UNION ALL
              SELECT n.symbol, b.security_id, false, n.cik IS NULL AND s.cik IS NOT NULL
                FROM sid_now n
                JOIN (SELECT DISTINCT y.symbol, y.security_id FROM public.security_symbols y
                       WHERE y.source = 'listing' AND y.valid_to IS NOT NULL) b ON b.symbol = n.symbol
                JOIN public.securities s ON s.security_id = b.security_id
               WHERE n.fresh
                 AND NOT EXISTS (SELECT 1 FROM sid_was w WHERE w.security_id = b.security_id AND NOT w.freed)
                 AND NOT coalesce(s.cik <> n.cik, false)
                 AND ((s.name = n.name AND (s.security_class = n.cls OR 'other' IN (s.security_class, n.cls)))
                      OR (s.security_class = n.cls AND s.cik = n.cik AND (SELECT count(*) FROM public.securities x
                                                              WHERE x.cik = s.cik AND x.security_class = s.security_class) = 1
                                      AND (SELECT count(*) FROM sid_now x WHERE x.cik = s.cik AND x.cls = s.security_class) = 1))) c
       GROUP BY c.symbol, c.security_id;
    UPDATE sid_pair p SET alone = (SELECT count(*) FROM sid_pair o WHERE o.symbol = p.symbol) = 1
                              AND (SELECT count(*) FROM sid_pair o WHERE o.security_id = p.security_id) = 1;
    SELECT count(DISTINCT p.symbol) INTO n_ambiguous FROM sid_pair p WHERE NOT p.alone;
    DELETE FROM sid_pair p WHERE NOT p.alone;
    SELECT count(*) FILTER (WHERE p.renamed), count(*) FILTER (WHERE NOT p.renamed) INTO n_renamed, n_returned FROM sid_pair p;

    UPDATE public.security_symbols y SET valid_to = prev
     WHERE y.source = 'listing' AND y.valid_to IS NULL AND EXISTS (SELECT 1 FROM sid_was w WHERE w.symbol = y.symbol AND w.freed);
    INSERT INTO public.security_symbols (security_id, source, symbol, valid_from)
      SELECT p.security_id, 'listing', p.symbol, r.snapshot_date FROM sid_pair p;
    UPDATE public.securities s SET matched_by_name_on = r.snapshot_date FROM sid_pair p WHERE p.security_id = s.security_id AND p.by_name;

    -- What the list says now of a security that kept its id. A number the SEC's file lacks today is kept, and so is a
    -- class the name no longer tells, or a name the list leaves out. A name that was purged and is back has not changed.
    UPDATE public.securities s
       SET name = coalesce(n.name, s.name), security_class = CASE WHEN n.cls = 'other' THEN s.security_class ELSE n.cls END, is_etf = n.etf, cik = coalesce(n.cik, s.cik),
           -- a change within 30 days of another keeps the name that held before the first
           former_name = CASE WHEN s.name <> n.name AND NOT coalesce(s.name_changed_on >= r.snapshot_date - 30, false) THEN s.name ELSE s.former_name END,
           name_changed_on = CASE WHEN s.name <> n.name THEN r.snapshot_date ELSE s.name_changed_on END,
           cik_changed_on = CASE WHEN s.cik <> n.cik THEN r.snapshot_date ELSE s.cik_changed_on END,
           matched_by_name_on = CASE WHEN n.cik IS NULL THEN s.matched_by_name_on END
      FROM sid_now n JOIN public.security_symbols y ON y.source = 'listing' AND y.symbol = n.symbol AND y.valid_to IS NULL
     WHERE s.security_id = y.security_id
       AND ((s.name, s.is_etf, s.cik) IS DISTINCT FROM (coalesce(n.name, s.name), n.etf, coalesce(n.cik, s.cik))
            OR (n.cls <> 'other' AND s.security_class <> n.cls)
            OR (n.cik IS NOT NULL AND s.matched_by_name_on IS NOT NULL));

    -- The rest is new. One statement a symbol keeps the id and its symbol together.
    n_minted := 0;
    DECLARE
      n record;
      new_id bigint;
    BEGIN
      FOR n IN SELECT x.*, EXISTS (SELECT 1 FROM sid_was w WHERE w.symbol = x.symbol) AS held FROM sid_now x
                WHERE NOT EXISTS (SELECT 1 FROM public.security_symbols y WHERE y.source = 'listing' AND y.symbol = x.symbol AND y.valid_to IS NULL)
                ORDER BY x.symbol
      LOOP
        INSERT INTO public.securities (name, security_class, is_etf, cik, first_seen, first_run_id, minted_for)
          VALUES (n.name, n.cls, n.etf, n.cik, r.snapshot_date, r.run_id,
                  CASE WHEN prev IS NULL THEN 'first_run' WHEN n.held THEN 'handed_over' ELSE 'new_symbol' END)
          RETURNING security_id INTO new_id;
        INSERT INTO public.security_symbols (security_id, source, symbol, valid_from) VALUES (new_id, 'listing', n.symbol, r.snapshot_date);
        n_minted := n_minted + 1;
      END LOOP;
    END;

    -- The other free sources' symbols, by rule. The SEC's stays while the listing symbol does, though its file skips a day.
    INSERT INTO sid_want
      SELECT y.security_id, 'schwab', y.symbol FROM public.security_symbols y
       WHERE y.source = 'listing' AND y.valid_to IS NULL AND y.symbol ~ '^[A-Z]+(\.[A-Z]+)?$'
      UNION ALL
      SELECT min(y.security_id), 'finra', replace(y.symbol, '.', '') FROM public.security_symbols y
       WHERE y.source = 'listing' AND y.valid_to IS NULL AND y.symbol ~ '^[A-Z]+(\.[A-Z]+)?$'
       GROUP BY 3 HAVING count(*) = 1
      UNION ALL
      SELECT y.security_id, 'sec', coalesce(n.sec_symbol, e.symbol)
        FROM public.security_symbols y JOIN sid_now n ON n.symbol = y.symbol
        LEFT JOIN public.security_symbols e ON e.security_id = y.security_id AND e.source = 'sec' AND e.valid_to IS NULL
                                           AND replace(e.symbol, '-', '.') = y.symbol
       WHERE y.source = 'listing' AND y.valid_to IS NULL AND coalesce(n.sec_symbol, e.symbol) IS NOT NULL;
    UPDATE public.security_symbols y SET valid_to = prev
     WHERE y.source IN ('schwab', 'finra', 'sec') AND y.vendor = 'free' AND y.valid_to IS NULL
       AND NOT EXISTS (SELECT 1 FROM sid_want w WHERE w.source = y.source AND w.symbol = y.symbol AND w.security_id = y.security_id);
    INSERT INTO public.security_symbols (security_id, source, symbol, valid_from)
      SELECT w.security_id, w.source, w.symbol, r.snapshot_date FROM sid_want w
       WHERE NOT EXISTS (SELECT 1 FROM public.security_symbols y
                          WHERE y.source = w.source AND y.symbol = w.symbol AND y.valid_to IS NULL);

    INSERT INTO public.security_id_runs (snapshot_date, run_id, listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous)
      VALUES (r.snapshot_date, r.run_id, n_listed, n_minted, n_renamed, n_returned, n_gone, n_number, n_handed, n_ambiguous);
    n_read := n_read + 1;
  END LOOP;
  IF skip_date IS NOT NULL THEN
    RAISE EXCEPTION '% is not a listing date waiting to be read: nothing was skipped', skip_date;
  END IF;
END;
$function$;
REVOKE ALL ON FUNCTION public.assign_security_ids(integer, jsonb) FROM PUBLIC;

-- The id of each pick and ranked name, resolved on the entry's date. Null when the symbol has none, which the rig reports.
-- The scan and the lock the lint warns of cost nothing here: both tables are empty (0 rows on 2026-12-19, before
-- the first real entry) and `securities` is made above.
-- squawk-ignore adding-foreign-key-constraint
ALTER TABLE public.forward_log_lines    ADD COLUMN IF NOT EXISTS security_id bigint REFERENCES public.securities (security_id);
-- squawk-ignore adding-foreign-key-constraint
ALTER TABLE public.forward_log_rankings ADD COLUMN IF NOT EXISTS security_id bigint REFERENCES public.securities (security_id);

-- The log is never changed, so a wrong id would stay. Checked at commit, when the entry's rows are all there: an id
-- is the one its symbol had on the entry's one reference date, and that date's listing was read (a symbol may have
-- changed hands on a list not read yet). A licensed vendor's row gives none: the log is never deleted from, and a
-- subscription's rows are. No id is always taken: the writer before these columns sends none, and a
-- name without one can be looked up later by its symbol and the date.
CREATE OR REPLACE FUNCTION public.forward_log_security_id_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
  on_day date;
  last_day date;
  want bigint;
BEGIN
  SELECT min(l.ref_close_date), max(l.ref_close_date) INTO on_day, last_day FROM public.forward_log_lines l WHERE l.entry_id = NEW.entry_id;
  IF on_day <> last_day AND (EXISTS (SELECT 1 FROM public.forward_log_lines l WHERE l.entry_id = NEW.entry_id AND l.security_id IS NOT NULL)
                             OR EXISTS (SELECT 1 FROM public.forward_log_rankings k WHERE k.entry_id = NEW.entry_id AND k.security_id IS NOT NULL)) THEN
    RAISE EXCEPTION '%: entry % has security ids and closes of two dates, % and %', TG_TABLE_NAME, NEW.entry_id, on_day, last_day
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.security_id IS NULL THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.security_id_runs d WHERE d.snapshot_date = on_day AND NOT d.skipped) THEN
    RAISE EXCEPTION '%: % is written with security id %, and the listing of % was not read', TG_TABLE_NAME, NEW.symbol,
      NEW.security_id, coalesce(on_day::text, 'no known date') USING ERRCODE = 'check_violation';
  END IF;
  SELECT y.security_id INTO want FROM public.security_symbols y
   WHERE y.source = 'schwab' AND y.vendor = 'free' AND y.symbol = NEW.symbol AND y.valid_from <= on_day AND (y.valid_to IS NULL OR y.valid_to >= on_day);
  IF NEW.security_id IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: % is written with security id %, and on % it had %', TG_TABLE_NAME, NEW.symbol,
      NEW.security_id, on_day, coalesce(want::text, 'none') USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$function$;
REVOKE ALL ON FUNCTION public.forward_log_security_id_guard() FROM PUBLIC;
DROP TRIGGER IF EXISTS forward_log_lines_with_security_id ON public.forward_log_lines;
CREATE CONSTRAINT TRIGGER forward_log_lines_with_security_id AFTER INSERT ON public.forward_log_lines
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.forward_log_security_id_guard();
DROP TRIGGER IF EXISTS forward_log_rankings_with_security_id ON public.forward_log_rankings;
CREATE CONSTRAINT TRIGGER forward_log_rankings_with_security_id AFTER INSERT ON public.forward_log_rankings
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.security_id IS NOT NULL) EXECUTE FUNCTION public.forward_log_security_id_guard();

COMMENT ON TABLE public.securities IS
'Used for: telling one stock from another across sources and through ticker changes; the id the forward log records.
One row per security, with our own id, minted from the daily listing snapshot by assign_security_ids() and from nothing else. The attributes are the newest known, not as of a date.';
COMMENT ON COLUMN public.securities.security_id IS 'our id: never reused and never changed; it starts on 2026-12-08, the first snapshot';
COMMENT ON COLUMN public.securities.name IS 'the newest name in Nasdaq Trader''s lists; NULL after a purge of that source';
COMMENT ON COLUMN public.securities.former_name IS 'the name before it last changed, or before the first of changes less than 30 days apart; NULL if it never changed; a number that changes within 30 days of the name means another company has the symbol, unless both names start with the same distinctive word';
COMMENT ON COLUMN public.securities.name_changed_on IS 'the snapshot date it last changed';
COMMENT ON COLUMN public.securities.matched_by_name_on IS 'the date the id took its symbol by name alone, its SEC number missing from that day''s file; NULL once the number agreed, and another number means another company';
COMMENT ON COLUMN public.securities.cik_changed_on IS 'the snapshot date cik last changed under this id; a new name within 30 days of it means another company, as a new number does after a new name';
COMMENT ON COLUMN public.securities.security_class IS 'common, preferred, warrant, unit, right, adr or other, guessed from the name (listing_snapshots); the last one told, when a new name tells none';
COMMENT ON COLUMN public.securities.is_etf IS 'the exchange list''s fund flag';
COMMENT ON COLUMN public.securities.cik IS 'the SEC''s number of the company that issued it, the newest known; it can change under one id (a new holding company)';
COMMENT ON COLUMN public.securities.first_seen IS 'the snapshot date the id was minted on';
COMMENT ON COLUMN public.securities.first_run_id IS 'the listing run it was minted from';
COMMENT ON COLUMN public.securities.minted_for IS 'first_run (listed on the first snapshot), new_symbol, or handed_over (its symbol was another company''s the day before)';
COMMENT ON COLUMN public.securities.recorded_at IS 'when the row was written';
COMMENT ON TABLE public.security_symbols IS
'Used for: joining one stock across prices, listings, the SEC and FINRA on a date.
One row per source, symbol and the dates it held, with the security it named. On date d: valid_from <= d and (valid_to is null or valid_to >= d).';
COMMENT ON COLUMN public.security_symbols.security_id IS 'the security (securities)';
COMMENT ON COLUMN public.security_symbols.source IS 'who writes the symbol this way: listing (Nasdaq Trader), schwab, sec, finra, later a vendor';
COMMENT ON COLUMN public.security_symbols.symbol IS 'the symbol as that source writes it';
COMMENT ON COLUMN public.security_symbols.valid_from IS 'the first snapshot date it named this security; the first snapshot of all is 2026-12-08';
COMMENT ON COLUMN public.security_symbols.valid_to IS 'the last snapshot date it did; NULL while it does';
COMMENT ON COLUMN public.security_symbols.source_key IS 'the source''s own permanent id, where it has one (a vendor''s rows only)';
COMMENT ON COLUMN public.security_symbols.vendor IS 'whose terms govern the row: free, or a licensed vendor''s name';
COMMENT ON COLUMN public.security_symbols.subscription_id IS 'the subscription a licensed row came under, the unit a deletion works by; NULL for free rows';
COMMENT ON COLUMN public.security_symbols.recorded_at IS 'when the row was written';
COMMENT ON TABLE public.security_id_runs IS
'Used for: seeing what each day''s listing changed in the security ids, the odd cases counted.
One row per listing date assign_security_ids() has read. A date is read once; a later run of the same date changes nothing.';
COMMENT ON COLUMN public.security_id_runs.snapshot_date IS 'the listing date';
COMMENT ON COLUMN public.security_id_runs.run_id IS 'the complete listing run read for it';
COMMENT ON COLUMN public.security_id_runs.listed IS 'symbols in the run, test issues dropped';
COMMENT ON COLUMN public.security_id_runs.minted IS 'new ids';
COMMENT ON COLUMN public.security_id_runs.renamed IS 'ids that took a new symbol';
COMMENT ON COLUMN public.security_id_runs.returned IS 'symbols that came back to the id they had';
COMMENT ON COLUMN public.security_id_runs.gone IS 'symbols of the run before that are not in this one, renamed ones included';
COMMENT ON COLUMN public.security_id_runs.new_number IS 'symbols in both runs whose SEC company number changed';
COMMENT ON COLUMN public.security_id_runs.handed_over IS 'symbols in both runs that another company has now';
COMMENT ON COLUMN public.security_id_runs.ambiguous IS 'new symbols that matched a gone one in more than one way: minted as new, to be looked at';
COMMENT ON COLUMN public.security_id_runs.skipped IS 'the date was passed over by hand: nothing was read, every count is 0';
COMMENT ON COLUMN public.security_id_runs.processed_at IS 'when the date was read';
COMMENT ON COLUMN public.forward_log_lines.security_id IS 'the pick''s id on the entry''s date (security_symbols, source schwab); NULL when it had none, or that date''s listing was not read yet';
COMMENT ON COLUMN public.forward_log_rankings.security_id IS 'the name''s id on the entry''s date (security_symbols, source schwab); NULL when it had none, or that date''s listing was not read yet';

DO $$
DECLARE
  bad text;
  n_jobs int;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace AND r.rolname <> current_user
     AND c.relname IN ('securities', 'security_symbols', 'security_id_runs');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner WHERE p.pronamespace = 'public'::regnamespace AND r.rolname <> current_user
               AND p.proname IN ('assign_security_ids', 'forward_log_security_id_guard', 'security_symbols_no_overlap')) THEN
    RAISE EXCEPTION 'refusing to adopt functions not owned by %', current_user;   -- one made since the check at the top
  END IF;
  -- The job, once: verified and never altered when it is there (as 002).
  SELECT count(*) INTO n_jobs FROM timescaledb_information.jobs j WHERE j.proc_name = 'assign_security_ids';
  IF n_jobs = 0 THEN
    PERFORM public.add_job('public.assign_security_ids'::regproc, INTERVAL '1 hour', NULL::jsonb,
                           NULL::timestamptz, true, NULL::regproc, true, NULL::text);
  ELSIF n_jobs > 1 OR NOT EXISTS (SELECT 1 FROM timescaledb_information.jobs j
                                   WHERE j.proc_name = 'assign_security_ids' AND j.proc_schema = 'public'
                                     AND j.owner::text = current_user AND j.config IS NULL
                                     AND j.scheduled AND j.schedule_interval = INTERVAL '1 hour') THEN
    RAISE EXCEPTION 'assign_security_ids has another job than this file''s (one, every hour, scheduled, owned by %)', current_user;
  END IF;
END $$;

-- The function writes them, as the owner; 020's default privileges gave the store writes.
REVOKE INSERT, UPDATE, DELETE ON public.securities, public.security_symbols, public.security_id_runs FROM marketstore;
GRANT SELECT ON public.securities, public.security_symbols, public.security_id_runs TO rig_reader;
GRANT SELECT ON public.security_symbols, public.security_id_runs TO forward_log_writer;   -- the guard on the log's rows runs as their writer
