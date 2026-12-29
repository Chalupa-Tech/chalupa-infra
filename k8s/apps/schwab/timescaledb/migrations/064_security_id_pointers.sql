-- A renamed stock keeps its id (data-estate phase 3zzi; chalupa-brain workstreams/data-estate/briefs/
-- 2026-12-stock-identity-second-design.md, "Decided" and "Results").
--
-- assign_security_ids() (031, 041, 044) reads each day's list once and never looks back. The SEC's file gives a renamed
-- ticker its company number days after the exchanges list it, so a share whose name and ticker change on one day gets a
-- new id and its old one looks delisted: 4 shares in the first 20 lists. A published id is never changed, because
-- rankings carry it. This file adds, beside that job and without touching it:
--
--   sec_company_names       what the SEC's record of a company said, each time it was read: its name and former names
--   security_rule_lists     the lists read here, numbered
--   security_rule_facts     what the lists said of each symbol, one row for as long as nothing changed
--   security_rule_ids,      the state of the rule after the last list that can no longer change (31 days ago), so an
--   security_rule_symbols   evening reads 30 lists again and not all of them
--   security_rule_runs      one row for each time the rule ran
--   security_id_pointers    THE RESULT: from this day on, this id means that security. Rows are added, never changed.
--
-- The rule: today's, on the last 30 days again, with the company numbers known by now.
--   1. For 30 days after a ticker appears or its name changes, the last number the SEC gave it counts from the first of
--      those days: for shares only (common, ADR, fund company, business development company; no ETF), and once the
--      number has stood for `stand` lists (config of the job, 5).
--   2. A new share without a number takes that of a share that left at most 30 days before, when the SEC's record of
--      that company, read by then, has the new name after the old one, and only one company fits.
--   3. A preferred share, warrant, unit or right follows its company's share and only by the same ending: the old
--      share's ticker with that ending has to have left the day this one came. The very security that held it is joined,
--      not whichever one carries the company's number.
-- The replay gives every ticker of every day a security. Where that is not what the published id says, a pointer says so.
--
-- To read a pointer: of the rows of one security_id recorded by your moment, the last recorded for each from_day counts,
-- and of those the one with the latest from_day on or before your day. It says which security the id meant (means_id);
-- the id itself when there is no such row. Take ONE step: means_id is final, and the same id can mean another
-- security on that day where it was published under another ticker. security_id_meant() and security_listings_as_of()
-- do this. A withdrawal is a row whose means_id is the id itself again. means_id NULL: another security, which has no id yet.
--
-- Known weak sides, accepted by the operator on 2026-12-28: a number that the SEC has wrong for good joins two
-- companies; shares listed the day after a bankruptcy under a new ticker and the old number are joined to the cancelled
-- ones. security_id_joins lists every pointer for a person to read, with the SEC's page.
--
-- The lists are Nasdaq Trader's (personal, non-commercial use; 014). A purge of them (031) also needs, in the same
-- transaction and with this job paused (it cannot run again without the lists):
--   DELETE FROM public.security_rule_symbols; DELETE FROM public.security_rule_ids; DELETE FROM public.security_rule_facts;
--   ALTER TABLE public.security_id_pointers DISABLE TRIGGER security_id_pointers_are_kept;
--   UPDATE public.security_id_pointers SET symbol = '', means_symbol = NULL;
--   ALTER TABLE public.security_id_pointers ENABLE TRIGGER security_id_pointers_are_kept;
-- What stays says which number meant which, and the SEC's own names and numbers.
--
-- IF NOT EXISTS and OR REPLACE, ownership checked after the DDL, and names resolved in pg_catalog only, as 024.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- CREATE OR REPLACE keeps an existing function's owner, who could then change what the job runs (as 031).
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
   WHERE p.pronamespace = 'public'::regnamespace AND r.rolname <> current_user
     AND p.proname IN ('sec_name_until', 'sec_former_names_ok', 'sec_company_words', 'listed_company_words', 'security_rows_are_kept', 'security_rule_numbers',
                       'security_rule_day', 'point_security_ids', 'security_id_meant', 'security_listings_as_of');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '064: refusing to replace functions not owned by %: %', current_user, bad;
  END IF;
END $$;

-- When one of the SEC's former names ended; NULL when it gives no end. An end that is no date is an error.
CREATE OR REPLACE FUNCTION public.sec_name_until(former jsonb) RETURNS date
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
  SELECT nullif(left($1 ->> 'to', 10), '')::date
$function$;

-- Whether the rule can read a record's former names. The table takes no other, so one bad record never stops the rule for every company.
CREATE OR REPLACE FUNCTION public.sec_former_names_ok(former_names jsonb) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
  SELECT coalesce(bool_and(jsonb_typeof(e) = 'object' AND btrim(coalesce(e ->> 'name', '')) <> '' AND coalesce(public.sec_name_until(e), '-infinity'::date) < 'infinity'), true)
    FROM jsonb_array_elements($1) e
$function$;
REVOKE ALL ON FUNCTION public.sec_name_until(jsonb), public.sec_former_names_ok(jsonb) FROM PUBLIC;

CREATE TABLE IF NOT EXISTS public.sec_company_names (
  cik          bigint      NOT NULL CHECK (cik > 0),
  read_at      timestamptz NOT NULL,
  name         text        NOT NULL CHECK (name <> ''),
  former_names jsonb       NOT NULL CHECK (public.sec_former_names_ok(former_names)),
  recorded_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (cik, read_at)
);

CREATE TABLE IF NOT EXISTS public.security_rule_lists (
  list_no       integer PRIMARY KEY,
  snapshot_date date    NOT NULL UNIQUE,
  run_id        uuid    NOT NULL UNIQUE
);

CREATE TABLE IF NOT EXISTS public.security_rule_facts (
  symbol         text    NOT NULL,
  from_no        integer NOT NULL REFERENCES public.security_rule_lists (list_no),
  to_no          integer CHECK (to_no >= from_no),
  name           text,
  security_class text    NOT NULL,
  is_etf         boolean,
  cik            bigint,
  PRIMARY KEY (symbol, from_no)
);
CREATE UNIQUE INDEX IF NOT EXISTS security_rule_facts_one_open ON public.security_rule_facts (symbol) WHERE to_no IS NULL;
CREATE INDEX IF NOT EXISTS security_rule_facts_began ON public.security_rule_facts (from_no);
CREATE INDEX IF NOT EXISTS security_rule_facts_ended ON public.security_rule_facts (to_no);

CREATE TABLE IF NOT EXISTS public.security_rule_ids (
  rule_id            bigint PRIMARY KEY,
  name               text,
  former_name        text,
  name_changed_on    date,
  matched_by_name_on date,
  cik_changed_on     date,
  security_class     text NOT NULL,
  cik                bigint
);

CREATE TABLE IF NOT EXISTS public.security_rule_symbols (
  rule_id bigint  NOT NULL REFERENCES public.security_rule_ids (rule_id),
  symbol  text    NOT NULL,
  from_no integer NOT NULL,
  to_no   integer CHECK (to_no >= from_no),
  PRIMARY KEY (symbol, from_no)
);

CREATE TABLE IF NOT EXISTS public.security_rule_runs (
  run_no        bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  snapshot_date date        NOT NULL,
  settled_no    integer     NOT NULL,
  stand         integer     NOT NULL,
  names_read_at timestamptz,
  late_numbers  integer     NOT NULL,
  by_record     integer     NOT NULL,
  by_ending     integer     NOT NULL,
  pointed       integer     NOT NULL,
  withdrawn     integer     NOT NULL,
  took          interval    NOT NULL,
  ran_at        timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.security_id_pointers (
  pointer_id    bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  security_id   bigint      NOT NULL REFERENCES public.securities (security_id),
  from_day      date        NOT NULL,
  means_id      bigint      REFERENCES public.securities (security_id),
  because       text        NOT NULL CHECK (because IN ('late_number', 'company_record', 'same_ending', 'replay', 'withdrawn', 'itself_again')),
  symbol        text        NOT NULL,
  means_symbol  text,
  cik           bigint,
  names_read_at timestamptz,
  snapshot_date date        NOT NULL,
  recorded_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT security_id_pointers_itself CHECK ((because IN ('withdrawn', 'itself_again')) = (means_id IS NOT DISTINCT FROM security_id))
);
CREATE INDEX IF NOT EXISTS security_id_pointers_by_id ON public.security_id_pointers (security_id, from_day, pointer_id);

-- What was recorded stays: a reader asks what was believed on a day.
CREATE OR REPLACE FUNCTION public.security_rows_are_kept() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
BEGIN
  RAISE EXCEPTION '%: rows are added and never changed; a pointer is withdrawn by a later row', TG_TABLE_NAME USING ERRCODE = 'check_violation';
END;
$function$;
REVOKE ALL ON FUNCTION public.security_rows_are_kept() FROM PUBLIC;
DROP TRIGGER IF EXISTS security_id_pointers_are_kept ON public.security_id_pointers;
CREATE TRIGGER security_id_pointers_are_kept BEFORE UPDATE OR DELETE OR TRUNCATE ON public.security_id_pointers
  FOR EACH STATEMENT EXECUTE FUNCTION public.security_rows_are_kept();
DROP TRIGGER IF EXISTS sec_company_names_are_kept ON public.sec_company_names;
CREATE TRIGGER sec_company_names_are_kept BEFORE UPDATE OR DELETE OR TRUNCATE ON public.sec_company_names
  FOR EACH STATEMENT EXECUTE FUNCTION public.security_rows_are_kept();

-- A company's name in the form names are compared in: lower case, no punctuation, no state tag (/DE/), short endings.
CREATE OR REPLACE FUNCTION public.sec_company_words(name text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = pg_catalog, pg_temp AS $function$
  SELECT regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
           btrim(regexp_replace(regexp_replace(lower($1), '/[a-z]{2,4}/?', ' ', 'g'), '[^a-z0-9]+', ' ', 'g')),
           '\mcorporation\M', 'corp', 'g'), '\mincorporated\M', 'inc', 'g'), '\mlimited\M', 'ltd', 'g'), '\mcompany\M', 'co', 'g'), '\mcompanies\M', 'cos', 'g')
$function$;

-- The company's name inside a listed security's: what stands before " - ", or before the words that say what kind it is.
CREATE OR REPLACE FUNCTION public.listed_company_words(name text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = pg_catalog, pg_temp AS $function$
  SELECT public.sec_company_words(CASE WHEN strpos($1, ' - ') > 0 THEN split_part($1, ' - ', 1)
                                       WHEN p.at > 1 THEN left($1, p.at - 1) ELSE $1 END)
    FROM (SELECT regexp_instr($1, '\y(class [a-z]\y|common s(tock|hares?)|ordinary shares?|american depositary|depositary (shares?|receipts?)|preferred|warrants?|units?\y|rights?\y|series [a-z0-9]+\y|shares of|each representing|beneficial interest|notes due|senior notes|subordinate voting|capital stock)', 2, 1, 0, 'i') AS at) p   -- from the second letter: a company can be called Preferred Bank
$function$;
REVOKE ALL ON FUNCTION public.sec_company_words(text), public.listed_company_words(text) FROM PUBLIC;

-- The numbers that count from an earlier day than the SEC gave them (rule_late): steps 1 to 3 of the rule, as known on list t_no.
CREATE OR REPLACE FUNCTION public.security_rule_numbers(t_no integer, since date, stand integer) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
  t_date date := (SELECT l.snapshot_date FROM public.security_rule_lists l WHERE l.list_no = t_no);
BEGIN
  TRUNCATE rule_run, rule_late;
  -- A run: the lists in a row on which a ticker had one name. to_no is its last list inside the 30 days after its first.
  INSERT INTO rule_run (symbol, from_no, to_no, from_date, was_listed, name, cls, share)
    SELECT g.symbol, g.from_no, least(g.to_no, w.last_no), l.snapshot_date, g.was_listed, g.name, g.security_class,
           g.security_class IN ('common', 'adr', 'fund', 'bdc') AND NOT coalesce(g.is_etf, false)
      FROM (SELECT s.symbol, min(s.from_no) AS from_no, max(coalesce(s.to_no, t_no)) AS to_no, bool_or(s.starts AND s.adjoins) AS was_listed,
                   min(s.name) AS name, (array_agg(s.security_class ORDER BY s.from_no))[1] AS security_class, (array_agg(s.is_etf ORDER BY s.from_no))[1] AS is_etf
              FROM (SELECT x.*, count(*) FILTER (WHERE x.starts) OVER (PARTITION BY x.symbol ORDER BY x.from_no) AS n
                      FROM (SELECT f.*, coalesce(lag(f.to_no) OVER s = f.from_no - 1, false) AS adjoins,
                                   NOT coalesce(lag(f.to_no) OVER s = f.from_no - 1 AND lag(f.name) OVER s IS NOT DISTINCT FROM f.name, false) AS starts
                              FROM public.security_rule_facts f WINDOW s AS (PARTITION BY f.symbol ORDER BY f.from_no)) x) s
             GROUP BY s.symbol, s.n) g
      JOIN public.security_rule_lists l ON l.list_no = g.from_no
      CROSS JOIN LATERAL (SELECT max(e.list_no) AS last_no FROM public.security_rule_lists e
                           WHERE e.list_no <= t_no AND e.snapshot_date <= l.snapshot_date + 30) w
     WHERE g.from_no > 1 AND l.snapshot_date >= since - 30;   -- no earlier run reaches the lists read again

  -- The last number in the run, and on how many of its lists it has stood since another one did.
  UPDATE rule_run r SET cik = n.cik, stood = n.stood
    FROM (SELECT k.symbol, k.from_no, k.cik, (SELECT sum(least(coalesce(f.to_no, t_no), k.to_no) - f.from_no + 1) FROM public.security_rule_facts f
                                               WHERE f.symbol = k.symbol AND f.cik = k.cik AND f.from_no BETWEEN k.from_no AND k.to_no
                                                 AND f.from_no > coalesce((SELECT max(o.from_no) FROM public.security_rule_facts o
                                                                            WHERE o.symbol = k.symbol AND o.cik <> k.cik AND o.from_no BETWEEN k.from_no AND k.to_no), 0)) AS stood
            FROM (SELECT DISTINCT ON (q.symbol, q.from_no) q.symbol, q.from_no, q.to_no, f.cik
                    FROM rule_run q JOIN public.security_rule_facts f ON f.symbol = q.symbol AND f.from_no BETWEEN q.from_no AND q.to_no AND f.cik IS NOT NULL
                   ORDER BY q.symbol, q.from_no, f.from_no DESC) k) n
   WHERE r.symbol = n.symbol AND r.from_no = n.from_no;

  -- 1. A share's late number.
  INSERT INTO rule_late (symbol, from_no, to_no, cik, because)
    SELECT r.symbol, r.from_no, r.to_no, r.cik, 'late_number' FROM rule_run r WHERE r.share AND r.stood >= stand;

  -- 2. The company's record. The reading that showed the rename counts until a later one, inside the 30 days, lacks one
  -- of the two names: a second change of name takes nothing back. A number the SEC's file gives speaks for itself.
  INSERT INTO rule_late (symbol, from_no, to_no, cik, because, means_symbol, names_read_at)
    SELECT c.symbol, c.from_no, c.to_no, min(c.cik), 'company_record', min(c.old_symbol), min(c.read_at)
      FROM (SELECT r.symbol, r.from_no, r.to_no, o.cik, o.symbol AS old_symbol, k.read_at
              FROM rule_run r
              JOIN LATERAL (SELECT f.symbol, f.cik, f.name FROM public.security_rule_facts f JOIN public.security_rule_lists l ON l.list_no = f.to_no
                             WHERE f.to_no < r.from_no AND l.snapshot_date >= r.from_date - 30 AND f.cik IS NOT NULL
                               AND f.security_class IN ('common', 'adr', 'fund', 'bdc') AND NOT coalesce(f.is_etf, false)
                               AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts g WHERE g.symbol = f.symbol AND g.from_no = f.to_no + 1)) o ON true
              -- The first record that says so dates the join, and a newer one ends it when it lacks a name or gives the other order.
              -- Every former name came before the present one; which of two former names came first is known only when both have
              -- an end and not the same one, and a record that leaves it open (NULL) neither makes a join nor ends one.
              JOIN LATERAL (SELECT min(v.read_at) FILTER (WHERE v.renamed) AS read_at,
                                   (array_agg(v.renamed ORDER BY v.read_at DESC) FILTER (WHERE v.renamed IS NOT NULL))[1] AS still
                              FROM (SELECT n.read_at, CASE WHEN count(*) FILTER (WHERE a.words = listed.old AND b.words = listed.new) = 0 THEN false
                                                ELSE bool_or(b.present OR nullif(a.until, b.until) < b.until) FILTER (WHERE a.words = listed.old AND b.words = listed.new) END AS renamed
                                      FROM public.sec_company_names n
                                     CROSS JOIN (SELECT public.listed_company_words(o.name) AS old, public.listed_company_words(r.name) AS new) listed
                                      LEFT JOIN LATERAL (SELECT public.sec_company_words(e ->> 'name') AS words, public.sec_name_until(e) AS until
                                                           FROM jsonb_array_elements(n.former_names) e) a ON true   -- a record with no former names is a reading too: it can end a join
                                     CROSS JOIN LATERAL (SELECT public.sec_company_words(n.name) AS words, NULL::date AS until, true AS present
                                                         UNION ALL
                                                         SELECT public.sec_company_words(e ->> 'name'), public.sec_name_until(e), false
                                                           FROM jsonb_array_elements(n.former_names) e) b
                                     WHERE n.cik = o.cik AND (n.read_at AT TIME ZONE 'America/New_York')::date <= least(t_date, r.from_date + 30)
                                     GROUP BY n.read_at) v) k ON k.read_at IS NOT NULL AND k.still
             WHERE r.share AND NOT r.was_listed AND coalesce(r.stood, 0) < stand AND (r.cik IS NULL OR r.cik = o.cik)) c
     GROUP BY c.symbol, c.from_no, c.to_no HAVING count(DISTINCT c.cik) = 1;

  -- 3. A preferred, warrant, unit or right, beside its company's share: one new share it is named after, one old share of the
  -- company gone that day, and the old share's ticker with the same ending, of the same kind, gone with it.
  INSERT INTO rule_late (symbol, from_no, to_no, cik, because, means_symbol)
    SELECT m.symbol, m.from_no, m.to_no, min(m.cik), 'same_ending', min(m.old_symbol)
      FROM (SELECT r.symbol, r.from_no, r.to_no, h.symbol AS head, h.cik, o.symbol || substr(r.symbol, length(h.symbol) + 1) AS old_symbol, r.cls
              FROM rule_run r
              -- the new share, with the number it has that day by step 1 or 2 or from the SEC's file
              JOIN LATERAL (SELECT q.symbol, coalesce(a.cik, f.cik) AS cik, a.because FROM rule_run q
                              JOIN public.security_rule_facts f ON f.symbol = q.symbol AND f.from_no = q.from_no
                              LEFT JOIN rule_late a ON a.symbol = q.symbol AND a.from_no = q.from_no
                             WHERE q.from_no = r.from_no AND NOT q.was_listed AND q.symbol <> r.symbol AND starts_with(r.symbol, q.symbol)
                               AND q.cls IN ('common', 'adr', 'fund', 'bdc')) h ON h.cik = r.cik
                                 OR (h.because = 'company_record' AND r.cls NOT IN ('common', 'adr', 'fund', 'bdc') AND r.cik IS NULL)
              JOIN public.security_rule_facts o ON o.to_no = r.from_no - 1 AND o.cik = h.cik AND o.security_class IN ('common', 'adr', 'fund', 'bdc')
                                               AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts g WHERE g.symbol = o.symbol AND g.from_no = r.from_no)
             WHERE r.cls IN ('preferred', 'warrant', 'unit', 'right') AND NOT r.was_listed   -- not a fund or a note: its ticker can end alike by chance
               -- its own company's share, not a shorter ticker: BARAW belongs to BARA where that is listed, not to BAR
               AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts g
                                WHERE g.from_no <= r.from_no AND coalesce(g.to_no, t_no) >= r.from_no AND g.security_class IN ('common', 'adr', 'fund', 'bdc')
                                  AND length(g.symbol) > length(h.symbol) AND g.symbol <> r.symbol AND starts_with(r.symbol, g.symbol))
               AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts g   -- and the same of the old ticker, the day before
                                WHERE g.from_no < r.from_no AND coalesce(g.to_no, t_no) >= r.from_no - 1 AND g.security_class IN ('common', 'adr', 'fund', 'bdc')
                                  AND length(g.symbol) > length(o.symbol) AND starts_with(o.symbol || substr(r.symbol, length(h.symbol) + 1), g.symbol))) m
     GROUP BY m.symbol, m.from_no, m.to_no, m.cls
    HAVING count(*) = 1
       AND EXISTS (SELECT 1 FROM public.security_rule_facts t WHERE t.symbol = min(m.old_symbol) AND t.to_no = m.from_no - 1 AND t.security_class = m.cls
                                                                AND NOT coalesce(t.cik <> min(m.cik), false)
                                                                AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts g WHERE g.symbol = t.symbol AND g.from_no = m.from_no));
END;
$function$;
REVOKE ALL ON FUNCTION public.security_rule_numbers(integer, date, integer) FROM PUBLIC;

-- One list, by the rule of 044, on the temporary tables of point_security_ids() and with the numbers of rule_late. The
-- conditions are 044's word for word; what differs is marked. A ticker with the same name, class and number as the day
-- before keeps its security whatever else happens, so only the others are read, with every ticker of their companies.
CREATE OR REPLACE FUNCTION public.security_rule_day(d_no integer) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
  d date := (SELECT l.snapshot_date FROM public.security_rule_lists l WHERE l.list_no = d_no);
BEGIN
  TRUNCATE rule_touched, rule_now, rule_was, rule_pair;
  INSERT INTO rule_touched
    SELECT f.symbol FROM public.security_rule_facts f WHERE f.from_no = d_no
     UNION SELECT f.symbol FROM public.security_rule_facts f WHERE f.to_no = d_no - 1
     UNION SELECT a.symbol FROM rule_late a WHERE a.from_no = d_no OR a.to_no = d_no - 1;
  INSERT INTO rule_touched
    SELECT y.symbol
      FROM (SELECT f.cik FROM rule_touched t JOIN public.security_rule_facts f ON f.symbol = t.symbol AND f.from_no <= d_no AND (f.to_no IS NULL OR f.to_no >= d_no) WHERE f.cik IS NOT NULL
             UNION SELECT a.cik FROM rule_touched t JOIN rule_late a ON a.symbol = t.symbol AND d_no BETWEEN a.from_no AND a.to_no
             UNION SELECT s.cik FROM rule_touched t JOIN rule_symbol y ON y.symbol = t.symbol AND y.to_no IS NULL JOIN rule_id s ON s.rule_id = y.rule_id WHERE s.cik IS NOT NULL) c
      JOIN rule_id s ON s.cik = c.cik JOIN rule_symbol y ON y.rule_id = s.rule_id AND y.to_no IS NULL
    ON CONFLICT DO NOTHING;
  INSERT INTO rule_now (symbol, name, cls, told, cik, fresh)
    SELECT f.symbol, f.name, CASE WHEN f.security_class IN ('fund', 'bdc') THEN 'common' ELSE f.security_class END, f.security_class, coalesce(a.cik, f.cik), true
      FROM rule_touched t JOIN public.security_rule_facts f ON f.symbol = t.symbol LEFT JOIN rule_late a ON a.symbol = f.symbol AND d_no BETWEEN a.from_no AND a.to_no
     WHERE f.from_no <= d_no AND (f.to_no IS NULL OR f.to_no >= d_no);
  INSERT INTO rule_was
    SELECT y.symbol, y.rule_id, s.name, CASE WHEN s.security_class IN ('fund', 'bdc') THEN 'common' ELSE s.security_class END, s.cik, s.former_name, s.name_changed_on, s.matched_by_name_on, s.cik_changed_on, true
      FROM rule_touched t JOIN rule_symbol y ON y.symbol = t.symbol AND y.to_no IS NULL JOIN rule_id s USING (rule_id);

  UPDATE rule_now n SET fresh = false FROM rule_was w
   WHERE w.symbol = n.symbol
     AND (n.cls = w.cls OR 'other' IN (n.cls, w.cls) OR (n.name = w.name AND NOT coalesce(n.cik <> w.cik, false)))
     AND NOT coalesce(n.cik <> w.cik AND w.matched_by_name_on IS NOT NULL, false)
     AND NOT coalesce((n.cik <> w.cik OR (n.name <> w.name AND w.cik_changed_on >= d - 30)) AND EXISTS (
           SELECT 1 FROM (SELECT CASE WHEN w.name_changed_on >= d - 30 THEN coalesce(w.former_name, w.name) ELSE w.name END AS old_name) o
            CROSS JOIN LATERAL (SELECT regexp_replace(lower(split_part(n.name, ' ', 1)), '[^a-z0-9]', '', 'g') AS new_word,
                                       regexp_replace(lower(split_part(o.old_name, ' ', 1)), '[^a-z0-9]', '', 'g') AS old_word) f
            WHERE o.old_name <> n.name
              AND (f.new_word <> f.old_word OR length(f.new_word) < 3
                   OR f.new_word IN ('the', 'new', 'first', 'american', 'united', 'national', 'general', 'global', 'international'))), false)
     AND NOT (coalesce(n.cik <> w.cik, n.name <> w.name, false)
              AND EXISTS (SELECT 1 FROM rule_now m WHERE m.cik = w.cik AND (m.cls = w.cls OR 'other' IN (m.cls, w.cls))
                                                     AND NOT EXISTS (SELECT 1 FROM rule_was x WHERE x.symbol = m.symbol)));
  UPDATE rule_now n SET fresh = true FROM rule_was w JOIN rule_now m ON m.name = w.name AND m.cik = w.cik
   WHERE w.symbol = n.symbol AND n.name <> w.name AND NOT EXISTS (SELECT 1 FROM rule_was x WHERE x.symbol = m.symbol);
  UPDATE rule_was w SET freed = false FROM rule_now n WHERE n.symbol = w.symbol AND NOT n.fresh;
  UPDATE rule_was w SET name = w.former_name, former_name = NULL, name_changed_on = NULL FROM rule_now n
   WHERE n.symbol = w.symbol AND n.fresh AND n.cik <> w.cik AND n.name = w.name
     AND w.name_changed_on >= d - 30 AND w.former_name IS NOT NULL AND w.matched_by_name_on IS NULL;
  UPDATE rule_id s SET name = w.name, former_name = NULL, name_changed_on = NULL FROM rule_was w
   WHERE s.rule_id = w.rule_id AND w.freed AND s.name IS DISTINCT FROM w.name;

  INSERT INTO rule_pair
    SELECT c.symbol, c.rule_id, bool_and(c.by_name), NULL
      FROM (SELECT n.symbol, w.rule_id, n.cik IS NULL AND w.cik IS NOT NULL AS by_name
              FROM rule_now n JOIN rule_was w ON (w.cls = n.cls AND w.cik = n.cik)
                                              OR (w.name = n.name AND (w.cls = n.cls OR 'other' IN (w.cls, n.cls)))
             WHERE n.fresh AND w.freed AND w.symbol <> n.symbol
               AND NOT coalesce(w.cik <> n.cik, false)
               AND (w.name = n.name OR ((SELECT count(*) FROM rule_was x WHERE x.cik = w.cik AND x.cls = w.cls) = 1
                                          AND (SELECT count(*) FROM rule_now x WHERE x.cik = w.cik AND x.cls = w.cls) = 1))
            UNION ALL
            SELECT n.symbol, b.rule_id, n.cik IS NULL AND s.cik IS NOT NULL
              FROM rule_now n
              JOIN (SELECT DISTINCT y.symbol, y.rule_id FROM rule_symbol y WHERE y.to_no IS NOT NULL) b ON b.symbol = n.symbol
              JOIN (SELECT z.*, CASE WHEN z.security_class IN ('fund', 'bdc') THEN 'common' ELSE z.security_class END AS cls FROM rule_id z) s ON s.rule_id = b.rule_id
             WHERE n.fresh
               -- its id is free: 044 asks this of rule_was, which here holds the touched tickers only
               AND NOT EXISTS (SELECT 1 FROM rule_symbol z WHERE z.rule_id = b.rule_id AND z.to_no IS NULL
                                                             AND NOT EXISTS (SELECT 1 FROM rule_was w WHERE w.symbol = z.symbol AND w.freed))
               AND NOT coalesce(s.cik <> n.cik, false)
               AND (s.name = n.name
                    OR (s.cls = n.cls AND s.cik = n.cik AND (SELECT count(*) FROM rule_id x
                                                              WHERE x.cik = s.cik AND CASE WHEN x.security_class IN ('fund', 'bdc') THEN 'common' ELSE x.security_class END = s.cls) = 1
                                    AND (SELECT count(*) FROM rule_now x WHERE x.cik = s.cik AND x.cls = s.cls) = 1))) c
     GROUP BY c.symbol, c.rule_id;
  -- 044 does not have this: a security that follows its share by the same ending takes the very id that held the old ticker, and
  -- no other security takes that one.
  DELETE FROM rule_pair p USING rule_late a, rule_was w
   WHERE a.because = 'same_ending' AND a.from_no = d_no AND w.symbol = a.means_symbol AND w.freed AND (p.symbol = a.symbol OR p.rule_id = w.rule_id);
  INSERT INTO rule_pair
    SELECT a.symbol, w.rule_id, false, NULL FROM rule_late a JOIN rule_was w ON w.symbol = a.means_symbol
     WHERE a.because = 'same_ending' AND a.from_no = d_no AND w.freed;
  UPDATE rule_pair p SET alone = (SELECT count(*) FROM rule_pair o WHERE o.symbol = p.symbol) = 1
                             AND (SELECT count(*) FROM rule_pair o WHERE o.rule_id = p.rule_id) = 1;
  DELETE FROM rule_pair p WHERE NOT p.alone;

  UPDATE rule_symbol y SET to_no = d_no - 1 FROM rule_was w WHERE y.to_no IS NULL AND w.symbol = y.symbol AND w.freed;
  INSERT INTO rule_symbol (rule_id, symbol, from_no) SELECT p.rule_id, p.symbol, d_no FROM rule_pair p;
  UPDATE rule_id s SET matched_by_name_on = d FROM rule_pair p WHERE p.rule_id = s.rule_id AND p.by_name;

  UPDATE rule_id s
     SET name = coalesce(n.name, s.name), security_class = CASE WHEN n.told = 'other' THEN s.security_class ELSE n.told END, cik = coalesce(n.cik, s.cik),
         former_name = CASE WHEN s.name <> n.name AND NOT coalesce(s.name_changed_on >= d - 30, false) THEN s.name ELSE s.former_name END,
         name_changed_on = CASE WHEN s.name <> n.name THEN d ELSE s.name_changed_on END,
         cik_changed_on = CASE WHEN s.cik <> n.cik THEN d ELSE s.cik_changed_on END,
         matched_by_name_on = CASE WHEN n.cik IS NULL THEN s.matched_by_name_on END
    FROM rule_now n JOIN rule_symbol y ON y.symbol = n.symbol AND y.to_no IS NULL
   WHERE s.rule_id = y.rule_id
     AND ((s.name, s.cik) IS DISTINCT FROM (coalesce(n.name, s.name), coalesce(n.cik, s.cik))
          OR (n.told <> 'other' AND s.security_class <> n.told)
          OR (n.cik IS NOT NULL AND s.matched_by_name_on IS NOT NULL));

  WITH new AS (SELECT n.*, coalesce((SELECT max(i.rule_id) FROM rule_id i), 0) + row_number() OVER (ORDER BY n.symbol) AS rule_id
                 FROM rule_now n WHERE NOT EXISTS (SELECT 1 FROM rule_symbol y WHERE y.symbol = n.symbol AND y.to_no IS NULL)),
       made AS (INSERT INTO rule_id (rule_id, name, security_class, cik) SELECT x.rule_id, x.name, x.told, x.cik FROM new x)
  INSERT INTO rule_symbol (rule_id, symbol, from_no) SELECT x.rule_id, x.symbol, d_no FROM new x;
END;
$function$;
REVOKE ALL ON FUNCTION public.security_rule_day(integer) FROM PUBLIC;

-- A TimescaleDB job passes (job_id, config); by hand: SELECT public.point_security_ids(NULL, NULL).
-- config: stand (on how many lists a late number has to have stood, 5; only in the job's own config), allow (how many pointer rows one call may add,
-- 100: more would be a broken file, not that many renames), again (true: run though nothing is new).
-- jit off: it runs many small queries on temporary tables, and compiling one takes longer than running it.
CREATE OR REPLACE FUNCTION public.point_security_ids(job_id integer, config jsonb) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp SET jit = off SET client_min_messages = warning AS $function$
DECLARE
  began timestamptz := clock_timestamp();
  written timestamptz;
  lists int := coalesce((config ->> 'stand')::int, 5);
  allow int := coalesce((config ->> 'allow')::int, 100);
  r record;
  no int;
  t_no int; t_date date;
  settled int; settle_to int;
  read_to timestamptz;
  n_late int; n_record int; n_ending int; n_rows int; n_withdrawn int;
BEGIN
  IF config - ARRAY['stand', 'allow', 'again'] <> '{}' THEN
    RAISE EXCEPTION 'unknown option in %: stand, allow and again are known', config;
  END IF;
  IF job_id IS NULL AND config ? 'stand' THEN
    RAISE EXCEPTION 'stand is the job''s: a run by hand would settle lists by another rule than the runs after it';
  END IF;
  IF lists < 1 THEN
    RAISE EXCEPTION 'stand is %: a number stands on one list at least', lists;
  END IF;
  -- After the job whose ids it reads, never beside it: both take this lock.
  PERFORM pg_advisory_xact_lock(hashtextextended('assign_security_ids', 0));

  IF EXISTS (SELECT 1 FROM public.security_rule_lists) AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts) THEN
    RAISE EXCEPTION 'the lists were purged: read on from here, the rule would take back pointers made on what it can no longer see';
  END IF;

  -- The lists that job has read since, each as what it changed.
  FOR r IN SELECT d.snapshot_date, d.run_id FROM public.security_id_runs d
            WHERE NOT d.skipped AND d.snapshot_date > coalesce((SELECT max(l.snapshot_date) FROM public.security_rule_lists l), '-infinity'::date)
            ORDER BY d.snapshot_date
  LOOP
    INSERT INTO public.security_rule_lists (list_no, snapshot_date, run_id)
      SELECT coalesce(max(l.list_no), 0) + 1, r.snapshot_date, r.run_id FROM public.security_rule_lists l RETURNING list_no INTO no;
    CREATE TEMP TABLE IF NOT EXISTS rule_list (symbol text PRIMARY KEY, name text, security_class text, is_etf boolean, cik bigint) ON COMMIT DROP;
    TRUNCATE rule_list;
    INSERT INTO rule_list
      SELECT DISTINCT ON (l.symbol) l.symbol, nullif(btrim(l.name), ''), l.security_class, l.is_etf, s.cik
        FROM public.listing_snapshots l
        LEFT JOIN (SELECT replace(x.symbol, '-', '.') AS dotted, min(x.cik) AS cik FROM public.listing_snapshots x
                    WHERE x.run_id = r.run_id AND x.source = 'sec_company_tickers'
                    GROUP BY 1 HAVING count(DISTINCT x.cik) = 1) s ON s.dotted = l.symbol
       WHERE l.run_id = r.run_id AND l.source IN ('nasdaqlisted', 'otherlisted') AND NOT coalesce(l.is_test_issue, false)
       ORDER BY l.symbol, l.source;
    IF (SELECT count(*) FROM rule_list) <> (SELECT d.listed FROM public.security_id_runs d WHERE d.snapshot_date = r.snapshot_date) THEN
      RAISE EXCEPTION 'listing run % of % no longer holds the symbols assign_security_ids read', r.run_id, r.snapshot_date;
    END IF;
    IF (SELECT count(*) FROM public.listing_snapshots x WHERE x.run_id = r.run_id AND x.source = 'sec_company_tickers')
       IS DISTINCT FROM (SELECT coalesce((x.row_counts ->> 'sec_company_tickers')::int, 0) FROM public.listing_snapshot_complete_runs x WHERE x.run_id = r.run_id) THEN
      RAISE EXCEPTION 'listing run % of % no longer holds the SEC''s rows it completed with', r.run_id, r.snapshot_date;
    END IF;
    ANALYZE rule_list;
    UPDATE public.security_rule_facts f SET to_no = no - 1
     WHERE f.to_no IS NULL AND NOT EXISTS (SELECT 1 FROM rule_list l WHERE l.symbol = f.symbol
                                              AND (l.name, l.security_class, l.is_etf, l.cik) IS NOT DISTINCT FROM (f.name, f.security_class, f.is_etf, f.cik));
    INSERT INTO public.security_rule_facts (symbol, from_no, name, security_class, is_etf, cik)
      SELECT l.symbol, no, l.name, l.security_class, l.is_etf, l.cik FROM rule_list l
       WHERE NOT EXISTS (SELECT 1 FROM public.security_rule_facts f WHERE f.symbol = l.symbol AND f.to_no IS NULL);
  END LOOP;

  SELECT l.list_no, l.snapshot_date INTO t_no, t_date FROM public.security_rule_lists l ORDER BY l.list_no DESC LIMIT 1;
  IF t_no IS NULL THEN RETURN; END IF;
  SELECT max(n.recorded_at) INTO read_to FROM public.sec_company_names n;
  IF NOT coalesce((config ->> 'again')::boolean, false)
     AND EXISTS (SELECT 1 FROM (SELECT * FROM public.security_rule_runs x ORDER BY x.run_no DESC LIMIT 1) x
                  WHERE x.snapshot_date = t_date AND x.stand = lists AND x.names_read_at IS NOT DISTINCT FROM read_to) THEN
    RETURN;   -- nothing new since
  END IF;

  CREATE TEMP TABLE IF NOT EXISTS rule_run (symbol text, from_no int, to_no int, from_date date, was_listed boolean, name text, cls text, share boolean, cik bigint, stood int, PRIMARY KEY (symbol, from_no)) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_late (symbol text, from_no int, to_no int, cik bigint, because text, means_symbol text, names_read_at timestamptz, PRIMARY KEY (symbol, from_no)) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_touched (symbol text PRIMARY KEY) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_now (symbol text PRIMARY KEY, name text, cls text, told text, cik bigint, fresh boolean) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_was (symbol text PRIMARY KEY, rule_id bigint, name text, cls text, cik bigint, former_name text, name_changed_on date, matched_by_name_on date, cik_changed_on date, freed boolean) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_pair (symbol text, rule_id bigint, by_name boolean, alone boolean) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_id (rule_id bigint PRIMARY KEY, name text, former_name text, name_changed_on date, matched_by_name_on date, cik_changed_on date, security_class text, cik bigint) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_symbol (rule_id bigint, symbol text, from_no int, to_no int, PRIMARY KEY (symbol, from_no)) ON COMMIT DROP;
  CREATE TEMP TABLE IF NOT EXISTS rule_piece (security_id bigint, from_no int, rule_id bigint, symbol text, means_id bigint) ON COMMIT DROP;
  CREATE INDEX IF NOT EXISTS rule_id_cik ON rule_id (cik);
  CREATE UNIQUE INDEX IF NOT EXISTS rule_symbol_open ON rule_symbol (rule_id) WHERE to_no IS NULL;
  TRUNCATE rule_id, rule_symbol, rule_piece;
  INSERT INTO rule_id SELECT i.rule_id, i.name, i.former_name, i.name_changed_on, i.matched_by_name_on, i.cik_changed_on, i.security_class, i.cik FROM public.security_rule_ids i;
  INSERT INTO rule_symbol SELECT y.rule_id, y.symbol, y.from_no, y.to_no FROM public.security_rule_symbols y;
  ANALYZE rule_id; ANALYZE rule_symbol;

  -- Emptied together, the four tables of the rule's state are made again from the first list.
  SELECT coalesce(max(x.settled_no), 0) INTO settled FROM public.security_rule_runs x WHERE EXISTS (SELECT 1 FROM public.security_rule_ids);
  PERFORM public.security_rule_numbers(t_no, (SELECT l.snapshot_date FROM public.security_rule_lists l WHERE l.list_no = settled + 1), lists);
  ANALYZE rule_late;

  -- A list more than 30 days old is settled: every number that can count on it has come. Its result is kept.
  SELECT coalesce(max(l.list_no), 0) INTO settle_to FROM public.security_rule_lists l WHERE l.snapshot_date < t_date - 30;
  settle_to := greatest(settle_to, settled);
  FOR no IN settled + 1 .. settle_to LOOP
    PERFORM public.security_rule_day(no);
  END LOOP;
  IF settle_to > settled THEN
    INSERT INTO public.security_rule_ids AS i SELECT x.* FROM rule_id x
      ON CONFLICT (rule_id) DO UPDATE SET (name, former_name, name_changed_on, matched_by_name_on, cik_changed_on, security_class, cik)
        = (excluded.name, excluded.former_name, excluded.name_changed_on, excluded.matched_by_name_on, excluded.cik_changed_on, excluded.security_class, excluded.cik)
      WHERE (i.name, i.former_name, i.name_changed_on, i.matched_by_name_on, i.cik_changed_on, i.security_class, i.cik)
            IS DISTINCT FROM (excluded.name, excluded.former_name, excluded.name_changed_on, excluded.matched_by_name_on, excluded.cik_changed_on, excluded.security_class, excluded.cik);
    INSERT INTO public.security_rule_symbols AS y SELECT x.rule_id, x.symbol, x.from_no, x.to_no FROM rule_symbol x
      ON CONFLICT (symbol, from_no) DO UPDATE SET to_no = excluded.to_no WHERE y.to_no IS DISTINCT FROM excluded.to_no;
  END IF;
  FOR no IN settle_to + 1 .. t_no LOOP
    PERFORM public.security_rule_day(no);
  END LOOP;

  -- Each stretch of a published id beside the security the replay gives that ticker on those days. The security goes by
  -- the first id published for it, and an id belongs to the security it was first published for.
  INSERT INTO rule_piece (security_id, from_no, rule_id, symbol)
    SELECT p.security_id, greatest(p.from_no, y.from_no), y.rule_id, p.symbol
      FROM (SELECT s.security_id, s.symbol, a.list_no AS from_no, coalesce(b.list_no, t_no) AS to_no
              FROM public.security_symbols s JOIN public.security_rule_lists a ON a.snapshot_date = s.valid_from
              LEFT JOIN public.security_rule_lists b ON b.snapshot_date = s.valid_to WHERE s.source = 'listing') p
      JOIN rule_symbol y ON y.symbol = p.symbol AND y.from_no <= p.to_no AND coalesce(y.to_no, t_no) >= p.from_no;
  WITH home AS (SELECT DISTINCT ON (p.security_id) p.security_id, p.rule_id, p.from_no FROM rule_piece p ORDER BY p.security_id, p.from_no),
       goes_by AS (SELECT DISTINCT ON (h.rule_id) h.rule_id, h.security_id FROM home h ORDER BY h.rule_id, h.from_no, h.security_id)
  UPDATE rule_piece p SET means_id = g.security_id FROM goes_by g WHERE g.rule_id = p.rule_id;

  -- Where that differs from what the pointers in force say, a row. One time for all of them: no as-of read sees half of a swap.
  written := clock_timestamp();
  WITH want AS (   -- the days on which an id begins to mean something else than the day before
         SELECT w.* FROM (SELECT p.*, l.snapshot_date AS from_day, lag(p.means_id) OVER i AS before, row_number() OVER i AS n FROM rule_piece p
                            JOIN public.security_rule_lists l ON l.list_no = p.from_no WINDOW i AS (PARTITION BY p.security_id ORDER BY p.from_no)) w
          WHERE w.means_id IS DISTINCT FROM CASE WHEN w.n = 1 THEN w.security_id ELSE w.before END),
       have AS (SELECT DISTINCT ON (q.security_id, q.from_day) q.security_id, q.from_day, q.means_id FROM public.security_id_pointers q
                 ORDER BY q.security_id, q.from_day, q.pointer_id DESC),
       days AS (SELECT w.security_id, w.from_day FROM want w UNION SELECT h.security_id, h.from_day FROM have h),
       says AS (
         SELECT d.security_id, d.from_day, w.rule_id, CASE WHEN w.security_id IS NULL THEN d.security_id ELSE w.means_id END AS want_id
           FROM days d
           LEFT JOIN LATERAL (SELECT x.* FROM want x WHERE x.security_id = d.security_id AND x.from_day <= d.from_day ORDER BY x.from_day DESC LIMIT 1) w ON true),
       -- what a reader would find on that day once the rows before it are written: the row of that very day, or else what the day before it says
       both_say AS (
         SELECT y.*, h.security_id IS NOT NULL AS had_row,
                CASE WHEN h.security_id IS NOT NULL THEN h.means_id
                     WHEN lag(y.security_id) OVER i IS NOT NULL THEN lag(y.want_id) OVER i ELSE y.security_id END AS have_id
           FROM says y LEFT JOIN have h ON h.security_id = y.security_id AND h.from_day = y.from_day
         WINDOW i AS (PARTITION BY y.security_id ORDER BY y.from_day)),
       put AS (
  INSERT INTO public.security_id_pointers (security_id, from_day, means_id, because, symbol, means_symbol, cik, names_read_at, snapshot_date, recorded_at)
    SELECT b.security_id, b.from_day, b.want_id, CASE WHEN b.want_id = b.security_id THEN CASE WHEN b.had_row THEN 'withdrawn' ELSE 'itself_again' END ELSE coalesce(a.because, 'replay') END,
           y.symbol, old.symbol, a.cik, a.names_read_at, t_date, written
      FROM both_say b
      JOIN public.security_rule_lists l ON l.snapshot_date = b.from_day
      -- the ticker the id was published under that day (or last before it)
      JOIN LATERAL (SELECT s.symbol FROM public.security_symbols s WHERE s.security_id = b.security_id AND s.source = 'listing' AND s.valid_from <= b.from_day ORDER BY s.valid_from DESC LIMIT 1) y ON true
      LEFT JOIN rule_late a ON a.symbol = y.symbol AND l.list_no BETWEEN a.from_no AND a.to_no
      -- the ticker that the security it means had before that day
      LEFT JOIN LATERAL (SELECT s.symbol FROM rule_symbol s WHERE s.rule_id = b.rule_id AND s.from_no < l.list_no ORDER BY s.from_no DESC LIMIT 1) old ON b.want_id <> b.security_id
     WHERE b.want_id IS DISTINCT FROM b.have_id
     ORDER BY b.from_day, b.security_id
  RETURNING because)
  SELECT count(*), count(*) FILTER (WHERE x.because = 'withdrawn') INTO n_rows, n_withdrawn FROM put x;
  IF n_rows > allow THEN
    RAISE EXCEPTION '% pointer rows on the list of %: more than %, so none is written until someone has looked', n_rows, t_date, allow;
  END IF;
  SELECT count(*) FILTER (WHERE a.because = 'late_number'), count(*) FILTER (WHERE a.because = 'company_record'), count(*) FILTER (WHERE a.because = 'same_ending')
    INTO n_late, n_record, n_ending FROM rule_late a JOIN public.security_rule_facts f ON f.symbol = a.symbol AND f.from_no = a.from_no
   JOIN public.security_rule_lists l ON l.list_no = a.from_no WHERE f.cik IS DISTINCT FROM a.cik AND l.snapshot_date >= t_date - 30;
  INSERT INTO public.security_rule_runs (snapshot_date, settled_no, stand, names_read_at, late_numbers, by_record, by_ending, pointed, withdrawn, took)
    VALUES (t_date, settle_to, lists, read_to, n_late, n_record, n_ending, n_rows - n_withdrawn, n_withdrawn, clock_timestamp() - began);
END;
$function$;
REVOKE ALL ON FUNCTION public.point_security_ids(integer, jsonb) FROM PUBLIC;

-- Which security an id meant on a day, by what was recorded at as_of. NULL: another one than its own, without an id yet.
CREATE OR REPLACE FUNCTION public.security_id_meant(id bigint, day date, as_of timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
  SELECT CASE WHEN count(*) = 0 THEN $1 ELSE min(p.means_id) END
    FROM (SELECT x.means_id FROM (SELECT DISTINCT ON (q.from_day) q.from_day, q.means_id FROM public.security_id_pointers q
                                   WHERE q.security_id = $1 AND q.from_day <= $2 AND q.recorded_at <= $3 ORDER BY q.from_day DESC, q.pointer_id DESC) x
           ORDER BY x.from_day DESC LIMIT 1) p
$function$;

-- Every listing symbol and the days on which it named a security, the pointers followed: what was believed at as_of.
-- A day after valid_to, or before valid_from, is not covered; valid_to NULL is still open.
CREATE OR REPLACE FUNCTION public.security_listings_as_of(as_of timestamptz DEFAULT now())
RETURNS TABLE (security_id bigint, symbol text, valid_from date, valid_to date, published_id bigint)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
  WITH last_read AS (SELECT max(d.snapshot_date) AS day FROM public.security_id_runs d WHERE NOT d.skipped AND d.processed_at <= $1),
       had AS (SELECT s.security_id, s.symbol, s.valid_from, CASE WHEN s.valid_to < l.day THEN s.valid_to END AS valid_to
                 FROM public.security_symbols s JOIN last_read l ON s.valid_from <= l.day WHERE s.source = 'listing'),
       says AS (SELECT DISTINCT ON (q.security_id, q.from_day) q.security_id, q.from_day, q.means_id
                  FROM public.security_id_pointers q WHERE q.recorded_at <= $1 ORDER BY q.security_id, q.from_day, q.pointer_id DESC),
       cut AS (SELECT h.security_id, h.symbol, h.valid_from AS since, h.valid_from, h.valid_to FROM had h
                UNION
               SELECT h.security_id, h.symbol, p.from_day, h.valid_from, h.valid_to
                 FROM had h JOIN says p ON p.security_id = h.security_id AND p.from_day > h.valid_from AND (h.valid_to IS NULL OR p.from_day <= h.valid_to))
  SELECT CASE WHEN m.found THEN m.means_id ELSE c.security_id END, c.symbol, c.since,
         coalesce(lead(c.since) OVER (PARTITION BY c.security_id, c.symbol, c.valid_from ORDER BY c.since) - 1, c.valid_to), c.security_id
    FROM cut c
    LEFT JOIN LATERAL (SELECT true AS found, p.means_id FROM says p WHERE p.security_id = c.security_id AND p.from_day <= c.since ORDER BY p.from_day DESC LIMIT 1) m ON true
$function$;
REVOKE ALL ON FUNCTION public.security_id_meant(bigint, date, timestamptz), public.security_listings_as_of(timestamptz) FROM PUBLIC;

-- Every pointer for a person to read: both tickers, both names, both numbers and the SEC's page.
CREATE OR REPLACE VIEW public.security_id_joins AS
SELECT q.pointer_id, q.recorded_at, q.snapshot_date, q.from_day, q.because,
       NOT EXISTS (SELECT 1 FROM public.security_id_pointers z WHERE z.security_id = q.security_id AND z.from_day = q.from_day AND z.pointer_id > q.pointer_id) AS in_force,
       q.means_symbol AS old_symbol, q.symbol AS new_symbol, o.name AS old_name, n.name AS new_name,
       o.cik AS old_cik, coalesce(q.cik, n.cik) AS new_cik, n.security_class, q.means_id AS old_id, q.security_id AS new_id, q.names_read_at,
       'https://www.sec.gov/cgi-bin/browse-edgar?action=getcompany&CIK=' || lpad(coalesce(q.cik, n.cik, o.cik)::text, 10, '0') AS sec_page
  FROM public.security_id_pointers q
  JOIN public.security_rule_lists l ON l.snapshot_date = q.from_day
  LEFT JOIN LATERAL (SELECT f.name, f.security_class, (SELECT g.cik FROM public.security_rule_facts g JOIN public.security_rule_lists b ON b.list_no = g.from_no
                                                         WHERE g.symbol = q.symbol AND g.from_no >= f.from_no AND b.snapshot_date <= q.from_day + 30 AND g.cik IS NOT NULL ORDER BY g.from_no LIMIT 1) AS cik
                       FROM public.security_rule_facts f WHERE f.symbol = q.symbol AND f.from_no <= l.list_no ORDER BY f.from_no DESC LIMIT 1) n ON true
  LEFT JOIN LATERAL (SELECT f.name, f.cik FROM public.security_rule_facts f
                      WHERE f.symbol = q.means_symbol AND f.from_no < l.list_no ORDER BY f.from_no DESC LIMIT 1) o ON true;

-- The companies whose SEC record go-event-feed reads each day: those a new share without a number could be, for as long
-- as an answer can count. Their share left at most 30 days before the new one came.
CREATE OR REPLACE VIEW public.sec_companies_to_read AS
WITH last_list AS (SELECT l.list_no, l.snapshot_date FROM public.security_rule_lists l ORDER BY l.list_no DESC LIMIT 1),
     fact AS (SELECT f.*, a.snapshot_date AS from_date FROM public.security_rule_facts f JOIN public.security_rule_lists a ON a.list_no = f.from_no
               WHERE f.security_class IN ('common', 'adr', 'fund', 'bdc') AND NOT coalesce(f.is_etf, false)),
     came AS (SELECT f.symbol, f.from_no, f.from_date FROM fact f CROSS JOIN last_list t
               WHERE f.from_no > 1 AND f.from_date >= t.snapshot_date - 30 AND f.cik IS NULL
                 AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts g WHERE g.symbol = f.symbol AND g.to_no = f.from_no - 1)),
     gone AS (SELECT f.symbol, f.cik, f.to_no, b.snapshot_date AS last_date FROM fact f JOIN public.security_rule_lists b ON b.list_no = f.to_no
               WHERE f.cik IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.security_rule_facts g WHERE g.symbol = f.symbol AND g.from_no = f.to_no + 1))
SELECT g.cik, max(c.from_date + 30) AS read_until,
       (SELECT max(n.read_at) FROM public.sec_company_names n WHERE n.cik = g.cik) AS last_read_at
  FROM gone g JOIN came c ON g.to_no < c.from_no AND g.last_date >= c.from_date - 30
 GROUP BY g.cik;


-- For SecurityIdsNotRead: how long the oldest listing date of the last week that a job has not read has been waiting, by job;
-- for the second job also a company's record not read.
-- A date the first job passed over by hand has its row. A date whose list completes after a later one was read never gets one.
CREATE OR REPLACE VIEW public.security_id_jobs AS
SELECT 'assign_security_ids' AS database_job, coalesce(extract(epoch FROM now() - min(c.completed_at)), 0)::float AS waiting_seconds
  FROM public.listing_snapshot_complete_runs c
 WHERE c.snapshot_date > (now() AT TIME ZONE 'America/New_York')::date - 7
   AND NOT EXISTS (SELECT 1 FROM public.security_id_runs d WHERE d.snapshot_date = c.snapshot_date)
UNION ALL
SELECT 'point_security_ids', coalesce(extract(epoch FROM now() - least(
         (SELECT min(d.processed_at) FROM public.security_id_runs d
           WHERE NOT d.skipped AND d.snapshot_date > (now() AT TIME ZONE 'America/New_York')::date - 7
             AND NOT EXISTS (SELECT 1 FROM public.security_rule_lists l WHERE l.snapshot_date = d.snapshot_date)),
         -- or a company's record that no run has seen: it can end a join
         (SELECT min(n.recorded_at) FROM public.sec_company_names n
           WHERE n.recorded_at > (SELECT coalesce(max(x.names_read_at), '-infinity') FROM public.security_rule_runs x)))), 0)::float;

COMMENT ON TABLE public.sec_company_names IS
'Used for: telling whether a company was renamed, as known on a day, when its new ticker has no SEC number yet.
One row per time the SEC''s record of a company was read (go-event-feed, once a day while sec_companies_to_read asks). Rows are never changed.';
COMMENT ON COLUMN public.sec_company_names.cik IS 'the SEC''s number of the company';
COMMENT ON COLUMN public.sec_company_names.read_at IS 'when the record was received: what it says was not known to us before';
COMMENT ON COLUMN public.sec_company_names.name IS 'the company''s name in the record on that day';
COMMENT ON COLUMN public.sec_company_names.former_names IS 'its earlier names as the SEC gives them: [{name, from, to}], empty when it never had another; "to" is when the SEC changed it';
COMMENT ON COLUMN public.sec_company_names.recorded_at IS 'when the row was written';
COMMENT ON TABLE public.security_rule_lists IS
'Used for: numbering the daily listings point_security_ids() has read; other tables here count in these numbers.';
COMMENT ON COLUMN public.security_rule_lists.list_no IS 'the list''s number, 1 for the first of 2026-12-08, without gaps';
COMMENT ON COLUMN public.security_rule_lists.snapshot_date IS 'the listing date';
COMMENT ON COLUMN public.security_rule_lists.run_id IS 'the listing run read for it, the one assign_security_ids() read (security_id_runs)';
COMMENT ON TABLE public.security_rule_facts IS
'Used for: reading the last 30 days'' lists again quickly.
One row per symbol for as long as the lists said the same of it; a change ends the row and begins another.';
COMMENT ON COLUMN public.security_rule_facts.symbol IS 'the symbol as Nasdaq Trader writes it';
COMMENT ON COLUMN public.security_rule_facts.from_no IS 'the first list that said so (security_rule_lists)';
COMMENT ON COLUMN public.security_rule_facts.to_no IS 'the last list that did; NULL while the newest does';
COMMENT ON COLUMN public.security_rule_facts.name IS 'the security''s name in the list; NULL when it gave none, or after a purge of that source';
COMMENT ON COLUMN public.security_rule_facts.security_class IS 'as in listing_snapshots';
COMMENT ON COLUMN public.security_rule_facts.is_etf IS 'the exchange list''s fund flag';
COMMENT ON COLUMN public.security_rule_facts.cik IS 'the company number the SEC''s ticker file gave the symbol that day; NULL when it gave none or more than one';
COMMENT ON TABLE public.security_rule_ids IS
'Used for: the rule''s own state after the last list that can no longer change (31 days ago). Not an id to use: read security_id_pointers.';
COMMENT ON COLUMN public.security_rule_ids.rule_id IS 'the rule''s own number of the security, used nowhere else';
COMMENT ON COLUMN public.security_rule_ids.name IS 'as securities.name';
COMMENT ON COLUMN public.security_rule_ids.former_name IS 'as securities.former_name';
COMMENT ON COLUMN public.security_rule_ids.name_changed_on IS 'as securities.name_changed_on';
COMMENT ON COLUMN public.security_rule_ids.matched_by_name_on IS 'as securities.matched_by_name_on';
COMMENT ON COLUMN public.security_rule_ids.cik_changed_on IS 'as securities.cik_changed_on';
COMMENT ON COLUMN public.security_rule_ids.security_class IS 'as securities.security_class';
COMMENT ON COLUMN public.security_rule_ids.cik IS 'as securities.cik';
COMMENT ON TABLE public.security_rule_symbols IS
'Used for: the rule''s own state, as security_rule_ids: which ticker each of its securities held, by list number.';
COMMENT ON COLUMN public.security_rule_symbols.rule_id IS 'the security (security_rule_ids)';
COMMENT ON COLUMN public.security_rule_symbols.symbol IS 'the ticker';
COMMENT ON COLUMN public.security_rule_symbols.from_no IS 'the first list it held it on (security_rule_lists)';
COMMENT ON COLUMN public.security_rule_symbols.to_no IS 'the last; NULL while it does';
COMMENT ON TABLE public.security_rule_runs IS
'Used for: seeing that the rule ran on each list, and how many joins rest on each kind of proof.
One row per run that had something new to read: a list, or a company''s record.';
COMMENT ON COLUMN public.security_rule_runs.run_no IS 'the run';
COMMENT ON COLUMN public.security_rule_runs.snapshot_date IS 'the newest list it read';
COMMENT ON COLUMN public.security_rule_runs.settled_no IS 'the last list whose result is kept and not read again (security_rule_lists)';
COMMENT ON COLUMN public.security_rule_runs.stand IS 'on how many lists a late number had to have stood';
COMMENT ON COLUMN public.security_rule_runs.names_read_at IS 'when the newest company record it could use was stored; NULL when there was none';
COMMENT ON COLUMN public.security_rule_runs.late_numbers IS 'tickers of the last 30 days whose SEC number came after them and counts from their first day';
COMMENT ON COLUMN public.security_rule_runs.by_record IS 'tickers without a number that took one by the company''s record';
COMMENT ON COLUMN public.security_rule_runs.by_ending IS 'preferreds, warrants, units and rights that followed their company''s share by the same ending';
COMMENT ON COLUMN public.security_rule_runs.pointed IS 'pointer rows written, withdrawals left out';
COMMENT ON COLUMN public.security_rule_runs.withdrawn IS 'pointers withdrawn';
COMMENT ON COLUMN public.security_rule_runs.took IS 'how long the run took';
COMMENT ON COLUMN public.security_rule_runs.ran_at IS 'when it ran';
COMMENT ON TABLE public.security_id_pointers IS
'Used for: following a renamed stock: from this day on, this id means that security.
Of the rows of one security_id recorded by your moment, the last for each from_day counts, and of those the latest from_day on or before your day; take one step only. Read by security_id_meant() or security_listings_as_of(). Rows are never changed. In use only once the operator has switched the readers to it.';
COMMENT ON COLUMN public.security_id_pointers.pointer_id IS 'the order the rows were written in: of two for one id and day, the later counts';
COMMENT ON COLUMN public.security_id_pointers.security_id IS 'the published id (securities)';
COMMENT ON COLUMN public.security_id_pointers.from_day IS 'the listing date from which it holds, until the next from_day of the same id';
COMMENT ON COLUMN public.security_id_pointers.means_id IS 'the security it means; the id itself where a pointer was withdrawn or the id names its own security again; NULL: another security, which has no id yet';
COMMENT ON COLUMN public.security_id_pointers.because IS 'late_number (the SEC gave the new ticker the old one''s company number), company_record (its record has the new name after the old), same_ending (it follows its company''s share), replay (the rule on the lists read again, none of those), withdrawn (a later fact spoke against the pointer), itself_again (from this day the id names its own security)';
COMMENT ON COLUMN public.security_id_pointers.symbol IS 'the ticker the id was published under on from_day';
COMMENT ON COLUMN public.security_id_pointers.means_symbol IS 'the ticker the security it means had before that day';
COMMENT ON COLUMN public.security_id_pointers.cik IS 'the company number the join rests on';
COMMENT ON COLUMN public.security_id_pointers.names_read_at IS 'for company_record: when the record that proves it was read';
COMMENT ON COLUMN public.security_id_pointers.snapshot_date IS 'the newest list known when the row was written';
COMMENT ON COLUMN public.security_id_pointers.recorded_at IS 'when the row was written: before it, nobody could know';
COMMENT ON VIEW public.security_id_joins IS
'Used for: checking the joined stocks by eye: every pointer with both tickers, names and company numbers, and the SEC''s page of the company.';
COMMENT ON VIEW public.sec_companies_to_read IS
'Used for: go-event-feed''s daily reading of company names: the companies a new share without an SEC number could be, for 30 days after it came.';
COMMENT ON VIEW public.security_id_jobs IS
'Used for: the alert SecurityIdsNotRead: how long the oldest listing date of the last week that each of the two id jobs has not read has waited, for point_security_ids also the oldest company record not read; 0 when none does.';
COMMENT ON FUNCTION public.security_id_meant(bigint, date, timestamptz) IS 'which security an id meant on a day, by what was recorded at as_of; NULL: another than its own, without an id yet';
COMMENT ON FUNCTION public.security_listings_as_of(timestamptz) IS 'every listing symbol and the days it named a security, the pointers followed, as believed at as_of';

DO $$
DECLARE
  bad text;
  n_jobs int;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace AND r.rolname <> current_user
     AND c.relname IN ('sec_company_names', 'security_rule_lists', 'security_rule_facts', 'security_rule_ids', 'security_rule_symbols',
                       'security_rule_runs', 'security_id_pointers', 'security_id_joins', 'sec_companies_to_read', 'security_id_jobs');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '064: refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner WHERE p.pronamespace = 'public'::regnamespace AND r.rolname <> current_user
               AND p.proname IN ('sec_name_until', 'sec_former_names_ok', 'sec_company_words', 'listed_company_words', 'security_rows_are_kept', 'security_rule_numbers',
                                 'security_rule_day', 'point_security_ids', 'security_id_meant', 'security_listings_as_of')) THEN
    RAISE EXCEPTION '064: refusing to adopt functions not owned by %', current_user;   -- one made since the check at the top
  END IF;
  -- The job, once: verified and never altered when it is there (as 031). It starts five minutes after the job whose ids it reads.
  SELECT count(*) INTO n_jobs FROM timescaledb_information.jobs j WHERE j.proc_name = 'point_security_ids';
  IF n_jobs = 0 THEN
    PERFORM public.add_job('public.point_security_ids'::regproc, INTERVAL '1 hour', NULL::jsonb,
                           (SELECT greatest(j.next_start, now()) + INTERVAL '5 minutes' FROM timescaledb_information.jobs j WHERE j.proc_name = 'assign_security_ids'),
                           true, NULL::regproc, true, NULL::text);
  ELSIF n_jobs > 1 OR NOT EXISTS (SELECT 1 FROM timescaledb_information.jobs j
                                   WHERE j.proc_name = 'point_security_ids' AND j.proc_schema = 'public'
                                     AND j.owner::text = current_user AND j.config IS NULL
                                     AND j.scheduled AND j.schedule_interval = INTERVAL '1 hour') THEN
    RAISE EXCEPTION '064: point_security_ids has another job than this file''s (one, every hour, scheduled, owned by %)', current_user;
  END IF;
END $$;

-- 020's default privileges gave the store writes on every new table. It writes the company records and nothing else here.
REVOKE INSERT, UPDATE, DELETE ON public.security_rule_lists, public.security_rule_facts, public.security_rule_ids, public.security_rule_symbols,
  public.security_rule_runs, public.security_id_pointers, public.security_id_joins, public.sec_companies_to_read,
  public.security_id_jobs FROM marketstore;
REVOKE UPDATE, DELETE ON public.sec_company_names FROM marketstore;
GRANT SELECT, INSERT ON public.sec_company_names TO marketstore;
GRANT EXECUTE ON FUNCTION public.sec_name_until(jsonb), public.sec_former_names_ok(jsonb) TO marketstore;   -- the table's check runs as the writer
GRANT SELECT ON public.sec_companies_to_read TO pricereader;   -- go-event-feed's login
GRANT SELECT ON public.security_id_jobs TO pg_monitor;          -- CloudNativePG's exporter
GRANT SELECT ON public.security_id_pointers TO rig_reader;
GRANT EXECUTE ON FUNCTION public.security_id_meant(bigint, date, timestamptz), public.security_listings_as_of(timestamptz) TO rig_reader;
