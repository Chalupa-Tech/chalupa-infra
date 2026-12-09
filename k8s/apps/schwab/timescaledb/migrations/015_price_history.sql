-- Free daily price history (market-data phase 28; data-estate recommendation-system design brief,
-- section 4.2; chalupa-brain market-data brief 2026-12-price-history-loader).
--
-- go-schwab-feed's `feed prices` fetches each universe symbol's daily bars from Schwab and publishes
-- them on stream PRICES; go-market-store writes them here. Schwab re-adjusts a symbol's whole history
-- after a split, so a re-download can differ from what is stored: nothing is updated, every delivered
-- version is kept as its own fetch, and readers choose a version per symbol and fetch, never per row.
--
-- The load rule (design brief 4.2): each fetch has its own fetch_id, and a retry is a new fetch, never
-- more rows on an old one. A fetch's status is its latest row in price_fetches, `complete` and `failed` are final,
-- and a fetch becomes `complete` only in a transaction that counts its own stored rows and finds
-- exactly its declared row_count (and its declared first and last dates). A loading or failed fetch is
-- invisible: price_series reads complete fetches only. The triggers enforce this whichever process
-- writes, under the fetch's advisory lock (the same key go-market-store takes).
--
-- price_series(symbol, as_of) is the one function that chooses a version; the rig, pins, the monthly
-- comparison and the scores call it. As of a time: the latest complete `full` fetch completed by then,
-- plus every complete `append` on it completed by then. For a time before the symbol's first complete
-- fetch: that first fetch, only its rows whose assumed_known_at is by then.
--
-- assumed_known_at: the trade date's 16:00 New York close for rows of a `full` fetch, received_at for
-- `append` and `raw_daily` rows. The design brief defines it from the fetch's completed_at, which does
-- not exist yet when a row is inserted (rows are never updated); price_series reads the column only on
-- the backdated path above, and every other row is visible from its fetch's completed_at.
--
-- Roles: go-market-store writes as `marketstore`, which holds pg_write_all_data, so its price
-- transactions run SET LOCAL ROLE price_writer (INSERT and SELECT only on these tables): the writer
-- path cannot update or delete even by mistake. go-schwab-feed's loader reads as `pricereader`.
-- None of the three tables is ever updated (triggers). A purge of a source (a vendor's terms) is a
-- DELETE by the database owner: DELETE FROM price_daily WHERE source = '...', then the same for
-- corporate_actions, and price_fetches under SET price.allow_delete = on. Splits with source
-- 'inferred' are derived from Schwab's bars (the only source so far), so a Schwab purge deletes them too.
--
-- Size (session 397, our measurement): about 5,400 universe symbols, 12 to 27 million rows per full
-- version, 3 to 7 GB while uncompressed and 1 to 2 GB compressed, on a 50 Gi volume with 46 G free.

-- The application roles can create in public: CREATE OR REPLACE would keep a function or view of
-- these names that one of them made first, owner and all, and its owner could later change what the
-- triggers enforce or what price_series returns, and CREATE ... IF NOT EXISTS would keep a table or
-- index of these names the same way. Refuse to adopt one. The catalog alone is searched from here to
-- the hypertable section (every object below is qualified with public.), so an operator or function a
-- role made in public cannot be picked over the built-in one while this superuser session runs.
SET LOCAL search_path = pg_catalog, pg_temp;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('price_fetches_guard', 'price_daily_guard', 'price_no_delete', 'price_no_update', 'price_series')
     AND r.rolname <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to replace functions not owned by %: %', current_user, bad;
  END IF;
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace AND r.rolname <> current_user
     AND c.relname IN ('price_fetches_complete', 'price_fetches', 'price_daily', 'corporate_actions',
                       'price_fetches_by_fetch', 'price_fetches_by_symbol', 'price_fetches_by_base',
                       'price_fetches_one_complete', 'price_daily_by_fetch', 'corporate_actions_once');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.price_fetches (
  status_id     bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  fetch_id      uuid        NOT NULL,
  source        text        NOT NULL,   -- schwab, alpaca, later a vendor
  symbol        text,                   -- NULL only for raw_daily, one fetch per day for the universe
  kind          text        NOT NULL CHECK (kind IN ('full', 'append', 'raw_daily')),
  base_fetch_id uuid,                   -- the full fetch an append extends
  first_date    date,                   -- declared by the loader; the stored rows' first trade date
  last_date     date,
  row_count     bigint      CHECK (row_count >= 0),  -- declared by the loader; NULL until it has
  status        text        NOT NULL CHECK (status IN ('loading', 'complete', 'failed')),
  started_at    timestamptz NOT NULL,   -- when the loader began the fetch
  completed_at  timestamptz,            -- set on the `complete` row only, by the database's clock
  recorded_at   timestamptz NOT NULL DEFAULT now(),
  details       jsonb,                  -- why a fetch failed; the request; the stored counts
  CONSTRAINT price_fetches_completed_at CHECK ((status = 'complete') = (completed_at IS NOT NULL)),
  CONSTRAINT price_fetches_append_base CHECK ((kind = 'append') = (base_fetch_id IS NOT NULL)),
  CONSTRAINT price_fetches_raw_daily_symbol CHECK ((kind = 'raw_daily') = (symbol IS NULL)),
  CONSTRAINT price_fetches_raw_daily_dates CHECK (kind <> 'raw_daily' OR (first_date IS NOT NULL AND last_date IS NOT NULL AND first_date = last_date)),
  CONSTRAINT price_fetches_complete_declared CHECK (status <> 'complete' OR row_count IS NOT NULL),
  CONSTRAINT price_fetches_date_order CHECK (first_date IS NULL OR last_date IS NULL OR first_date <= last_date)
);

CREATE INDEX IF NOT EXISTS price_fetches_by_fetch
  ON public.price_fetches (fetch_id, status_id DESC);

CREATE INDEX IF NOT EXISTS price_fetches_by_symbol
  ON public.price_fetches (source, symbol, kind, completed_at DESC) WHERE status = 'complete';

CREATE INDEX IF NOT EXISTS price_fetches_by_base
  ON public.price_fetches (base_fetch_id) WHERE status = 'complete' AND kind = 'append';

CREATE UNIQUE INDEX IF NOT EXISTS price_fetches_one_complete
  ON public.price_fetches (fetch_id) WHERE status = 'complete';

-- One row per delivered version of a bar.
CREATE TABLE IF NOT EXISTS public.price_daily (
  source           text        NOT NULL,
  symbol           text        NOT NULL,
  trade_date       date        NOT NULL,
  open             numeric,
  high             numeric,
  low              numeric,
  close            numeric,
  volume           bigint,
  adjustment       text        NOT NULL CHECK (adjustment IN ('none', 'split', 'split_dividend')),
  fetch_id         uuid        NOT NULL,
  received_at      timestamptz NOT NULL,
  assumed_known_at timestamptz NOT NULL,
  row_hash         bytea       NOT NULL CHECK (length(row_hash) = 32),
  vendor           text        NOT NULL DEFAULT 'free',
  subscription_id  text,
  PRIMARY KEY (source, symbol, trade_date, fetch_id)
);

CREATE INDEX IF NOT EXISTS price_daily_by_fetch
  ON public.price_daily (fetch_id, source, symbol);

-- A row is an event, an action is information (design brief 4.2: rows delivered adjusted are never
-- adjusted again; the reader applies actions only to rows with adjustment = 'none').
CREATE TABLE IF NOT EXISTS public.corporate_actions (
  action_id       bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  source          text        NOT NULL,   -- `inferred` for a split read off two full fetches; later a vendor
  symbol          text        NOT NULL,
  action          text        NOT NULL CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger')),
  effective_date  date        NOT NULL,
  ratio           numeric,                -- a split: new shares per old share (10-for-1 is 10)
  amount          numeric,                -- a dividend: per share
  details         jsonb,
  known_at        timestamptz NOT NULL,
  row_hash        bytea       NOT NULL CHECK (length(row_hash) = 32),
  vendor          text        NOT NULL DEFAULT 'free',
  subscription_id text,
  recorded_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT corporate_actions_once UNIQUE (source, symbol, action, effective_date, row_hash)
);

-- What a reader may see of the fetches.
CREATE OR REPLACE VIEW public.price_fetches_complete AS
  SELECT fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count,
         started_at, completed_at, details
  FROM public.price_fetches
  WHERE status = 'complete';

-- Both guards hold a fetch's lock, the key go-market-store also takes, and read committed state only
-- after taking it.
CREATE OR REPLACE FUNCTION public.price_fetches_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  first_row  public.price_fetches%ROWTYPE;
  base_row   public.price_fetches%ROWTYPE;
  n          bigint;
  lo         date;
  hi         date;
  bad        bigint;
  series_end date;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'price writes need READ COMMITTED: a snapshot taken before the fetch lock could miss what the last writer committed'
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.fetch_id::text, 0));
  -- complete and failed are both final: a failed attempt never becomes visible, even if its rows
  -- turn out to be whole; a retry is a new fetch.
  IF EXISTS (SELECT 1 FROM public.price_fetches WHERE fetch_id = NEW.fetch_id AND status IN ('complete', 'failed')) THEN
    RAISE EXCEPTION 'price fetch % is closed: no status row may follow complete or failed', NEW.fetch_id
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  SELECT * INTO first_row FROM public.price_fetches WHERE fetch_id = NEW.fetch_id ORDER BY status_id LIMIT 1;
  IF FOUND THEN
    IF NEW.status = 'loading' THEN
      RAISE EXCEPTION 'price fetch % already has a status: loading can only be its first', NEW.fetch_id
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    IF (NEW.source, NEW.symbol, NEW.kind, NEW.base_fetch_id, NEW.started_at)
       IS DISTINCT FROM (first_row.source, first_row.symbol, first_row.kind, first_row.base_fetch_id, first_row.started_at) THEN
      RAISE EXCEPTION 'price fetch % is (%, %, %, %, %), not (%, %, %, %, %)', NEW.fetch_id,
        first_row.source, first_row.symbol, first_row.kind, first_row.base_fetch_id, first_row.started_at,
        NEW.source, NEW.symbol, NEW.kind, NEW.base_fetch_id, NEW.started_at
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    IF first_row.kind = 'raw_daily' AND (NEW.first_date, NEW.last_date) IS DISTINCT FROM (first_row.first_date, first_row.last_date) THEN
      RAISE EXCEPTION 'raw_daily fetch % covers % to %, not % to %', NEW.fetch_id,
        first_row.first_date, first_row.last_date, NEW.first_date, NEW.last_date
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
  END IF;
  IF NEW.status <> 'complete' THEN
    RETURN NEW;
  END IF;

  -- One completion of a symbol's series at a time: a full fetch and an append cannot both judge the
  -- series as it was before the other, and their completed_at follow the order they were judged in.
  IF NEW.kind <> 'raw_daily' THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('price_series:' || NEW.source || ':' || NEW.symbol, 0));
  END IF;

  -- Count the stored rows. Every query names the symbol (the compression segment), so a compressed
  -- chunk is opened for this symbol's batches only; raw_daily rows lie within the fetch's own dates.
  IF NEW.kind = 'raw_daily' THEN
    SELECT count(*), min(trade_date), max(trade_date),
           count(*) FILTER (WHERE adjustment <> 'none' OR source <> NEW.source)
      INTO n, lo, hi, bad
      FROM public.price_daily
     WHERE fetch_id = NEW.fetch_id AND trade_date BETWEEN NEW.first_date AND NEW.last_date;
  ELSE
    -- One adjustment basis per fetch: rows on two bases would make one series of incompatible prices.
    SELECT count(*), min(trade_date), max(trade_date), greatest(count(DISTINCT adjustment) - 1, 0)
      INTO n, lo, hi, bad
      FROM public.price_daily
     WHERE source = NEW.source AND symbol = NEW.symbol AND fetch_id = NEW.fetch_id;
  END IF;
  IF bad > 0 THEN
    RAISE EXCEPTION 'price fetch % has rows of another source or of more than one adjustment (% too many)', NEW.fetch_id, bad
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF n IS DISTINCT FROM NEW.row_count OR (lo, hi) IS DISTINCT FROM (NEW.first_date, NEW.last_date) THEN
    RAISE EXCEPTION 'price fetch % is not complete: % rows stored from % to %, declared % from % to %',
      NEW.fetch_id, n, lo, hi, NEW.row_count, NEW.first_date, NEW.last_date
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF NEW.kind = 'append' AND n = 0 THEN
    RAISE EXCEPTION 'append fetch % has no rows: an append with nothing new is not recorded', NEW.fetch_id
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;

  IF NEW.kind = 'append' THEN
    -- The base's lock serialises the appends of one series, so two cannot both extend the same end.
    PERFORM pg_advisory_xact_lock(hashtextextended(NEW.base_fetch_id::text, 0));
    SELECT * INTO base_row FROM public.price_fetches
     WHERE fetch_id = NEW.base_fetch_id AND status = 'complete';
    IF NOT FOUND OR base_row.kind <> 'full' OR base_row.source <> NEW.source OR base_row.symbol <> NEW.symbol THEN
      RAISE EXCEPTION 'append fetch % extends %, which is not a complete full fetch of % %',
        NEW.fetch_id, NEW.base_fetch_id, NEW.source, NEW.symbol
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    -- An append on a full fetch a later one has replaced would complete and never be read.
    IF EXISTS (SELECT 1 FROM public.price_fetches f
                WHERE f.status = 'complete' AND f.kind = 'full' AND f.source = NEW.source AND f.symbol = NEW.symbol
                  AND f.row_count > 0 AND (f.completed_at, f.fetch_id) > (base_row.completed_at, base_row.fetch_id)) THEN
      RAISE EXCEPTION 'append fetch % extends %, which a later full fetch has replaced', NEW.fetch_id, NEW.base_fetch_id
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    SELECT max(f.last_date) INTO series_end FROM public.price_fetches f
     WHERE f.status = 'complete' AND (f.fetch_id = NEW.base_fetch_id OR (f.kind = 'append' AND f.base_fetch_id = NEW.base_fetch_id));
    IF series_end IS NOT NULL AND lo <= series_end THEN
      RAISE EXCEPTION 'append fetch % starts %, not after its series'' last date %', NEW.fetch_id, lo, series_end
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
    IF EXISTS (SELECT 1 FROM public.price_daily d
                WHERE d.source = NEW.source AND d.symbol = NEW.symbol AND d.fetch_id = NEW.fetch_id
                  AND d.adjustment IS DISTINCT FROM (SELECT b.adjustment FROM public.price_daily b
                                                      WHERE b.source = NEW.source AND b.symbol = NEW.symbol
                                                        AND b.fetch_id = NEW.base_fetch_id LIMIT 1)) THEN
      RAISE EXCEPTION 'append fetch % is not on its base''s adjustment basis', NEW.fetch_id
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
  END IF;
  -- The database's clock, read last, under the fetch's and the series' locks, orders complete
  -- fetches: a writer's own clock (skewed, or read before a delayed commit) cannot put an older fetch
  -- on top. It is still read before the commit, by the few milliseconds the commit takes.
  NEW.completed_at := clock_timestamp();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS price_fetches_guard ON public.price_fetches;
CREATE TRIGGER price_fetches_guard
  BEFORE INSERT ON public.price_fetches
  FOR EACH ROW EXECUTE FUNCTION public.price_fetches_guard();

-- A row joins a fetch that is loading, of its own source and symbol (raw_daily: within its dates, and
-- unadjusted). The store records `loading` before the fetch's first rows, in the same transaction.
CREATE OR REPLACE FUNCTION public.price_daily_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  latest    text;
  first_row public.price_fetches%ROWTYPE;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'price writes need READ COMMITTED: a snapshot taken before the fetch lock could miss what the last writer committed'
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.fetch_id::text, 0));
  -- complete outranks failed outranks loading, then the newest: the identity is allocated before the
  -- guard takes the lock, so status_id alone could put a late row above a complete one.
  SELECT status INTO latest FROM public.price_fetches WHERE fetch_id = NEW.fetch_id
   ORDER BY CASE status WHEN 'complete' THEN 3 WHEN 'failed' THEN 2 ELSE 1 END DESC, status_id DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'price fetch % has no status: record it loading before its rows', NEW.fetch_id
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF latest <> 'loading' THEN
    RAISE EXCEPTION 'price fetch % is %: no row may join it', NEW.fetch_id, latest
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  SELECT * INTO first_row FROM public.price_fetches WHERE fetch_id = NEW.fetch_id ORDER BY status_id LIMIT 1;
  IF first_row.source <> NEW.source THEN
    RAISE EXCEPTION 'price fetch % is from %, a row from %', NEW.fetch_id, first_row.source, NEW.source
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF first_row.kind = 'raw_daily' THEN
    IF NEW.adjustment <> 'none' OR (NEW.trade_date BETWEEN first_row.first_date AND first_row.last_date) IS NOT TRUE THEN
      RAISE EXCEPTION 'raw_daily fetch % takes unadjusted rows from % to %, not a % row of %', NEW.fetch_id,
        first_row.first_date, first_row.last_date, NEW.adjustment, NEW.trade_date
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
  ELSIF first_row.symbol <> NEW.symbol THEN
    RAISE EXCEPTION 'price fetch % is for %, a row for %', NEW.fetch_id, first_row.symbol, NEW.symbol
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS price_daily_guard ON public.price_daily;
CREATE TRIGGER price_daily_guard
  BEFORE INSERT ON public.price_daily
  FOR EACH ROW EXECUTE FUNCTION public.price_daily_guard();

-- Nothing is deleted but by hand: a deleted `complete` row would reopen its fetch, and a deleted bar
-- would leave a complete fetch serving fewer rows than it counted. marketstore holds DELETE on every
-- table through pg_write_all_data, so the setting alone is not enough: only the tables' owner (the
-- migration role) or a superuser may delete, and only with SET price.allow_delete = on.
-- The search path is pinned: the caller's temporary schema comes first by default, and a table of its
-- own named pg_class would otherwise answer the ownership question. A check that cannot be answered
-- (no owner found) refuses.
CREATE OR REPLACE FUNCTION public.price_no_delete() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF pg_catalog.pg_has_role(current_user,
       (SELECT c.relowner FROM pg_catalog.pg_class c WHERE c.oid = TG_RELID), 'MEMBER') IS NOT TRUE
     OR coalesce(pg_catalog.current_setting('price.allow_delete', true), '') <> 'on' THEN
    RAISE EXCEPTION '% rows are not deleted, but by its owner with SET price.allow_delete = on (a purge by hand)', TG_TABLE_NAME
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS price_fetches_no_delete ON public.price_fetches;
CREATE TRIGGER price_fetches_no_delete
  BEFORE DELETE ON public.price_fetches
  FOR EACH STATEMENT EXECUTE FUNCTION public.price_no_delete();

DROP TRIGGER IF EXISTS price_daily_no_delete ON public.price_daily;
CREATE TRIGGER price_daily_no_delete
  BEFORE DELETE ON public.price_daily
  FOR EACH STATEMENT EXECUTE FUNCTION public.price_no_delete();

DROP TRIGGER IF EXISTS corporate_actions_no_delete ON public.corporate_actions;
CREATE TRIGGER corporate_actions_no_delete
  BEFORE DELETE ON public.corporate_actions
  FOR EACH STATEMENT EXECUTE FUNCTION public.price_no_delete();

-- No table here is ever updated.
CREATE OR REPLACE FUNCTION public.price_no_update() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION '% is append-only: a row is never updated', TG_TABLE_NAME
    USING ERRCODE = 'integrity_constraint_violation';
END;
$$;

DROP TRIGGER IF EXISTS price_fetches_no_update ON public.price_fetches;
CREATE TRIGGER price_fetches_no_update
  BEFORE UPDATE ON public.price_fetches
  FOR EACH ROW EXECUTE FUNCTION public.price_no_update();

DROP TRIGGER IF EXISTS price_daily_no_update ON public.price_daily;
CREATE TRIGGER price_daily_no_update
  BEFORE UPDATE ON public.price_daily
  FOR EACH ROW EXECUTE FUNCTION public.price_no_update();

DROP TRIGGER IF EXISTS corporate_actions_no_update ON public.corporate_actions;
CREATE TRIGGER corporate_actions_no_update
  BEFORE UPDATE ON public.corporate_actions
  FOR EACH ROW EXECUTE FUNCTION public.price_no_update();

-- The one function that chooses a version of a symbol's series (design brief 4.2).
CREATE OR REPLACE FUNCTION public.price_series(p_symbol text, p_as_of timestamptz, p_source text DEFAULT 'schwab')
RETURNS TABLE (
  trade_date       date,
  open             numeric,
  high             numeric,
  low              numeric,
  close            numeric,
  volume           bigint,
  adjustment       text,
  fetch_id         uuid,
  series_fetch_id  uuid,
  assumed_known_at timestamptz
)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  base uuid;
BEGIN
  SELECT f.fetch_id INTO base FROM public.price_fetches f
   WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.kind = 'full'
     AND f.row_count > 0 AND f.completed_at <= p_as_of
   ORDER BY f.completed_at DESC, f.fetch_id DESC LIMIT 1;
  IF base IS NOT NULL THEN
    RETURN QUERY
      SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, base, d.assumed_known_at
        FROM public.price_daily d
       WHERE d.source = p_source AND d.symbol = p_symbol
         AND d.fetch_id IN (
           SELECT base
           UNION ALL
           SELECT a.fetch_id FROM public.price_fetches a
            WHERE a.status = 'complete' AND a.kind = 'append' AND a.base_fetch_id = base
              AND a.source = p_source AND a.symbol = p_symbol AND a.completed_at <= p_as_of)
       ORDER BY d.trade_date;
    RETURN;
  END IF;
  -- Before the symbol's first complete fetch: that fetch, as far as each row was known by then.
  SELECT f.fetch_id INTO base FROM public.price_fetches f
   WHERE f.status = 'complete' AND f.source = p_source AND f.symbol = p_symbol AND f.kind = 'full'
     AND f.row_count > 0
   ORDER BY f.completed_at, f.fetch_id LIMIT 1;
  IF base IS NULL THEN
    RETURN;
  END IF;
  RETURN QUERY
    SELECT d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id, base, d.assumed_known_at
      FROM public.price_daily d
     WHERE d.source = p_source AND d.symbol = p_symbol AND d.fetch_id = base AND d.assumed_known_at <= p_as_of
     ORDER BY d.trade_date;
END;
$$;

-- Hypertable and compression. This session is a superuser and the application roles can create in
-- public, where the extension lives; create_hypertable and add_compression_policy take "any"
-- arguments, so a function of theirs with a more exact signature would win a call resolved by name.
-- As in 012: leave public out of the search path, bind each call once in a function whose SQL body
-- is parsed as it is created, check that it bound to the extension's function, and only then run it.
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE FUNCTION migrations.price_daily_hypertable() RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT 1 FROM public.create_hypertable('public.price_daily'::regclass, 'trade_date'::name,
    chunk_time_interval => INTERVAL '1 year', if_not_exists => true);
END;

CREATE FUNCTION migrations.price_daily_policy() RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy('public.price_daily'::regclass, INTERVAL '180 days',
    if_not_exists => true, schedule_interval => INTERVAL '1 day');
END;

DO $$
DECLARE
  fn  regprocedure;
  tbl text;
BEGIN
  -- The application roles can create in public: a table one of them made first (with triggers or
  -- grants of its own) is not adopted.
  FOREACH tbl IN ARRAY ARRAY['public.price_fetches', 'public.price_daily', 'public.corporate_actions'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
                    WHERE c.oid = tbl::regclass AND c.relkind = 'r' AND r.rolname = current_user) THEN
      RAISE EXCEPTION '% is not a table owned by %: refusing to use it', tbl, current_user;
    END IF;
  END LOOP;
  FOREACH fn IN ARRAY ARRAY['migrations.price_daily_hypertable()'::regprocedure, 'migrations.price_daily_policy()'::regprocedure] LOOP
    IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
          FROM pg_depend d
          LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
          LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
         WHERE d.classid = 'pg_proc'::regclass AND d.objid = fn AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
      RAISE EXCEPTION '% did not resolve to the timescaledb function: refusing to run it', fn;
    END IF;
  END LOOP;
  PERFORM migrations.price_daily_hypertable();
  -- Every reader and the completion count name the symbol, so a compressed chunk is opened for one
  -- symbol's batches; orderby follows the primary key's tail. Set only when not already so: a re-run
  -- (a lost ledger) over compressed chunks must not try to change the settings.
  IF (SELECT string_agg(attname, ',' ORDER BY segmentby_column_index)
        FROM timescaledb_information.compression_settings
       WHERE hypertable_schema = 'public' AND hypertable_name = 'price_daily' AND segmentby_column_index IS NOT NULL)
       IS DISTINCT FROM 'source,symbol'
     OR (SELECT string_agg(attname || ':' || orderby_asc, ',' ORDER BY orderby_column_index)
        FROM timescaledb_information.compression_settings
       WHERE hypertable_schema = 'public' AND hypertable_name = 'price_daily' AND orderby_column_index IS NOT NULL)
       IS DISTINCT FROM 'trade_date:true,fetch_id:true' THEN
    ALTER TABLE public.price_daily SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = 'source, symbol',
      timescaledb.compress_orderby = 'trade_date, fetch_id'
    );
  END IF;
  PERFORM migrations.price_daily_policy();
  IF (SELECT count(*) FROM timescaledb_information.jobs
       WHERE proc_name = 'policy_compression' AND hypertable_schema = 'public' AND hypertable_name = 'price_daily')
     IS DISTINCT FROM 1
     OR NOT EXISTS (SELECT 1 FROM timescaledb_information.jobs
          WHERE proc_name = 'policy_compression' AND hypertable_schema = 'public' AND hypertable_name = 'price_daily'
            AND (config ->> 'compress_after')::interval = INTERVAL '180 days'
            AND scheduled AND next_start IS DISTINCT FROM 'infinity') THEN
    RAISE EXCEPTION 'price_daily must have exactly one compression policy, at 180 days and scheduled';
  END IF;
END $$;

DROP FUNCTION migrations.price_daily_hypertable();
DROP FUNCTION migrations.price_daily_policy();

SET LOCAL search_path = public, pg_temp;

-- The writer role: INSERT and SELECT only. A grant on a hypertable covers its existing and future chunks.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'price_writer') THEN
    CREATE ROLE price_writer NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

GRANT SELECT, INSERT ON public.price_daily, public.price_fetches, public.corporate_actions TO price_writer;
GRANT SELECT ON public.price_fetches_complete TO price_writer;

DO $$ BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'marketstore') THEN
    GRANT price_writer TO marketstore;
  END IF;
END $$;

-- go-schwab-feed's loader: reads the universe and each symbol's series, writes nothing. CloudNativePG's
-- managed role `pricereader` (cluster.yaml) sets LOGIN and the password; as in 010, this file creates
-- the role without LOGIN if the reconcile has not yet.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'pricereader') THEN
    CREATE ROLE pricereader NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

GRANT SELECT ON public.price_daily, public.price_fetches, public.price_fetches_complete, public.corporate_actions,
  public.listing_snapshots, public.listing_snapshot_runs, public.listing_snapshot_complete_runs,
  public.listing_snapshots_latest TO pricereader;

-- One symbol's series is a few thousand rows; nothing the loader does should hold the 1Gi database long.
ALTER ROLE pricereader SET statement_timeout = '60s';
