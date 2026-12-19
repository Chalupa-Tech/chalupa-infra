-- Price levels as known at a time (market-data phase 36b; chalupa-brain data-estate brief
-- 2026-12-leak-boundaries, rule 1, C2 and C2b).
--
-- price_series serves, at a time before a symbol's first complete fetch, that fetch's bars at the
-- levels Schwab gave when it was fetched: divided by every split, and lowered by every special
-- dividend, up to the fetch. A return survives a split (both ends are scaled alike); a price compared
-- with $5 does not. price_levels(symbol, as_of) is the read for levels. Per trade date, the first of:
--   raw    the session's unadjusted bar, if its raw_daily fetch was complete by as_of;
--   fetch  the bar of the newest full fetch complete by as_of, or of an append on it complete by then;
--   none   a split leaves neither fit to serve: the date, no price, and the reason in `missing`.
-- A date with no bar by as_of has no row. Nothing is ever divided here: each price is one as stored.
-- price_series is unchanged, for returns and for the readers it has.
--
-- An empty full fetch replaces nothing, as in price_series: the newest one that holds rows is the series.
--
-- Splits. Schwab names no split; the loader infers one when a new full fetch differs from the last, and
-- its record (details) says which fetch lacked it, which showed it, and the dates it can have taken
-- effect on. Each full fetch after a symbol's first records which one it replaced (details, loader).
--   - A split counts from recorded_at, the database's clock (known_at is the producer's claim). One the
--     loader inferred is already in Schwab's prices, before its effective date too (a Monday's split on the
--     Saturday); one of another source counts from its effective date.
--   - A raw bar is served only if it is surely from after every such split: dated from
--     effective_date_latest on, or from effective_date when that is exact. An earlier one gives way to
--     the fetch's bar, which Schwab adjusted.
--   - A fetch's bar dated before that is served only if its full fetch is known to hold the split: the
--     split's record names that fetch, or one it goes back to, as showing it (or another record of the
--     same split does: a save that failed, and its retry. The same ratio against the same predecessor, and
--     dates that overlap, since both hold the day it took effect).
-- So a wrong guess cannot be a wrong price. What is left without one: the time from a split's record to
-- the completion of the fetch that holds it, a retry whose record was dropped as a duplicate, two loader
-- runs at once, and a split of any source but the loader, or read against another source's prices, which
-- needs a rule here first. A split whose record comes after its fetch is not seen until then, and one the
-- loader cannot infer (it needs three dates from before it) never is: raw bars from before it stand
-- beside that fetch's.
-- Schwab can apply a split the evening before it takes effect, and the levels follow Schwab. A fetch's
-- bars have the special dividends known by that fetch subtracted; a raw bar has none.
--
-- The commit window. completed_at is read just before its transaction commits (015), and recorded_at is
-- its transaction's start, so a read of a time inside that gap would miss a row the same read finds
-- later. as_of must be at least 60 seconds before the reading transaction began, and anything later is
-- refused. That is a margin, not a proof: a writer that commits more than 60 seconds after either clock
-- would still change an answer. For a fetch the gap is the commit itself; go-market-store writes an
-- action in a transaction of one insert (InsertCorporateAction). Neither delay is recorded, so neither
-- is measured; transactions that completed a fetch ran at most 2.6 s up to completed_at (the live
-- store, 2026-12-19). recorded_at was a default a writer could override; an insert now must leave it.
--
-- No stored row is changed, and no other read changes. The function runs with its caller's
-- rights, like price_series: rig_reader and pricereader hold SELECT on the tables it reads.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.price_levels(p_symbol text, p_as_of timestamptz, p_source text DEFAULT 'schwab')
RETURNS TABLE (
  trade_date date,
  open       numeric,
  high       numeric,
  low        numeric,
  close      numeric,
  volume     bigint,
  basis      text,          -- raw or fetch; null when no price is served
  adjustment text,          -- as stored: what the source had applied
  missing    text,          -- why no price is served, else null
  fetch_id   uuid,
  known_at   timestamptz    -- when the bar's own fetch completed
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  base uuid;
BEGIN
  IF p_as_of IS NULL OR p_as_of > now() - INTERVAL '60 seconds' THEN
    RAISE EXCEPTION 'price_levels: as_of % is not at least 60 seconds before this transaction began (%): a fetch completing now could still change the answer',
      p_as_of, now()
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT f.fetch_id INTO base
    FROM public.price_fetches f
   WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.kind = 'full'
     AND f.row_count > 0 AND f.completed_at <= p_as_of
   ORDER BY f.completed_at DESC, f.fetch_id DESC LIMIT 1;

  RETURN QUERY
  WITH RECURSIVE chain AS (   -- the full fetch read here, the one it replaced, and so on back
    SELECT base::text AS id
    UNION
    SELECT f.details->'loader'->>'previous_fetch_id'
      FROM chain c JOIN public.price_fetches f ON f.fetch_id = c.id::uuid AND f.status = 'complete'
     WHERE f.details->'loader'->>'previous_fetch_id' IS NOT NULL
  ), recorded AS (
    SELECT a.effective_date AS first_day, a.ratio, a.source,
           a.details->>'previous_fetch_id' AS lacked_by, a.details->>'new_fetch_id' AS shown_by,
           -- The first date a bar is surely from after it. A record without the latest date gets five days
           -- past its storing, over the next session after any weekend or holiday.
           CASE WHEN (a.details->>'effective_date_exact')::boolean THEN a.effective_date
                ELSE greatest(a.effective_date, coalesce((a.details->>'effective_date_latest')::date,
                                                         (a.recorded_at AT TIME ZONE 'America/New_York')::date + 5)) END AS after_from
      FROM public.corporate_actions a
     WHERE a.symbol = p_symbol AND a.action = 'split' AND a.recorded_at <= p_as_of
       AND (a.source = 'inferred' OR a.effective_date <= (p_as_of AT TIME ZONE 'America/New_York')::date)
  ), splits AS MATERIALIZED (
    SELECT r.first_day, r.after_from, to_char(r.first_day, 'YYYY-MM-DD') AS named,
           (r.lacked_by = base::text) IS TRUE AS lacking,
           EXISTS (SELECT 1 FROM recorded o JOIN chain c ON c.id = o.shown_by
                    WHERE r.source = 'inferred' AND o.source = 'inferred'
                      AND o.lacked_by = r.lacked_by AND o.ratio = r.ratio
                      AND o.first_day <= r.after_from AND r.first_day <= o.after_from
                      -- Nor for either of two splits whose dates are apart: it may hold one. (Its own is never so.)
                      AND NOT EXISTS (SELECT 1 FROM recorded x
                           WHERE x.source = 'inferred' AND x.lacked_by = o.lacked_by AND x.ratio = o.ratio
                             AND x.first_day <= o.after_from AND o.first_day <= x.after_from
                             AND (x.first_day > r.after_from OR r.first_day > x.after_from))) AS held
      FROM recorded r
  ), raw AS (
    SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, f.completed_at,
           (SELECT 'the newest fetch does not have this date, and its unadjusted bar may be from before the split recorded for ' || s.named
              FROM splits s WHERE s.after_from > d.trade_date ORDER BY s.first_day DESC LIMIT 1) AS unfit
      FROM public.price_fetches f
      JOIN public.price_daily d ON d.fetch_id = f.fetch_id AND d.trade_date = f.first_date
     WHERE f.status = 'complete' AND f.kind = 'raw_daily' AND f.source = p_source AND f.completed_at <= p_as_of
       AND d.source = p_source AND d.symbol = p_symbol
  ), fetched AS (
    SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, f.completed_at,
           (SELECT CASE WHEN s.lacking THEN 'the newest fetch lacks the split recorded for '
                        ELSE 'the newest fetch is not known to hold the split recorded for ' END || s.named
              FROM splits s WHERE s.after_from > d.trade_date AND NOT s.held
             ORDER BY s.first_day DESC, s.lacking DESC LIMIT 1) AS unfit
      FROM public.price_fetches f
      JOIN public.price_daily d ON d.fetch_id = f.fetch_id
     WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.completed_at <= p_as_of
       AND (f.fetch_id = base OR f.base_fetch_id = base)
       AND d.source = p_source AND d.symbol = p_symbol
  ), chosen AS (   -- per date the raw bar if fit, else the fetch's if fit, else the fetch's reason, else the raw bar's
    SELECT DISTINCT ON (b.trade_date) b.*
      FROM (SELECT 'raw'::text AS kind, r.* FROM raw r UNION ALL SELECT 'fetch'::text, q.* FROM fetched q) b
     ORDER BY b.trade_date, b.unfit IS NOT NULL, (b.kind = 'raw') <> (b.unfit IS NULL)
  )
  SELECT c.trade_date,
         CASE WHEN c.unfit IS NULL THEN c.open END, CASE WHEN c.unfit IS NULL THEN c.high END,
         CASE WHEN c.unfit IS NULL THEN c.low END, CASE WHEN c.unfit IS NULL THEN c.close END,
         CASE WHEN c.unfit IS NULL THEN c.volume END, CASE WHEN c.unfit IS NULL THEN c.kind END,
         CASE WHEN c.unfit IS NULL THEN c.adjustment END, c.unfit,
         CASE WHEN c.unfit IS NULL THEN c.fetch_id END, CASE WHEN c.unfit IS NULL THEN c.completed_at END
    FROM chosen c
   ORDER BY c.trade_date;
END;
$$;

-- The commit window's other half: an action's recorded_at is its transaction's own clock (as in 018).
CREATE OR REPLACE FUNCTION public.corporate_action_recorded_now() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a corporate action is recorded at its transaction''s own time, now(), not %', NEW.recorded_at
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER corporate_actions_recorded_now
  BEFORE INSERT ON public.corporate_actions
  FOR EACH ROW EXECUTE FUNCTION public.corporate_action_recorded_now();

-- The application roles can create in public: CREATE OR REPLACE keeps a function of this name that one
-- of them made, owner and all, who could later change what it returns (as in 015 and 027). Checked
-- after the replacement, which holds the function's row: no role can put its own there before this commits.
DO $$
DECLARE
  fn regprocedure;
BEGIN
  FOREACH fn IN ARRAY ARRAY['public.price_levels(text, timestamptz, text)', 'public.corporate_action_recorded_now()']::regprocedure[] LOOP
    IF (SELECT r.rolname FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner WHERE p.oid = fn) <> current_user THEN
      RAISE EXCEPTION '029: refusing to replace %, not owned by %', fn, current_user;
    END IF;
  END LOOP;
END
$$;
