-- The industry code each company had at each annual report (data-estate phase 5d), from the headers of every original
-- 10-K and 10-K405 the SEC lists for 1996 to 2019. Public filings only.
-- Loaded once by py-ranking-rig scripts/filing_text (`load-codes`), from the suspended CronJob filing-text, as the login
-- that stores the other filing data. A row for each row of annual_report_wording (065), about 206,000.
-- IF NOT EXISTS, so the file can run again (the migration suite replays migrations after clearing the ledger).
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.annual_report_industry (
  cik          bigint      NOT NULL,
  accession    text        NOT NULL CHECK (accession ~ '^[0-9]{10}-[0-9]{2}-[0-9]{6}$'),
  filed_on     date        NOT NULL CHECK (filed_on < '2020-01-01'),
  accepted_at  timestamptz,
  sic          integer     CHECK (sic BETWEEN 1 AND 9999),
  blank        text        CHECK (blank IN ('unread', 'not_named', 'no_code', 'unreadable', 'two_codes')),
  code_version text        NOT NULL,
  recorded_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (cik, accession),
  CHECK ((sic IS NULL) = (blank IS NOT NULL))
);

DO $$
DECLARE
  bad text;
BEGIN
  IF (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.annual_report_industry'::regclass) <> current_user THEN
    RAISE EXCEPTION 'refusing to adopt public.annual_report_industry: not owned by %', current_user;
  END IF;
  -- One of that name made elsewhere is taken only with this file's columns, key and checks, as PostgreSQL writes them.
  SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod) || CASE WHEN a.attnotnull THEN ' NOT NULL' ELSE '' END
                    || coalesce(' ' || pg_get_expr(d.adbin, d.adrelid), ''), ', ' ORDER BY a.attnum) INTO bad
    FROM pg_attribute a LEFT JOIN pg_attrdef d ON (d.adrelid, d.adnum) = (a.attrelid, a.attnum)
   WHERE a.attrelid = 'public.annual_report_industry'::regclass AND a.attnum > 0 AND NOT a.attisdropped;
  IF bad IS DISTINCT FROM 'cik bigint NOT NULL, accession text NOT NULL, filed_on date NOT NULL, accepted_at timestamp with time zone, sic integer, blank text, code_version text NOT NULL, recorded_at timestamp with time zone NOT NULL now()' THEN
    RAISE EXCEPTION 'refusing to adopt public.annual_report_industry: its columns are %', bad;
  END IF;
  SELECT string_agg(k.def, '; ') INTO bad
    FROM (VALUES ('CHECK ((accession ~ ''^[0-9]{10}-[0-9]{2}-[0-9]{6}$''::text))'),
                    ('CHECK ((blank = ANY (ARRAY[''unread''::text, ''not_named''::text, ''no_code''::text, ''unreadable''::text, ''two_codes''::text])))'),
                    ('CHECK (((sic >= 1) AND (sic <= 9999)))'),
                    ('CHECK (((sic IS NULL) = (blank IS NOT NULL)))'),
                    ('CHECK ((filed_on < ''2020-01-01''::date))'),
                    ('PRIMARY KEY (cik, accession)')) k(def)
   WHERE NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid = 'public.annual_report_industry'::regclass AND c.convalidated
                     AND pg_get_constraintdef(c.oid) = k.def);
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt public.annual_report_industry: without %', bad;
  END IF;
END $$;

-- 020's default privileges give the store every write; it only adds rows here. From nothing, whatever either had before.
REVOKE ALL ON public.annual_report_industry FROM marketstore, rig_reader;
GRANT SELECT, INSERT ON public.annual_report_industry TO marketstore;
GRANT SELECT ON public.annual_report_industry TO rig_reader;

COMMENT ON TABLE public.annual_report_industry IS
'Used for: counts of how many ranked companies have an industry code of their day (data-estate phase 5d); no model reads it.
One row for each original 10-K or 10-K405 of 1996 to 2019 and each company it was filed for: the industry code its header gave that company, so the code of that day and not today''s. Made of the SEC''s own files. Either sic has a value or blank says why it has none.';
COMMENT ON COLUMN public.annual_report_industry.cik IS 'the SEC''s number of the company; a filing of several companies has a row for each, with that company''s own code';
COMMENT ON COLUMN public.annual_report_industry.accession IS 'the filing''s accession number, with its dashes';
COMMENT ON COLUMN public.annual_report_industry.filed_on IS 'the SEC''s filing date';
COMMENT ON COLUMN public.annual_report_industry.accepted_at IS 'when the SEC accepted it; NULL where the header has no time (most before 2002): count it as the end of filed_on, New York';
COMMENT ON COLUMN public.annual_report_industry.sic IS 'the industry code (SIC) the filing''s header gives the company, up to four digits, so 100 is 0100. It is the code the SEC had on record that day, and it lags a change of business';
COMMENT ON COLUMN public.annual_report_industry.blank IS 'why there is no code: unread (the filing could not be had), not_named (the header does not name the company), no_code (it names it without a code, or with 0), unreadable (what stands there is no code), two_codes (it gives the company two)';
COMMENT ON COLUMN public.annual_report_industry.code_version IS 'commit of py-ranking-rig that loaded it';
COMMENT ON COLUMN public.annual_report_industry.recorded_at IS 'when the row was written';
