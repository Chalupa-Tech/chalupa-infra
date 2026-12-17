-- What go-schwab-feed drops of Schwab's account and quote responses, kept (market-data phase 20).
-- go-market-store writes all three; deploy it after this file and before the feed release that
-- publishes the fields, since a field the store does not read is dropped without an error.
--
-- account_snapshots: the account's three balance blocks as published (jsonb, Schwab's names, a value
-- Schwab did not send is null), the account flags, and typed columns for the values an alert reads.
-- About 96 rows a day; the blocks add about 4 kB a row, so about 2.7 MB a week.
-- quotes: the previous close and Schwab's extended and regular blocks, one column each. Nullable with no
-- default, so compressed chunks are not rewritten; earlier rows read NULL.
-- quote_fundamentals: a quote's fundamental block, one row per market.fundamental message (the feed sends
-- one when the block changes and one a New York day per symbol, about 31 rows a day).
--
-- Values are stored as Schwab sent them; nothing is derived (which of two cash figures is settled is
-- Schwab's to say). A 0 in a fundamental is Schwab's "none".
-- IF NOT EXISTS, so the file can run again on a database that has its columns and table (the migration
-- suite replays migrations after clearing the ledger). Names resolve in pg_catalog only, as 024.
SET LOCAL search_path = pg_catalog, pg_temp;

-- An ACCESS EXCLUSIVE lock on quotes queues every later reader and writer behind it: give up quickly,
-- record nothing, and let the next sync retry (as 007).
SET LOCAL lock_timeout = '3s';

ALTER TABLE public.account_snapshots
  ADD COLUMN IF NOT EXISTS account_type                       text,
  ADD COLUMN IF NOT EXISTS round_trips                        bigint,
  ADD COLUMN IF NOT EXISTS is_day_trader                      boolean,
  ADD COLUMN IF NOT EXISTS is_closing_only_restricted         boolean,
  ADD COLUMN IF NOT EXISTS pfcb_flag                          boolean,
  ADD COLUMN IF NOT EXISTS is_portfolio_margin                boolean,
  ADD COLUMN IF NOT EXISTS is_intraday_margin                 boolean,
  ADD COLUMN IF NOT EXISTS initial_is_in_call                 boolean,
  ADD COLUMN IF NOT EXISTS current_is_in_call                 boolean,
  ADD COLUMN IF NOT EXISTS projected_is_in_call               boolean,
  ADD COLUMN IF NOT EXISTS current_maintenance_call           double precision,
  ADD COLUMN IF NOT EXISTS current_reg_t_call                 double precision,
  ADD COLUMN IF NOT EXISTS current_cash_balance               double precision,
  ADD COLUMN IF NOT EXISTS current_liquidation_value          double precision,
  ADD COLUMN IF NOT EXISTS current_pending_deposits           double precision,
  ADD COLUMN IF NOT EXISTS initial_cash_available_for_trading double precision,
  ADD COLUMN IF NOT EXISTS initial_balances                   jsonb,
  ADD COLUMN IF NOT EXISTS current_balances                   jsonb,
  ADD COLUMN IF NOT EXISTS projected_balances                 jsonb,
  ADD COLUMN IF NOT EXISTS aggregated_balance                 jsonb;

COMMENT ON COLUMN public.account_snapshots.account_type IS 'securitiesAccount.type: MARGIN or CASH';
COMMENT ON COLUMN public.account_snapshots.round_trips IS 'securitiesAccount.roundTrips';
COMMENT ON COLUMN public.account_snapshots.initial_is_in_call IS 'initialBalances.isInCall (start of day)';
COMMENT ON COLUMN public.account_snapshots.current_is_in_call IS 'currentBalances.isInCall; not sent for this account on 2026-12-13';
COMMENT ON COLUMN public.account_snapshots.projected_is_in_call IS 'projectedBalances.isInCall';
COMMENT ON COLUMN public.account_snapshots.current_maintenance_call IS 'currentBalances.maintenanceCall';
COMMENT ON COLUMN public.account_snapshots.current_reg_t_call IS 'currentBalances.regTCall';
COMMENT ON COLUMN public.account_snapshots.current_cash_balance IS 'currentBalances.cashBalance';
COMMENT ON COLUMN public.account_snapshots.current_liquidation_value IS 'currentBalances.liquidationValue';
COMMENT ON COLUMN public.account_snapshots.current_pending_deposits IS 'currentBalances.pendingDeposits';
COMMENT ON COLUMN public.account_snapshots.initial_cash_available_for_trading IS 'initialBalances.cashAvailableForTrading (start of day; the only block that sends it for a margin account)';
COMMENT ON COLUMN public.account_snapshots.initial_balances IS 'initialBalances as published: every field of Schwab''s margin and cash balance blocks, under Schwab''s names, null when not sent';
COMMENT ON COLUMN public.account_snapshots.current_balances IS 'currentBalances as published, as initial_balances';
COMMENT ON COLUMN public.account_snapshots.projected_balances IS 'projectedBalances as published, as initial_balances';
COMMENT ON COLUMN public.account_snapshots.aggregated_balance IS 'aggregatedBalance as published: balances across the accounts the login reaches';

-- One column a statement: TimescaleDB takes ADD COLUMN on a hypertable with compression, one at a time.
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS close_price double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_bid double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_bid_size bigint;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_ask double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_ask_size bigint;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_last_price double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_last_size bigint;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_mark double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_total_volume double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_quote_time timestamptz;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS ext_trade_time timestamptz;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS reg_last_price double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS reg_last_size bigint;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS reg_net_change double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS reg_percent_change double precision;
ALTER TABLE public.quotes ADD COLUMN IF NOT EXISTS reg_trade_time timestamptz;

COMMENT ON COLUMN public.quotes.close_price IS 'quote.closePrice: the previous session''s close';
COMMENT ON COLUMN public.quotes.ext_bid IS 'extended.bidPrice; the ext_ columns are Schwab''s extended block (equities), live about 20 hours a day';
COMMENT ON COLUMN public.quotes.ext_quote_time IS 'extended.quoteTime (sent as Unix milliseconds)';
COMMENT ON COLUMN public.quotes.ext_trade_time IS 'extended.tradeTime (sent as Unix milliseconds)';
COMMENT ON COLUMN public.quotes.ext_total_volume IS 'extended.totalVolume, as Schwab sends it (a decimal number)';
COMMENT ON COLUMN public.quotes.reg_last_price IS 'regular.regularMarketLastPrice; the reg_ columns are Schwab''s regular block (equities and options)';
COMMENT ON COLUMN public.quotes.reg_percent_change IS 'regular.regularMarketPercentChange, in percent as Schwab sends it';
COMMENT ON COLUMN public.quotes.reg_trade_time IS 'regular.regularMarketTradeTime (sent as Unix milliseconds)';

CREATE TABLE IF NOT EXISTS public.quote_fundamentals (
  source               text        NOT NULL,   -- the registration
  symbol               text        NOT NULL,
  observed_at          timestamptz NOT NULL,   -- the feed's envelope time: when it published the message
  received_at          timestamptz NOT NULL,   -- when go-market-store handled the message
  avg_10_days_volume   double precision,
  avg_1_year_volume    double precision,
  declaration_date     timestamptz,
  div_amount           double precision,
  div_ex_date          text,
  div_freq             bigint,
  div_pay_amount       double precision,
  div_pay_date         timestamptz,
  div_yield            double precision,
  eps                  double precision,
  fund_leverage_factor double precision,
  fund_strategy        text,
  last_earnings_date   timestamptz,
  next_div_ex_date     timestamptz,
  next_div_pay_date    timestamptz,
  pe_ratio             double precision,
  shares_outstanding   double precision,
  PRIMARY KEY (source, symbol, observed_at)
);

COMMENT ON TABLE public.quote_fundamentals IS
  'A quote''s fundamental block (market.fundamental.<symbol>), one row per observation: the feed publishes when the block changes and once a New York day per symbol. Append-only. Values as Schwab sent them; 0 is Schwab''s "none". What the feed had published by t: the newest row with observed_at <= t. received_at is taken when the store handles the message, before its insert commits: received_at <= t also admits a row that committed shortly after t, and no column records the commit.';
COMMENT ON COLUMN public.quote_fundamentals.observed_at IS 'the feed''s envelope time of the message, set when it published it, after reading the quote batch from Schwab and publishing its quotes (seconds later, or longer if a publish stalls)';
COMMENT ON COLUMN public.quote_fundamentals.received_at IS 'when go-market-store handled the message, taken before the insert commits: the row is in the database no earlier, and possibly some time later';
COMMENT ON COLUMN public.quote_fundamentals.div_ex_date IS 'fundamental.divExDate, as the text Schwab sends';
COMMENT ON COLUMN public.quote_fundamentals.div_freq IS 'fundamental.divFreq: payments a year (0 for none)';
COMMENT ON COLUMN public.quote_fundamentals.last_earnings_date IS 'fundamental.lastEarningsDate: not in Schwab''s spec, sent by the live API';
COMMENT ON COLUMN public.quote_fundamentals.shares_outstanding IS 'fundamental.sharesOutstanding: not in Schwab''s spec, sent by the live API';

DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace
     AND r.rolname <> current_user
     AND c.relname = 'quote_fundamentals';
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
END $$;

-- 020's default privileges give the store every write and grafana SELECT; the store only appends.
REVOKE UPDATE, DELETE ON public.quote_fundamentals FROM marketstore;
