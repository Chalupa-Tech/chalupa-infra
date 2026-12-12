-- The forward log, the operator-pick record, the Kalshi trade log and the monthly message's view
-- (data-estate phase 1z; chalupa-brain data-estate brief 2026-12-recommendation-system-design,
-- sections 4.5 and 4.7, decisions D2 and D3).
--
-- What each table is:
--   forward_log_entries        one entry per period, book and model (or comparator fund), recorded
--                              before the period's first open by `rig record` (Chalupa-Tech/py-ranking-rig)
--   forward_log_lines          an entry's picks: rank, weight, and the reference close and fetch chosen
--   forward_log_rankings       the full month's ranking of the universe behind a model entry
--   forward_log_message_lines  the rows of the monthly message, written only after the rig's
--                              gate(tags, 'discord', ...) passed them (phase 1z, session 401 addendum)
--   forward_log_events         a comparator's start, strategy change, closure or rename
--   operator_pick_entries/_lines  the operator's own picks, from the account ledger (written once
--                              market-data phase 26 exists; account-derived, so private)
--   kalshi_trade_log           one Kalshi trade, recorded before its market settles
--
-- Nothing here is updated, deleted or truncated (no setting allows it: a superuser who disables the
-- triggers is outside this file). The forward log takes free data only (every vendor tag free:, no
-- subscription): no purge is ever owed, and a later migration lifts this once a deletion workflow
-- that keeps the chain verifiable exists. The rules the triggers and checks hold:
--   - an entry carries recorded_at = now(), the inserting transaction's own time, never one supplied;
--   - a model entry (contribution, roth_monthly) and every row of it are refused at or after its
--     period's first open by the wall clock (clock_timestamp(), so a transaction opened before the
--     open cannot finish after it), and again at commit. The first open is taken as the month's first
--     weekday at 09:30 New York: the earliest the real first open can be;
--   - every symbol is ticker syntax ([A-Z][A-Z0-9.-]{0,15}): nothing else reaches the message;
--   - entries form one hash chain: each entry's prev_hash is the head's entry_hash (32 zero bytes for
--     the first), under one advisory lock, and no two entries share a prev_hash. entry_hash itself is
--     computed and checked by the rig (`rig record`, `rig verify-log`): sha256 over the entry, its
--     lines, rankings and message lines in canonical form;
--   - an entry is written whole, once: a line, ranking or message line whose entry was not inserted by
--     the same transaction is refused (the entry row's xmin against the current transaction id), and
--     at commit a model entry has lines and a ranking, a comparator entry exactly one line (a second
--     line or any ranking of a comparator is refused as it is inserted, too). A writer
--     that uses a savepoint for the entry is refused too (the entry's xmin is then the savepoint's);
--     the rig writes without one;
--   - each table is written only by its writer role or the owner: marketstore holds
--     pg_write_all_data, so the grant alone would not keep it out.
--
-- Roles (brief 4.5; they separate programs from each other, they do not keep a session out: sessions
-- can read every login's secret with the operator's token):
--   forward_log_writer  LOGIN (CloudNativePG managed role): INSERT and SELECT on forward_log_* and
--                       kalshi_trade_log, EXECUTE on record_manual_action; nothing else
--   monthly_report      LOGIN (managed role): SELECT on monthly_report_v and EXECUTE on the function
--                       behind it, which returns exactly the view's rows; nothing else
--   pick_recorder       NOLOGIN until phase 26 builds its job: SELECT on the account snapshots,
--                       INSERT and SELECT on operator_pick_*
--   forward_log_scorer  NOLOGIN, no members: owns the report function and view and the Kalshi guard,
--                       and reads what they read
--   manual_action_writer  NOLOGIN, no members: owns record_manual_action, the one path by which the rig
--                       adds a row to corporate_actions, and only with source 'manual'
-- rig_reader (016) and notify (010) get nothing here. grafana and marketstore hold pg_read_all_data:
-- they can read the forward log's free tables, and row-level security keeps them (and every role but
-- the writers and the scorer) from any row of kalshi_trade_log and operator_pick_*; the
-- kalshi_trade_results view runs as its caller, so it shows them nothing either.

-- As in 015: refuse to adopt a function, view or table of these names that an application role made
-- first. Each may be owned only by this session's role or by the role this file gives it.
SET LOCAL search_path = pg_catalog, pg_temp;
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('forward_log_no_change', 'forward_log_first_open', 'forward_log_entry_guard',
                       'forward_log_entry_whole', 'forward_log_child_guard', 'forward_log_writer_guard',
                       'operator_pick_child_guard', 'kalshi_trade_guard', 'record_manual_action',
                       'forward_log_report', 'forward_log_events_guard', 'operator_pick_entry_guard',
                       'forward_log_tags_free')
     AND r.rolname NOT IN (current_user, 'forward_log_scorer', 'manual_action_writer');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to replace functions not owned by %: %', current_user, bad;
  END IF;
  SELECT string_agg(c.relname || ' owned by ' || r.rolname, ', ') INTO bad
    FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
   WHERE c.relnamespace = 'public'::regnamespace
     AND r.rolname NOT IN (current_user, 'forward_log_scorer')
     AND c.relname IN ('forward_log_entries', 'forward_log_lines', 'forward_log_rankings',
                       'forward_log_message_lines', 'forward_log_events', 'operator_pick_entries',
                       'operator_pick_lines', 'kalshi_trade_log', 'kalshi_trade_results', 'monthly_report_v',
                       'forward_log_entries_one', 'forward_log_entries_chain', 'forward_log_events_once');
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'refusing to adopt relations not owned by %: %', current_user, bad;
  END IF;
END $$;

-- The roles first: the functions below are given to them.
DO $$
DECLARE
  r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['forward_log_writer', 'monthly_report', 'pick_recorder', 'forward_log_scorer',
                           'manual_action_writer'] LOOP
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      BEGIN
        EXECUTE format('CREATE ROLE %I NOLOGIN', r);
      EXCEPTION WHEN duplicate_object OR unique_violation THEN
        NULL;   -- CloudNativePG made it between the check and the CREATE: the role this file wants
      END;
    END IF;
  END LOOP;
END $$;

-- Free data only: every vendor tag free:, no subscription (the header says why).
CREATE OR REPLACE FUNCTION public.forward_log_tags_free(p_tags text[], p_subs text[]) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT cardinality(p_subs) = 0 AND pg_catalog.array_position(p_tags, NULL) IS NULL
     AND NOT EXISTS (SELECT 1 FROM unnest(p_tags) AS t(tag) WHERE t.tag NOT LIKE 'free:_%')
$$;

CREATE TABLE IF NOT EXISTS public.forward_log_entries (
  entry_id         uuid        PRIMARY KEY,
  period           text        NOT NULL CHECK (period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  book             text        NOT NULL CHECK (book IN ('contribution', 'roth_monthly', 'comparator')),
  model_id         text CHECK (model_id ~ '^[A-Za-z0-9][A-Za-z0-9._:-]{0,79}$'),   -- the trial id; null for a comparator
  horizon_months   integer     CHECK (horizon_months IN (1, 12)),
  comparator       text        CHECK (comparator IN ('sp500_fund', 'momentum_fund', 'aieq', 'aied')),
  code_sha         text        NOT NULL,
  criteria_sha     text,
  panels           jsonb       NOT NULL,   -- the PanelRefs the ranking (or the fund's close) read
  stage            text        NOT NULL CHECK (stage IN ('untested', 'paper')),
  recorded_at      timestamptz NOT NULL DEFAULT now(),
  vendor_tags      text[]      NOT NULL CHECK (cardinality(vendor_tags) > 0),
  subscription_ids text[]      NOT NULL DEFAULT '{}',
  prev_hash        bytea       NOT NULL CHECK (length(prev_hash) = 32),
  entry_hash       bytea       NOT NULL CHECK (length(entry_hash) = 32) UNIQUE,
  CONSTRAINT forward_log_entries_free CHECK (public.forward_log_tags_free(vendor_tags, subscription_ids)),
  CONSTRAINT forward_log_entries_kind CHECK (
    (book = 'comparator' AND comparator IS NOT NULL AND model_id IS NULL AND horizon_months IS NULL)
    OR (book <> 'comparator' AND comparator IS NULL AND model_id IS NOT NULL AND horizon_months IS NOT NULL)),
  CONSTRAINT forward_log_entries_chain UNIQUE (prev_hash)
);

-- One entry per period, book and model (or fund): a second `rig record` of a period is refused.
CREATE UNIQUE INDEX IF NOT EXISTS forward_log_entries_one
  ON public.forward_log_entries (period, book, coalesce(model_id, ''), coalesce(comparator, ''));

CREATE TABLE IF NOT EXISTS public.forward_log_lines (
  entry_id       uuid    NOT NULL REFERENCES public.forward_log_entries (entry_id),
  rank           integer NOT NULL CHECK (rank > 0),
  symbol         text    NOT NULL CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  score          numeric CHECK (score > '-Infinity'::numeric AND score < 'Infinity'::numeric),   -- finite; null for a comparator's line
  weight         numeric NOT NULL CHECK (weight > 0 AND weight <= 1),   -- excludes NaN and Infinity
  ref_close      numeric NOT NULL CHECK (ref_close > 0 AND ref_close < 'Infinity'::numeric),   -- NaN sorts above Infinity
  ref_close_date date    NOT NULL,
  ref_fetch_id   uuid    NOT NULL,
  PRIMARY KEY (entry_id, rank),
  UNIQUE (entry_id, symbol)
);

CREATE TABLE IF NOT EXISTS public.forward_log_rankings (
  entry_id uuid    NOT NULL REFERENCES public.forward_log_entries (entry_id),
  symbol   text    NOT NULL CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  rank     integer NOT NULL CHECK (rank > 0),
  score    numeric NOT NULL CHECK (score > '-Infinity'::numeric AND score < 'Infinity'::numeric),
  PRIMARY KEY (entry_id, symbol),
  UNIQUE (entry_id, rank)
);

-- What the message shows of an entry, written only through the rig's gate.
--   ranked   the contribution book's names in rank order
--   held     the Roth book's names
--   added, removed  the Roth book's changes from the previous period's entry
CREATE TABLE IF NOT EXISTS public.forward_log_message_lines (
  entry_id uuid    NOT NULL REFERENCES public.forward_log_entries (entry_id),
  section  text    NOT NULL CHECK (section IN ('ranked', 'held', 'added', 'removed')),
  position integer NOT NULL CHECK (position > 0),
  symbol   text    NOT NULL CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  PRIMARY KEY (entry_id, section, position)
);

CREATE TABLE IF NOT EXISTS public.forward_log_events (
  event_id    bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event_date  date        NOT NULL,
  symbol      text        NOT NULL CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  kind        text        NOT NULL CHECK (kind IN ('start', 'strategy_change', 'closure', 'rename')),
  note        text        NOT NULL CHECK (btrim(note) <> ''),
  source      text        NOT NULL CHECK (btrim(source) <> ''),   -- the filing or page that states it
  recorded_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT forward_log_events_once UNIQUE (symbol, kind, event_date)
);

CREATE TABLE IF NOT EXISTS public.operator_pick_entries (
  entry_id    uuid        PRIMARY KEY,
  period      text        NOT NULL CHECK (period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  recorded_at timestamptz NOT NULL DEFAULT now(),
  details     jsonb
);

CREATE TABLE IF NOT EXISTS public.operator_pick_lines (
  entry_id       uuid    NOT NULL REFERENCES public.operator_pick_entries (entry_id),
  rank           integer NOT NULL CHECK (rank > 0),
  symbol         text    NOT NULL CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  weight         numeric NOT NULL CHECK (weight > 0 AND weight <= 1),   -- excludes NaN and Infinity
  ref_close      numeric NOT NULL CHECK (ref_close > 0 AND ref_close < 'Infinity'::numeric),   -- NaN sorts above Infinity
  ref_close_date date    NOT NULL,
  ref_fetch_id   uuid,
  PRIMARY KEY (entry_id, rank),
  UNIQUE (entry_id, symbol)
);

-- Settlement is not a column: a row is never updated. kalshi_trade_results reads it from the Kalshi
-- rows go-event-feed collects.
CREATE TABLE IF NOT EXISTS public.kalshi_trade_log (
  trade_id          uuid        PRIMARY KEY,
  market_ticker     text        NOT NULL CHECK (market_ticker ~ '^[A-Z0-9][A-Z0-9._-]{0,63}$'),
  recorded_at       timestamptz NOT NULL DEFAULT now(),
  our_probability   numeric     NOT NULL CHECK (our_probability > 0 AND our_probability < 1),   -- excludes NaN
  prediction_source text        NOT NULL CHECK (prediction_source IN ('model', 'operator_estimate')),
  kalshi_price      numeric     NOT NULL CHECK (kalshi_price > 0 AND kalshi_price < 1),
  gap_after_fees    numeric     NOT NULL CHECK (gap_after_fees > -1 AND gap_after_fees < 1),
  side              text        NOT NULL CHECK (side IN ('yes', 'no')),
  contracts         integer     NOT NULL CHECK (contracts > 0),
  stake             numeric     NOT NULL CHECK (stake > 0 AND stake < 'Infinity'::numeric)
);

-- Nothing is updated, deleted or truncated, by anyone: deleting a row would change an entry its
-- hash covers or break the chain.
CREATE OR REPLACE FUNCTION public.forward_log_no_change() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    RAISE EXCEPTION '% is insert-only: a row is never updated', TG_TABLE_NAME
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RAISE EXCEPTION '% is insert-only: a row is never deleted', TG_TABLE_NAME
    USING ERRCODE = 'insufficient_privilege';
END;
$$;

-- The month's first weekday at 09:30 New York: the earliest its first open can be.
CREATE OR REPLACE FUNCTION public.forward_log_first_open(p_period text) RETURNS timestamptz
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT ((d + time '09:30') AT TIME ZONE 'America/New_York')
    FROM (SELECT min(x)::date AS d
            FROM generate_series(to_date(p_period || '-01', 'YYYY-MM-DD'),
                                 to_date(p_period || '-01', 'YYYY-MM-DD') + 6, interval '1 day') AS x
           WHERE extract(isodow FROM x) < 6) AS first_weekday
$$;

-- Who may insert into each table: its writer role, or the tables' owner (the migration role).
CREATE OR REPLACE FUNCTION public.forward_log_writer_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF pg_catalog.pg_has_role(current_user, TG_ARGV[0], 'MEMBER') IS NOT TRUE
     AND pg_catalog.pg_has_role(current_user,
           (SELECT c.relowner FROM pg_catalog.pg_class c WHERE c.oid = TG_RELID), 'MEMBER') IS NOT TRUE THEN
    RAISE EXCEPTION '% is written only by %', TG_TABLE_NAME, TG_ARGV[0]
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.forward_log_entry_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  head bytea;
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'an entry is recorded at its transaction''s own time, now(), not %', NEW.recorded_at
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.book <> 'comparator' AND pg_catalog.clock_timestamp() >= public.forward_log_first_open(NEW.period) THEN
    RAISE EXCEPTION 'a % entry for % is recorded before the period''s first open (%), not at %',
      NEW.book, NEW.period, public.forward_log_first_open(NEW.period), pg_catalog.clock_timestamp()
      USING ERRCODE = 'check_violation';
  END IF;
  -- One chain: the head is read under the lock every writer takes.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('forward_log_chain'));
  SELECT e.entry_hash INTO head FROM public.forward_log_entries e
   WHERE NOT EXISTS (SELECT 1 FROM public.forward_log_entries n WHERE n.prev_hash = e.entry_hash);
  IF NEW.prev_hash IS DISTINCT FROM coalesce(head, pg_catalog.decode(pg_catalog.repeat('00', 32), 'hex')) THEN
    RAISE EXCEPTION 'an entry''s prev_hash is the chain head''s entry_hash'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- At commit: a model entry has its lines and its ranking, a comparator entry exactly one line.
CREATE OR REPLACE FUNCTION public.forward_log_entry_whole() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  n_lines bigint;
  n_ranks bigint;
BEGIN
  SELECT count(*) INTO n_lines FROM public.forward_log_lines WHERE entry_id = NEW.entry_id;
  SELECT count(*) INTO n_ranks FROM public.forward_log_rankings WHERE entry_id = NEW.entry_id;
  IF NEW.book = 'comparator' AND (n_lines <> 1 OR n_ranks <> 0) THEN
    RAISE EXCEPTION 'a comparator entry has exactly one line and no ranking (entry %)', NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.book <> 'comparator' AND (n_lines = 0 OR n_ranks = 0) THEN
    RAISE EXCEPTION 'a model entry is written with its lines and its ranking (entry %)', NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.book <> 'comparator' AND pg_catalog.clock_timestamp() >= public.forward_log_first_open(NEW.period) THEN
    RAISE EXCEPTION 'a % entry for % commits before the period''s first open (%)',
      NEW.book, NEW.period, public.forward_log_first_open(NEW.period)
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;

-- A child row only for an entry this transaction inserted (the brief's xmin rule). xmin is a 32-bit
-- transaction id; the current id is compared modulo 2^32.
CREATE OR REPLACE FUNCTION public.forward_log_child_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  parent_xmin text;
  parent_book text;
  parent_period text;
BEGIN
  SELECT e.xmin::text, e.book, e.period INTO parent_xmin, parent_book, parent_period
    FROM public.forward_log_entries e WHERE e.entry_id = NEW.entry_id;
  IF parent_xmin IS NULL
     OR parent_xmin::bigint <> (pg_catalog.pg_current_xact_id()::text::numeric % 4294967296)::bigint THEN
    RAISE EXCEPTION '% rows are written with their entry, in the transaction that inserted it (entry %)',
      TG_TABLE_NAME, NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  IF parent_book <> 'comparator' AND pg_catalog.clock_timestamp() >= public.forward_log_first_open(parent_period) THEN
    RAISE EXCEPTION '% rows of a % entry for % are written before the first open', TG_TABLE_NAME, parent_book, parent_period
      USING ERRCODE = 'check_violation';
  END IF;
  -- A comparator has one line and nothing else, checked as each row arrives (the commit check can be
  -- run early with SET CONSTRAINTS ... IMMEDIATE).
  IF parent_book = 'comparator' AND (TG_TABLE_NAME <> 'forward_log_lines'
       OR EXISTS (SELECT 1 FROM public.forward_log_lines l WHERE l.entry_id = NEW.entry_id)) THEN
    RAISE EXCEPTION 'a comparator entry has exactly one line and no ranking or message line (entry %)', NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_pick_child_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  parent_xmin text;
BEGIN
  SELECT e.xmin::text INTO parent_xmin FROM public.operator_pick_entries e WHERE e.entry_id = NEW.entry_id;
  IF parent_xmin IS NULL
     OR parent_xmin::bigint <> (pg_catalog.pg_current_xact_id()::text::numeric % 4294967296)::bigint THEN
    RAISE EXCEPTION 'operator_pick_lines rows are written with their entry, in the transaction that inserted it (entry %)',
      NEW.entry_id
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- A Kalshi trade is recorded before its market settles. Reads the collected Kalshi rows, which the
-- writer cannot, so it runs as forward_log_scorer.
CREATE OR REPLACE FUNCTION public.kalshi_trade_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'a trade is recorded at its transaction''s own time, now()'
      USING ERRCODE = 'check_violation';
  END IF;
  IF EXISTS (SELECT 1 FROM public.events e
              WHERE e.source = 'kalshi' AND e.event_type = 'market_price' AND e.source_event_id = NEW.market_ticker
                AND (coalesce(e.payload->>'result', '') <> ''
                     OR e.payload->>'status' IN ('settled', 'finalized', 'closed', 'determined'))) THEN
    -- The messages name no market: which markets the operator trades is private.
    RAISE EXCEPTION 'the market has settled: a trade is recorded before settlement'
      USING ERRCODE = 'check_violation';
  END IF;
  -- Fail closed: the latest collected row of the market says it is open (status active or open) with
  -- its close time still ahead, so a market never collected, closed, or past its close time is refused.
  -- (go-event-feed writes a row only when the market changes, so its age says nothing.)
  IF NOT EXISTS (SELECT 1 FROM (SELECT e.payload FROM public.events e
                                 WHERE e.source = 'kalshi' AND e.event_type = 'market_price'
                                   AND e.source_event_id = NEW.market_ticker
                                 ORDER BY e.received_at DESC LIMIT 1) AS latest
                  WHERE latest.payload->>'status' IN ('active', 'open')
                    AND latest.payload->>'close_time' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T'
                    AND (latest.payload->>'close_time')::timestamptz > pg_catalog.clock_timestamp()) THEN
    RAISE EXCEPTION 'the market is not seen open: a trade is recorded only while its latest collected row is open with its close ahead'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.forward_log_events_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'an event is recorded at its transaction''s own time, now()'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_pick_entry_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NEW.recorded_at IS DISTINCT FROM now() THEN
    RAISE EXCEPTION 'an operator-pick entry is recorded at its transaction''s own time, now()'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- The triggers. Dropped and made again, so a re-run of this file leaves exactly these.
DO $$
DECLARE
  t text;
  writer text;
BEGIN
  FOR t, writer IN VALUES ('forward_log_entries', 'forward_log_writer'), ('forward_log_lines', 'forward_log_writer'),
      ('forward_log_rankings', 'forward_log_writer'), ('forward_log_message_lines', 'forward_log_writer'),
      ('forward_log_events', 'forward_log_writer'), ('kalshi_trade_log', 'forward_log_writer'),
      ('operator_pick_entries', 'pick_recorder'), ('operator_pick_lines', 'pick_recorder') LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', t || '_no_update', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change()', t || '_no_update', t);
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', t || '_no_delete', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE DELETE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change()', t || '_no_delete', t);
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', t || '_no_truncate', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE TRUNCATE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change()', t || '_no_truncate', t);
    -- "a_" sorts first: who may write is checked before anything else (triggers fire in name order).
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', 'a_' || t || '_writer', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.forward_log_writer_guard(%L)', 'a_' || t || '_writer', t, writer);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['forward_log_lines', 'forward_log_rankings', 'forward_log_message_lines'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', t || '_with_entry', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.forward_log_child_guard()', t || '_with_entry', t);
  END LOOP;
END $$;

DROP TRIGGER IF EXISTS forward_log_entries_guard ON public.forward_log_entries;
CREATE TRIGGER forward_log_entries_guard
  BEFORE INSERT ON public.forward_log_entries
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_entry_guard();

DROP TRIGGER IF EXISTS forward_log_entries_whole ON public.forward_log_entries;
CREATE CONSTRAINT TRIGGER forward_log_entries_whole
  AFTER INSERT ON public.forward_log_entries
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_entry_whole();

DROP TRIGGER IF EXISTS forward_log_events_guard ON public.forward_log_events;
CREATE TRIGGER forward_log_events_guard
  BEFORE INSERT ON public.forward_log_events
  FOR EACH ROW EXECUTE FUNCTION public.forward_log_events_guard();

DROP TRIGGER IF EXISTS operator_pick_entries_guard ON public.operator_pick_entries;
CREATE TRIGGER operator_pick_entries_guard
  BEFORE INSERT ON public.operator_pick_entries
  FOR EACH ROW EXECUTE FUNCTION public.operator_pick_entry_guard();

DROP TRIGGER IF EXISTS operator_pick_lines_with_entry ON public.operator_pick_lines;
CREATE TRIGGER operator_pick_lines_with_entry
  BEFORE INSERT ON public.operator_pick_lines
  FOR EACH ROW EXECUTE FUNCTION public.operator_pick_child_guard();

DROP TRIGGER IF EXISTS kalshi_trade_log_guard ON public.kalshi_trade_log;
CREATE TRIGGER kalshi_trade_log_guard
  BEFORE INSERT ON public.kalshi_trade_log
  FOR EACH ROW EXECUTE FUNCTION public.kalshi_trade_guard();

-- A delisted pick's consideration, entered by the operator through `rig action add` with the filing
-- that states it (an 8-K or merger proxy). The rig cannot write corporate_actions otherwise.
CREATE OR REPLACE FUNCTION public.record_manual_action(p_symbol text, p_action text, p_effective_date date,
  p_amount numeric, p_filing text, p_note text)
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  id bigint;
BEGIN
  IF p_symbol IS NULL OR p_symbol !~ '^[A-Z][A-Z0-9.\-]{0,15}$' THEN
    -- No value in a message: what the operator enters is private.
    RAISE EXCEPTION 'a symbol is upper-case letters, digits, ''.'' and ''-''' USING ERRCODE = 'check_violation';
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('delisting', 'merger') THEN
    RAISE EXCEPTION 'a manual action is a delisting or a merger' USING ERRCODE = 'check_violation';
  END IF;
  IF p_effective_date IS NULL OR p_amount IS NULL OR p_amount < 0 OR p_amount >= 'Infinity'::numeric THEN  -- NaN sorts above Infinity
    RAISE EXCEPTION 'a manual action has its effective date and the consideration per share (0 or more)' USING ERRCODE = 'check_violation';
  END IF;
  IF coalesce(btrim(p_filing), '') = '' THEN
    RAISE EXCEPTION 'a manual action names the filing that states it' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO public.corporate_actions (source, symbol, action, effective_date, ratio, amount, details, known_at, row_hash)
  VALUES ('manual', p_symbol, p_action, p_effective_date, NULL, p_amount,
          jsonb_build_object('filing', p_filing, 'note', p_note), now(),
          sha256(convert_to(concat_ws(E'\x1f', 'manual', p_symbol, p_action, p_effective_date::text, p_amount::text, p_filing), 'UTF8')))
  RETURNING action_id INTO id;
  RETURN id;
END;
$$;

-- Everything the monthly message shows, and nothing more (brief 4.7). Rows:
--   section entry    one per model entry: status 'shown' when its data is free, else 'withheld' (the entries' free-data check refuses such an entry; this is the second line of defence)
--   section ranked, held, added, removed  the gate-passed message lines of free entries
--   section record   per book or fund and horizon: the mean holding score, in points after tax against
--                    the same dollars in the S&P 500 fund on the same dates; status ok, incomplete
--                    (a pick whose quotes stopped with no manual consideration, or no fund line for
--                    the period) or pending (no entry that old yet)
--   section head     the chain head's entry_hash
-- Holding scores (brief 4.5): both ends of each return from one series, price_series(symbol, now()),
-- never the stored ref_close against a later close, so a split between them is neutral. The start is
-- the close on the reference date itself; the end is the horizon date's session, the last close at
-- most 4 days before it (a weekend and a holiday). A pick whose series ends earlier than that is valued
-- at a `manual` delisting or merger consideration, else the entry is incomplete for that horizon (no
-- older close stands in for either end). After tax as if sold at the horizon:
-- 28.4% on a net gain under 12 months, 19.4% from 12, no credit for a net loss (it offsets no other
-- income, rig/aftertax.py), on both sides. Only entries whose tags are all free are scored or shown.
-- The account lines wait for market-data phase 26's account record table.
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
    SELECT fe.entry_id, fe.period, fe.book, coalesce(fe.comparator, fe.book) AS key, fe.stage, fe.recorded_at
      FROM free_entries fe
    UNION ALL
    SELECT o.entry_id, o.period, 'operator'::text, 'operator'::text, NULL::text, o.recorded_at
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
    -- day is then missing, and the score incomplete). Finite closes only.
    SELECT s.symbol, p.trade_date, p.close
      FROM syms s CROSS JOIN LATERAL public.price_series(s.symbol, now(), 'schwab'::text) AS p
      JOIN public.price_daily d ON d.source = 'schwab' AND d.symbol = s.symbol AND d.trade_date = p.trade_date
                               AND d.fetch_id = p.fetch_id
     WHERE p.close > 0 AND p.close < 'Infinity'::numeric
       AND d.vendor = 'free' AND d.subscription_id IS NULL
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
           (SELECT max(se.trade_date) FROM series se WHERE se.symbol = eh.bench_symbol
             AND se.trade_date <= eh.d1 AND se.trade_date >= eh.d1 - 4) AS e1
      FROM entry_h eh
     WHERE eh.d0 IS NOT NULL
       AND eh.d1 <= coalesce((SELECT ld.last_date FROM last_day ld WHERE ld.symbol = eh.bench_symbol),
                             CASE WHEN eh.bench_symbol IS NULL THEN (SELECT max(ld.last_date) FROM last_day ld) END)
  ),
  line_h AS (
    SELECT r.entry_id, r.months, al.weight,
           (SELECT se.close FROM series se WHERE se.symbol = al.symbol AND se.trade_date = al.ref_close_date) AS p0,
           CASE WHEN ld.last_date >= r.e1 THEN
                  (SELECT se.close FROM series se WHERE se.symbol = al.symbol AND se.trade_date = r.e1)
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
  ),
  entry_ret AS (
    SELECT lh.entry_id, lh.months,
           CASE WHEN bool_and(lh.p0 IS NOT NULL AND lh.p1 IS NOT NULL)
                THEN sum(lh.weight * (lh.p1 / lh.p0 - 1)) / sum(lh.weight) END AS r
      FROM line_h lh GROUP BY lh.entry_id, lh.months
  ),
  bench_ret AS (
    SELECT r.entry_id, r.months,
           (SELECT se.close FROM series se WHERE se.symbol = r.bench_symbol AND se.trade_date = r.e1)
           / (SELECT se.close FROM series se WHERE se.symbol = r.bench_symbol AND se.trade_date = r.d0) - 1 AS b
      FROM reached r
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
    SELECT sc.key, min(sc.book) AS book,
           (SELECT sc2.stage FROM scored sc2 WHERE sc2.key = sc.key ORDER BY sc2.recorded_at DESC LIMIT 1) AS stage,
           (SELECT l.symbol FROM scored sc3 JOIN public.forward_log_lines l ON l.entry_id = sc3.entry_id
             WHERE sc3.key = sc.key AND sc3.book = 'comparator' ORDER BY sc3.recorded_at DESC LIMIT 1) AS fund_symbol,
           min(eh.d0) AS since
      FROM scored sc LEFT JOIN entry_h eh ON eh.entry_id = sc.entry_id
     WHERE sc.key <> 'sp500_fund'
     GROUP BY sc.key
  ),
  record AS (
    SELECT k.key, k.book, k.stage, k.fund_symbol, k.since, h.months,
           count(es.entry_id)::integer AS n,
           bool_or(es.pts IS NULL) AS any_incomplete,
           round(avg(es.pts), 2) AS pts
      FROM keys k CROSS JOIN horizons h
      LEFT JOIN entry_score es ON es.key = k.key AND es.months = h.months
     GROUP BY k.key, k.book, k.stage, k.fund_symbol, k.since, h.months
  )
  SELECT e.period, 'entry'::text, e.book, e.model_id, e.stage, NULL::integer, NULL::text, e.horizon_months,
         NULL::numeric, NULL::integer,
         CASE WHEN e.entry_id IN (SELECT fe.entry_id FROM free_entries fe) THEN 'shown' ELSE 'withheld' END, NULL::text
    FROM public.forward_log_entries e
   WHERE e.book <> 'comparator'
  UNION ALL
  SELECT fe.period, m.section, fe.book, fe.model_id, fe.stage, m.position, m.symbol, fe.horizon_months,
         NULL::numeric, NULL::integer, NULL::text, NULL::text
    FROM free_entries fe JOIN public.forward_log_message_lines m ON m.entry_id = fe.entry_id
  UNION ALL
  SELECT NULL::text, 'record'::text, rc.book, coalesce(rc.fund_symbol, rc.key), rc.stage, NULL::integer, rc.fund_symbol,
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

CREATE OR REPLACE VIEW public.monthly_report_v AS
  SELECT * FROM public.forward_log_report();

-- Owners: the definer functions run with exactly their owner's grants below.
ALTER FUNCTION public.forward_log_report() OWNER TO forward_log_scorer;
ALTER VIEW public.monthly_report_v OWNER TO forward_log_scorer;
ALTER FUNCTION public.kalshi_trade_guard() OWNER TO forward_log_scorer;
ALTER FUNCTION public.record_manual_action(text, text, date, numeric, text, text) OWNER TO manual_action_writer;

-- Settlement of each trade, from the collected Kalshi rows (owner only). It runs as its caller, so
-- the trade log's row-level security applies to whoever reads it.
CREATE OR REPLACE VIEW public.kalshi_trade_results WITH (security_invoker = true) AS
  SELECT t.trade_id, t.market_ticker, t.recorded_at, t.side, t.contracts, t.kalshi_price, t.our_probability,
         t.prediction_source, s.settled_at, s.result,
         CASE WHEN s.result IS NULL THEN NULL ELSE s.result = t.side END AS won
    FROM public.kalshi_trade_log t
    LEFT JOIN LATERAL (
      SELECT e.received_at AS settled_at, e.payload->>'result' AS result
        FROM public.events e
       WHERE e.source = 'kalshi' AND e.event_type = 'market_price' AND e.source_event_id = t.market_ticker
         AND coalesce(e.payload->>'result', '') <> ''
       ORDER BY e.received_at LIMIT 1) AS s ON true;

-- Grants. Functions are executable by PUBLIC unless revoked: the definer functions are not.
REVOKE ALL ON FUNCTION public.forward_log_report() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_manual_action(text, text, date, numeric, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.kalshi_trade_guard() FROM PUBLIC;

GRANT SELECT ON public.price_daily, public.price_fetches, public.corporate_actions, public.events,
  public.forward_log_entries, public.forward_log_lines, public.forward_log_rankings, public.forward_log_message_lines,
  public.forward_log_events, public.operator_pick_entries, public.operator_pick_lines TO forward_log_scorer;

GRANT INSERT ON public.corporate_actions TO manual_action_writer;
GRANT SELECT (action_id) ON public.corporate_actions TO manual_action_writer;   -- RETURNING action_id

GRANT SELECT, INSERT ON public.forward_log_entries, public.forward_log_lines, public.forward_log_rankings,
  public.forward_log_message_lines, public.forward_log_events, public.kalshi_trade_log TO forward_log_writer;
GRANT EXECUTE ON FUNCTION public.record_manual_action(text, text, date, numeric, text, text) TO forward_log_writer;
ALTER ROLE forward_log_writer SET statement_timeout = '120s';
ALTER ROLE forward_log_writer SET idle_in_transaction_session_timeout = '60s';

GRANT SELECT ON public.monthly_report_v TO monthly_report;
GRANT EXECUTE ON FUNCTION public.forward_log_report() TO monthly_report;
ALTER ROLE monthly_report SET default_transaction_read_only = on;
ALTER ROLE monthly_report SET statement_timeout = '60s';

-- Private rows: row-level security, so pg_read_all_data (grafana, marketstore) reads none of them.
-- The tables' owner is not subject to it; the scorer reads operator picks for the report.
-- pg_read_all_data also reads pg_statistic, whose value lists would show these rows' values after
-- ANALYZE: no statistics are gathered on these tables' columns (each is a few rows a month).
DO $$
DECLARE
  c record;
BEGIN
  FOR c IN SELECT a.attrelid::regclass AS rel, a.attname FROM pg_catalog.pg_attribute a
            WHERE a.attrelid IN ('public.kalshi_trade_log'::regclass, 'public.operator_pick_entries'::regclass,
                                 'public.operator_pick_lines'::regclass)
              AND a.attnum > 0 AND NOT a.attisdropped LOOP
    EXECUTE format('ALTER TABLE %s ALTER COLUMN %I SET STATISTICS 0', c.rel, c.attname);
  END LOOP;
END $$;
ALTER TABLE public.kalshi_trade_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operator_pick_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operator_pick_lines ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS kalshi_trade_log_writer ON public.kalshi_trade_log;
CREATE POLICY kalshi_trade_log_writer ON public.kalshi_trade_log TO forward_log_writer USING (true) WITH CHECK (true);
DROP POLICY IF EXISTS operator_pick_entries_readers ON public.operator_pick_entries;
CREATE POLICY operator_pick_entries_readers ON public.operator_pick_entries TO pick_recorder, forward_log_scorer
  USING (true) WITH CHECK (true);
DROP POLICY IF EXISTS operator_pick_lines_readers ON public.operator_pick_lines;
CREATE POLICY operator_pick_lines_readers ON public.operator_pick_lines TO pick_recorder, forward_log_scorer
  USING (true) WITH CHECK (true);

GRANT SELECT ON public.account_snapshots, public.position_snapshots TO pick_recorder;
GRANT SELECT, INSERT ON public.operator_pick_entries, public.operator_pick_lines TO pick_recorder;

-- Comparator events known now (data-estate brief 2026-12-investing-products, claims MG4d, MG4f, AF5d).
INSERT INTO public.forward_log_events (event_date, symbol, kind, note, source)
SELECT DATE '2026-12-18', 'AIED', 'strategy_change',
       'AMOM becomes Defiance LLM Catalyst Momentum ETF (AIED): new sponsor, price momentum with news read by large language models; effective 60 days after the supplement of 2026-10-19. The comparison starts here.',
       'https://www.sec.gov/Archives/edgar/data/1547950/000121390026091721/ea0302428-01_497.htm'
WHERE NOT EXISTS (SELECT 1 FROM public.forward_log_events WHERE symbol = 'AIED' AND kind = 'strategy_change');

INSERT INTO public.forward_log_events (event_date, symbol, kind, note, source)
SELECT DATE '2026-07-24', 'QRFT', 'closure',
       'Qraft AI-Enhanced U.S. Large Cap ETF liquidated on or about 2026-07-24 (last trading day about 2026-07-21); recorded, not dropped.',
       'https://finviz.com/news/364968/exchange-traded-concepts-to-close-and-liquidate-qraft-ai-enhanced-us-large-cap-etf-nyse-qrft'
WHERE NOT EXISTS (SELECT 1 FROM public.forward_log_events WHERE symbol = 'QRFT' AND kind = 'closure');
