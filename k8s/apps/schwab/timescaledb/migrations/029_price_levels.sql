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
-- An empty full fetch replaces nothing, as in price_series: the newest one that holds rows is the series.
--
-- Splits. Schwab names no split; the loader infers one when a new full fetch differs from the last, and
-- its record (details) says which fetch lacked it and the dates it can have taken effect on. Only that
-- evidence is used, never a guess from dates:
--   - a split counts from recorded_at, the database's clock (known_at is the producer's claim);
--   - each full fetch after a symbol's first records which one it replaced (details, loader,
--     previous_fetch_id). A fetch's bars lack a split recorded as missing from their own full fetch, and
--     hold one shown by that fetch or by one it goes back to; or by a fetch that never completed, when
--     the one it was to replace was replaced later (the loader compares the same two series again);
--   - a raw bar is divided by every recorded split after it;
--   - a bar inside the window of a split it may or may not hold (effective_date up to, not including,
--     effective_date_latest, when the date is not exact) is not served: a raw bar gives way to the
--     fetch's, and without one the date has no row.
-- Two fetches that showed one split of the same predecessor (a close that failed, and its retry) are one
-- split, its window the widest of the two. Any other split is refused, not guessed at: another source's,
-- a ratio that is not positive, two attempts that differ in more than the dates, or a fetch whose own
-- past does not say (two loader runs at once, each replacing the same fetch). A new source of splits
-- needs a rule here first. Schwab can
-- apply a split the evening before it takes effect, and the levels follow Schwab. Special dividends and
-- spin-offs change no raw level; a fetch's bars stay on Schwab's basis, those known by it subtracted.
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
  base          uuid;
  bad           date;
  -- The splits recorded by p_as_of, newest first, one place each in the four.
  first_days    date[];      -- the first date each can have taken effect on
  held_froms    date[];      -- the first date a bar surely holds it
  ratios        numeric[];
  missings      boolean[];   -- from the bars of the full fetch read here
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

  WITH RECURSIVE chain AS (   -- the full fetch read here, the one it replaced, and so on back
    SELECT base AS id, (SELECT f.details->'loader'->>'previous_fetch_id' FROM public.price_fetches f
                         WHERE f.fetch_id = base AND f.status = 'complete') AS replaced
    UNION
    SELECT c.replaced::uuid, (SELECT f.details->'loader'->>'previous_fetch_id' FROM public.price_fetches f
                               WHERE f.fetch_id = c.replaced::uuid AND f.status = 'complete')
      FROM chain c WHERE c.replaced IS NOT NULL
  ), recorded AS (
    SELECT a.action_id, a.effective_date AS first_day, a.ratio,
           a.details->>'previous_fetch_id' AS lacked_by, a.details->>'new_fetch_id' AS shown_by,
           -- A record from before the loader gave the latest date gets five days past its storing, over
           -- the next session after any weekend or holiday.
           CASE WHEN (a.details->>'effective_date_exact')::boolean THEN a.effective_date
                ELSE greatest(a.effective_date, coalesce((a.details->>'effective_date_latest')::date,
                                                         (a.recorded_at AT TIME ZONE 'America/New_York')::date + 5)) END AS held_from,
           (a.source = 'inferred' AND a.ratio > 0 AND a.ratio < 'Infinity'::numeric) IS TRUE AS valid
      FROM public.corporate_actions a
     WHERE a.symbol = p_symbol AND a.action = 'split' AND a.recorded_at <= p_as_of
  ), attempts AS (   -- per fetch that lacked one: how many fetches showed what it lacked, and whether they agree
    SELECT r.lacked_by, count(DISTINCT r.shown_by) AS n,
           count(DISTINCT r.shown_by) = 1
             OR (count(DISTINCT r.ratio) = 1 AND count(*) = count(DISTINCT r.shown_by)) AS agree
      FROM recorded r GROUP BY r.lacked_by
  ), split AS (
    SELECT min(r.action_id) AS id, min(r.first_day) AS first_day, max(r.held_from) AS held_from, min(r.ratio) AS ratio,
           r.lacked_by, array_agg(r.shown_by) AS shown_by, bool_and(r.valid AND t.agree) AS valid
      FROM recorded r JOIN attempts t ON t.lacked_by IS NOT DISTINCT FROM r.lacked_by
     GROUP BY r.lacked_by, CASE WHEN t.n = 1 THEN r.action_id END
  ), told AS (
    SELECT s.id, s.first_day, s.held_from, s.ratio, s.valid, (s.lacked_by = base::text) IS TRUE AS missing,
           EXISTS (SELECT 1 FROM chain c
                    WHERE c.replaced = s.lacked_by
                      AND (c.id::text = ANY (s.shown_by)
                           OR NOT EXISTS (SELECT 1 FROM public.price_fetches f
                                           WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol
                                             AND f.kind = 'full' AND f.completed_at <= p_as_of
                                             AND f.fetch_id::text = ANY (s.shown_by)))) AS held
      FROM split s
  )
  SELECT array_agg(d.first_day ORDER BY d.first_day DESC, d.id), array_agg(d.held_from ORDER BY d.first_day DESC, d.id),
         array_agg(d.ratio ORDER BY d.first_day DESC, d.id), array_agg(d.missing ORDER BY d.first_day DESC, d.id),
         min(d.first_day) FILTER (WHERE (d.valid AND (d.missing OR d.held)) IS NOT TRUE)
    INTO first_days, held_froms, ratios, missings, bad
    FROM told d;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'price_levels: the split of % on % does not say which bars hold it as of %', p_symbol, bad, p_as_of
      USING ERRCODE = 'data_exception';
  END IF;

  RETURN QUERY
  WITH RECURSIVE splits AS MATERIALIZED (
    SELECT s.first_day, s.held_from, s.ratio, s.missing, s.n
      FROM unnest(first_days, held_froms, ratios, missings) WITH ORDINALITY AS s(first_day, held_from, ratio, missing, n)
  ), cumulative AS (   -- per split, the product of it and every later one: of all, and of those the fetch lacks
    SELECT s.n, s.first_day, s.ratio AS of_all, CASE WHEN s.missing THEN s.ratio ELSE 1 END AS of_missing
      FROM splits s WHERE s.n = 1
    UNION ALL
    SELECT s.n, s.first_day, c.of_all * s.ratio, c.of_missing * CASE WHEN s.missing THEN s.ratio ELSE 1 END
      FROM splits s JOIN cumulative c ON s.n = c.n + 1
  ), raw AS MATERIALIZED (
    SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, f.completed_at
      FROM public.price_fetches f
      JOIN public.price_daily d ON d.fetch_id = f.fetch_id AND d.trade_date = f.first_date
     WHERE f.status = 'complete' AND f.kind = 'raw_daily' AND f.source = p_source AND f.completed_at <= p_as_of
       AND d.source = p_source AND d.symbol = p_symbol
       AND NOT EXISTS (SELECT 1 FROM splits s WHERE s.first_day <= d.trade_date AND d.trade_date < s.held_from)
  ), fetched AS (
    SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, f.completed_at
      FROM public.price_fetches f
      JOIN public.price_daily d ON d.fetch_id = f.fetch_id
     WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.completed_at <= p_as_of
       AND (f.fetch_id = base OR (f.kind = 'append' AND f.base_fetch_id = base))
       AND d.source = p_source AND d.symbol = p_symbol
       AND NOT EXISTS (SELECT 1 FROM raw r WHERE r.trade_date = d.trade_date)
       AND NOT EXISTS (SELECT 1 FROM splits s WHERE s.missing AND s.first_day <= d.trade_date AND d.trade_date < s.held_from)
  ), bars AS (
    SELECT 'raw'::text AS basis, r.* FROM raw r
    UNION ALL
    SELECT 'fetch'::text, q.* FROM fetched q
  ), priced AS (
    SELECT b.*, coalesce((SELECT CASE b.basis WHEN 'raw' THEN c.of_all ELSE c.of_missing END
                            FROM cumulative c WHERE c.first_day > b.trade_date ORDER BY c.n DESC LIMIT 1), 1) AS split_factor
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
