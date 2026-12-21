-- Security types from Schwab and the SEC as well as the name (market-data phase 54; chalupa-brain
-- workstreams/market-data/briefs/2026-12-phase-54-security-types.md). Additive only: nothing reads either
-- new thing until go-market-store's LISTING_TYPES_FROM_SOURCES is turned on, with migration 037.
--
-- listing_snapshots.files_fund_forms: on an SEC row, whether the company's recent filings hold a form only
-- a fund files (go-event-feed's `filer.fund_forms`); NULL on exchange rows, and on an SEC row whose company
-- was not read yet. Nullable with no default: earlier rows read NULL and nothing is rewritten.
-- listing_snapshots_latest is SELECT s.*, which PostgreSQL expands when the view is made: it is made again
-- to carry the column (CREATE OR REPLACE keeps its grants, comments and dependent views; the column is last).
--
-- schwab_asset_types: a symbol's asset type as Schwab's quote gives it (assetMainType EQUITY; assetSubType
-- COE, ADR, GDR, CEF, ETF, PRF ...; NULL when not sent), one row per observation, from go-schwab-feed's
-- nightly `feed asset-types` (market.asset_types): about 7,400 rows a night. Every observation is kept, so
-- what is current does not depend on the order the nights' messages arrive in.
--
-- The new table comes first; the change to listing_snapshots, which takes its ACCESS EXCLUSIVE lock until
-- this file commits, comes last, so the lock is held only for that ALTER, the view and their comments
-- (taken through the view, in the order readers take them). The
-- column is nullable with no default, so the ALTER rewrites nothing; a reader holding the table past
-- lock_timeout fails this file, which the next sync runs again.
--
-- Deploy go-market-store's phase-54 release after this file: it writes files_fund_forms on every listing row.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.schwab_asset_types (
  symbol          text        NOT NULL,   -- as the listing snapshot writes it (BRK.B)
  asset_main_type text,                   -- Schwab's assetMainType; NULL when not sent
  asset_sub_type  text,                   -- Schwab's assetSubType; NULL when not sent
  observed_at     timestamptz NOT NULL,   -- the feed's envelope time: when it published the message
  received_at     timestamptz NOT NULL,   -- when go-market-store handled the message
  source          text        NOT NULL,   -- the Schwab registration
  PRIMARY KEY (symbol, observed_at)
);

DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace
     AND r.rolname <> current_user
     AND c.relname = 'schwab_asset_types';
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
END $$;

-- 020's default privileges give the store every write and grafana SELECT; the store only appends.
REVOKE UPDATE, DELETE ON public.schwab_asset_types FROM marketstore;

COMMENT ON TABLE public.schwab_asset_types IS
'Used for: typing a listed security whose name says nothing about what it is (go-market-store models.DecideClass).
A symbol''s asset type as Schwab''s quote gives it, one row per observation (every night); append-only. What was known at t: the newest row with observed_at <= t and received_at <= t; the listing typing reads it only if observed within 7 days of t.';
COMMENT ON COLUMN public.schwab_asset_types.symbol IS 'the symbol as the listing snapshot writes it (BRK.B)';
COMMENT ON COLUMN public.schwab_asset_types.asset_main_type IS 'Schwab''s assetMainType (EQUITY); NULL when not sent';
COMMENT ON COLUMN public.schwab_asset_types.asset_sub_type IS 'Schwab''s assetSubType: COE common, ADR, GDR, CEF closed-end fund, ETF, ETN, PRF preferred, UIT, WAR, RGT; NULL when not sent (a REIT''s EQUITY has none)';
COMMENT ON COLUMN public.schwab_asset_types.observed_at IS 'when go-schwab-feed published the message, after reading the quotes';
COMMENT ON COLUMN public.schwab_asset_types.received_at IS 'when go-market-store handled the message, before its insert committed';
COMMENT ON COLUMN public.schwab_asset_types.source IS 'the Schwab registration';

-- A reader takes the view's lock before the table's; taking the table's first and the view's after
-- (the ALTER, then CREATE OR REPLACE VIEW) could deadlock with one. LOCK on a view locks it and then the
-- relations its query reads, in that order.
LOCK TABLE public.listing_snapshots_latest IN ACCESS EXCLUSIVE MODE;
ALTER TABLE public.listing_snapshots ADD COLUMN IF NOT EXISTS files_fund_forms boolean;

CREATE OR REPLACE VIEW public.listing_snapshots_latest AS
  SELECT s.*
  FROM public.listing_snapshots s
  JOIN (
    SELECT DISTINCT ON (snapshot_date) run_id, snapshot_date
    FROM public.listing_snapshot_complete_runs
    ORDER BY snapshot_date, completed_at DESC, run_id
  ) r ON r.run_id = s.run_id AND r.snapshot_date = s.snapshot_date;

COMMENT ON COLUMN public.listing_snapshots.files_fund_forms IS 'SEC rows: whether the company''s recent filings hold a form only a fund files (N-2, N-CSR, N-PORT ...); NULL on exchange rows and before the company was read';
COMMENT ON COLUMN public.listing_snapshots_latest.files_fund_forms IS 'SEC rows: whether the company''s recent filings hold a fund''s form; NULL on exchange rows and before the company was read';
COMMENT ON COLUMN public.listing_snapshots.security_class IS 'common, preferred, warrant, unit, right, adr or other: from the name, and, where the name says nothing, from Schwab''s asset type and the SEC''s fund forms (go-market-store models.DecideClass, from market-data phase 54); other for every SEC row';
COMMENT ON COLUMN public.listing_snapshots_latest.security_class IS 'common, preferred, warrant, unit, right, adr or other: from the name, and, where it says nothing, from Schwab''s asset type and the SEC''s fund forms';
COMMENT ON VIEW public.listing_snapshots_latest IS
'Used for: the price universe and the symbols asked for asset types (go-schwab-feed), the wide headline list and, through headline_tagger_names, the headline tagger''s company names (go-event-feed), and looking up by hand which securities were listed on a recorded date.
The rows of each date''s newest complete run. A read as of an earlier time takes a run from listing_snapshot_complete_runs instead.';
