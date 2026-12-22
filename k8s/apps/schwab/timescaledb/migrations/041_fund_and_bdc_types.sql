-- Closed-end funds and business development companies get types of their own (market-data phase 54b; chalupa-brain
-- workstreams/market-data/briefs/2026-12-phase-54b-fund-and-bdc-types.md; operator, 2026-12-20). Nothing writes a new
-- type until go-market-store's LISTING_TYPES_FROM_SOURCES is turned on (market-data phase 54a).
--
-- 1. assign_security_ids() (031) compares the shares of a company, a closed-end fund and a business development company
--    as one kind. 031 gives a security that changes from one kind to another a new id, and these change under one
--    security: Ellington Credit was a REIT and became a fund in 2025, Advanced Flower Capital elected to be a business
--    development company on 2025-12-31, and every newly listed fund is `common` by its name on its first day, before
--    the SEC's facts about it are read. When the types are switched on 309 securities typed common take one of the new
--    ones (2026-12-21) and keep their ids. The body is 031's but for `told` and the CASEs that make cls the kind.
-- 2. listing_snapshots gets the SEC's word on which kind of fund the row's company is now, beside files_fund_forms
--    (036): is_registered_fund and is_bdc, on SEC rows; NULL on exchange rows and before go-event-feed read the company.
-- 3. The CHECK on listing_snapshots.security_class admits fund and bdc.
--
-- As 036: the table's ACCESS EXCLUSIVE lock is taken last, through the view first, and held for the ALTERs, one scan of
-- the table for the CHECK (about 330,000 rows), the view and the comments. A reader past lock_timeout fails this file,
-- which the next sync runs again.
--
-- Deploy go-market-store's phase-54b release after this file: it writes the two columns on every listing row.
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
    RAISE EXCEPTION '041: refusing to replace functions not owned by %: %', current_user, bad;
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
                JOIN (SELECT z.*, CASE WHEN z.security_class IN ('fund', 'bdc') THEN 'common' ELSE z.security_class END AS cls FROM public.securities z) s
                  ON s.security_id = b.security_id
               WHERE n.fresh
                 AND NOT EXISTS (SELECT 1 FROM sid_was w WHERE w.security_id = b.security_id AND NOT w.freed)
                 AND NOT coalesce(s.cik <> n.cik, false)
                 AND ((s.name = n.name AND (s.cls = n.cls OR 'other' IN (s.cls, n.cls)))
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
COMMENT ON COLUMN public.securities.security_class IS 'common, preferred, warrant, unit, right, adr, other, fund (a closed-end fund''s shares) or bdc (a business development company''s), as listing_snapshots says; the last one told, when a new name tells none. A security that moves among common, fund and bdc keeps its id';

-- One made between the check at the top and the statement above would have kept its owner (as 031).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
              WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'assign_security_ids' AND r.rolname <> current_user) THEN
    RAISE EXCEPTION '041: assign_security_ids is not owned by %', current_user;
  END IF;
END $$;

-- The view and both tables under it, all at once or none: the store and the hourly id job take the two tables in
-- either order, so waiting for one while holding another could stop both sides. A failed try gives back what it took.
DO $$
BEGIN
  FOR i IN 1..60 LOOP
    BEGIN
      LOCK TABLE public.listing_snapshots_latest IN ACCESS EXCLUSIVE MODE NOWAIT;
      RETURN;
    EXCEPTION WHEN lock_not_available THEN
      PERFORM pg_sleep(1);
    END;
  END LOOP;
  RAISE EXCEPTION '041: the listing tables were in use for a minute: run the migration again';
END $$;
ALTER TABLE public.listing_snapshots ADD COLUMN IF NOT EXISTS is_registered_fund boolean;
ALTER TABLE public.listing_snapshots ADD COLUMN IF NOT EXISTS is_bdc boolean;
-- A wider check replaces it in the same transaction.
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.listing_snapshots DROP CONSTRAINT listing_snapshots_security_class_check;
-- Validated on purpose: the scan proves every stored row is in the new list.
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE public.listing_snapshots ADD CONSTRAINT listing_snapshots_security_class_check
  CHECK (security_class IN ('common', 'preferred', 'warrant', 'unit', 'right', 'adr', 'other', 'fund', 'bdc'));

CREATE OR REPLACE VIEW public.listing_snapshots_latest AS
  SELECT s.*
  FROM public.listing_snapshots s
  JOIN (
    SELECT DISTINCT ON (snapshot_date) run_id, snapshot_date
    FROM public.listing_snapshot_complete_runs
    ORDER BY snapshot_date, completed_at DESC, run_id
  ) r ON r.run_id = s.run_id AND r.snapshot_date = s.snapshot_date;

COMMENT ON COLUMN public.listing_snapshots.is_registered_fund IS 'SEC rows: whether the company is a registered investment company now: its newest fund report (N-CEN, N-CSR, N-CSRS, NPORT-P, N-PORT) is newer than any 10-K, 10-Q, 20-F or 40-F, and it is no business development company; NULL on exchange rows and before the company was read for it';
COMMENT ON COLUMN public.listing_snapshots_latest.is_registered_fund IS 'SEC rows: whether the company is a registered investment company now; NULL on exchange rows and before the company was read for it';
COMMENT ON COLUMN public.listing_snapshots.is_bdc IS 'SEC rows: whether the company is a business development company now: by its newest N-54A (the election) or N-54C (the withdrawal), else as recorded before, else by a periodic report under an 814- file number; NULL on exchange rows and before the company was read for it';
COMMENT ON COLUMN public.listing_snapshots_latest.is_bdc IS 'SEC rows: whether the company is a business development company now; NULL on exchange rows and before the company was read for it';
COMMENT ON COLUMN public.listing_snapshots.security_class IS 'common, preferred, warrant, unit, right, adr, other, fund (a closed-end fund''s shares) or bdc (a business development company''s): from the name, and from Schwab''s asset type and the SEC''s facts about the company where the name says nothing or hides a fund (go-market-store models.DecideClass); other for every SEC row';
COMMENT ON COLUMN public.listing_snapshots_latest.security_class IS 'common, preferred, warrant, unit, right, adr, other, fund (a closed-end fund''s shares) or bdc (a business development company''s): from the name, Schwab''s asset type and the SEC''s facts about the company';
