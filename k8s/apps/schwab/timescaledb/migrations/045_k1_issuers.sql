-- Which listed companies issue Schedule K-1s (market-data phase 55; chalupa-brain
-- workstreams/market-data/briefs/2026-12-phase-55-k1-issuers.md). Additive only: nothing writes the columns until
-- go-market-store's phase-55 release, and nothing reads them until py-ranking-rig's.
--
-- listing_snapshots gets three columns, on SEC rows go-event-feed's answer about the company and on exchange rows what
-- the security's own name suggests: k1_status, k1_basis (what said so) and k1_accession (the annual report read). NULL is
-- not known, never none. Nullable with no default: earlier rows read NULL and nothing is rewritten.
-- listing_snapshots_latest is SELECT s.*, which PostgreSQL expands when the view is made: it is made again to carry the
-- columns (CREATE OR REPLACE keeps its grants, comments and dependent views; the columns are last).
--
-- As 041: the view and both tables under it are locked at once or not at all, and held for the ALTERs, one scan of the
-- table for the CHECK (about 350,000 rows), the view and the comments. A reader that holds one for a minute fails this file, which
-- the next sync runs again.
--
-- Deploy go-market-store's phase-55 release after this file: it writes the columns on every listing row.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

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
  RAISE EXCEPTION '045: the listing tables were in use for a minute: run the migration again';
END $$;
ALTER TABLE public.listing_snapshots ADD COLUMN IF NOT EXISTS k1_status text;
ALTER TABLE public.listing_snapshots ADD COLUMN IF NOT EXISTS k1_basis text;
ALTER TABLE public.listing_snapshots ADD COLUMN IF NOT EXISTS k1_accession text;
-- Dropped first so that the file can run again.
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.listing_snapshots DROP CONSTRAINT IF EXISTS listing_snapshots_k1_status_check;
-- An SEC row says what its company is; an exchange row only whether its name makes it a candidate.
-- The fact is whole or absent: a status says what it rests on, and a report is named.
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE public.listing_snapshots ADD CONSTRAINT listing_snapshots_k1_status_check
  CHECK (CASE WHEN k1_status IS NULL THEN k1_basis IS NULL AND k1_accession IS NULL
              ELSE k1_basis IS NOT NULL AND (k1_basis <> 'report' OR k1_accession IS NOT NULL)
                   AND (k1_status = 'none'
                        OR (source = 'sec_company_tickers' AND k1_status IN ('issuer', 'corporation', 'undecided'))
                        OR (source <> 'sec_company_tickers' AND k1_status = 'candidate')) END);

CREATE OR REPLACE VIEW public.listing_snapshots_latest AS
  SELECT s.*
  FROM public.listing_snapshots s
  JOIN (
    SELECT DISTINCT ON (snapshot_date) run_id, snapshot_date
    FROM public.listing_snapshot_complete_runs
    ORDER BY snapshot_date, completed_at DESC, run_id
  ) r ON r.run_id = s.run_id AND r.snapshot_date = s.snapshot_date;

COMMENT ON COLUMN public.listing_snapshots.k1_status IS 'whether the company sends its holders a Schedule K-1 (a publicly traded partnership taxed as one). SEC rows: issuer, corporation (looked like a partnership and is not taxed as one), undecided (looked like one and nothing has answered yet) or none (no sign of one). Exchange rows, by the security''s name alone: candidate or none. NULL is not known, never none: rows stored before market-data phase 55 was released, and SEC rows of a night go-event-feed could not tell the candidates';
COMMENT ON COLUMN public.listing_snapshots_latest.k1_status IS 'whether the company sends its holders a Schedule K-1: issuer, corporation, undecided or none on SEC rows; candidate or none, by the name alone, on exchange rows; NULL is not known, never none';
COMMENT ON COLUMN public.listing_snapshots.k1_basis IS 'what k1_status rests on: report (the latest annual report read says so), reviewed (go-event-feed internal/listings/k1_reviewed.csv answers, because the report says nothing either way or there is none), silent (the report says nothing either way), unclear (its statements conflict), no_report, not_read, name or no_sign; NULL with no k1_status';
COMMENT ON COLUMN public.listing_snapshots_latest.k1_basis IS 'what k1_status rests on: report, reviewed, silent, unclear, no_report, not_read, name or no_sign; NULL with no k1_status';
COMMENT ON COLUMN public.listing_snapshots.k1_accession IS 'the SEC accession number of the annual report (10-K, 10-KT, 20-F or 40-F) read for k1_status, the latest one read; with k1_basis reviewed the answer is the reviewed file''s, not that report''s; NULL when none was read';
COMMENT ON COLUMN public.listing_snapshots_latest.k1_accession IS 'the SEC accession number of the annual report read for k1_status; NULL when none was read';
