-- Daily listing snapshots (market-data phase 27; data-estate recommendation-system design brief, section 4.2).
-- go-event-feed reads Nasdaq Trader's two symbol lists and SEC's company tickers file once a day and
-- publishes one message per row on stream LISTINGS; go-market-store writes them here. The lists show
-- only today, so a day not recorded is lost: in two years this is our own record of which US stocks
-- existed on each date.
--
-- The load rule (design brief 4.2): one poll of all three sources is one attempt, `run_id`; a retry is a
-- new attempt with a new id, never more rows on an old one. An attempt's status is its latest row in
-- listing_snapshot_runs, `complete` is final, and an attempt becomes `complete` only in a transaction
-- that counts its own stored rows and finds, for every source, exactly the count the poller declared.
-- A reader sees only complete attempts (the two views below, and a pin that names a run_id).
-- The trigger enforces the last two rules whichever process writes, so the writer cannot get them wrong.
--
-- Nasdaq Trader's site terms limit storing its content to personal, non-commercial use, and SEC's
-- company tickers are public: the rows of a source are told apart by `source`, so a purge under
-- Nasdaq's terms is DELETE FROM listing_snapshots WHERE source IN ('nasdaqlisted', 'otherlisted').
-- About 23,700 rows a day (5,601 nasdaqlisted + 7,711 otherlisted + 10,341 SEC rows on 2026-12-08),
-- so about 8.7 million rows a year: plain tables, no hypertable (the primary key is fixed by the design
-- brief and does not hold the date) and no retention policy, because the lists cannot be re-fetched.

CREATE TABLE IF NOT EXISTS public.listing_snapshots (
  run_id         uuid        NOT NULL,   -- the attempt; one per poll of all three sources
  snapshot_date  date        NOT NULL,   -- the New York date the poll ran
  source         text        NOT NULL CHECK (source IN ('nasdaqlisted', 'otherlisted', 'sec_company_tickers')),
  symbol         text        NOT NULL,   -- as the source delivered it
  name           text,
  exchange       text,                   -- Nasdaq Trader's otherlisted codes named (N = NYSE ...), SEC's as delivered
  is_etf         boolean,                -- NULL for SEC, which does not say
  is_test_issue  boolean,                -- NULL for SEC, which does not say
  cik            bigint,                 -- SEC only
  security_class text        NOT NULL CHECK (security_class IN ('common', 'preferred', 'warrant', 'unit', 'right', 'adr', 'other')),
  raw            jsonb       NOT NULL,   -- every field of the source's row, as delivered
  received_at    timestamptz NOT NULL,   -- when go-event-feed received the file the row came from
  PRIMARY KEY (run_id, source, symbol)
);

CREATE INDEX IF NOT EXISTS listing_snapshots_by_date
  ON public.listing_snapshots (snapshot_date, source, symbol);

-- One row per status change of an attempt; nothing is updated. status_id orders them.
CREATE TABLE IF NOT EXISTS public.listing_snapshot_runs (
  status_id     bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_id        uuid        NOT NULL,
  snapshot_date date        NOT NULL,
  row_counts    jsonb       NOT NULL DEFAULT '{}'::jsonb,  -- one count per source, as the poller declared them; {} before it did
  status        text        NOT NULL CHECK (status IN ('loading', 'complete', 'failed')),
  completed_at  timestamptz,                               -- set on the `complete` row only
  recorded_at   timestamptz NOT NULL DEFAULT now(),
  details       jsonb,                                     -- why a run failed; the stored counts; each source file's own time
  CONSTRAINT listing_snapshot_runs_completed_at CHECK ((status = 'complete') = (completed_at IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS listing_snapshot_runs_by_run
  ON public.listing_snapshot_runs (run_id, status_id DESC);

CREATE UNIQUE INDEX IF NOT EXISTS listing_snapshot_runs_one_complete
  ON public.listing_snapshot_runs (run_id) WHERE status = 'complete';

-- Runs under the lock of their run_id, so two writers cannot interleave a count and a status row.
CREATE OR REPLACE FUNCTION public.listing_snapshot_runs_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  stored jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.run_id::text, 0));
  IF EXISTS (SELECT 1 FROM public.listing_snapshot_runs WHERE run_id = NEW.run_id AND status = 'complete') THEN
    RAISE EXCEPTION 'listing run % is complete: no status row may follow it', NEW.run_id
      USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF NEW.status = 'complete' THEN
    SELECT coalesce(jsonb_object_agg(source, n), '{}'::jsonb) INTO stored
      FROM (SELECT source, count(*) AS n FROM public.listing_snapshots WHERE run_id = NEW.run_id GROUP BY source) c;
    IF NEW.row_counts = '{}'::jsonb OR stored IS DISTINCT FROM NEW.row_counts THEN
      RAISE EXCEPTION 'listing run % is not complete: stored rows % differ from the declared counts %', NEW.run_id, stored, NEW.row_counts
        USING ERRCODE = 'integrity_constraint_violation';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS listing_snapshot_runs_guard ON public.listing_snapshot_runs;
CREATE TRIGGER listing_snapshot_runs_guard
  BEFORE INSERT ON public.listing_snapshot_runs
  FOR EACH ROW EXECUTE FUNCTION public.listing_snapshot_runs_guard();

-- What a reader may see: complete attempts only.
CREATE OR REPLACE VIEW public.listing_snapshot_complete_runs AS
  SELECT run_id, snapshot_date, row_counts, completed_at, details
  FROM public.listing_snapshot_runs
  WHERE status = 'complete';

-- "A listing snapshot" for the present: the latest complete run of each date, and only that run's rows.
-- A read as of an earlier time or a pin takes a run from listing_snapshot_complete_runs by completed_at
-- or run_id and joins listing_snapshots itself.
CREATE OR REPLACE VIEW public.listing_snapshots_latest AS
  SELECT s.*
  FROM public.listing_snapshots s
  JOIN (
    SELECT DISTINCT ON (snapshot_date) run_id
    FROM public.listing_snapshot_complete_runs
    ORDER BY snapshot_date, completed_at DESC, run_id
  ) r ON r.run_id = s.run_id;
