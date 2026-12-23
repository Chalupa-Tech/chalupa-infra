-- A security keeps its id when its class changes and its symbol and name do not (market-data phase 54a; chalupa-brain
-- workstreams/market-data/briefs/2026-12-phase-54a-switch.md).
--
-- 031 takes a class that changes from one kind to another for another security. That held while the class came from the
-- name alone: another kind was another name. With go-market-store's LISTING_TYPES_FROM_SOURCES the class comes from Schwab
-- and the SEC as well, so it can change while the security does not: on the day it is turned on 49 do (BP common to adr,
-- BNS preferred to common, FFC preferred to fund), on the day it is turned off the same 49 again, and on any later day one
-- whose facts were late. The exchanges' name says which it is: it names the kind of share where a company lists several.
-- In the 15 listings of 2026-12-08 to 2026-12-22 no symbol changed kind under a new name, and the 5 that changed under
-- the same one (ASML, PHG, AEG, MT, LOGI on 2026-12-21) did so because our own rule had changed.
--
-- So one symbol under the same name keeps its id whatever its class, from one listing to the next and when it comes back
-- after an absence. The numbers still decide as before: another kind with another company number is another security, and so
-- is a company matched by name whose number turns out to be another. Another kind under another name is still a new id,
-- and so is a symbol renamed on the very day its kind changes.
-- Nothing changes while the class comes from the name alone. This replaces the correction in place that the comments of
-- 036 and 041 call migration 037: there is none, and the number stays unused.
--
-- What it cannot say: an ADR that the exchange names "Common Stock", replaced by the company's ordinary shares under the
-- same symbol and name, keeps its id, as it did when it was typed by name.
--
-- The body is 041's but for the two conditions and their comments. Apply it before LISTING_TYPES_FROM_SOURCES is turned on.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- CREATE OR REPLACE keeps an existing function's owner, who could then change what the job runs (as 031).
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'assign_security_ids' AND r.rolname <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '044: refusing to replace functions not owned by %: %', current_user, bad;
  END IF;
END $$;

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
  -- cls is the kind a security is compared by: the shares of a company, of a closed-end fund and of a business development
  -- company are one kind (common), so a security that moves among the three keeps its id. told is the class the list gives.
  CREATE TEMP TABLE IF NOT EXISTS sid_now (symbol text PRIMARY KEY, name text, cls text, told text, etf boolean, cik bigint, sec_symbol text, fresh boolean) ON COMMIT DROP;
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
      SELECT DISTINCT ON (l.symbol) l.symbol, nullif(btrim(l.name), ''), CASE WHEN l.security_class IN ('fund', 'bdc') THEN 'common' ELSE l.security_class END,
             l.security_class, l.is_etf, s.cik, s.symbol, true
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
      SELECT y.symbol, y.security_id, s.name, CASE WHEN s.security_class IN ('fund', 'bdc') THEN 'common' ELSE s.security_class END, s.cik, s.former_name, s.name_changed_on, s.matched_by_name_on, s.cik_changed_on, true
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
    -- to be another. A security of another kind is another security, unless the list gives the same name and no other
    -- number: then only our reading of it changed (the class can come from Schwab and the SEC as well as the name).
    UPDATE sid_now n SET fresh = false FROM sid_was w
     WHERE w.symbol = n.symbol
       AND (n.cls = w.cls OR 'other' IN (n.cls, w.cls) OR (n.name = w.name AND NOT coalesce(n.cik <> w.cik, false)))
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
                JOIN (SELECT z.*, CASE WHEN z.security_class IN ('fund', 'bdc') THEN 'common' ELSE z.security_class END AS cls FROM public.securities z) s
                  ON s.security_id = b.security_id
               WHERE n.fresh
                 AND NOT EXISTS (SELECT 1 FROM sid_was w WHERE w.security_id = b.security_id AND NOT w.freed)
                 AND NOT coalesce(s.cik <> n.cik, false)
                 AND (s.name = n.name   -- the same symbol under the same name, whatever its class was
                      OR (s.cls = n.cls AND s.cik = n.cik AND (SELECT count(*) FROM public.securities x
                                                              WHERE x.cik = s.cik AND CASE WHEN x.security_class IN ('fund', 'bdc') THEN 'common' ELSE x.security_class END = s.cls) = 1
                                      AND (SELECT count(*) FROM sid_now x WHERE x.cik = s.cik AND x.cls = s.cls) = 1))) c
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
       SET name = coalesce(n.name, s.name), security_class = CASE WHEN n.told = 'other' THEN s.security_class ELSE n.told END, is_etf = n.etf, cik = coalesce(n.cik, s.cik),
           -- a change within 30 days of another keeps the name that held before the first
           former_name = CASE WHEN s.name <> n.name AND NOT coalesce(s.name_changed_on >= r.snapshot_date - 30, false) THEN s.name ELSE s.former_name END,
           name_changed_on = CASE WHEN s.name <> n.name THEN r.snapshot_date ELSE s.name_changed_on END,
           cik_changed_on = CASE WHEN s.cik <> n.cik THEN r.snapshot_date ELSE s.cik_changed_on END,
           matched_by_name_on = CASE WHEN n.cik IS NULL THEN s.matched_by_name_on END
      FROM sid_now n JOIN public.security_symbols y ON y.source = 'listing' AND y.symbol = n.symbol AND y.valid_to IS NULL
     WHERE s.security_id = y.security_id
       AND ((s.name, s.is_etf, s.cik) IS DISTINCT FROM (coalesce(n.name, s.name), n.etf, coalesce(n.cik, s.cik))
            OR (n.told <> 'other' AND s.security_class <> n.told)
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
          VALUES (n.name, n.told, n.etf, n.cik, r.snapshot_date, r.run_id,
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

-- One made between the check at the top and the statement above would have kept its owner (as 031).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
              WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'assign_security_ids' AND r.rolname <> current_user) THEN
    RAISE EXCEPTION '044: assign_security_ids is not owned by %', current_user;
  END IF;
END $$;
