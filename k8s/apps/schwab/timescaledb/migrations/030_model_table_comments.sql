-- Comments on every table, view and column the ranking model reads (data-estate phase 1zj; chalupa-brain
-- data-estate brief 2026-12-model-data-readiness, section 3).
--
-- The relations are the ones rig_reader may read (016), the table behind the run view, and FINRA's short
-- interest, the next input. The first line of a table's comment says what the dataset is used for: the
-- schema pages (docs/schema/market, made by tbls) and the inventory (data-contracts/INVENTORY.md) both
-- read it from there. A comment holds no vendor's values.
--
-- Comments only: no row, column, grant or trigger changes. COMMENT takes a lock that lets reads and
-- writes go on. A later change to one of these relations comments its new columns in its own migration;
-- scripts/ci-tests/timescaledb-migrations-db-test.sh fails on a column without one.

SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

COMMENT ON TABLE public.price_daily IS
'Used for: the model''s labels (next month''s return), its price and volume inputs, and the size rule of the free universe.
Daily bars as delivered, one row per delivered version of a bar, from Schwab''s price history. Read adjusted prices through price_series(symbol, as_of), which chooses one complete fetch per symbol, and a price as it stood at a time (a price floor, dollar volume) through price_levels(symbol, as_of), never from this table; raw_daily rows (adjustment none) are read by their fetch.';
COMMENT ON COLUMN public.price_daily.source IS 'who delivered the bar: schwab';
COMMENT ON COLUMN public.price_daily.symbol IS 'the symbol as requested, in Nasdaq Trader''s form (BRK.B); a ticker can have belonged to another company earlier';
COMMENT ON COLUMN public.price_daily.trade_date IS 'the trading day, a New York date';
COMMENT ON COLUMN public.price_daily.open IS 'opening price on the row''s adjustment; NULL on some bars whose adjusted price is near zero';
COMMENT ON COLUMN public.price_daily.high IS 'highest price on the row''s adjustment; NULL on some bars whose adjusted price is near zero';
COMMENT ON COLUMN public.price_daily.low IS 'lowest price on the row''s adjustment; NULL on some bars whose adjusted price is near zero';
COMMENT ON COLUMN public.price_daily.close IS 'closing price on the row''s adjustment; split_special subtracts later special dividends, so an old close can be zero or negative';
COMMENT ON COLUMN public.price_daily.volume IS 'shares traded, adjusted for splits in an adjusted row; 0 on some days without a trade';
COMMENT ON COLUMN public.price_daily.adjustment IS 'what the source applied: none (raw_daily fetches only), split, split_dividend, or split_special (splits divided out, spin-offs by a ratio, special dividends subtracted, regular dividends not adjusted)';
COMMENT ON COLUMN public.price_daily.fetch_id IS 'the fetch that delivered the row (price_fetches); rows of a fetch that is not complete are never read';
COMMENT ON COLUMN public.price_daily.received_at IS 'when the loader received the response the row came from';
COMMENT ON COLUMN public.price_daily.assumed_known_at IS 'when the bar is taken as known on the backdated path: the trade date''s close in New York for a full fetch, received_at otherwise';
COMMENT ON COLUMN public.price_daily.row_hash IS 'sha256 of the delivered values, 32 bytes';
COMMENT ON COLUMN public.price_daily.vendor IS 'whose terms govern the row: free, or a licensed vendor''s name';
COMMENT ON COLUMN public.price_daily.subscription_id IS 'the subscription a licensed row came under, the unit a deletion works by; NULL for free rows';

COMMENT ON TABLE public.price_fetches IS
'Used for: saying which delivered version of a symbol''s prices is whole and when it became known.
The status log of each price fetch: one symbol''s full history, an append of new days to one, or one session''s unadjusted bars for the universe (raw_daily). One row per status change; nothing is updated. Read price_fetches_complete.';
COMMENT ON COLUMN public.price_fetches.status_id IS 'identity; orders the statuses of a fetch';
COMMENT ON COLUMN public.price_fetches.fetch_id IS 'the fetch; a retry is a new one';
COMMENT ON COLUMN public.price_fetches.source IS 'who was asked: schwab';
COMMENT ON COLUMN public.price_fetches.symbol IS 'the symbol fetched; NULL exactly for raw_daily, which covers the universe';
COMMENT ON COLUMN public.price_fetches.kind IS 'full (a symbol''s whole history), append (new days on a full fetch) or raw_daily (one session, unadjusted, every symbol)';
COMMENT ON COLUMN public.price_fetches.base_fetch_id IS 'the full fetch an append extends; set exactly for append';
COMMENT ON COLUMN public.price_fetches.first_date IS 'first trade date the loader declared; NULL for an empty full fetch; the session for raw_daily';
COMMENT ON COLUMN public.price_fetches.last_date IS 'last trade date the loader declared';
COMMENT ON COLUMN public.price_fetches.row_count IS 'rows the loader declared; a fetch completes only when its stored rows equal it';
COMMENT ON COLUMN public.price_fetches.status IS 'loading, complete or failed; complete and failed are final';
COMMENT ON COLUMN public.price_fetches.started_at IS 'when the loader began the fetch';
COMMENT ON COLUMN public.price_fetches.completed_at IS 'when the fetch completed, by the database''s clock: its rows are known from then; set on the complete row only';
COMMENT ON COLUMN public.price_fetches.recorded_at IS 'when this status row was written';
COMMENT ON COLUMN public.price_fetches.details IS 'why a fetch failed, the range requested, the stored counts; keys are not a fixed schema';

COMMENT ON VIEW public.price_fetches_complete IS
'Used for: choosing and pinning the price versions a model run reads.
The complete fetches of price_fetches. A symbol has several complete full fetches once its history was re-adjusted; the newest by completed_at is current.';
COMMENT ON COLUMN public.price_fetches_complete.fetch_id IS 'the fetch; a pin names these';
COMMENT ON COLUMN public.price_fetches_complete.source IS 'who was asked: schwab';
COMMENT ON COLUMN public.price_fetches_complete.symbol IS 'the symbol fetched; NULL exactly for raw_daily';
COMMENT ON COLUMN public.price_fetches_complete.kind IS 'full, append or raw_daily';
COMMENT ON COLUMN public.price_fetches_complete.base_fetch_id IS 'the full fetch an append extends';
COMMENT ON COLUMN public.price_fetches_complete.first_date IS 'first trade date held; the session for raw_daily';
COMMENT ON COLUMN public.price_fetches_complete.last_date IS 'last trade date held';
COMMENT ON COLUMN public.price_fetches_complete.row_count IS 'rows held, as declared and counted at completion';
COMMENT ON COLUMN public.price_fetches_complete.started_at IS 'when the loader began the fetch';
COMMENT ON COLUMN public.price_fetches_complete.completed_at IS 'when the fetch became whole: its rows are known from then';
COMMENT ON COLUMN public.price_fetches_complete.details IS 'the request and the stored counts; keys are not a fixed schema';

COMMENT ON TABLE public.corporate_actions IS
'Used for: adjusting unadjusted bars for splits, and valuing a delisted pick.
Corporate actions as known, one row each. Inferred rows come from a symbol''s new full fetch differing from its previous one; the operator enters a delisting''s consideration by hand (record_manual_action). Adjusted bars are never adjusted again.';
COMMENT ON COLUMN public.corporate_actions.action_id IS 'identity';
COMMENT ON COLUMN public.corporate_actions.source IS 'inferred (read off two fetches), manual (entered by the operator), later a vendor';
COMMENT ON COLUMN public.corporate_actions.symbol IS 'the symbol the action applies to, in Nasdaq Trader''s form';
COMMENT ON COLUMN public.corporate_actions.action IS 'split, dividend, delisting, symbol_change, merger, special_dividend or spinoff';
COMMENT ON COLUMN public.corporate_actions.effective_date IS 'the first day the action is in the price';
COMMENT ON COLUMN public.corporate_actions.ratio IS 'a split: new shares per old share; a spin-off: the factor on earlier prices; NULL otherwise';
COMMENT ON COLUMN public.corporate_actions.amount IS 'a dividend or special dividend: dollars per share; a delisting: the consideration per share';
COMMENT ON COLUMN public.corporate_actions.details IS 'what the row rests on: the two fetches and dates compared, or the filing';
COMMENT ON COLUMN public.corporate_actions.known_at IS 'when we first knew it; a read at an earlier time does not see it';
COMMENT ON COLUMN public.corporate_actions.row_hash IS 'sha256 of the action''s values, 32 bytes';
COMMENT ON COLUMN public.corporate_actions.vendor IS 'whose terms govern the row: free, or a licensed vendor''s name';
COMMENT ON COLUMN public.corporate_actions.subscription_id IS 'the subscription a licensed row came under; NULL for free rows';
COMMENT ON COLUMN public.corporate_actions.recorded_at IS 'when the row was written';

COMMENT ON TABLE public.listing_snapshots IS
'Used for: which stocks exist, and which are common stock on a main exchange (the free universe''s type filter), and matching a stock across sources.
Our own daily record of listed US securities, one row per security, source and attempt. Each source shows only today, so a day not recorded is lost. Read a complete run only (listing_snapshot_complete_runs, or listing_snapshots_latest).';
COMMENT ON COLUMN public.listing_snapshots.run_id IS 'the attempt: one poll of all three sources; a retry has a new id';
COMMENT ON COLUMN public.listing_snapshots.snapshot_date IS 'the New York date of the poll';
COMMENT ON COLUMN public.listing_snapshots.source IS 'nasdaqlisted, otherlisted or sec_company_tickers';
COMMENT ON COLUMN public.listing_snapshots.symbol IS 'the symbol as the source writes it: BRK.B in the exchange files, BRK-B in the SEC''s';
COMMENT ON COLUMN public.listing_snapshots.name IS 'the security''s name (exchange files) or the issuer''s (SEC)';
COMMENT ON COLUMN public.listing_snapshots.exchange IS 'the listing exchange; the otherlisted code is spelled out, the SEC''s is as delivered';
COMMENT ON COLUMN public.listing_snapshots.is_etf IS 'the exchange file''s fund flag; NULL from the SEC, which does not say';
COMMENT ON COLUMN public.listing_snapshots.is_test_issue IS 'the exchange file''s test-security flag; NULL from the SEC, which does not say';
COMMENT ON COLUMN public.listing_snapshots.cik IS 'the SEC''s company number; SEC rows only. One company can list several securities under one number';
COMMENT ON COLUMN public.listing_snapshots.security_class IS 'common, preferred, warrant, unit, right, adr or other, guessed from the name; other for every SEC row';
COMMENT ON COLUMN public.listing_snapshots.raw IS 'every field of the source''s row, as delivered';
COMMENT ON COLUMN public.listing_snapshots.received_at IS 'when the file the row came from was received';

COMMENT ON TABLE public.listing_snapshot_runs IS
'Used for: saying which day''s listing snapshot is whole and when it became known.
The status log of each listing attempt: loading, then complete or failed. One row per status change; nothing is updated. Read listing_snapshot_complete_runs.';
COMMENT ON COLUMN public.listing_snapshot_runs.status_id IS 'identity; orders the statuses of a run';
COMMENT ON COLUMN public.listing_snapshot_runs.run_id IS 'the attempt; a retry is a new one';
COMMENT ON COLUMN public.listing_snapshot_runs.snapshot_date IS 'the New York date of the poll';
COMMENT ON COLUMN public.listing_snapshot_runs.row_counts IS 'rows per source as the poller declared them; {} on the loading row';
COMMENT ON COLUMN public.listing_snapshot_runs.status IS 'loading, complete or failed';
COMMENT ON COLUMN public.listing_snapshot_runs.completed_at IS 'when the run completed, by the database''s clock; set on the complete row only';
COMMENT ON COLUMN public.listing_snapshot_runs.recorded_at IS 'when this status row was written';
COMMENT ON COLUMN public.listing_snapshot_runs.details IS 'why a run failed, the stored counts, each source file''s own time; keys are not a fixed schema';

COMMENT ON VIEW public.listing_snapshot_complete_runs IS
'Used for: choosing and pinning the listing snapshot a model run reads.
The complete attempts of listing_snapshot_runs. A date can have more than one; the newest by completed_at counts.';
COMMENT ON COLUMN public.listing_snapshot_complete_runs.run_id IS 'the attempt; a pin names it';
COMMENT ON COLUMN public.listing_snapshot_complete_runs.snapshot_date IS 'the New York date of the poll';
COMMENT ON COLUMN public.listing_snapshot_complete_runs.row_counts IS 'rows per source, as declared and counted at completion';
COMMENT ON COLUMN public.listing_snapshot_complete_runs.completed_at IS 'when the run became whole: its rows are known from then';
COMMENT ON COLUMN public.listing_snapshot_complete_runs.details IS 'the stored counts and each source file''s own time; keys are not a fixed schema';

COMMENT ON VIEW public.listing_snapshots_latest IS
'Used for: looking up by hand which securities were listed on a recorded date; no model run reads it.
The rows of each date''s newest complete run. A read as of an earlier time takes a run from listing_snapshot_complete_runs instead.';
COMMENT ON COLUMN public.listing_snapshots_latest.run_id IS 'the date''s newest complete attempt';
COMMENT ON COLUMN public.listing_snapshots_latest.snapshot_date IS 'the New York date of the poll';
COMMENT ON COLUMN public.listing_snapshots_latest.source IS 'nasdaqlisted, otherlisted or sec_company_tickers';
COMMENT ON COLUMN public.listing_snapshots_latest.symbol IS 'the symbol as the source writes it';
COMMENT ON COLUMN public.listing_snapshots_latest.name IS 'the security''s name (exchange files) or the issuer''s (SEC)';
COMMENT ON COLUMN public.listing_snapshots_latest.exchange IS 'the listing exchange';
COMMENT ON COLUMN public.listing_snapshots_latest.is_etf IS 'the exchange file''s fund flag; NULL from the SEC';
COMMENT ON COLUMN public.listing_snapshots_latest.is_test_issue IS 'the exchange file''s test-security flag; NULL from the SEC';
COMMENT ON COLUMN public.listing_snapshots_latest.cik IS 'the SEC''s company number; SEC rows only';
COMMENT ON COLUMN public.listing_snapshots_latest.security_class IS 'common, preferred, warrant, unit, right, adr or other, guessed from the name';
COMMENT ON COLUMN public.listing_snapshots_latest.raw IS 'every field of the source''s row, as delivered';
COMMENT ON COLUMN public.listing_snapshots_latest.received_at IS 'when the file the row came from was received';

COMMENT ON TABLE public.finra_short_interest IS
'Used for: short-interest inputs, the round after the price-only model; nothing reads it yet.
FINRA''s twice-monthly consolidated short interest per symbol, every version of every row kept. Read a point in time with received_at <= t and the newest version per settlement date and symbol.';
COMMENT ON COLUMN public.finra_short_interest.settlement_date IS 'the date the positions were held, published about two weeks later';
COMMENT ON COLUMN public.finra_short_interest.symbol IS 'symbolCode as FINRA writes it, without punctuation (BRKB)';
COMMENT ON COLUMN public.finra_short_interest.current_short_position IS 'shares sold short on the settlement date';
COMMENT ON COLUMN public.finra_short_interest.previous_short_position IS 'shares sold short on the settlement date before';
COMMENT ON COLUMN public.finra_short_interest.avg_daily_volume IS 'average shares traded a day over the period, as FINRA computes it';
COMMENT ON COLUMN public.finra_short_interest.days_to_cover IS 'the short position over the average daily volume, as FINRA computes it';
COMMENT ON COLUMN public.finra_short_interest.revision_flag IS 'FINRA''s mark of a revised row; NULL when it sent none';
COMMENT ON COLUMN public.finra_short_interest.change_percent IS 'change from the previous position, in percent, as FINRA computes it';
COMMENT ON COLUMN public.finra_short_interest.row_hash IS 'sha256 of the eight values, 64 hex characters; a revised row has another';
COMMENT ON COLUMN public.finra_short_interest.received_at IS 'when this version first reached us: the history was first pulled in December 2026, long after it was published';
COMMENT ON COLUMN public.finra_short_interest.source IS 'finra.otcMarket.consolidatedShortInterest';

COMMENT ON VIEW public.finra_short_interest_latest IS
'Used for: looking up short interest as it stands now; a model reads the table as of a time.
The newest version of each settlement date and symbol of finra_short_interest.';
COMMENT ON COLUMN public.finra_short_interest_latest.settlement_date IS 'the date the positions were held';
COMMENT ON COLUMN public.finra_short_interest_latest.symbol IS 'symbolCode as FINRA writes it, without punctuation';
COMMENT ON COLUMN public.finra_short_interest_latest.current_short_position IS 'shares sold short on the settlement date';
COMMENT ON COLUMN public.finra_short_interest_latest.previous_short_position IS 'shares sold short on the settlement date before';
COMMENT ON COLUMN public.finra_short_interest_latest.avg_daily_volume IS 'average shares traded a day over the period';
COMMENT ON COLUMN public.finra_short_interest_latest.days_to_cover IS 'the short position over the average daily volume';
COMMENT ON COLUMN public.finra_short_interest_latest.revision_flag IS 'FINRA''s mark of a revised row; NULL when it sent none';
COMMENT ON COLUMN public.finra_short_interest_latest.change_percent IS 'change from the previous position, in percent';
COMMENT ON COLUMN public.finra_short_interest_latest.row_hash IS 'sha256 of the eight values, 64 hex characters';
COMMENT ON COLUMN public.finra_short_interest_latest.received_at IS 'when this version first reached us';
COMMENT ON COLUMN public.finra_short_interest_latest.source IS 'finra.otcMarket.consolidatedShortInterest';
