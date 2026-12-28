-- What a practice trial on Sharadar's rows leaves (data-estate phase 3zj; chalupa-brain data-estate brief
-- 2026-12-practice-runner-design). The CronJob `practice` in namespace sharadar (py-ranking-rig scripts/practice/runner.py)
-- runs what a session asked for in a merged file, and these tables are the only way its results leave that namespace:
--   derived.practice_runs     one request, once: what it asked for, and that it was started or refused
--   derived.practice_ends     how a started one ended
--   derived.practice_figures  the rounded figures of one that finished
--   derived.practice_results  (a view) all of it, each result beside its run's number and how many runs there have been
-- `derived` is what has been released from a licensed set (038): it may be read here.
--
-- The runner's code decides what is kept. The rules below hold whatever it does: a figure has a name on the list and at most
-- four decimals, no more than 500 of them are added in 24 hours (operator, 2026-12-27), and an outcome, a reason and a treatment
-- are each one of a few words. A request's name, a criteria file's, `error` and `error_in` are held to a shape only: that they
-- are a merged file's, a Python exception's class and a module of ours is the runner's to see to. Nothing is updated or deleted, and an end and its figures are one transaction's.
--
-- practice_run_writer (LOGIN, a CloudNativePG managed role): SELECT and INSERT on these three tables, and no other table.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

DO $$ BEGIN
  IF EXISTS (SELECT FROM pg_class WHERE relnamespace = 'derived'::regnamespace AND relname LIKE 'practice\_%' AND pg_get_userbyid(relowner) <> current_user) THEN
    RAISE EXCEPTION '062: a relation derived.practice_... belongs to another role than %', current_user;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'practice_run_writer') THEN
    CREATE ROLE practice_run_writer NOLOGIN;
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;   -- CloudNativePG made it between the check and the CREATE
END $$;

CREATE TABLE IF NOT EXISTS derived.practice_runs (
  request      text        CONSTRAINT practice_runs_pkey PRIMARY KEY
                           CONSTRAINT practice_runs_request CHECK (request ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}-[a-z0-9][a-z0-9-]{0,59}$'),
  request_sha  text        NOT NULL CONSTRAINT practice_runs_request_sha CHECK (request_sha ~ '^[0-9a-f]{40}$'),
  main_commit  text        NOT NULL CONSTRAINT practice_runs_commit CHECK (main_commit ~ '^[0-9a-f]{40}$'),
  code_sha     text        NOT NULL CONSTRAINT practice_runs_code CHECK (code_sha ~ '^[0-9a-f]{40}$'),
  outcome      text        NOT NULL,
  reason       text,
  criteria     text        CONSTRAINT practice_runs_criteria CHECK (criteria ~ '^criteria/monthly/[a-z0-9][a-z0-9-]{0,79}\.md$'),
  criteria_sha text        CONSTRAINT practice_runs_criteria_sha CHECK (criteria_sha ~ '^[0-9a-f]{40}$'),
  -- Which run this is of all there have been, and how many the operator allowed by then (2026-12-27).
  run_number   integer     CONSTRAINT practice_runs_number UNIQUE,
  runs_allowed integer,
  started_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT practice_runs_outcome CHECK (
    (outcome = 'started' AND reason IS NULL AND num_nulls(criteria, criteria_sha, run_number, runs_allowed) = 0 AND run_number BETWEEN 1 AND runs_allowed)
    OR (outcome = 'refused' AND num_nonnulls(criteria, criteria_sha, run_number, runs_allowed) = 0 AND reason IS NOT NULL AND reason IN (
        'shape', 'criteria_missing', 'criteria_changed', 'counted', 'boundary', 'book', 'period', 'horizon', 'dataset')))
);
COMMENT ON TABLE derived.practice_runs IS
  'Practice trials on Sharadar''s development years, asked for in py-ranking-rig practice/requests/. A look at those years even where it did not finish. Never evidence of a counted trial.';

CREATE TABLE IF NOT EXISTS derived.practice_ends (
  request    text        CONSTRAINT practice_ends_pkey PRIMARY KEY CONSTRAINT practice_ends_run REFERENCES derived.practice_runs (request),
  outcome    text        NOT NULL,
  reason     text,
  error      text        CONSTRAINT practice_ends_error CHECK (error ~ '^[A-Za-z]{1,60}$'),
  error_in   text        CONSTRAINT practice_ends_error_in CHECK (error_in ~ '^[a-z_0-9]{1,40}$'),
  error_line integer     CONSTRAINT practice_ends_error_line CHECK (error_line BETWEEN 1 AND 99999),
  held_back  smallint    CONSTRAINT practice_ends_held_back CHECK (held_back BETWEEN 0 AND 999),
  ended_at   timestamptz NOT NULL DEFAULT clock_timestamp(),   -- now() is when the transaction began
  CONSTRAINT practice_ends_outcome CHECK (
    (outcome = 'finished' AND held_back IS NOT NULL AND num_nonnulls(reason, error, error_in, error_line) = 0)
    OR (outcome = 'failed' AND error IS NOT NULL AND num_nonnulls(reason, held_back) = 0 AND num_nonnulls(error_in, error_line) IN (0, 2))
    OR (outcome = 'withheld' AND reason IS NOT NULL AND reason IN ('too_few_stocks', 'too_few_periods', 'mostly_one_score', 'days_figures_used')
        AND num_nonnulls(error, error_in, error_line, held_back) = 0)
    OR (outcome = 'lost' AND num_nonnulls(reason, error, error_in, error_line, held_back) = 0))
);
COMMENT ON COLUMN derived.practice_ends.held_back IS 'figures with no rule for their rounding, which were not kept';
COMMENT ON COLUMN derived.practice_ends.outcome IS 'lost: the pod ended before it could say how';

CREATE TABLE IF NOT EXISTS derived.practice_figures (
  request   text             NOT NULL CONSTRAINT practice_figures_end REFERENCES derived.practice_ends (request),
  treatment text             NOT NULL CONSTRAINT practice_figures_treatment CHECK (treatment IN ('rig_rule', 'last_price')),
  name      text             NOT NULL,
  value     double precision,
  under_ten boolean          NOT NULL,
  CONSTRAINT practice_figures_pkey PRIMARY KEY (request, treatment, name),
  -- py-ranking-rig scripts/practice/coarse.py's names: a new one is a migration.
  CONSTRAINT practice_figures_name CHECK (name IN ('cohort_months', 'delisted_rows', 'inconclusive', 'lag_flag', 'lag_ic', 'deflated_sharpe') OR name ~
    '^(survivors_|worst_)?(cohort|n_months|mean_ic|ic_t_stat|top_decile_excess_mean|top_decile_excess_t_stat)$'),
  CONSTRAINT practice_figures_value CHECK (value IS NULL OR (NOT under_ten AND value > '-Infinity' AND value < 'Infinity' AND value = round(value::numeric, 4)::double precision)),
  CONSTRAINT practice_figures_under_ten CHECK (NOT under_ten OR name ~ '^(delisted_rows|(survivors_|worst_)?cohort)$')
);
COMMENT ON COLUMN derived.practice_figures.value IS 'rounded before it left; null where there is no such figure, or where under_ten is true. A flag is 1 or 0';

-- The number counts every start there is, so that it can be read beside a result as how many were tried.
CREATE OR REPLACE FUNCTION derived.practice_run_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  -- A repeatable read counts what stood when it began, whatever another run added since.
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'practice rows are added in a read committed transaction' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.outcome = 'started' AND NEW.run_number IS DISTINCT FROM (SELECT count(*) + 1 FROM derived.practice_runs r WHERE r.outcome = 'started') THEN
    RAISE EXCEPTION 'a practice run has the number after the last one''s' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION derived.practice_end_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (SELECT r.outcome FROM derived.practice_runs r WHERE r.request = NEW.request) IS DISTINCT FROM 'started' THEN
    RAISE EXCEPTION 'only a started practice run ends' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

-- Figures come with the end of a finished run, in its transaction, and not past the day's number. One at a time: two
-- transactions that each saw room would together pass it.
CREATE OR REPLACE FUNCTION derived.practice_figure_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  made record;
BEGIN
  -- A repeatable read counts what stood when it began, whatever another run added since.
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'practice rows are added in a read committed transaction' USING ERRCODE = 'check_violation';
  END IF;
  SELECT e.xmin::text::bigint AS made_by, e.outcome INTO made FROM derived.practice_ends e WHERE e.request = NEW.request;
  IF made.outcome IS DISTINCT FROM 'finished' OR made.made_by IS DISTINCT FROM (pg_current_xact_id()::text::numeric % 4294967296)::bigint THEN
    RAISE EXCEPTION 'figures are written with the end of a finished run' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('derived.practice_figures', 0));
  RETURN NEW;
END;
$$;
CREATE OR REPLACE FUNCTION derived.practice_figure_limit() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (SELECT count(*) FROM derived.practice_figures f JOIN derived.practice_ends e USING (request) WHERE e.ended_at > clock_timestamp() - INTERVAL '24 hours') > 500 THEN
    RAISE EXCEPTION 'more than 500 practice figures in 24 hours' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NULL;
END;
$$;
CREATE OR REPLACE FUNCTION derived.practice_kept() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  RAISE EXCEPTION '% keeps what it was given', TG_TABLE_NAME USING ERRCODE = 'check_violation';
END;
$$;
CREATE OR REPLACE TRIGGER practice_runs_guard BEFORE INSERT ON derived.practice_runs FOR EACH ROW EXECUTE FUNCTION derived.practice_run_guard();
CREATE OR REPLACE TRIGGER practice_ends_guard BEFORE INSERT ON derived.practice_ends FOR EACH ROW EXECUTE FUNCTION derived.practice_end_guard();
CREATE OR REPLACE TRIGGER practice_figures_guard BEFORE INSERT ON derived.practice_figures FOR EACH ROW EXECUTE FUNCTION derived.practice_figure_guard();
CREATE OR REPLACE TRIGGER practice_figures_limit AFTER INSERT ON derived.practice_figures FOR EACH STATEMENT EXECUTE FUNCTION derived.practice_figure_limit();
CREATE OR REPLACE TRIGGER practice_runs_kept BEFORE UPDATE OR DELETE OR TRUNCATE ON derived.practice_runs FOR EACH STATEMENT EXECUTE FUNCTION derived.practice_kept();
CREATE OR REPLACE TRIGGER practice_ends_kept BEFORE UPDATE OR DELETE OR TRUNCATE ON derived.practice_ends FOR EACH STATEMENT EXECUTE FUNCTION derived.practice_kept();
CREATE OR REPLACE TRIGGER practice_figures_kept BEFORE UPDATE OR DELETE OR TRUNCATE ON derived.practice_figures FOR EACH STATEMENT EXECUTE FUNCTION derived.practice_kept();

-- Run again over tables it finds: they must have the rules.
DO $$ BEGIN
  IF (SELECT count(*) FROM pg_constraint WHERE convalidated AND contype IN ('c', 'p', 'f', 'u') AND conrelid IN (
        'derived.practice_runs'::regclass, 'derived.practice_ends'::regclass, 'derived.practice_figures'::regclass)) <> 22 THEN
    RAISE EXCEPTION '062: derived.practice_... exist without the rules on what they hold';
  END IF;
END $$;

CREATE OR REPLACE VIEW derived.practice_results AS
SELECT r.request, r.run_number, (SELECT count(*)::integer FROM derived.practice_runs u WHERE u.outcome = 'started') AS runs_used, r.runs_allowed,
       r.started_at, r.criteria, r.criteria_sha, r.code_sha, r.outcome AS taken, coalesce(e.reason, r.reason) AS reason, e.outcome, e.ended_at,
       f.treatment, f.name, f.value, f.under_ten, e.error, e.error_in, e.error_line, e.held_back
  FROM derived.practice_runs r LEFT JOIN derived.practice_ends e USING (request) LEFT JOIN derived.practice_figures f USING (request);
COMMENT ON VIEW derived.practice_results IS
  'Each practice result beside its run''s number and how many runs there have been: of many tries on the same years, some look good by luck alone.';

GRANT USAGE ON SCHEMA derived TO practice_run_writer;
GRANT SELECT ON derived.practice_runs, derived.practice_ends, derived.practice_figures TO practice_run_writer;
GRANT INSERT (request, request_sha, main_commit, code_sha, outcome, reason, criteria, criteria_sha, run_number, runs_allowed) ON derived.practice_runs TO practice_run_writer;
GRANT INSERT (request, outcome, reason, error, error_in, error_line, held_back) ON derived.practice_ends TO practice_run_writer;
GRANT INSERT (request, treatment, name, value, under_ten) ON derived.practice_figures TO practice_run_writer;
-- As sharadar_compare's (038): PostgreSQL's log, which sessions read, can hold a refused value.
ALTER ROLE practice_run_writer SET log_min_messages = 'panic';
ALTER ROLE practice_run_writer SET statement_timeout = '60s';
ALTER ROLE practice_run_writer SET idle_in_transaction_session_timeout = '60s';
