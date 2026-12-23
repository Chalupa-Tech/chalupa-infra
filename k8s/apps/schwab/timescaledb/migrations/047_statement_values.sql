-- Values companies reported in their SEC filings (market-data phase 42a), written by go-market-store's
-- market-store-edgar from stream EDGAR, which go-event-feed fills from the SEC's companyfacts and
-- submissions files: the nightly bulk files for the history since 2009, a filer's own two files when it files.
-- Contract: chalupa-brain workstreams/market-data/briefs/2026-12-history-backfills.md, sections 2.1, 4 and 5.
--
--   statement_fetches        one read of the SEC's files, with their sizes and digests
--   statement_submissions    one filing: form, dates and when the SEC accepted it
--   statement_concepts       a number for each taxonomy's concept, with the SEC's words for it
--   statement_values         one filing's report of one value, every version kept
--   statement_filing_counts  what a fetch brought of one filing; written with its values, so a message
--                            delivered twice adds nothing
--   statement_fetch_counts   a filer whose filings add up to what the source file lists; no row, not whole
--
-- Readers use statement_facts (names, text accession numbers and known_at) or statement_facts_as_of, never
-- statement_values: when a value was public is decided in the view and nowhere else.
--
-- Rows are keyed by the SEC's company number (CIK), which is the filer. A filer can have several listed
-- securities; securities.cik joins them.
-- accession is the accession number without its dashes (0000320193-25-000008 is 32019325000008), and
-- concept_id and fetch_no stand for names: the names would be most of the table.
--
-- IF NOT EXISTS and OR REPLACE, so the file can run again (the migration suite replays migrations after
-- clearing the ledger). Deploy go-market-store's phase-42a release after this file.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.statement_fetches (
  fetch_no    integer     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  fetch_id    uuid        NOT NULL UNIQUE,
  source      text        NOT NULL CHECK (source IN ('bulk', 'filer')),
  files       jsonb       NOT NULL,
  received_at timestamptz NOT NULL
);

CREATE TABLE IF NOT EXISTS public.statement_submissions (
  cik            bigint      NOT NULL,
  accession      bigint      NOT NULL,
  form           text        NOT NULL,
  filing_date    date        NOT NULL,
  report_date    date,
  accepted_at    timestamptz NOT NULL,
  raw            jsonb       NOT NULL,
  first_fetch_no integer     NOT NULL,
  PRIMARY KEY (cik, accession)
);

CREATE TABLE IF NOT EXISTS public.statement_concepts (
  concept_id  integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  taxonomy    text NOT NULL,
  concept     text NOT NULL,
  label       text,
  description text,
  UNIQUE (taxonomy, concept)
);

CREATE TABLE IF NOT EXISTS public.statement_values (
  cik          bigint   NOT NULL,
  accession    bigint   NOT NULL,
  concept_id   integer  NOT NULL,
  unit         text     NOT NULL,
  period_start date     NOT NULL,
  period_end   date     NOT NULL,
  seq          smallint NOT NULL,
  fetch_no     integer  NOT NULL,
  value        numeric,
  fy           smallint,
  fp           text,
  form         text,
  filed        date     NOT NULL,
  frame        text,
  revised      boolean  NOT NULL,
  removed      boolean  NOT NULL,
  PRIMARY KEY (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no),
  CHECK (NOT removed OR (revised AND value IS NULL))
);

CREATE TABLE IF NOT EXISTS public.statement_filing_counts (
  fetch_no  integer NOT NULL,
  cik       bigint  NOT NULL,
  accession bigint  NOT NULL,
  facts     integer NOT NULL,
  stored    integer NOT NULL,
  unchanged integer NOT NULL,
  removed   integer NOT NULL,
  PRIMARY KEY (cik, accession, fetch_no),
  CHECK (stored >= 0 AND unchanged >= 0 AND removed >= 0 AND stored + unchanged = facts)
);

CREATE TABLE IF NOT EXISTS public.statement_fetch_counts (
  fetch_no   integer     NOT NULL,
  cik        bigint      NOT NULL,
  whole      boolean     NOT NULL,
  filings    integer     NOT NULL,
  declared   integer     NOT NULL,
  stored     integer     NOT NULL,
  unchanged  integer     NOT NULL,
  removed    integer     NOT NULL,
  counted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (fetch_no, cik),
  CHECK (stored + unchanged = declared)
);

DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname LIKE 'statement\_%'
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE 'statement\_%') o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
END $$;

-- statement_values is compressed by filer: 13.5 bytes a row against 181 in a plain table, measured on 290
-- filers' 3.5 million rows of 2026-12-23, so about 1 GB for the 69.6 million rows of the filers with a
-- security id, not 12.6. value stays the exact decimal: floating point would save 5%. A new filing is still
-- added in some 40 ms. The policy runs every hour so that the bulk load is compressed as it goes.
-- The two TimescaleDB functions take "any" arguments, so they are bound once with public out of the search
-- path, checked, run and dropped, as in 007 and 009.
CREATE FUNCTION migrations.make_hypertable_047(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.create_hypertable(target, 'period_end'::name, chunk_time_interval => '1 year'::interval,
    create_default_indexes => false, if_not_exists => true);
END;

CREATE FUNCTION migrations.add_policy_047(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '7 days'::interval, if_not_exists => true, schedule_interval => '1 hour'::interval);
END;

DO $$
DECLARE
  wrapper text;
BEGIN
  FOREACH wrapper IN ARRAY ARRAY['migrations.make_hypertable_047(regclass)', 'migrations.add_policy_047(regclass)'] LOOP
    IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
          FROM pg_depend d
          LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
          LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
         WHERE d.classid = 'pg_proc'::regclass AND d.objid = wrapper::regprocedure
           AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
      RAISE EXCEPTION '% did not resolve to the timescaledb function: refusing to run it', wrapper;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM timescaledb_information.hypertables
                  WHERE hypertable_schema = 'public' AND hypertable_name = 'statement_values') THEN
    PERFORM migrations.make_hypertable_047('public.statement_values'::regclass);
  END IF;
  -- A re-run must not try to change settings under compressed chunks.
  IF NOT (SELECT compression_enabled FROM timescaledb_information.hypertables
           WHERE hypertable_schema = 'public' AND hypertable_name = 'statement_values') THEN
    ALTER TABLE public.statement_values SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = 'cik',
      timescaledb.compress_orderby = 'concept_id, unit, period_end, period_start, accession, seq, fetch_no'
    );
  END IF;
  PERFORM migrations.add_policy_047('public.statement_values'::regclass);
END $$;

-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.make_hypertable_047(regclass);
-- squawk-ignore ban-drop-function
DROP FUNCTION migrations.add_policy_047(regclass);

-- Every version of every fact, with names, and known_at: when a reader could have had it.
--   A filing accepted by 5:30 PM New York is public when the SEC accepts it. One accepted later is published
--   the next business day, which is its filing date; it counts from that day's open, 9:30 AM New York.
--   A version first seen in a later fetch than the filing's first (revised) was not public as of the filing,
--   so it counts from that fetch.
--   What a first fetch holds counts from the filing: a change the SEC made under the same accession number
--   before our first fetch cannot be seen. The SEC's quarterly data sets, made in the filing's own quarter,
--   bound it: 207,897 values were in both and none differed (the contract's section 3), and go-event-feed's
--   statements-check compares them again each quarter.
--   The SEC's acceptance time is UTC, but some recent rows hold New York time marked as UTC, four or five
--   hours too early (iangow.github.io/sec_submissions/audit: 54 of 4,153 rows of 2026, all at most 90 days old
--   when read, none of 10,264 older ones). So a filing first read within 120 days of its acceptance counts from
--   the later of the two readings, or from when it had been read if that came first.
--   One whose filing date is a later day than the time given counts from that day's open, as above.
--   known_at is NULL when the filer's submissions files do not list the filing: such a row has no date and
--   must not be used.
CREATE OR REPLACE VIEW public.statement_facts AS
  SELECT v.cik, k.taxonomy, k.concept, v.unit, nullif(v.period_start, '-infinity') AS period_start, v.period_end,
    substr(lpad(v.accession::text, 18, '0'), 1, 10) || '-' || substr(lpad(v.accession::text, 18, '0'), 11, 2)
      || '-' || substr(lpad(v.accession::text, 18, '0'), 13, 6) AS accession,
    v.seq, v.value, v.fy, v.fp, v.form, v.filed, v.frame, s.accepted_at,
    CASE WHEN v.revised AND q.public_at IS NOT NULL THEN greatest(q.public_at, f.received_at) ELSE q.public_at END AS known_at,
    v.revised, v.removed, v.fetch_no, f.received_at
  FROM public.statement_values v
  JOIN public.statement_concepts k ON k.concept_id = v.concept_id
  JOIN public.statement_fetches f ON f.fetch_no = v.fetch_no
  LEFT JOIN public.statement_submissions s ON s.cik = v.cik AND s.accession = v.accession
  LEFT JOIN public.statement_fetches r ON r.fetch_no = s.first_fetch_no
  LEFT JOIN LATERAL (SELECT s.accepted_at AT TIME ZONE 'America/New_York' AS ny) t ON true
  LEFT JOIN LATERAL (SELECT CASE
      WHEN t.ny::time <= '17:30' THEN s.accepted_at
      WHEN s.filing_date > t.ny::date THEN (s.filing_date + time '09:30') AT TIME ZONE 'America/New_York'
      -- A filing date that is not after the acceptance: a week later, longer than any run of days the SEC was closed.
      ELSE (t.ny::date + 7 + time '09:30') AT TIME ZONE 'America/New_York'
    END AS public_at) p ON true
  LEFT JOIN LATERAL (SELECT CASE WHEN s.accepted_at > r.received_at - interval '120 days'
      THEN greatest(p.public_at, CASE WHEN s.filing_date > (s.accepted_at AT TIME ZONE 'UTC')::date
        THEN (s.filing_date + time '09:30') AT TIME ZONE 'America/New_York'
        ELSE least((s.accepted_at AT TIME ZONE 'UTC') AT TIME ZONE 'America/New_York', r.received_at) END)
      ELSE p.public_at END AS public_at) q ON true;

-- What a filer had reported by p_as_of: for each concept, unit and period the value of the newest filing
-- known by then, a restated value replacing the earlier one and a fact the SEC withdrew left out.
CREATE OR REPLACE FUNCTION public.statement_facts_as_of(p_cik bigint, p_as_of timestamptz)
RETURNS TABLE (taxonomy text, concept text, unit text, period_start date, period_end date, value numeric,
  accession text, form text, fy smallint, fp text, filed date, accepted_at timestamptz, known_at timestamptz)
LANGUAGE sql STABLE
BEGIN ATOMIC
  SELECT DISTINCT ON (x.taxonomy, x.concept, x.unit, x.period_start, x.period_end)
    x.taxonomy, x.concept, x.unit, x.period_start, x.period_end, x.value,
    x.accession, x.form, x.fy, x.fp, x.filed, x.accepted_at, x.known_at
  FROM (
    SELECT DISTINCT ON (v.taxonomy, v.concept, v.unit, v.period_start, v.period_end, v.accession, v.seq) v.*
    FROM public.statement_facts v
    WHERE v.cik = p_cik AND v.known_at <= p_as_of
    ORDER BY v.taxonomy, v.concept, v.unit, v.period_start, v.period_end, v.accession, v.seq, v.received_at DESC, v.fetch_no DESC
  ) x
  WHERE NOT x.removed
  ORDER BY x.taxonomy, x.concept, x.unit, x.period_start, x.period_end, x.accepted_at DESC, x.accession DESC, x.seq;
END;

-- A concept is given its words once: no writer can replace or clear them.
CREATE OR REPLACE FUNCTION public.statement_concepts_words_once() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  RAISE EXCEPTION 'statement_concepts: % already has its words', OLD.concept USING ERRCODE = 'restrict_violation';
END $$;
CREATE OR REPLACE TRIGGER statement_concepts_words_once BEFORE UPDATE ON public.statement_concepts
  FOR EACH ROW WHEN (OLD.label IS NOT NULL OR OLD.description IS NOT NULL) EXECUTE FUNCTION public.statement_concepts_words_once();

-- 020's default privileges give the store every write and grafana SELECT; the store only appends, and
-- gives a concept its words once.
REVOKE UPDATE, DELETE ON public.statement_fetches, public.statement_submissions, public.statement_concepts,
  public.statement_values, public.statement_filing_counts, public.statement_fetch_counts FROM marketstore;
REVOKE INSERT, UPDATE, DELETE ON public.statement_facts FROM marketstore;
GRANT UPDATE (label, description) ON public.statement_concepts TO marketstore;

-- The rig reads values through the view only, and which filers are whole; go-event-feed's loader (as
-- pricereader) reads which companies have a security id and which filers are whole, and its quarterly check
-- (statements-check) the values as they were filed.
GRANT SELECT ON public.statement_facts, public.statement_fetch_counts TO rig_reader;
GRANT SELECT ON public.statement_fetches, public.statement_fetch_counts, public.statement_values, public.statement_concepts TO pricereader;
GRANT SELECT (cik) ON public.securities TO pricereader;

COMMENT ON TABLE public.statement_fetches IS 'One read of the SEC''s companyfacts and submissions files. The same files read again are the same fetch.';
COMMENT ON COLUMN public.statement_fetches.fetch_no IS 'stands for the fetch in the other statement tables; received_at, not this number, says which fetch is newer';
COMMENT ON COLUMN public.statement_fetches.fetch_id IS 'made by go-event-feed from the files'' digests';
COMMENT ON COLUMN public.statement_fetches.source IS 'bulk: the nightly files of every filer; filer: one filer''s own files, read when it filed';
COMMENT ON COLUMN public.statement_fetches.files IS 'each file''s address, bytes, sha256 and Last-Modified';
COMMENT ON COLUMN public.statement_fetches.received_at IS 'when the companyfacts file had arrived; it orders the versions of a value';
COMMENT ON TABLE public.statement_submissions IS 'One filing that has statement values, from its filer''s submissions file; first reading kept.';
COMMENT ON COLUMN public.statement_submissions.cik IS 'the filer''s SEC company number; a filing of several filers has a row for each';
COMMENT ON COLUMN public.statement_submissions.accession IS 'the accession number without its dashes';
COMMENT ON COLUMN public.statement_submissions.form IS 'form type (10-K, 10-Q, 10-K/A, 8-K)';
COMMENT ON COLUMN public.statement_submissions.filing_date IS 'the SEC''s filing date: the next business day for a filing accepted after 5:30 PM New York';
COMMENT ON COLUMN public.statement_submissions.report_date IS 'end of the period reported; NULL when the SEC gives none';
COMMENT ON COLUMN public.statement_submissions.accepted_at IS 'acceptanceDateTime as the SEC gives it, in UTC; a few recent rows are New York time marked as UTC, which known_at in statement_facts allows for';
COMMENT ON COLUMN public.statement_submissions.raw IS 'the filing''s whole row of the submissions file';
COMMENT ON COLUMN public.statement_submissions.first_fetch_no IS 'the fetch this row came from';
COMMENT ON TABLE public.statement_concepts IS 'A number for each concept of the standard taxonomies companyfacts holds, with the SEC''s words for it.';
COMMENT ON COLUMN public.statement_concepts.concept_id IS 'stands for the concept in statement_values';
COMMENT ON COLUMN public.statement_concepts.taxonomy IS 'us-gaap, ifrs-full, dei and the SEC''s small ones (srt, ecd, ffd, cef, invest and others)';
COMMENT ON COLUMN public.statement_concepts.concept IS 'the concept''s name (Assets)';
COMMENT ON COLUMN public.statement_concepts.label IS 'the SEC''s label; NULL when it gives none';
COMMENT ON COLUMN public.statement_concepts.description IS 'the SEC''s description; NULL when it gives none';
COMMENT ON TABLE public.statement_values IS
'Used for: company fundamentals as they were first reported. Read it through statement_facts or statement_facts_as_of.
One row per version of one filing''s report of one value, from the SEC''s companyfacts; append-only. A value restated in a later filing is that filing''s own row. Standard taxonomies only, no segment values.';
COMMENT ON COLUMN public.statement_values.cik IS 'the filer''s SEC company number';
COMMENT ON COLUMN public.statement_values.accession IS 'the reporting filing: its accession number without the dashes';
COMMENT ON COLUMN public.statement_values.concept_id IS 'the concept (statement_concepts)';
COMMENT ON COLUMN public.statement_values.unit IS 'unit as filed (USD, shares, USD/shares)';
COMMENT ON COLUMN public.statement_values.period_start IS 'first day of the period; -infinity for a value at a point in time';
COMMENT ON COLUMN public.statement_values.period_end IS 'last day of the period, or the day of a value at a point in time';
COMMENT ON COLUMN public.statement_values.seq IS '0, or the entry''s place among those the file lists under the same filing, concept, unit and period';
COMMENT ON COLUMN public.statement_values.fetch_no IS 'the fetch that first held this version';
COMMENT ON COLUMN public.statement_values.value IS 'the value exactly as the file spells it; NULL when it holds null, or removed';
COMMENT ON COLUMN public.statement_values.fy IS 'fiscal year of the filing, not of the value';
COMMENT ON COLUMN public.statement_values.fp IS 'fiscal period of the filing (FY, Q1, Q2, Q3), not of the value';
COMMENT ON COLUMN public.statement_values.form IS 'form type of the filing as companyfacts gives it';
COMMENT ON COLUMN public.statement_values.filed IS 'filing date as companyfacts gives it';
COMMENT ON COLUMN public.statement_values.frame IS 'the SEC''s calendar frame (CY2024Q3I) as of the fetch; it moves to the newest filing of a period, so it is no version of its own';
COMMENT ON COLUMN public.statement_values.revised IS 'first seen in a later fetch than the filing''s first: known from that fetch, not from the filing';
COMMENT ON COLUMN public.statement_values.removed IS 'the SEC no longer lists this fact';
COMMENT ON TABLE public.statement_filing_counts IS 'What one fetch brought of one filing; written in the transaction that stores its values.';
COMMENT ON COLUMN public.statement_filing_counts.fetch_no IS 'the fetch';
COMMENT ON COLUMN public.statement_filing_counts.cik IS 'the filer';
COMMENT ON COLUMN public.statement_filing_counts.accession IS 'the filing, without dashes';
COMMENT ON COLUMN public.statement_filing_counts.facts IS 'facts the fetch listed for the filing; 0 when it no longer listed the filing';
COMMENT ON COLUMN public.statement_filing_counts.stored IS 'facts stored as new versions';
COMMENT ON COLUMN public.statement_filing_counts.unchanged IS 'facts already stored as they are';
COMMENT ON COLUMN public.statement_filing_counts.removed IS 'facts stored earlier and no longer listed';
COMMENT ON TABLE public.statement_fetch_counts IS 'Used for: which filers a fetch has whole. A row says that every fact its source file lists was stored or already there. A filer without a row is not whole.';
COMMENT ON COLUMN public.statement_fetch_counts.fetch_no IS 'the fetch';
COMMENT ON COLUMN public.statement_fetch_counts.cik IS 'the filer';
COMMENT ON COLUMN public.statement_fetch_counts.whole IS 'the fetch read everything the SEC lists for the filer; false when it read some filings';
COMMENT ON COLUMN public.statement_fetch_counts.filings IS 'filings declared';
COMMENT ON COLUMN public.statement_fetch_counts.declared IS 'facts counted in the source file, by a counter separate from the code that sends them';
COMMENT ON COLUMN public.statement_fetch_counts.stored IS 'facts stored as new versions';
COMMENT ON COLUMN public.statement_fetch_counts.unchanged IS 'facts already stored as they are';
COMMENT ON COLUMN public.statement_fetch_counts.removed IS 'facts stored earlier and no longer listed';
COMMENT ON COLUMN public.statement_fetch_counts.counted_at IS 'when the counts were found to add up';
COMMENT ON FUNCTION public.statement_concepts_words_once() IS 'refuses a change to a concept that already has its words';
COMMENT ON VIEW public.statement_facts IS 'Used for: company fundamentals by when they were public. statement_values with names and known_at, when each version could first be read; NULL known_at: never use the row. For one filer at one time use statement_facts_as_of.';
COMMENT ON COLUMN public.statement_facts.cik IS 'the filer''s SEC company number';
COMMENT ON COLUMN public.statement_facts.taxonomy IS 'us-gaap, ifrs-full, dei and the SEC''s small ones (srt, ecd, ffd, cef, invest and others)';
COMMENT ON COLUMN public.statement_facts.concept IS 'the concept''s name (Assets)';
COMMENT ON COLUMN public.statement_facts.unit IS 'unit as filed (USD, shares, USD/shares)';
COMMENT ON COLUMN public.statement_facts.period_start IS 'first day of the period; NULL for a value at a point in time';
COMMENT ON COLUMN public.statement_facts.period_end IS 'last day of the period, or the day of a value at a point in time';
COMMENT ON COLUMN public.statement_facts.accession IS 'the reporting filing''s accession number (0000320193-25-000008)';
COMMENT ON COLUMN public.statement_facts.seq IS '0, or the entry''s place among those the file lists under the same filing, concept, unit and period';
COMMENT ON COLUMN public.statement_facts.value IS 'the value exactly as the file spells it; NULL when it holds null, or removed';
COMMENT ON COLUMN public.statement_facts.fy IS 'fiscal year of the filing, not of the value';
COMMENT ON COLUMN public.statement_facts.fp IS 'fiscal period of the filing (FY, Q1, Q2, Q3), not of the value';
COMMENT ON COLUMN public.statement_facts.form IS 'form type of the filing as companyfacts gives it';
COMMENT ON COLUMN public.statement_facts.filed IS 'filing date as companyfacts gives it';
COMMENT ON COLUMN public.statement_facts.frame IS 'the SEC''s calendar frame (CY2024Q3I) as of the fetch; it moves to the newest filing of a period, so it is no version of its own';
COMMENT ON COLUMN public.statement_facts.accepted_at IS 'when the SEC accepted the reporting filing; NULL when its submissions files do not list it';
COMMENT ON COLUMN public.statement_facts.known_at IS 'when a reader could first have had this version; NULL: never use the row';
COMMENT ON COLUMN public.statement_facts.revised IS 'first seen in a later fetch than the filing''s first: known from that fetch, not from the filing';
COMMENT ON COLUMN public.statement_facts.removed IS 'the SEC no longer lists this fact';
COMMENT ON COLUMN public.statement_facts.fetch_no IS 'the fetch that first held this version';
COMMENT ON COLUMN public.statement_facts.received_at IS 'when that fetch''s file had arrived; the newest is the current version';
COMMENT ON FUNCTION public.statement_facts_as_of(bigint, timestamptz) IS 'What a filer had reported by a time: one value per concept, unit and period, from the newest filing known by then.';
