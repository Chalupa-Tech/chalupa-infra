-- The checks after each Sharadar pull (data-estate phase 3zo; py-ranking-rig scripts/sharadar_checks/recurring.py): the
-- readiness invariants and the two-pull comparison. 039's rules stand unchanged for its three checks, and the two new ones have
-- their own branch: a row of these is unit `days`, and its population is rows of one table's year, of `securities` securities (10 or more).
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- Every rule is made again under its name in this one transaction, so a second run ends the same. A lost ledger over rows of
-- `invariants` or `pulls` stops at 039, whose narrower list they break: 039 is applied and cannot be edited, so record it in
-- migrations.schema_migrations by hand and run again.
-- squawk-ignore ban-drop-constraint
ALTER TABLE derived.sharadar_checks DROP CONSTRAINT IF EXISTS sharadar_checks_words;
-- squawk-ignore constraint-missing-not-valid
ALTER TABLE derived.sharadar_checks ADD CONSTRAINT sharadar_checks_words CHECK (
    CASE
      WHEN check_name IN ('types', 'sp500', 'prices') THEN
        jsonb_typeof(grouping) = 'object'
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
        ELSE false END
      WHEN check_name IN ('invariants', 'pulls') THEN
        unit = 'days' AND jsonb_typeof(grouping) = 'object'
        AND CASE check_name
              WHEN 'invariants' THEN measure IN ('duplicate_keys', 'nonpositive_price', 'high_below_low', 'no_known_at')
                                     AND grouping - ARRAY['table', 'year'] = '{}'
                                     AND (measure NOT IN ('nonpositive_price', 'high_below_low')
                                          OR coalesce(grouping ->> 'table' IN ('stocks', 'funds'), false))
              ELSE measure IN ('rows_added', 'rows_retired', 'rows_reversioned', 'rows_silent')
                   AND grouping - ARRAY['table', 'year', 'kind'] = '{}'
                   -- A re-versioned row always has its kind, and no other count does. Only a table with `lastupdated`
                   -- can show a silent restatement.
                   AND (grouping ? 'kind') = (measure = 'rows_reversioned')
                   AND (measure <> 'rows_silent'
                        OR coalesce(grouping ->> 'table' IN ('stocks', 'funds', 'daily', 'fundamentals'), false)) END
        AND coalesce(grouping ->> 'table' IN ('stocks', 'funds', 'daily', 'fundamentals', 'insiders', 'events'), false)
        AND coalesce(jsonb_typeof(grouping -> 'year') = 'string' AND grouping ->> 'year' ~ '^(19|20)[0-9][0-9]$', false)
        AND coalesce(grouping ->> 'kind' = 'other'
                     OR (grouping ->> 'kind' IN ('price', 'volume') AND grouping ->> 'table' IN ('stocks', 'funds')), NOT grouping ? 'kind')
      ELSE false END);
