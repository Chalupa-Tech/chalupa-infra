-- How much each company's annual report was reworded since the year before (news-signals phase 2x): one number a
-- report, from every original 10-K and 10-K405 the SEC lists for 1996 to 2019. Public filings only, and no text.
-- Contract and formula: chalupa-brain workstreams/news-signals/briefs/2026-12-news-over-months.md, "The input".
-- Loaded once by py-ranking-rig scripts/filing_text, from the suspended CronJob filing-text, as the login that
-- stores the other filing data. About 210,000 rows.
-- IF NOT EXISTS, so the file can run again (the migration suite replays migrations after clearing the ledger).
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.annual_report_wording (
  cik             bigint           NOT NULL,
  accession       text             NOT NULL CHECK (accession ~ '^[0-9]{10}-[0-9]{2}-[0-9]{6}$'),
  company_name    text             NOT NULL,
  form            text             NOT NULL CHECK (form IN ('10-K', '10-K405')),
  fiscal_year_end date,
  filed_on        date             NOT NULL CHECK (filed_on < '2020-01-01'),
  accepted_at     timestamptz,
  words           integer          NOT NULL CHECK (words >= 0),
  exhibit_13      boolean          NOT NULL,
  year_before     text,
  changed         double precision CHECK (changed BETWEEN 0 AND 1),
  blank           text             CHECK (blank IN ('unread', 'after_an_unread_one', 'no_period', 'not_first_of_year',
                                                    'no_main_document', 'no_year_before', 'year_before_filed_later', 'too_short', 'exhibit_13_in_one')),
  code_version    text             NOT NULL,
  recorded_at     timestamptz      NOT NULL DEFAULT now(),
  PRIMARY KEY (cik, accession),
  CHECK ((changed IS NULL) = (blank IS NOT NULL)),
  CHECK (changed IS NULL OR year_before IS NOT NULL)
);

DO $$
DECLARE
  bad text;
BEGIN
  IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.annual_report_wording'::regclass) <> current_user THEN
    RAISE EXCEPTION 'refusing to adopt public.annual_report_wording: not owned by %', current_user;
  END IF;
  -- One of that name made elsewhere is taken only with this file's key and checks, as PostgreSQL writes them.
  SELECT string_agg(k.def, '; ') INTO bad
    FROM (VALUES ('CHECK ((accession ~ ''^[0-9]{10}-[0-9]{2}-[0-9]{6}$''::text))'),
                    ('CHECK ((blank = ANY (ARRAY[''unread''::text, ''after_an_unread_one''::text, ''no_period''::text, ''not_first_of_year''::text, ''no_main_document''::text, ''no_year_before''::text, ''year_before_filed_later''::text, ''too_short''::text, ''exhibit_13_in_one''::text])))'),
                    ('CHECK (((changed >= (0)::double precision) AND (changed <= (1)::double precision)))'),
                    ('CHECK (((changed IS NULL) = (blank IS NOT NULL)))'),
                    ('CHECK (((changed IS NULL) OR (year_before IS NOT NULL)))'),
                    ('CHECK ((filed_on < ''2020-01-01''::date))'),
                    ('CHECK ((form = ANY (ARRAY[''10-K''::text, ''10-K405''::text])))'),
                    ('CHECK ((words >= 0))'),
                    ('PRIMARY KEY (cik, accession)')) k(def)
   WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid = 'public.annual_report_wording'::regclass AND c.convalidated
                     AND pg_get_constraintdef(c.oid) = k.def);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt public.annual_report_wording: without %', bad;
  END IF;
END $$;

-- 020's default privileges give the store every write; it only adds rows here.
REVOKE UPDATE, DELETE ON public.annual_report_wording FROM marketstore;
GRANT SELECT ON public.annual_report_wording TO rig_reader;

COMMENT ON TABLE public.annual_report_wording IS
'Used for: a test of whether companies that reworded their annual report most fall behind (news-signals phase 2y); no model reads it.
One row for each original 10-K or 10-K405 of 1996 to 2019 and each company it was filed for: how much its wording changed since the same company''s report of the year before. Made of the SEC''s own files; no text is kept. Either changed has a value or blank says why it has none.';
COMMENT ON COLUMN public.annual_report_wording.cik IS 'the SEC''s number of the company; a filing of several companies has a row for each';
COMMENT ON COLUMN public.annual_report_wording.accession IS 'the filing''s accession number, with its dashes';
COMMENT ON COLUMN public.annual_report_wording.company_name IS 'the company''s name in the SEC''s index of that quarter, so its name at the time';
COMMENT ON COLUMN public.annual_report_wording.form IS '10-K or 10-K405, originals only';
COMMENT ON COLUMN public.annual_report_wording.fiscal_year_end IS 'end of the fiscal year reported, from the filing''s header; the header''s fiscal year end where its period is missing or within 14 days of the filing; NULL when it gives neither';
COMMENT ON COLUMN public.annual_report_wording.filed_on IS 'the SEC''s filing date';
COMMENT ON COLUMN public.annual_report_wording.accepted_at IS 'when the SEC accepted it; NULL where the header has no time (most before 2002): count it as the end of filed_on, New York';
COMMENT ON COLUMN public.annual_report_wording.words IS 'words of two letters or more in the main document and Exhibit 13, without tables that are mostly figures; 0 when blank is unread';
COMMENT ON COLUMN public.annual_report_wording.exhibit_13 IS 'whether an Exhibit 13 (the annual report to shareholders) was attached and counted';
COMMENT ON COLUMN public.annual_report_wording.year_before IS 'accession of the company''s report for the fiscal year that ended 10 to 14 months earlier; NULL when there is none';
COMMENT ON COLUMN public.annual_report_wording.changed IS '1 less the cosine of the two reports'' word counts: 0 is the same wording. Common words weigh most, so most values are under 0.01; only their order within a month is used';
COMMENT ON COLUMN public.annual_report_wording.blank IS 'why there is no value: unread (the filing could not be had), after_an_unread_one (filed within three years after one of the company''s that is unread or has no period, so that one may be its year before), no_period, not_first_of_year (a second original for the year), no_main_document (none that can be read, in either), no_year_before, year_before_filed_later, too_short (under 1,000 words in either), exhibit_13_in_one (attached in only one of the two)';
COMMENT ON COLUMN public.annual_report_wording.code_version IS 'commit of py-ranking-rig that loaded it';
COMMENT ON COLUMN public.annual_report_wording.recorded_at IS 'when the row was written';
