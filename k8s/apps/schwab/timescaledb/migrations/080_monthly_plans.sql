-- The monthly plan and its rehearsals (Chalupa-Tech/py-ranking-rig, rig/plan.py and rig/rehearse.py; data-estate phase 30).
--
--   monthly_plans              which models record a month, on which image: one text, named by its sha256
--   monthly_rehearsals         a row as each rehearsal of a plan begins
--   monthly_rehearsal_results  a row as it ends: passed, a fault of the night, or a fault of the plan
--   monthly_plan_state         the live plan, when it last passed, and whether it is stopped (for alerts to come;
--                              the recording also asks for a pass of the last 7 days, which is not judged here)
--
-- A row in monthly_plans approves nothing. A plan is approved by merging its sha256 and its image's digest into the chart
-- k8s/apps/ranking-rig; the recording is given both there and takes no other.
-- A run with no result ended no one knows how, and stops a recording until the plan has passed again.
-- Nothing is updated, deleted or truncated (018's trigger), and each row's time is the database's own.
--
-- monthly_rehearsal_writer (LOGIN, a CloudNativePG managed role): INSERT and SELECT on the three tables, and SELECT on the forward
-- log, which a rehearsal compares itself with. It has no right to write in the log: the rehearsal asks that of each forward_log table, each night.
-- forward_log_writer reads the three tables: the recording asks them before a month's first entry.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- As in 018: refuse to adopt an object of these names that an application role made first.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(o.name || ' owned by ' || o.owner, ', ') INTO bad FROM (
    SELECT c.relname::text AS name, pg_get_userbyid(c.relowner)::text AS owner FROM pg_class c
     WHERE c.relnamespace = 'public'::regnamespace AND c.relname ~ '^monthly_(plan|rehearsal)'
    UNION ALL
    SELECT p.proname::text, pg_get_userbyid(p.proowner)::text FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.proname ~ '^monthly_(plan|rehearsal)') o
   WHERE o.owner <> current_user;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '080: refusing to adopt objects not owned by %: %', current_user, bad;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'monthly_rehearsal_writer') THEN
    BEGIN
      CREATE ROLE monthly_rehearsal_writer NOLOGIN;
    EXCEPTION WHEN duplicate_object OR unique_violation THEN
      NULL;   -- CloudNativePG made it between the check and the CREATE: the role this file wants
    END;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.monthly_plans (
  plan_sha256 text        PRIMARY KEY,
  from_period text        NOT NULL CHECK (from_period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  image       text        NOT NULL CHECK (image ~ '^[^[:space:]]+@sha256:[0-9a-f]{64}$'),
  document    text        NOT NULL,
  stored_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT monthly_plans_named_by_hash CHECK (plan_sha256 = encode(sha256(convert_to(document, 'UTF8')), 'hex')),
  CONSTRAINT monthly_plans_as_written CHECK (coalesce(document::jsonb ->> 'kind' = 'monthly_plan' AND document::jsonb ->> 'from' = from_period
                                             AND document::jsonb ->> 'image' = image, false)),
  CONSTRAINT monthly_plans_image UNIQUE (plan_sha256, image)   -- what a rehearsal names
);

CREATE TABLE IF NOT EXISTS public.monthly_rehearsals (
  run_id      uuid        PRIMARY KEY,
  plan_sha256 text        NOT NULL,
  image       text        NOT NULL,
  role        text        NOT NULL CHECK (role IN ('live', 'candidate')),
  began_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT monthly_rehearsals_of_plan FOREIGN KEY (plan_sha256, image) REFERENCES public.monthly_plans (plan_sha256, image)
);
CREATE INDEX IF NOT EXISTS monthly_rehearsals_plan ON public.monthly_rehearsals (plan_sha256, began_at DESC);

CREATE TABLE IF NOT EXISTS public.monthly_rehearsal_results (
  run_id   uuid        PRIMARY KEY REFERENCES public.monthly_rehearsals (run_id),
  outcome  text        NOT NULL CHECK (outcome IN ('passed', 'night', 'plan')),
  session  date,
  as_of    timestamptz,
  document jsonb       NOT NULL CHECK (jsonb_typeof(document) = 'object'),
  ended_at timestamptz NOT NULL DEFAULT now(),
  -- A pass says of which session, as of when, and at least one entry that it would have written.
  CONSTRAINT monthly_rehearsal_results_ranked CHECK (outcome <> 'passed' OR session IS NOT NULL AND as_of IS NOT NULL
    AND coalesce(jsonb_path_exists(document, 'strict $.entries[*] ? (@.book.type() == "string" && @.id.type() == "string")', '{}', true), false))
);

CREATE OR REPLACE FUNCTION public.monthly_plan_own_time() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (to_jsonb(NEW) ->> TG_ARGV[0])::timestamptz IS DISTINCT FROM now() THEN
    RAISE EXCEPTION '%.% is its transaction''s own time', TG_TABLE_NAME, TG_ARGV[0] USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['monthly_plans', 'monthly_rehearsals', 'monthly_rehearsal_results'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS no_change ON public.%I', t);
    EXECUTE format('CREATE TRIGGER no_change BEFORE UPDATE OR DELETE OR TRUNCATE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION public.forward_log_no_change()', t);
    EXECUTE format('DROP TRIGGER IF EXISTS own_time ON public.%I', t);
    EXECUTE format('CREATE TRIGGER own_time BEFORE INSERT ON public.%I FOR EACH ROW EXECUTE FUNCTION public.monthly_plan_own_time(%L)', t,
                   CASE t WHEN 'monthly_plans' THEN 'stored_at' WHEN 'monthly_rehearsals' THEN 'began_at' ELSE 'ended_at' END);
  END LOOP;
END $$;

-- The live plan is that of the newest live rehearsal. `stopped`: since its last pass ended, a run of it ended with a fault of the plan,
-- or one began that has no result after two hours; at the same moment the fault counts. rig/plan.py (may_record) decides by the
-- same rule, and the rig's tests hold the two together.
CREATE OR REPLACE VIEW public.monthly_plan_state WITH (security_barrier) AS
WITH live AS (
  SELECT r.plan_sha256 FROM public.monthly_rehearsals r WHERE r.role = 'live' ORDER BY r.began_at DESC, r.run_id LIMIT 1
), runs AS (
  SELECT r.began_at, x.outcome, x.ended_at FROM public.monthly_rehearsals r JOIN live USING (plan_sha256)
    LEFT JOIN public.monthly_rehearsal_results x USING (run_id)
), pass AS (
  SELECT max(ended_at) AS ended_at FROM runs WHERE outcome = 'passed'
), month AS (
  SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM') AS this,
         to_char(date_trunc('month', now() AT TIME ZONE 'America/New_York') + interval '1 month', 'YYYY-MM') AS next
)
SELECT p.plan_sha256, p.from_period, p.image, pass.ended_at AS passed_at,
       EXISTS (SELECT FROM runs WHERE (coalesce(runs.ended_at, runs.began_at) >= pass.ended_at OR pass.ended_at IS NULL)
                 AND (runs.outcome = 'plan' OR runs.outcome IS NULL AND now() - runs.began_at >= interval '2 hours')) AS stopped,
       CASE WHEN now() < public.forward_log_first_open(month.this) THEN month.this ELSE month.next END AS coming_period,
       CASE WHEN now() < public.forward_log_first_open(month.this) THEN public.forward_log_first_open(month.this)
            ELSE public.forward_log_first_open(month.next) END AS first_open
  FROM public.monthly_plans p JOIN live USING (plan_sha256) CROSS JOIN pass CROSS JOIN month;

-- 020's default privileges give the store every write on a new table.
REVOKE ALL ON public.monthly_plans, public.monthly_rehearsals, public.monthly_rehearsal_results, public.monthly_plan_state FROM marketstore;
-- The plans hold the models' texts, which are in a private repository: no dashboard's login reads them.
REVOKE ALL ON public.monthly_plans, public.monthly_rehearsals, public.monthly_rehearsal_results FROM grafana;
GRANT USAGE ON SCHEMA public TO monthly_rehearsal_writer;
GRANT SELECT, INSERT ON public.monthly_plans, public.monthly_rehearsals, public.monthly_rehearsal_results TO monthly_rehearsal_writer;
-- message_lines: a rehearsal inserts into temporary copies of the log's tables, and copying one takes SELECT.
GRANT SELECT ON public.forward_log_entries, public.forward_log_lines, public.forward_log_rankings, public.forward_log_message_lines, public.forward_log_events TO monthly_rehearsal_writer;
GRANT SELECT ON public.monthly_plans, public.monthly_rehearsals, public.monthly_rehearsal_results TO forward_log_writer;
GRANT SELECT ON public.monthly_plan_state TO pg_monitor;   -- CloudNativePG's exporter
-- A refused row is quoted in the server's log, which the sessions read, and a plan's text is private.
ALTER ROLE monthly_rehearsal_writer SET log_min_messages = 'panic';
ALTER ROLE monthly_rehearsal_writer SET statement_timeout = '120s';
ALTER ROLE monthly_rehearsal_writer SET idle_in_transaction_session_timeout = '60s';

COMMENT ON TABLE public.monthly_plans IS
'Used for: which models record a month, and on which image. A row approves nothing: the chart k8s/apps/ranking-rig names the plan that records.
One row per plan, named by the sha256 of its text. Insert-only.';
COMMENT ON COLUMN public.monthly_plans.plan_sha256 IS 'sha256 of document, in hex: the plan''s name';
COMMENT ON COLUMN public.monthly_plans.from_period IS 'the first month it holds for, YYYY-MM; it holds until another is approved';
COMMENT ON COLUMN public.monthly_plans.image IS 'the rig''s image, by its digest';
COMMENT ON COLUMN public.monthly_plans.document IS 'the plan as the rig writes it: the books'' criteria files in order, each whole, the comparison funds, the image and the rig''s commit';
COMMENT ON COLUMN public.monthly_plans.stored_at IS 'when it was stored';
COMMENT ON TABLE public.monthly_rehearsals IS
'Used for: whether a monthly plan works before a month rests on it. One row as each rehearsal begins; its end is in monthly_rehearsal_results, and one without an end was killed. Insert-only.';
COMMENT ON COLUMN public.monthly_rehearsals.run_id IS 'this rehearsal''s id';
COMMENT ON COLUMN public.monthly_rehearsals.plan_sha256 IS 'the plan rehearsed';
COMMENT ON COLUMN public.monthly_rehearsals.image IS 'the image it ran on: the plan''s own';
COMMENT ON COLUMN public.monthly_rehearsals.role IS 'live: the plan the chart had for the recording that night; candidate: another';
COMMENT ON COLUMN public.monthly_rehearsals.began_at IS 'when it began';
COMMENT ON TABLE public.monthly_rehearsal_results IS
'Used for: how a rehearsal of a monthly plan ended, and what it ranked. PRACTICE ONLY: no entry of the forward log, and no evidence about returns. Insert-only.';
COMMENT ON COLUMN public.monthly_rehearsal_results.run_id IS 'the rehearsal';
COMMENT ON COLUMN public.monthly_rehearsal_results.outcome IS 'passed; night: a fault a later night can mend; plan: a fault of the plan or of an unknown kind';
COMMENT ON COLUMN public.monthly_rehearsal_results.session IS 'the session at whose close it ranked; NULL when it ranked nothing';
COMMENT ON COLUMN public.monthly_rehearsal_results.as_of IS 'the moment its prices were read as of';
COMMENT ON COLUMN public.monthly_rehearsal_results.document IS 'faults, notes, seconds, memory, and each entry it would have written; the scores themselves, but where an earlier pass or the forward log holds every one of them';
COMMENT ON COLUMN public.monthly_rehearsal_results.ended_at IS 'when it ended';
COMMENT ON VIEW public.monthly_plan_state IS
'Used for: what monitoring reads of the monthly recording: the live plan, when it last passed a rehearsal, whether it is stopped, and the month it records next. No row before the first live rehearsal.';
COMMENT ON COLUMN public.monthly_plan_state.passed_at IS 'when a rehearsal of it last passed; NULL when none has';
COMMENT ON COLUMN public.monthly_plan_state.stopped IS 'whether a fault of the plan, or a run that was killed, stands since then: no month is recorded until it passes again';
COMMENT ON COLUMN public.monthly_plan_state.coming_period IS 'the month whose first open is still ahead';
COMMENT ON COLUMN public.monthly_plan_state.first_open IS 'its first open: the forward log takes nothing for it from then on';
