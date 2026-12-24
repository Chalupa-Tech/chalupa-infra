-- Two reports stored under the wrong company (market-data phase 42a). Entergy files its quarterly reports with
-- its subsidiaries, and the SEC's companyfacts listed those of July 31 and November 2, 2026 under Entergy
-- Arkansas (7323) with the parent's values. go-event-feed v0.17.1 stores them under Entergy (65984), where they
-- belong. A later load cannot clear these two: they are all that Entergy Arkansas has, and a load does not
-- close a company without a report of its own.
--
-- The rows are deleted, not marked removed: a removed version counts from the day it was found, so a reader
-- asking for an earlier day would still be given the parent's numbers as the subsidiary's.
--
-- It stops when the parent does not hold a value that is about to be deleted, as first reported and never
-- changed since, or when the subsidiary holds any other report. On a database without the two reports, and
-- when it is run again, it does nothing.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';
SET LOCAL statement_timeout = '60s';

DO $$
DECLARE
  holder  constant bigint   := 7323;
  owner   constant bigint   := 65984;
  reports constant bigint[] := ARRAY[6598426000283, 6598426000325];
  n        bigint;
  missing  bigint;
BEGIN
  -- The locks go-market-store writes a company under, in its order: nothing is added while this looks and deletes.
  PERFORM pg_advisory_xact_lock(hashtextextended('statement_values:' || holder, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('statement_values:' || owner, 0));
  SELECT count(*) INTO n FROM public.statement_values v WHERE v.cik = holder AND v.accession = ANY (reports);
  IF n = 0 THEN
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM public.statement_values v WHERE v.cik = holder AND v.accession <> ALL (reports))
     OR EXISTS (SELECT 1 FROM public.statement_filing_counts c WHERE c.cik = holder AND c.accession <> ALL (reports))
     OR EXISTS (SELECT 1 FROM public.statement_submissions s WHERE s.cik = holder AND s.accession <> ALL (reports)) THEN
    RAISE EXCEPTION 'company % holds other reports than the two: look before deleting its count', holder;
  END IF;
  SELECT count(*) INTO missing FROM public.statement_values v
   WHERE v.cik = holder AND v.accession = ANY (reports) AND NOT EXISTS (
     SELECT 1 FROM public.statement_values o
      WHERE o.cik = owner AND o.accession = v.accession AND o.concept_id = v.concept_id AND o.unit = v.unit
        AND o.period_start = v.period_start AND o.period_end = v.period_end AND o.seq = v.seq
     HAVING count(*) = 1 AND bool_and(o.value IS NOT DISTINCT FROM v.value AND NOT o.revised AND NOT o.removed));
  IF missing > 0 THEN
    RAISE EXCEPTION 'company % does not hold % of the % values: load it first', owner, missing, n;
  END IF;
  -- The company holds nothing else, as checked. By company alone: compressed batches are of one company each,
  -- so they are deleted whole and no chunk that other companies are written to is unpacked.
  DELETE FROM public.statement_values v WHERE v.cik = holder;
  DELETE FROM public.statement_submissions s WHERE s.cik = holder;
  DELETE FROM public.statement_filing_counts c WHERE c.cik = holder;
  DELETE FROM public.statement_fetch_counts c WHERE c.cik = holder;
  RAISE NOTICE 'deleted % values stored under company % that are company %''s', n, holder, owner;
END $$;
