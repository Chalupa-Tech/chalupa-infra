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
-- A row with adjustment 'none' joins only a raw_daily fetch. 015's price_daily_guard refuses adjusted
-- rows in a raw fetch but not the reverse; go-market-store refuses both before it writes. The refusal is
-- a trigger and function of its own, fired for unadjusted rows alone: a replay of 015 cannot undo it,
-- and the millions of adjusted rows of a load pay nothing for it.
--
-- No stored row is read, changed or deleted, except that the index reads price_fetches, which holds
-- about 13,000 rows and no raw_daily fetch (the live store, 2026-12-18); writes to it and to
-- price_daily wait meanwhile. Rows already in price_daily are not checked: the trigger judges a row as
-- it is inserted.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- Dropped first, so a re-run leaves this definition whatever carried the name. Neither can run
-- concurrently: the Job runs this file in one transaction, and the table is 4 MB (the live store).
-- squawk-ignore require-concurrent-index-deletion
DROP INDEX IF EXISTS public.price_fetches_one_raw_daily;
-- squawk-ignore require-concurrent-index-creation
CREATE UNIQUE INDEX price_fetches_one_raw_daily
  ON public.price_fetches (source, first_date) WHERE kind = 'raw_daily' AND status = 'complete';

-- Fires after price_daily_guard (triggers fire in name order), which takes the fetch's lock and refuses
-- a row whose fetch is not recorded. A fetch's kind never changes (price_fetches_guard).
CREATE OR REPLACE FUNCTION public.price_daily_unadjusted_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  fetch_kind text := (SELECT f.kind FROM public.price_fetches f WHERE f.fetch_id = NEW.fetch_id ORDER BY f.status_id LIMIT 1);
BEGIN
  IF fetch_kind IS DISTINCT FROM 'raw_daily' THEN
    RAISE EXCEPTION 'price fetch % is of kind %: only a raw_daily fetch takes unadjusted rows', NEW.fetch_id, fetch_kind
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- The application roles can create in public: CREATE OR REPLACE keeps a function of this name that one
-- of them made, owner and all, who could later change what it enforces (as in 015). Checked after the
-- replacement, which holds the function's row: no role can put its own there before this commits.
DO $$
BEGIN
  IF (SELECT r.rolname FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
       WHERE p.oid = 'public.price_daily_unadjusted_guard()'::regprocedure) <> current_user THEN
    RAISE EXCEPTION '027: refusing to replace public.price_daily_unadjusted_guard, not owned by %', current_user;
  END IF;
END
$$;

DROP TRIGGER IF EXISTS price_daily_unadjusted_guard ON public.price_daily;
CREATE TRIGGER price_daily_unadjusted_guard
  BEFORE INSERT ON public.price_daily
  FOR EACH ROW WHEN (NEW.adjustment = 'none') EXECUTE FUNCTION public.price_daily_unadjusted_guard();
