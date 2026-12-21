-- The day-by-day price comparison with Sharadar (data-estate phase 3m, stage 2; the table and the login are 038's).
--
-- derived.sharadar_checks takes a second kind of row. A row of unit `securities` is as before: population is how many
-- securities it is over. A row of unit `days` counts stock-days, or changes of level of stocks: population is the days
-- (or changes) it is a part of, and `securities` how many stocks those are of, 10 or more. Ten days of one stock are one stock.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

ALTER TABLE derived.sharadar_checks ADD COLUMN IF NOT EXISTS unit text NOT NULL DEFAULT 'securities';
ALTER TABLE derived.sharadar_checks ADD COLUMN IF NOT EXISTS securities bigint;

-- Every rule is dropped and made again under its name, in this one transaction, so a second run ends the same. The rows already
-- there are checked: 161 of them (2026-12-21), so the scan and the lock the lint warns of cost nothing.
-- squawk-ignore ban-drop-constraint
ALTER TABLE derived.sharadar_checks DROP CONSTRAINT IF EXISTS sharadar_checks_population;
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE derived.sharadar_checks ADD CONSTRAINT sharadar_checks_population CHECK (
    CASE unit
      WHEN 'securities' THEN population BETWEEN 10 AND 99999 AND securities IS NULL
      -- Every stock has a day or more. About 40 million is all we hold (2026-12).
      WHEN 'days' THEN securities IS NOT NULL AND securities BETWEEN 10 AND 99999 AND population BETWEEN securities AND 1000000000
      ELSE false END);
-- Every text but the commit is one of these words, a month or a year: no ticker or name can be written. They are py-ranking-rig
-- scripts/sharadar_reconcile/compare.py's VOCABULARY, DAY_VOCABULARY and measures: a new word is a migration.
-- squawk-ignore ban-drop-constraint
ALTER TABLE derived.sharadar_checks DROP CONSTRAINT IF EXISTS sharadar_checks_words;
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE derived.sharadar_checks ADD CONSTRAINT sharadar_checks_words CHECK (
    check_name IN ('types', 'sp500', 'prices') AND jsonb_typeof(grouping) = 'object'
    AND CASE unit
      WHEN 'securities' THEN
        measure IN ('listed', 'joined', 'ambiguous', 'pair', 'type_differs', 'ours_only', 'sharadar_only', 'sharadar_ambiguous',
                    'on_both', 'watchlist_not_compared', 'covered', 'below_zero')
        AND grouping - ARRAY['types', 'ours', 'category', 'exchange', 'status', 'year', 'withheld'] = '{}'
        AND coalesce(grouping -> 'withheld' IN ('true', '"exchange"', '"status"'), NOT grouping ? 'withheld')
        AND coalesce(grouping ->> 'types' IN ('live', 'proposed'), NOT grouping ? 'types')
        AND coalesce(grouping ->> 'ours' IN ('common', 'preferred', 'warrant', 'unit', 'right', 'adr', 'etf', 'fund', 'bdc', 'other', 'unknown'), NOT grouping ? 'ours')
        AND coalesce(grouping ->> 'exchange' IN ('NYSE', 'NASDAQ', 'NYSEMKT', 'NYSEARCA', 'BATS', 'OTC', 'unknown'), NOT grouping ? 'exchange')
        AND coalesce(grouping ->> 'status' IN ('listed', 'delisted', 'unknown'), NOT grouping ? 'status')
        AND coalesce(jsonb_typeof(grouping -> 'year') = 'string' AND grouping ->> 'year' ~ '^(199[89]|20[0-9][0-9])$', NOT grouping ? 'year')
        AND coalesce(grouping ->> 'category' IN (
                               'Domestic Common Stock', 'Domestic Common Stock Primary Class',
                               'Domestic Common Stock Secondary Class', 'Domestic Common Stock Warrant',
                               'Domestic Preferred Stock', 'Canadian Common Stock',
                               'Canadian Common Stock Primary Class', 'Canadian Common Stock Secondary Class',
                               'Canadian Common Stock Warrant', 'Canadian Preferred Stock', 'ADR Common Stock',
                               'ADR Common Stock Primary Class', 'ADR Common Stock Secondary Class',
                               'ADR Common Stock Warrant', 'ADR Preferred Stock', 'ETF', 'CEF', 'ETN', 'ETD',
                               'ETMF', 'unknown'), NOT grouping ? 'category')
      WHEN 'days' THEN
        measure IN ('stock_days', 'volume_days', 'price_changes')
        AND grouping - ARRAY['month', 'class', 'band', 'volume', 'cause', 'explained', 'withheld'] = '{}'
        AND coalesce(grouping -> 'withheld' IN ('"month"', '"band"', '"volume"'), NOT grouping ? 'withheld')
        AND coalesce(grouping ->> 'month' ~ '^(19|20)[0-9][0-9]-(0[1-9]|1[0-2])$', NOT grouping ? 'month')
        AND coalesce(grouping ->> 'class' IN ('equal', 'explained', 'rebased', 'unexplained_step', 'unexplained_day', 'only_ours',
                               'only_sharadar', 'before_ours', 'after_ours', 'ambiguous', 'no_close', 'disagrees', 'claimed_by_two_symbols'), NOT grouping ? 'class')
        AND coalesce(grouping ->> 'band' IN ('under_1', '1_to_5', '5_to_20', '20_plus', 'unknown'), NOT grouping ? 'band')
        AND coalesce(grouping ->> 'volume' IN ('within_1pct', 'within_5pct', 'within_25pct', 'further_apart', 'unknown'), NOT grouping ? 'volume')
        AND coalesce(grouping ->> 'cause' IN ('dividend', 'spinoffdividend', 'split', 'several_actions', 'temporary_split_gap', 'with_split',
                               'with_action', 'split_nearby', 'action_nearby', 'no_action', 'conflicting_amounts', 'ambiguous_match',
                               'newest_level'), NOT grouping ? 'cause')
        AND coalesce(grouping -> 'explained' IN ('true', 'false'), NOT grouping ? 'explained')
      ELSE false END);

GRANT INSERT (unit, securities) ON derived.sharadar_checks TO sharadar_compare;

-- Our side of it: public.price_series(symbol, as of) reads the first two as its caller, and the view says which symbols there are.
-- Schwab's prices, nothing about an account.
GRANT SELECT ON public.price_daily, public.price_fetches, public.price_fetches_complete TO sharadar_compare;
