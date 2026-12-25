-- The quarterly check of the statement values (go-event-feed statements-check, v0.18.0, market-data phase 42a)
-- looks up which companies each report is stored under, to find a copy under a company that did not sign it.
-- Its login, pricereader, may read the values but not the counts by report; it needs these two columns only.
SET LOCAL lock_timeout = '10s';
GRANT SELECT (cik, accession) ON public.statement_filing_counts TO pricereader;
