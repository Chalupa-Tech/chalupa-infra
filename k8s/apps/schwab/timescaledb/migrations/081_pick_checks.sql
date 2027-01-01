-- What the check of each month's picks found (data-estate phase 33; py-ranking-rig scripts/picks/month.py), and a login of its own
-- for the Job that checks them, the CronJob `picks-check` in namespace sharadar (the operator, 2027-01-01).
--
-- The login reads the recorded ranking, our prices and what belongs to them, headlines and quotes. It adds rows to
-- derived.pick_checks and can change nothing, here or anywhere: not the ranking, and not an earlier check.
-- That Job also reads Sharadar's rows, by another login on another server. Of them one word a stock may be written here,
-- `agrees` or `differs`: second_source takes no other. What the other columns hold is for month.py to keep to, which puts no figure of Sharadar's in them.
-- squawk-ignore-file ban-drop-constraint
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- CloudNativePG's managed role (cluster.yaml) sets LOGIN, the connection limit and the password; as in 038, made here without LOGIN if that has not run.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'picks_check') THEN
    CREATE ROLE picks_check NOLOGIN;
  -- A role of this name from elsewhere would bring its rights along.
  ELSIF EXISTS (SELECT FROM pg_roles r WHERE r.rolname = 'picks_check' AND (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls
                  OR EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid)
                  OR EXISTS (SELECT FROM pg_shdepend d WHERE d.refclassid = 'pg_authid'::regclass AND d.refobjid = r.oid
                               AND (d.deptype = 'o' OR to_regclass('derived.pick_checks') IS NULL)))) THEN   -- before this file first ran, nothing is granted to it
    RAISE EXCEPTION '081: a role picks_check exists with rights that are not this file''s';
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

CREATE TABLE IF NOT EXISTS derived.pick_checks (
  run_id           uuid        NOT NULL,
  period           text        NOT NULL,
  ranked_on        date        NOT NULL,
  ranking_read_at  timestamptz NOT NULL,
  symbol           text        NOT NULL,
  second_source    text,
  being_bought     boolean     NOT NULL,
  found            text[]      NOT NULL,
  still_open       text[]      NOT NULL,
  headlines_unread integer     NOT NULL,
  answers_known    integer     NOT NULL,
  code_version     text        NOT NULL,
  checked_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT pick_checks_pkey PRIMARY KEY (run_id, symbol)
);
CREATE INDEX IF NOT EXISTS pick_checks_by_month ON derived.pick_checks (period, ranking_read_at, checked_at DESC);

-- What a reader said of a stock's headlines. It counts only while the headlines are those it was given for: `headlines` is how many there were and a mark of their text.
CREATE TABLE IF NOT EXISTS derived.pick_headline_answers (
  symbol      text        NOT NULL,
  headlines   text        NOT NULL,
  kind        text        NOT NULL,
  words       text        NOT NULL,
  answered_by text        NOT NULL,
  answered_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT pick_headline_answers_pkey PRIMARY KEY (symbol, headlines, answered_at)
);

-- The login's search path finds these views before the tables of the same names, so check.py's own reads see what they ask for and no more: headlines
-- alone, entries on free data alone (the names of a list made of licensed data stay withheld: 052, 075), and the exchanges' own symbols.
-- A barrier, so that no condition of a query is tried on a row the view leaves out.
CREATE SCHEMA IF NOT EXISTS picks_check;
REVOKE ALL ON SCHEMA picks_check FROM PUBLIC;
COMMENT ON SCHEMA picks_check IS 'What the login picks_check sees in place of a wider table.';
CREATE OR REPLACE VIEW picks_check.events WITH (security_barrier) AS
SELECT e.symbol, e.event_type, e.received_at, e.published_at, e.payload FROM public.events e WHERE e.event_type = 'headline';
CREATE OR REPLACE VIEW picks_check.forward_log_entries WITH (security_barrier) AS
SELECT e.entry_id, e.period, e.book, e.model, e.horizon_months, e.panels, e.vendor_tags, e.subscription_ids
  FROM public.forward_log_entries e WHERE public.forward_log_tags_free(e.vendor_tags, e.subscription_ids);
CREATE OR REPLACE VIEW picks_check.forward_log_lines WITH (security_barrier) AS
SELECT l.entry_id, l.ref_close_date FROM public.forward_log_lines l JOIN picks_check.forward_log_entries e ON e.entry_id = l.entry_id;
CREATE OR REPLACE VIEW picks_check.forward_log_rankings WITH (security_barrier) AS
SELECT k.entry_id, k.rank, k.symbol, k.score, k.security_id FROM public.forward_log_rankings k JOIN picks_check.forward_log_entries e ON e.entry_id = k.entry_id;
CREATE OR REPLACE VIEW picks_check.security_symbols WITH (security_barrier) AS
SELECT y.security_id, y.source, y.symbol, y.valid_from, y.valid_to FROM public.security_symbols y WHERE y.source = 'listing' AND y.vendor = 'free';

-- What another role made under these names is refused, and so is a table without its rules.
DO $$
DECLARE
  bad text;
BEGIN
  SELECT string_agg(x.what, ', ') INTO bad FROM (
    SELECT 'schema ' || nspname AS what FROM pg_namespace WHERE nspname = 'picks_check' AND pg_get_userbyid(nspowner) <> current_user
    UNION ALL
    SELECT c.oid::regclass::text FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE (n.nspname = 'picks_check' OR n.nspname = 'derived' AND c.relname IN ('pick_checks', 'pick_headline_answers'))
       AND pg_get_userbyid(c.relowner) <> current_user) x;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '081: % belongs to another role than %', bad, current_user;
  END IF;
  IF (SELECT count(*) FROM pg_constraint WHERE contype = 'p' AND (conrelid, pg_get_constraintdef(oid)) IN (
        ('derived.pick_checks'::regclass, 'PRIMARY KEY (run_id, symbol)'),
        ('derived.pick_headline_answers'::regclass, 'PRIMARY KEY (symbol, headlines, answered_at)'))) <> 2 THEN
    RAISE EXCEPTION '081: a table exists without its key';
  END IF;
END $$;

-- The rules on what the tables hold, set anew at each run: a rule that has only the name of one of these would pass for it. A row that breaks one stops the file.
-- Each is dropped and added in one statement, so that the table is never without it.
-- The last of the first table: a stock that no second source spoke for is never said to be wholly checked.
ALTER TABLE derived.pick_checks
  DROP CONSTRAINT IF EXISTS pick_checks_period, ADD CONSTRAINT pick_checks_period CHECK (period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  DROP CONSTRAINT IF EXISTS pick_checks_symbol, ADD CONSTRAINT pick_checks_symbol CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  DROP CONSTRAINT IF EXISTS pick_checks_second, ADD CONSTRAINT pick_checks_second CHECK (second_source IN ('agrees', 'differs')),
  DROP CONSTRAINT IF EXISTS pick_checks_found, ADD CONSTRAINT pick_checks_found CHECK (array_position(found, NULL) IS NULL),
  DROP CONSTRAINT IF EXISTS pick_checks_open, ADD CONSTRAINT pick_checks_open CHECK (array_position(still_open, NULL) IS NULL),
  DROP CONSTRAINT IF EXISTS pick_checks_unread, ADD CONSTRAINT pick_checks_unread CHECK (headlines_unread >= 0),
  DROP CONSTRAINT IF EXISTS pick_checks_answers, ADD CONSTRAINT pick_checks_answers CHECK (answers_known >= 0),
  DROP CONSTRAINT IF EXISTS pick_checks_version, ADD CONSTRAINT pick_checks_version CHECK (code_version ~ '^([0-9a-f]{40}|unknown)$'),
  DROP CONSTRAINT IF EXISTS pick_checks_no_word, ADD CONSTRAINT pick_checks_no_word CHECK (second_source IS NOT NULL OR cardinality(still_open) > 0);
ALTER TABLE derived.pick_headline_answers
  DROP CONSTRAINT IF EXISTS pick_headline_answers_symbol, ADD CONSTRAINT pick_headline_answers_symbol CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,9}$'),
  DROP CONSTRAINT IF EXISTS pick_headline_answers_headlines, ADD CONSTRAINT pick_headline_answers_headlines CHECK (headlines ~ '^[1-9][0-9]{0,3}-[0-9a-f]{8}$'),
  DROP CONSTRAINT IF EXISTS pick_headline_answers_kind, ADD CONSTRAINT pick_headline_answers_kind CHECK (kind IN ('buyout', 'notice', 'dividend', 'renamed', 'talk', 'nothing')),
  DROP CONSTRAINT IF EXISTS pick_headline_answers_words, ADD CONSTRAINT pick_headline_answers_words CHECK (words ~ '\S'),
  DROP CONSTRAINT IF EXISTS pick_headline_answers_by, ADD CONSTRAINT pick_headline_answers_by CHECK (answered_by ~ '\S');

GRANT USAGE ON SCHEMA derived, picks_check TO picks_check;
GRANT SELECT ON picks_check.events, picks_check.forward_log_entries, picks_check.forward_log_lines, picks_check.forward_log_rankings,
  picks_check.security_symbols TO picks_check;
GRANT SELECT ON public.price_daily, public.price_fetches, public.corporate_actions, public.listing_snapshots, public.universe_quotes TO picks_check;
GRANT EXECUTE ON FUNCTION public.forward_log_tags_free(text[], text[]), public.price_series(text, timestamptz, text),
  public.price_series_fetches(text, timestamptz, text) TO picks_check;
-- It asks whether a month is checked, and when. When a row was checked is the database's to say.
GRANT SELECT (period, ranking_read_at, answers_known, checked_at) ON derived.pick_checks TO picks_check;
GRANT SELECT (symbol, headlines, kind, words, answered_at) ON derived.pick_headline_answers TO picks_check;
GRANT INSERT (run_id, period, ranked_on, ranking_read_at, symbol, second_source, being_bought, found, still_open, headlines_unread, answers_known, code_version)
  ON derived.pick_checks TO picks_check;

ALTER ROLE picks_check SET search_path = picks_check, public;
-- As for sharadar_compare (038): PostgreSQL's log can hold a refused value, and only a superuser can set this.
ALTER ROLE picks_check SET log_min_messages = 'panic';
ALTER ROLE picks_check SET statement_timeout = '120s';
ALTER ROLE picks_check SET idle_in_transaction_session_timeout = '300s';

COMMENT ON TABLE derived.pick_checks IS
  'Used for: what the check of a month''s first 20 of each model found, one row per stock and run. A later run adds rows; the newest checked_at of a ranking is the one that stands. It changes no pick.';
COMMENT ON COLUMN derived.pick_checks.run_id IS 'one check, written whole or not at all';
COMMENT ON COLUMN derived.pick_checks.period IS 'the month of the ranking, YYYY-MM';
COMMENT ON COLUMN derived.pick_checks.ranked_on IS 'the session the ranking stands on';
COMMENT ON COLUMN derived.pick_checks.ranking_read_at IS 'when the ranking read its prices, the last time where it was recorded at two attempts; it tells one making of a month from another';
COMMENT ON COLUMN derived.pick_checks.symbol IS 'the stock';
COMMENT ON COLUMN derived.pick_checks.second_source IS 'whether a second price source agrees or differs; NULL when it could not be compared';
COMMENT ON COLUMN derived.pick_checks.being_bought IS 'whether a reader of its headlines said it has agreed to be bought';
COMMENT ON COLUMN derived.pick_checks.found IS 'what is wrong or worth knowing, in plain words; empty when nothing was found';
COMMENT ON COLUMN derived.pick_checks.still_open IS 'what could not be settled, in plain words; the stock is checked only when this is empty';
COMMENT ON COLUMN derived.pick_checks.headlines_unread IS 'headlines about a deal, notice, dividend or split that nobody has read';
COMMENT ON COLUMN derived.pick_checks.answers_known IS 'how many rows pick_headline_answers held when this check read them: more since means that it is due again';
COMMENT ON COLUMN derived.pick_checks.code_version IS 'the commit of the image';
COMMENT ON COLUMN derived.pick_checks.checked_at IS 'the database''s clock';
COMMENT ON TABLE derived.pick_headline_answers IS
  'Used for: what a reader said of a pick''s headlines, so that the next check need not ask again while they are the same. Rows are added and never changed.';
COMMENT ON COLUMN derived.pick_headline_answers.symbol IS 'the stock';
COMMENT ON COLUMN derived.pick_headline_answers.headlines IS 'which headlines were read: how many, and a mark of their text, as the check gives it';
COMMENT ON COLUMN derived.pick_headline_answers.kind IS 'buyout, notice, dividend, renamed, talk or nothing';
COMMENT ON COLUMN derived.pick_headline_answers.words IS 'what the reader found, in plain words';
COMMENT ON COLUMN derived.pick_headline_answers.answered_by IS 'who read them';
COMMENT ON COLUMN derived.pick_headline_answers.answered_at IS 'the database''s clock';
