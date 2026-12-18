-- One complete raw fetch a session, and unadjusted rows only in raw fetches (market-data phase 36a;
-- chalupa-brain data-estate brief 2026-12-leak-boundaries, rule 1).
--
-- go-schwab-feed's `feed raw-daily` records one session's unadjusted bars for the universe as one
-- raw_daily fetch. It looks for a complete fetch of the session before it starts, but two runs started
-- together, or a rerun while the store lags, could both complete one, and a reader would then find two
-- versions of the night.
--
-- The index allows one `complete` row per source and session; the second fetch's completion fails with
-- a unique violation, which go-market-store (every version that takes raw_daily, v0.24.0 and later)
-- records as that fetch's failure, and its rows are never read. `loading` is not limited: status rows
-- are never removed, so a failed fetch, or one whose run died, would hold its session for ever, and
-- the store would discard the retry's rows. Every status row of a raw_daily fetch carries its session
-- as first_date and last_date (015's checks), so first_date is the session.
--
-- price_daily_guard is 015's with one more refusal: a row with adjustment 'none' joins only a raw_daily
-- fetch. 015 refused adjusted rows in a raw fetch but not the reverse; go-market-store refuses both
-- before it writes.
--
-- No stored row is read, changed or deleted, except that the index reads price_fetches, which holds
-- about 13,000 rows and no raw_daily fetch (the live store, 2026-12-18); writes to it wait meanwhile.
-- Rows already in price_daily are not checked: the guard judges a row as it is inserted.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- The application roles can create in public: CREATE OR REPLACE keeps the owner of a function that is
-- already there, who could later change what it enforces (as in 015). It must be there, and ours.
DO $$
BEGIN
  IF (SELECT r.rolname FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
       WHERE p.oid = to_regprocedure('public.price_daily_guard()')) IS DISTINCT FROM current_user THEN
    RAISE EXCEPTION '027: public.price_daily_guard() is missing or not owned by %', current_user;
  END IF;
END
$$;

-- Dropped first, so a re-run leaves this definition whatever carried the name. Neither can run
-- concurrently: the Job runs this file in one transaction, and the table is 4 MB (the live store).
-- squawk-ignore require-concurrent-index-deletion
DROP INDEX IF EXISTS public.price_fetches_one_raw_daily;
-- squawk-ignore require-concurrent-index-creation
CREATE UNIQUE INDEX price_fetches_one_raw_daily
  ON public.price_fetches (source, first_date) WHERE kind = 'raw_daily' AND status = 'complete';

CREATE OR REPLACE FUNCTION public.price_daily_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  latest    text;
  first_row public.price_fetches%ROWTYPE;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'price writes need READ COMMITTED: a snapshot taken before the fetch lock could miss what the last writer committed'
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.fetch_id::text, 0));
  -- complete outranks failed outranks loading, then the newest: the identity is allocated before the
  -- guard takes the lock, so status_id alone could put a late row above a complete one.
  SELECT status INTO latest FROM public.price_fetches WHERE fetch_id = NEW.fetch_id
   ORDER BY CASE status WHEN 'complete' THEN 3 WHEN 'failed' THEN 2 ELSE 1 END DESC, status_id DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'price fetch % has no status: record it loading before its rows', NEW.fetch_id
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF latest <> 'loading' THEN
    RAISE EXCEPTION 'price fetch % is %: no row may join it', NEW.fetch_id, latest
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  SELECT * INTO first_row FROM public.price_fetches WHERE fetch_id = NEW.fetch_id ORDER BY status_id LIMIT 1;
  IF first_row.source <> NEW.source THEN
    RAISE EXCEPTION 'price fetch % is from %, a row from %', NEW.fetch_id, first_row.source, NEW.source
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF first_row.kind = 'raw_daily' THEN
    IF NEW.adjustment <> 'none' OR (NEW.trade_date BETWEEN first_row.first_date AND first_row.last_date) IS NOT TRUE THEN
      RAISE EXCEPTION 'raw_daily fetch % takes unadjusted rows from % to %, not a % row of %', NEW.fetch_id,
        first_row.first_date, first_row.last_date, NEW.adjustment, NEW.trade_date
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
  ELSIF NEW.adjustment = 'none' THEN
    RAISE EXCEPTION 'price fetch % is of kind %: only a raw_daily fetch takes unadjusted rows', NEW.fetch_id, first_row.kind
      USING ERRCODE = 'integrity_constraint_violation';
  ELSIF first_row.symbol <> NEW.symbol THEN
    RAISE EXCEPTION 'price fetch % is for %, a row for %', NEW.fetch_id, first_row.symbol, NEW.symbol
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END;
$$;
