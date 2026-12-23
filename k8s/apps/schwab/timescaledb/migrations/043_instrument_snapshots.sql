-- instrument_snapshots: Schwab's fundamental snapshot of a symbol (/instruments, projection fundamental),
-- one row per symbol and session day, from go-schwab-feed's `feed instruments`
-- (market.instrument.<symbol>, market-data phase 43a). About 5,400 rows a day: the price universe and the
-- watchlist. Schwab serves the current values only, so a day not recorded is lost.
--
-- Every field Schwab sends is in raw. The typed columns are the ones that held a value for at least one of
-- the 5,404 stocks asked on 2026-12-22. Ten more were 0 for every stock and have no column:
-- divGrowthRate3Year, epsChange, epsChangeYear, interestCoverage, revChangeIn, shortIntDayToCover,
-- shortIntToFloat, vol10DayAvg, vol1DayAvg, vol3MonthAvg. Short interest is FINRA's (finra_short_interest).
--
-- Numbers are double precision, as Schwab sends them, except dividend_freq and the four average volumes, which
-- are bigint (a fraction or a negative is NULL). raw keeps the digits it sent.
-- quote_fundamentals (026) is another thing: the quote's own 17 fields, on change, for the watched symbols.
--
-- The primary key keeps the first snapshot of a day; a run repeated that day adds what the first one lacked.
-- IF NOT EXISTS, so the file can run again (the migration suite replays migrations after clearing the ledger).
-- Deploy go-market-store's phase-43a release after this file and go-schwab-feed's after that.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.instrument_snapshots (
  source        text        NOT NULL,   -- the registration
  symbol        text        NOT NULL,   -- as the listing snapshot writes it (BRK.B)
  snapshot_date date        NOT NULL,   -- the New York date the feed asked on, not the date of the values
  observed_at   timestamptz NOT NULL,   -- the feed's envelope time: when it published the message
  received_at   timestamptz NOT NULL,   -- when go-market-store handled the message
  cusip         text,
  description   text,
  exchange      text,
  asset_type    text,
  high_52_week           double precision,
  low_52_week            double precision,
  beta                   double precision,
  market_cap             double precision,
  market_cap_float       double precision,
  shares_outstanding     double precision,
  book_value_per_share   double precision,
  eps                    double precision,
  eps_ttm                double precision,
  eps_change_percent_ttm double precision,
  rev_change_year        double precision,
  rev_change_ttm         double precision,
  pe_ratio               double precision,
  peg_ratio              double precision,
  pb_ratio               double precision,
  pr_ratio               double precision,
  pcf_ratio              double precision,
  gross_margin_ttm       double precision,
  gross_margin_mrq       double precision,
  net_profit_margin_ttm  double precision,
  net_profit_margin_mrq  double precision,
  operating_margin_ttm   double precision,
  operating_margin_mrq   double precision,
  return_on_equity       double precision,
  return_on_assets       double precision,
  return_on_investment   double precision,
  quick_ratio            double precision,
  current_ratio          double precision,
  total_debt_to_capital  double precision,
  total_debt_to_equity   double precision,
  lt_debt_to_equity      double precision,
  dividend_amount        double precision,
  dividend_yield         double precision,
  dividend_pay_amount    double precision,
  dividend_freq          bigint,
  dividend_date          date,
  dividend_pay_date      date,
  next_dividend_date     date,
  next_dividend_pay_date date,
  declaration_date       date,
  corpaction_date        date,
  avg_1_day_volume       bigint,
  avg_10_days_volume     bigint,
  avg_3_month_volume     bigint,
  dtn_volume             bigint,
  fund_leverage_factor   double precision,
  raw           jsonb       NOT NULL,   -- the instrument as Schwab sent it, every field
  PRIMARY KEY (source, symbol, snapshot_date)
);

-- Held to the end, so the name stays with the table the check below reads.
LOCK TABLE public.instrument_snapshots IN ACCESS EXCLUSIVE MODE;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace
     AND r.rolname <> current_user
     AND c.relname = 'instrument_snapshots';
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
  -- The store's insert needs this key for its ON CONFLICT.
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                  WHERE conrelid = 'public.instrument_snapshots'::regclass AND contype = 'p'
                    AND pg_get_constraintdef(oid) = 'PRIMARY KEY (source, symbol, snapshot_date)') THEN
    RAISE EXCEPTION 'instrument_snapshots is there without the primary key (source, symbol, snapshot_date)';
  END IF;
END $$;

-- One day across all symbols: the feed's count of what was stored, and a reader's cross-section.
CREATE INDEX IF NOT EXISTS instrument_snapshots_date_idx ON public.instrument_snapshots (snapshot_date, symbol);

-- 020's default privileges give the store every write and grafana SELECT; the store only appends.
REVOKE UPDATE, DELETE ON public.instrument_snapshots FROM marketstore;
-- `feed instruments` counts the day's rows before it calls a run done.
GRANT SELECT ON public.instrument_snapshots TO pricereader;

COMMENT ON TABLE public.instrument_snapshots IS
'Used for: features and context from Schwab''s per-symbol fundamentals (market cap, float, margins, ratios, dividend dates); no reader yet.
Schwab''s /instruments answer for a symbol, one row per symbol and session day; append-only, the first snapshot of a day is kept. No row was readable before its received_at. snapshot_date is the day we asked, not the date of the values: on the evening of 2026-12-22 market_cap was at 2026-12-18''s close and pe_ratio at 2026-12-21''s. Values as Schwab sent them: 0 is its "none", and some are its own (BRK.B''s per-share figures are Class A''s).';
COMMENT ON COLUMN public.instrument_snapshots.source IS 'the Schwab registration';
COMMENT ON COLUMN public.instrument_snapshots.symbol IS 'the symbol as the listing snapshot writes it (BRK.B)';
COMMENT ON COLUMN public.instrument_snapshots.snapshot_date IS 'the New York date the feed asked Schwab on; the values are older';
COMMENT ON COLUMN public.instrument_snapshots.observed_at IS 'when go-schwab-feed published the message, within minutes of the answer';
COMMENT ON COLUMN public.instrument_snapshots.received_at IS 'when go-market-store handled the message, just before its insert committed: a reader could see the row moments later, or after a database outage much later than observed_at';
COMMENT ON COLUMN public.instrument_snapshots.cusip IS 'CUSIP as sent';
COMMENT ON COLUMN public.instrument_snapshots.description IS 'the security''s name as Schwab writes it';
COMMENT ON COLUMN public.instrument_snapshots.exchange IS 'the exchange as Schwab names it (NASDAQ, NYSE Arca)';
COMMENT ON COLUMN public.instrument_snapshots.asset_type IS 'Schwab''s assetType (EQUITY, ETF)';
COMMENT ON COLUMN public.instrument_snapshots.high_52_week IS 'fundamental.high52: highest price of the last 52 weeks, dollars a share';
COMMENT ON COLUMN public.instrument_snapshots.low_52_week IS 'fundamental.low52: lowest price of the last 52 weeks, dollars a share';
COMMENT ON COLUMN public.instrument_snapshots.beta IS 'fundamental.beta: Schwab''s beta; the window and the index are not stated';
COMMENT ON COLUMN public.instrument_snapshots.market_cap IS 'fundamental.marketCap: market capitalisation, dollars, at a price one or two sessions old (measured 2026-12-22); the whole company''s where it has several classes of share (BRK.B)';
COMMENT ON COLUMN public.instrument_snapshots.market_cap_float IS 'fundamental.marketCapFloat: shares in the float, not dollars, whatever its name (AAPL 2026-12-22: 14.5 billion beside 14.53 billion shares outstanding); 0 when Schwab has none';
COMMENT ON COLUMN public.instrument_snapshots.shares_outstanding IS 'fundamental.sharesOutstanding: shares outstanding; for a company with several classes, not a count that market_cap divided by a price gives (BRK.B)';
COMMENT ON COLUMN public.instrument_snapshots.book_value_per_share IS 'fundamental.bookValuePerShare: book value, dollars a share';
COMMENT ON COLUMN public.instrument_snapshots.eps IS 'fundamental.eps: earnings a share as sent, dollars; which period is not stated (it differs from epsTTM)';
COMMENT ON COLUMN public.instrument_snapshots.eps_ttm IS 'fundamental.epsTTM: earnings a share, trailing twelve months, dollars; for BRK.B Class A''s';
COMMENT ON COLUMN public.instrument_snapshots.eps_change_percent_ttm IS 'fundamental.epsChangePercentTTM: change of epsTTM, percent';
COMMENT ON COLUMN public.instrument_snapshots.rev_change_year IS 'fundamental.revChangeYear: change of yearly revenue, percent';
COMMENT ON COLUMN public.instrument_snapshots.rev_change_ttm IS 'fundamental.revChangeTTM: change of trailing twelve months revenue, percent';
COMMENT ON COLUMN public.instrument_snapshots.pe_ratio IS 'fundamental.peRatio: price to epsTTM; negative for a loss';
COMMENT ON COLUMN public.instrument_snapshots.peg_ratio IS 'fundamental.pegRatio: P/E to growth';
COMMENT ON COLUMN public.instrument_snapshots.pb_ratio IS 'fundamental.pbRatio: price to book';
COMMENT ON COLUMN public.instrument_snapshots.pr_ratio IS 'fundamental.prRatio: price to revenue';
COMMENT ON COLUMN public.instrument_snapshots.pcf_ratio IS 'fundamental.pcfRatio: price to cash flow';
COMMENT ON COLUMN public.instrument_snapshots.gross_margin_ttm IS 'fundamental.grossMarginTTM: gross margin, percent, trailing twelve months';
COMMENT ON COLUMN public.instrument_snapshots.gross_margin_mrq IS 'fundamental.grossMarginMRQ: gross margin, percent, most recent quarter';
COMMENT ON COLUMN public.instrument_snapshots.net_profit_margin_ttm IS 'fundamental.netProfitMarginTTM: net profit margin, percent, trailing twelve months';
COMMENT ON COLUMN public.instrument_snapshots.net_profit_margin_mrq IS 'fundamental.netProfitMarginMRQ: net profit margin, percent, most recent quarter';
COMMENT ON COLUMN public.instrument_snapshots.operating_margin_ttm IS 'fundamental.operatingMarginTTM: operating margin, percent, trailing twelve months';
COMMENT ON COLUMN public.instrument_snapshots.operating_margin_mrq IS 'fundamental.operatingMarginMRQ: operating margin, percent, most recent quarter';
COMMENT ON COLUMN public.instrument_snapshots.return_on_equity IS 'fundamental.returnOnEquity: return on equity, percent';
COMMENT ON COLUMN public.instrument_snapshots.return_on_assets IS 'fundamental.returnOnAssets: return on assets, percent';
COMMENT ON COLUMN public.instrument_snapshots.return_on_investment IS 'fundamental.returnOnInvestment: return on investment, percent';
COMMENT ON COLUMN public.instrument_snapshots.quick_ratio IS 'fundamental.quickRatio: quick ratio';
COMMENT ON COLUMN public.instrument_snapshots.current_ratio IS 'fundamental.currentRatio: current ratio';
COMMENT ON COLUMN public.instrument_snapshots.total_debt_to_capital IS 'fundamental.totalDebtToCapital: total debt to capital, percent';
COMMENT ON COLUMN public.instrument_snapshots.total_debt_to_equity IS 'fundamental.totalDebtToEquity: total debt to equity, percent';
COMMENT ON COLUMN public.instrument_snapshots.lt_debt_to_equity IS 'fundamental.ltDebtToEquity: long-term debt to equity, percent';
COMMENT ON COLUMN public.instrument_snapshots.dividend_amount IS 'fundamental.dividendAmount: dividends a year, dollars a share';
COMMENT ON COLUMN public.instrument_snapshots.dividend_yield IS 'fundamental.dividendYield: dividend yield, percent';
COMMENT ON COLUMN public.instrument_snapshots.dividend_pay_amount IS 'fundamental.dividendPayAmount: one payment, dollars a share';
COMMENT ON COLUMN public.instrument_snapshots.dividend_freq IS 'fundamental.dividendFreq: payments a year; 0 for none';
COMMENT ON COLUMN public.instrument_snapshots.dividend_date IS 'fundamental.dividendDate: Schwab''s dividendDate, taken to be the last ex-dividend date (it precedes dividendPayDate; not confirmed)';
COMMENT ON COLUMN public.instrument_snapshots.dividend_pay_date IS 'fundamental.dividendPayDate: the last payment date';
COMMENT ON COLUMN public.instrument_snapshots.next_dividend_date IS 'fundamental.nextDividendDate: Schwab''s nextDividendDate, taken to be the next ex-dividend date (an estimate until declared; not confirmed)';
COMMENT ON COLUMN public.instrument_snapshots.next_dividend_pay_date IS 'fundamental.nextDividendPayDate: the next payment date (an estimate until declared)';
COMMENT ON COLUMN public.instrument_snapshots.declaration_date IS 'fundamental.declarationDate: when the last dividend was declared';
COMMENT ON COLUMN public.instrument_snapshots.corpaction_date IS 'fundamental.corpactionDate: date of a corporate action; which action is not stated';
COMMENT ON COLUMN public.instrument_snapshots.avg_1_day_volume IS 'fundamental.avg1DayVolume: average volume, 1 day, shares; Schwab''s window is not stated';
COMMENT ON COLUMN public.instrument_snapshots.avg_10_days_volume IS 'fundamental.avg10DaysVolume: average daily volume over 10 days, shares';
COMMENT ON COLUMN public.instrument_snapshots.avg_3_month_volume IS 'fundamental.avg3MonthVolume: average daily volume over 3 months, shares';
COMMENT ON COLUMN public.instrument_snapshots.dtn_volume IS 'fundamental.dtnVolume: a day''s volume, shares (NVDA on 2026-12-22: that of 2026-12-18)';
COMMENT ON COLUMN public.instrument_snapshots.fund_leverage_factor IS 'fundamental.fundLeverageFactor: a fund''s leverage, percent (100 for SPY); 0 for a company';
COMMENT ON COLUMN public.instrument_snapshots.raw IS 'the instrument as Schwab sent it, every field, those without a column included';
