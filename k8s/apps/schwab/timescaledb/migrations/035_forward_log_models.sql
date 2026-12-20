-- What one month of the forward log holds, settled before its first entry (data-estate phase 3c): several
-- models per book, the equal-weighted mix of their inputs beside them, and on each entry what it is.
--
-- New columns of forward_log_entries, all null on a comparator fund's entry and all set on a model's:
--   model        the kind of model: a criteria file's `model`, or equal_weight_mix
--   counted      whether its criteria file is a counted trial; the first rankings are uncounted
--   price_basis  the adjustments its price panels carried (prices.bases in the rig), `unlabelled` for
--                prices that say none, `not_named` where no panel has one to name (the rig's prices.price_basis)
--   place        its place among the book's entries in rig/production.yaml, 1 first; the rig puts a mix after the models
-- The equal-weighted mix is what a model must beat (brief section 5.6). It is an entry of the book it is
-- compared in, with its lines and its ranking, and its model_id is equal_weight_mix:<hash of its definition>.
-- It fits nothing, so it has no horizon and no criteria file, and it is never counted. No other entry's model_id starts so.
-- The definition is in its panels; that the id is the definition's hash is the rig's to keep, as entry_hash is.
-- place is not unique: were the production file reordered between two runs of one month, a unique place would
-- refuse an entry that can never be recorded later. The message breaks a tie by model id.
-- A counted entry ranks on no basis that may not be judged (the rig's prices.COUNTED): the rig refuses it, and so
-- does this table, by the summary in price_basis: the panels themselves are the rig's to judge.
--
-- forward_log_report() gives the same columns as before (018), with three changes:
--   section record  one line per book and model (label: the model id) in place of one per book, which averaged
--                   every model of a book together; funds and the operator's picks as before
--   section entry   position: the entry's place; note: its model
--   the scores      each close is joined on (symbol, day) and the series start at the first reference date.
--                   018 searched the whole series again for every line and horizon, a cost that grows with
--                   every entry, under a login limited to 60 seconds.
-- What a score is has not changed; costs and tax by book are data-estate phase 3i's.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  -- The log is never updated, so an entry without these columns would stay so: there is none (0 on 2026-12-20).
  IF EXISTS (SELECT 1 FROM public.forward_log_entries e WHERE e.book <> 'comparator')
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid = 'public.forward_log_entries'::regclass
                        AND a.attname = 'price_basis' AND NOT a.attisdropped) THEN
    RAISE EXCEPTION 'the forward log holds model entries recorded before these columns: decide what they say first';
  END IF;
END $$;

-- The checks read an empty table, so the scan and the lock the lint warns of cost nothing.
ALTER TABLE public.forward_log_entries
  ADD COLUMN IF NOT EXISTS model       text    CHECK (model ~ '^[a-z][a-z0-9_]{0,39}$'),
  ADD COLUMN IF NOT EXISTS counted     boolean,
  ADD COLUMN IF NOT EXISTS price_basis text[]  CHECK (cardinality(price_basis) > 0 AND array_position(price_basis, NULL) IS NULL),
  ADD COLUMN IF NOT EXISTS place       integer CHECK (place > 0);

-- squawk-ignore ban-drop-constraint
ALTER TABLE public.forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_kind;
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE public.forward_log_entries ADD CONSTRAINT forward_log_entries_kind CHECK (
  (book = 'comparator' AND comparator IS NOT NULL AND model_id IS NULL AND horizon_months IS NULL
     AND num_nonnulls(model, counted, price_basis, place) = 0)
  OR (book <> 'comparator' AND comparator IS NULL AND model_id IS NOT NULL
     AND num_nonnulls(model, counted, price_basis, place) = 4
     AND (horizon_months IS NULL) = (model = 'equal_weight_mix')
     AND starts_with(model_id, 'equal_weight_mix:') = (model = 'equal_weight_mix')
     AND (criteria_sha IS NULL) = (model = 'equal_weight_mix')
     AND (model <> 'equal_weight_mix' OR (model_id ~ '^equal_weight_mix:[0-9a-f]{16}$'
          AND jsonb_path_exists(panels, '$[*].mix.inputs.keyvalue()')))));
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_counted;
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE public.forward_log_entries ADD CONSTRAINT forward_log_entries_counted CHECK (
  counted IS NOT TRUE OR (model <> 'equal_weight_mix' AND price_basis <@ ARRAY['none', 'split', 'split_dividend', 'not_named']));

COMMENT ON COLUMN public.forward_log_entries.model IS 'the kind of model (its criteria file''s `model`), or equal_weight_mix: the equal-weighted mix of the inputs, which a model must beat; NULL for a fund';
COMMENT ON COLUMN public.forward_log_entries.counted IS 'whether the model is a counted trial: an uncounted one shows nothing about an edge; NULL for a fund';
COMMENT ON COLUMN public.forward_log_entries.price_basis IS 'the price adjustments the ranking read (none, split, split_dividend, split_special, unlabelled for prices that say none), or not_named where no panel has one to name; NULL for a fund';
COMMENT ON COLUMN public.forward_log_entries.place IS 'its place among the book''s entries in the rig''s production file, 1 first: the first recorded is the one whose names the monthly message lists; NULL for a fund';

-- The exporter's count of a month's rankings (034) leaves the mix out: a month in which only the mix was
-- recorded has no ranking, and MonthlyRankingNotRecorded must still fire.
GRANT SELECT (model) ON public.forward_log_entries TO pg_monitor;

-- Replaced in place: its owner (forward_log_scorer) and its grants stay as 018 set them.
CREATE OR REPLACE FUNCTION public.forward_log_report()
RETURNS TABLE (period text, section text, book text, label text, stage text, "position" integer, symbol text,
               horizon_months integer, points numeric, entries integer, status text, note text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
BEGIN
  RETURN QUERY
  WITH free_entries AS (
    SELECT e.* FROM public.forward_log_entries e
     WHERE public.forward_log_tags_free(e.vendor_tags, e.subscription_ids)
  ),
  scored AS (
    -- One record per fund, and per book and model: two models of a book never share an average.
    SELECT fe.entry_id, fe.period, fe.book, coalesce(fe.comparator, fe.book || '/' || fe.model_id) AS key,
           coalesce(fe.comparator, fe.model_id) AS label, fe.stage, fe.recorded_at
      FROM free_entries fe
    UNION ALL
    SELECT o.entry_id, o.period, 'operator'::text, 'operator'::text, 'operator'::text, NULL::text, o.recorded_at
      FROM public.operator_pick_entries o
  ),
  all_lines AS (
    SELECT l.entry_id, l.symbol, l.weight, l.ref_close_date FROM public.forward_log_lines l
     WHERE l.entry_id IN (SELECT fe.entry_id FROM free_entries fe)
    UNION ALL
    SELECT l.entry_id, l.symbol, l.weight, l.ref_close_date FROM public.operator_pick_lines l
  ),
  bench AS (
    SELECT DISTINCT ON (fe.period) fe.period, l.symbol
      FROM free_entries fe JOIN public.forward_log_lines l ON l.entry_id = fe.entry_id
     WHERE fe.book = 'comparator' AND fe.comparator = 'sp500_fund'
     ORDER BY fe.period, fe.recorded_at
  ),
  syms AS (
    SELECT al.symbol FROM all_lines al UNION SELECT b.symbol FROM bench b
  ),
  series AS MATERIALIZED (
    -- Free rows only: a stored bar from a licensed vendor never feeds a score the message shows (its
    -- day is then missing, and the score incomplete). Finite closes only, from the first reference date on.
    SELECT s.symbol, p.trade_date, p.close
      FROM syms s CROSS JOIN LATERAL public.price_series(s.symbol, now(), 'schwab'::text) AS p
      JOIN public.price_daily d ON d.source = 'schwab' AND d.symbol = s.symbol AND d.trade_date = p.trade_date
                               AND d.fetch_id = p.fetch_id
     WHERE p.close > 0 AND p.close < 'Infinity'::numeric
       AND d.vendor = 'free' AND d.subscription_id IS NULL
       AND p.trade_date >= (SELECT min(al.ref_close_date) FROM all_lines al)
  ),
  bench_days AS MATERIALIZED (
    SELECT se.symbol, se.trade_date, se.close FROM series se WHERE se.symbol IN (SELECT b.symbol FROM bench b)
  ),
  last_day AS (
    SELECT se.symbol, max(se.trade_date) AS last_date FROM series se GROUP BY se.symbol
  ),
  horizons AS (
    SELECT unnest(ARRAY[1, 3, 6, 12, 24, 36]) AS months
  ),
  entry_h AS (
    SELECT sc.entry_id, sc.key, h.months, b.symbol AS bench_symbol, d.d0,
           (d.d0 + make_interval(months => h.months))::date AS d1
      FROM scored sc
      CROSS JOIN horizons h
      LEFT JOIN bench b ON b.period = sc.period
      CROSS JOIN LATERAL (SELECT min(al.ref_close_date) AS d0 FROM all_lines al WHERE al.entry_id = sc.entry_id) AS d
  ),
  reached AS (
    -- The horizon date is reached once the fund's series reaches it. With no fund line for the
    -- period, once any series does (and the entry is incomplete). e1 is the end session: the fund's
    -- last close at most 4 days before the horizon date (a weekend and a holiday); every pick and the
    -- fund are taken on that one day, never an older close.
    SELECT eh.*,
           (SELECT max(se.trade_date) FROM bench_days se WHERE se.symbol = eh.bench_symbol
             AND se.trade_date <= eh.d1 AND se.trade_date >= eh.d1 - 4) AS e1
      FROM entry_h eh
     WHERE eh.d0 IS NOT NULL
       AND eh.d1 <= coalesce((SELECT ld.last_date FROM last_day ld WHERE ld.symbol = eh.bench_symbol),
                             CASE WHEN eh.bench_symbol IS NULL THEN (SELECT max(ld.last_date) FROM last_day ld) END)
  ),
  line_h AS (
    -- Joined on (symbol, day), never looked up line by line: the series is read once however long the log is.
    SELECT r.entry_id, r.months, al.weight, s0.close AS p0,
           CASE WHEN ld.last_date >= r.e1 THEN s1.close
                WHEN ld.last_date < r.d1 - 4 THEN
                  -- quotes stopped before the horizon: the consideration entered by hand, finite only
                  (SELECT ca.amount FROM public.corporate_actions ca
                    WHERE ca.source = 'manual' AND ca.symbol = al.symbol AND ca.action IN ('delisting', 'merger')
                      AND ca.effective_date <= r.d1 AND ca.amount >= 0 AND ca.amount < 'Infinity'::numeric
                    ORDER BY ca.known_at DESC LIMIT 1)
           END AS p1
      FROM reached r
      JOIN all_lines al ON al.entry_id = r.entry_id
      LEFT JOIN last_day ld ON ld.symbol = al.symbol
      LEFT JOIN series s0 ON s0.symbol = al.symbol AND s0.trade_date = al.ref_close_date
      LEFT JOIN series s1 ON s1.symbol = al.symbol AND s1.trade_date = r.e1
  ),
  entry_ret AS (
    SELECT lh.entry_id, lh.months,
           CASE WHEN bool_and(lh.p0 IS NOT NULL AND lh.p1 IS NOT NULL)
                THEN sum(lh.weight * (lh.p1 / lh.p0 - 1)) / sum(lh.weight) END AS r
      FROM line_h lh GROUP BY lh.entry_id, lh.months
  ),
  bench_ret AS (
    SELECT r.entry_id, r.months, b1.close / b0.close - 1 AS b
      FROM reached r
      LEFT JOIN bench_days b0 ON b0.symbol = r.bench_symbol AND b0.trade_date = r.d0
      LEFT JOIN bench_days b1 ON b1.symbol = r.bench_symbol AND b1.trade_date = r.e1
  ),
  entry_score AS (
    SELECT r.entry_id, r.key, r.months,
           ((er.r - CASE WHEN r.months < 12 THEN 0.284 ELSE 0.194 END * greatest(er.r, 0))
            - (br.b - CASE WHEN r.months < 12 THEN 0.284 ELSE 0.194 END * greatest(br.b, 0))) * 100 AS pts
      FROM reached r
      JOIN entry_ret er ON er.entry_id = r.entry_id AND er.months = r.months
      JOIN bench_ret br ON br.entry_id = r.entry_id AND br.months = r.months
  ),
  keys AS (
    SELECT sc.key, min(sc.book) AS book, min(sc.label) AS label,
           (SELECT sc2.stage FROM scored sc2 WHERE sc2.key = sc.key ORDER BY sc2.recorded_at DESC LIMIT 1) AS stage,
           (SELECT l.symbol FROM scored sc3 JOIN public.forward_log_lines l ON l.entry_id = sc3.entry_id
             WHERE sc3.key = sc.key AND sc3.book = 'comparator' ORDER BY sc3.recorded_at DESC LIMIT 1) AS fund_symbol,
           min(eh.d0) AS since
      FROM scored sc LEFT JOIN entry_h eh ON eh.entry_id = sc.entry_id
     WHERE sc.key <> 'sp500_fund'
     GROUP BY sc.key
  ),
  record AS (
    SELECT k.key, k.book, k.label, k.stage, k.fund_symbol, k.since, h.months,
           count(es.entry_id)::integer AS n,
           bool_or(es.pts IS NULL) AS any_incomplete,
           round(avg(es.pts), 2) AS pts
      FROM keys k CROSS JOIN horizons h
      LEFT JOIN entry_score es ON es.key = k.key AND es.months = h.months
     GROUP BY k.key, k.book, k.label, k.stage, k.fund_symbol, k.since, h.months
  )
  SELECT e.period, 'entry'::text, e.book, e.model_id, e.stage, e.place, NULL::text, e.horizon_months,
         NULL::numeric, NULL::integer,
         CASE WHEN e.entry_id IN (SELECT fe.entry_id FROM free_entries fe) THEN 'shown' ELSE 'withheld' END, e.model
    FROM public.forward_log_entries e
   WHERE e.book <> 'comparator'
  UNION ALL
  SELECT fe.period, m.section, fe.book, fe.model_id, fe.stage, m.position, m.symbol, fe.horizon_months,
         NULL::numeric, NULL::integer, NULL::text, NULL::text
    FROM free_entries fe JOIN public.forward_log_message_lines m ON m.entry_id = fe.entry_id
  UNION ALL
  SELECT NULL::text, 'record'::text, rc.book, coalesce(rc.fund_symbol, rc.label), rc.stage, NULL::integer, rc.fund_symbol,
         rc.months, CASE WHEN rc.n > 0 AND NOT rc.any_incomplete THEN rc.pts END, rc.n,
         CASE WHEN rc.n = 0 THEN 'pending' WHEN rc.any_incomplete THEN 'incomplete' ELSE 'ok' END,
         coalesce(
           (SELECT 'closed ' || to_char(ev.event_date, 'YYYY-MM-DD') FROM public.forward_log_events ev
             WHERE ev.symbol = rc.fund_symbol AND ev.kind = 'closure' ORDER BY ev.event_date DESC LIMIT 1),
           'from ' || to_char(greatest(rc.since,
             (SELECT max(ev.event_date) FROM public.forward_log_events ev
               WHERE ev.symbol = rc.fund_symbol AND ev.kind IN ('start', 'strategy_change'))), 'YYYY-MM-DD'))
    FROM record rc
  UNION ALL
  SELECT NULL::text, 'head'::text, NULL::text, NULL::text, NULL::text, NULL::integer, NULL::text, NULL::integer,
         NULL::numeric, (SELECT count(*)::integer FROM public.forward_log_entries), NULL::text,
         encode(e.entry_hash, 'hex')
    FROM public.forward_log_entries e
   WHERE NOT EXISTS (SELECT 1 FROM public.forward_log_entries n WHERE n.prev_hash = e.entry_hash);
END;
$$;
