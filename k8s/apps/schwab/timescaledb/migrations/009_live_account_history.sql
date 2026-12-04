-- The live account's history (market-data phase 19), written by go-market-store from market.account and
-- market.orders. Rows are only inserted. No retention policy: this history cannot be re-fetched.
--
-- time / observed_at is the feed's envelope timestamp, received_at is when the row was written.
-- source is the registration, as in the other market tables. origin says where a row came from:
-- 'stream' (a NATS message) or 'metrics' (a one-off end-of-day backfill from the feed's gauges,
-- which lack some columns; those stay NULL).
--
-- Table kind, from the feed's cadence (one account message every 15 minutes, day and night, with
-- 26 positions):
--   account_snapshots     96 rows a day, about 35,000 a year: plain table. Chunking and compression
--                         would save a few MB a year.
--   position_snapshots    about 2,500 rows a day, 900,000 a year: hypertable, compressed after 7 days.
--                         Every message is stored: about 70% of position rows differ from the
--                         previous message, so storing only changes would save little.
--   order_status_history  one row per change of an order's status or filled quantity, at most tens a
--                         day: plain table, keyed on the business key.
CREATE TABLE IF NOT EXISTS public.account_snapshots (
  time            timestamptz NOT NULL,
  source          text        NOT NULL,
  origin          text        NOT NULL,
  received_at     timestamptz NOT NULL,
  account_number_last4 text,       -- the full number is not kept here
  total_value     double precision,
  day_gain_loss   double precision,
  buying_power    double precision,
  available_funds double precision,
  maintenance_req double precision,
  PRIMARY KEY (source, time)
);

CREATE TABLE IF NOT EXISTS public.position_snapshots (
  time              timestamptz NOT NULL,   -- the partition column
  source            text        NOT NULL,
  origin            text        NOT NULL,
  received_at       timestamptz NOT NULL,
  item              smallint    NOT NULL,   -- index in the message's position list, so no position can collide with another
  symbol            text        NOT NULL,   -- the OCC symbol for an option
  asset_type        text,
  quantity          double precision,
  long_quantity     double precision,
  short_quantity    double precision,
  current_price     double precision,
  average_price     double precision,
  market_value      double precision,
  day_gain_loss     double precision,
  day_gain_loss_pct double precision
);

CREATE TABLE IF NOT EXISTS public.order_status_history (
  source       text        NOT NULL,
  order_id     bigint      NOT NULL,
  observed_at  timestamptz NOT NULL,   -- the feed's timestamp of the snapshot that first showed this state
  origin       text        NOT NULL,
  received_at  timestamptz NOT NULL,
  symbol       text,
  side         text,
  order_type   text,
  status       text,
  quantity     double precision,
  filled_qty   double precision,
  price        double precision,
  filled_price double precision,
  entered_time timestamptz,
  close_time   timestamptz,
  PRIMARY KEY (source, order_id, observed_at)
);

-- A market.account or market.orders message the writer cannot store as rows, kept byte for byte so it
-- can be replayed after the stream has dropped it. Expected to stay empty.
CREATE TABLE IF NOT EXISTS public.account_message_rejects (
  stream_time timestamptz NOT NULL,   -- when the stream stored it; with stream_seq, its identity
  stream_seq  bigint      NOT NULL,
  subject     text        NOT NULL,
  reason      text        NOT NULL,
  error       text,
  body        bytea       NOT NULL,
  received_at timestamptz NOT NULL,
  PRIMARY KEY (stream_time, stream_seq)
);

-- This session is a superuser and the application roles can create in public. Two things follow.
-- A role could have made a relation of one of these names first, which IF NOT EXISTS would silently
-- adopt: so each table must be a plain table owned by this role, and each index must be ours.
-- And both TimescaleDB calls below take "any" arguments, so they are bound once with public out of
-- the search path, checked, run and dropped, as in 007.
--
-- A re-run (a lost ledger) finds everything present and issues no DDL on it, so it takes no lock
-- that would stall the writer. The timeout covers a repair that does need one.
SET LOCAL lock_timeout = '3s';
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE FUNCTION migrations.make_hypertable_30d(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.create_hypertable(target, 'time'::name, chunk_time_interval => '30 days'::interval, if_not_exists => true);
END;

CREATE FUNCTION migrations.add_policy_7d(target regclass) RETURNS integer
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.add_compression_policy(target, '7 days'::interval, if_not_exists => true);
END;

DO $$
DECLARE
  wrapper text;
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY['public.account_snapshots', 'public.position_snapshots', 'public.order_status_history', 'public.account_message_rejects'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
                    WHERE c.oid = tbl::regclass AND c.relkind = 'r' AND r.rolname = current_user) THEN
      RAISE EXCEPTION '% is not a table owned by %: refusing to use it', tbl, current_user;
    END IF;
  END LOOP;

  FOREACH wrapper IN ARRAY ARRAY['migrations.make_hypertable_30d(regclass)', 'migrations.add_policy_7d(regclass)'] LOOP
    -- Exactly one function is bound, and the timescaledb extension owns it.
    IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
          FROM pg_depend d
          LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
          LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
         WHERE d.classid = 'pg_proc'::regclass AND d.objid = wrapper::regprocedure
           AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
      RAISE EXCEPTION '% did not resolve to the timescaledb function: refusing to run it', wrapper;
    END IF;
  END LOOP;

  IF NOT EXISTS (SELECT 1 FROM timescaledb_information.hypertables
                  WHERE hypertable_schema = 'public' AND hypertable_name = 'position_snapshots') THEN
    PERFORM migrations.make_hypertable_30d('public.position_snapshots'::regclass);
  END IF;

  -- The unique key includes the partition column, as a hypertable requires.
  IF to_regclass('public.position_snapshots_key') IS NULL THEN
    CREATE UNIQUE INDEX position_snapshots_key ON public.position_snapshots (source, time, item);
  END IF;
  IF to_regclass('public.position_snapshots_symbol_time') IS NULL THEN
    CREATE INDEX position_snapshots_symbol_time ON public.position_snapshots (source, symbol, time DESC);
  END IF;
  IF (SELECT count(*) FILTER (WHERE i.indisunique OR c.relname = 'position_snapshots_symbol_time')
        FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
       WHERE i.indrelid = 'public.position_snapshots'::regclass
         AND c.relname IN ('position_snapshots_key', 'position_snapshots_symbol_time')) <> 2 THEN
    RAISE EXCEPTION 'the position_snapshots indexes are not as this migration makes them';
  END IF;

  -- A re-run must not try to change settings under compressed chunks.
  IF NOT (SELECT compression_enabled FROM timescaledb_information.hypertables
           WHERE hypertable_schema = 'public' AND hypertable_name = 'position_snapshots') THEN
    ALTER TABLE public.position_snapshots SET (
      timescaledb.compress,
      timescaledb.compress_segmentby = 'source, symbol',
      timescaledb.compress_orderby = 'time DESC, item'
    );
  END IF;
  PERFORM migrations.add_policy_7d('public.position_snapshots'::regclass);
END $$;

DROP FUNCTION migrations.make_hypertable_30d(regclass);
DROP FUNCTION migrations.add_policy_7d(regclass);
