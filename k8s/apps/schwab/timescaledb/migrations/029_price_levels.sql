-- Price levels as known at a time (market-data phase 36b; chalupa-brain data-estate brief
-- 2026-12-leak-boundaries, rule 1, C2 and C2b).
--
-- price_series serves, at a time before a symbol's first complete fetch, that fetch's bars at the
-- levels Schwab gave when it was fetched: divided by every split, and lowered by every special
-- dividend, up to the fetch. A return survives a split (both ends are scaled alike); a price compared
-- with $5 does not. price_levels(symbol, as_of) is the read for levels. Per trade date, the first of:
--   raw    the session's unadjusted bar, if its raw_daily fetch was complete by as_of;
--   fetch  the bar of the newest full fetch complete by as_of, or of an append on it complete by then;
--   no row: no level of that date was known, and nothing is served in its place.
-- price_series is unchanged, for returns and for the readers it has.
--
-- Splits. A raw bar is divided by every split recorded by as_of (corporate_actions.recorded_at, the
-- database's clock: known_at is the producer's claim, and a late delivery would change an earlier
-- answer) and effective after the bar's date and by as_of's New York date. A fetch's bar already holds
-- the splits Schwab had applied, so it takes only those effective after its full fetch's date.
-- Two sources that give one split different ratios, or a ratio that is not positive, are refused, never
-- chosen between, when the split would be applied. Special dividends and spin-offs change no raw level.
-- A fetch's bars stay on Schwab's basis, special dividends known by that fetch subtracted.
--
-- The commit window. completed_at is read just before its transaction commits (015), and recorded_at is
-- its transaction's start, so a read of a time inside that gap would miss a row the same read finds
-- later. as_of must be at least 60 seconds before the reading transaction began, and anything later is
-- refused. That is a margin, not a proof: a writer that commits more than 60 seconds after either clock
-- would still change an answer. For a fetch the gap is the commit itself; go-market-store writes an
-- action in a transaction of one insert (InsertCorporateAction). Neither delay is recorded, so neither
-- is measured; transactions that completed a fetch ran at most 2.6 s up to completed_at (the live
-- store, 2026-12-19).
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
  basis      text,          -- raw or fetch
  adjustment text,          -- as stored: what the source had applied
  factor     numeric,       -- the splits applied here: prices divided by it, volume multiplied
  fetch_id   uuid,
  known_at   timestamptz    -- when the bar's own fetch completed
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  base      uuid;
  base_day  date;
  as_of_day date := (p_as_of AT TIME ZONE 'America/New_York')::date;
  bad       date;
  oldest    date;
BEGIN
  IF p_as_of IS NULL OR p_as_of > now() - INTERVAL '60 seconds' THEN
    RAISE EXCEPTION 'price_levels: as_of % is not at least 60 seconds before this transaction began (%): a fetch completing now could still change the answer',
      p_as_of, now()
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  SELECT f.fetch_id, (f.completed_at AT TIME ZONE 'America/New_York')::date INTO base, base_day
    FROM public.price_fetches f
   WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.kind = 'full'
     AND f.row_count > 0 AND f.completed_at <= p_as_of
   ORDER BY f.completed_at DESC, f.fetch_id DESC LIMIT 1;

  -- The newest split whose ratio cannot be told, and the oldest date a split can be applied after: a
  -- bar the split would change is refused, and one that already holds it is not.
  SELECT max(s.effective_date) INTO bad
    FROM (SELECT a.effective_date FROM public.corporate_actions a
           WHERE a.symbol = p_symbol AND a.action = 'split' AND a.recorded_at <= p_as_of AND a.effective_date <= as_of_day
           GROUP BY a.effective_date
          HAVING count(DISTINCT a.ratio) <> 1 OR count(a.ratio) <> count(*)
              OR min(a.ratio) <= 0 OR max(a.ratio) >= 'Infinity'::numeric) s;
  IF bad IS NOT NULL THEN
    SELECT least(min(d.trade_date), base_day) INTO oldest
      FROM public.price_fetches f
      JOIN public.price_daily d ON d.fetch_id = f.fetch_id AND d.trade_date = f.first_date
     WHERE f.status = 'complete' AND f.kind = 'raw_daily' AND f.source = p_source AND f.completed_at <= p_as_of
       AND d.source = p_source AND d.symbol = p_symbol;
    IF bad > oldest THEN
      RAISE EXCEPTION 'price_levels: the split of % on % has no single positive ratio as of %', p_symbol, bad, p_as_of
        USING ERRCODE = 'data_exception';
    END IF;
  END IF;

  RETURN QUERY
  WITH RECURSIVE splits AS MATERIALIZED (
    SELECT s.effective_date, s.ratio, row_number() OVER (ORDER BY s.effective_date DESC) AS n
      FROM (SELECT DISTINCT a.effective_date, a.ratio FROM public.corporate_actions a
             WHERE a.symbol = p_symbol AND a.action = 'split' AND a.recorded_at <= p_as_of
               AND a.effective_date <= as_of_day) s
  ), cumulative AS (   -- per split, the product of it and every later one
    SELECT s.n, s.effective_date, s.ratio AS product FROM splits s WHERE s.n = 1
    UNION ALL
    SELECT s.n, s.effective_date, c.product * s.ratio FROM splits s JOIN cumulative c ON s.n = c.n + 1
  ), raw AS MATERIALIZED (
    SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, f.completed_at,
           d.trade_date AS split_after
      FROM public.price_fetches f
      JOIN public.price_daily d ON d.fetch_id = f.fetch_id AND d.trade_date = f.first_date
     WHERE f.status = 'complete' AND f.kind = 'raw_daily' AND f.source = p_source AND f.completed_at <= p_as_of
       AND d.source = p_source AND d.symbol = p_symbol
  ), fetched AS (
    SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, f.completed_at,
           greatest(d.trade_date, base_day) AS split_after
      FROM public.price_fetches f
      JOIN public.price_daily d ON d.fetch_id = f.fetch_id
     WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.completed_at <= p_as_of
       AND (f.fetch_id = base OR (f.kind = 'append' AND f.base_fetch_id = base))
       AND d.source = p_source AND d.symbol = p_symbol
       AND NOT EXISTS (SELECT 1 FROM raw r WHERE r.trade_date = d.trade_date)
  ), bars AS (
    SELECT 'raw'::text AS basis, r.* FROM raw r
    UNION ALL
    SELECT 'fetch'::text, q.* FROM fetched q
  ), priced AS (
    SELECT b.*, coalesce((SELECT c.product FROM cumulative c WHERE c.effective_date > b.split_after
                           ORDER BY c.effective_date LIMIT 1), 1) AS split_factor
      FROM bars b
  )
  SELECT p.trade_date,   -- a bar no split changes is served as stored, its digits included
         CASE WHEN p.split_factor = 1 THEN p.open ELSE p.open / p.split_factor END,
         CASE WHEN p.split_factor = 1 THEN p.high ELSE p.high / p.split_factor END,
         CASE WHEN p.split_factor = 1 THEN p.low ELSE p.low / p.split_factor END,
         CASE WHEN p.split_factor = 1 THEN p.close ELSE p.close / p.split_factor END,
         CASE WHEN p.split_factor = 1 THEN p.volume ELSE round(p.volume * p.split_factor)::bigint END,
         p.basis, p.adjustment, p.split_factor, p.fetch_id, p.completed_at
    FROM priced p
   ORDER BY p.trade_date;
END;
$$;

-- The application roles can create in public: CREATE OR REPLACE keeps a function of this name that one
-- of them made, owner and all, who could later change what it returns (as in 015 and 027). Checked
-- after the replacement, which holds the function's row: no role can put its own there before this commits.
DO $$
BEGIN
  IF (SELECT r.rolname FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
       WHERE p.oid = 'public.price_levels(text, timestamptz, text)'::regprocedure) <> current_user THEN
    RAISE EXCEPTION '029: refusing to replace public.price_levels, not owned by %', current_user;
  END IF;
END
$$;
