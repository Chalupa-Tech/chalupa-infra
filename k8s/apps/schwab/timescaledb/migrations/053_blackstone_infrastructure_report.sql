-- One report stored under the wrong company (market-data phase 42a). The 10-Q of August 11, 2026 of Blackstone
-- Infrastructure Strategies was signed by a feeder company too (2050229), and the SEC's companyfacts lists it
-- under the feeder. go-event-feed v0.18.0 stores it under the partnership (2030772), whose it is. A later load
-- cannot clear the feeder's copy: it is all that company has, and a load does not close a company without a
-- report of its own. As migration 051 did for Entergy.
--
-- The rows are deleted, not marked removed: a removed version counts from the day it was found, so a reader
-- asking for an earlier day would still be given the partnership's numbers as the feeder's.
--
-- It stops when the partnership does not hold a value that is about to be deleted, as first reported and never
-- changed since, when it has the report without an acceptance time (readers by date would lose it), or when the
-- feeder holds any other report. On a database without the report, and when it is
-- run again, it does nothing.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';
SET LOCAL statement_timeout = '60s';

DO $$
DECLARE
  holder  constant bigint   := 2050229;
  owner   constant bigint   := 2030772;
  reports constant bigint[] := ARRAY[203077226000017];
  n        bigint;
  missing  bigint;
BEGIN
  -- The locks go-market-store writes a company under, in its order (the lower number first, which is the owner):
  -- nothing is added while this looks and deletes.
  PERFORM pg_advisory_xact_lock(hashtextextended('statement_values:' || owner, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('statement_values:' || holder, 0));
  SELECT count(*) INTO n FROM public.statement_values v WHERE v.cik = holder AND v.accession = ANY (reports);
  IF n = 0 THEN
    RETURN;
  END IF;
  IF EXISTS (SELECT 1 FROM public.statement_values v WHERE v.cik = holder AND v.accession <> ALL (reports))
     OR EXISTS (SELECT 1 FROM public.statement_filing_counts c WHERE c.cik = holder AND c.accession <> ALL (reports))
     OR EXISTS (SELECT 1 FROM public.statement_submissions s WHERE s.cik = holder AND s.accession <> ALL (reports)) THEN
    RAISE EXCEPTION 'company % holds other reports than the one: look before deleting its count', holder;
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
  IF NOT EXISTS (SELECT 1 FROM public.statement_submissions s
                  WHERE s.cik = owner AND s.accession = ANY (reports)) THEN
    RAISE EXCEPTION 'company % has the report without an acceptance time: load it first', owner;
  END IF;
  -- The company holds nothing else, as checked. By company alone: compressed batches are of one company each,
  -- so they are deleted whole and no chunk that other companies are written to is unpacked.
  DELETE FROM public.statement_values v WHERE v.cik = holder;
  DELETE FROM public.statement_submissions s WHERE s.cik = holder;
  DELETE FROM public.statement_filing_counts c WHERE c.cik = holder;
  DELETE FROM public.statement_fetch_counts c WHERE c.cik = holder;
  RAISE NOTICE 'deleted % values stored under company % that are company %''s', n, holder, owner;
END $$;
