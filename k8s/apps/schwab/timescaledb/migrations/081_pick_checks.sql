-- What the check of each month's picks found (data-estate phase 33; py-ranking-rig scripts/picks/month.py), and a login of its own
-- for the Job that checks them, the CronJob `picks-check` in namespace sharadar (the operator, 2027-01-01).
--
-- The login reads the recorded ranking, our prices and what belongs to them, headlines and quotes. It adds rows to
-- derived.pick_checks and can change nothing, here or anywhere: not the ranking, and not an earlier check.
-- That Job also reads Sharadar's rows, by another login on another server. Of them one word a stock may be written here,
-- `agrees` or `differs`, and pick_checks_second takes no other.
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL lock_timeout = '10s';

-- CloudNativePG's managed role (cluster.yaml) sets LOGIN, the connection limit and the password; as in 038, made here without LOGIN if that has not run.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'picks_check') THEN
    CREATE ROLE picks_check NOLOGIN;
  -- A role of this name from elsewhere would bring its rights along.
  ELSIF EXISTS (SELECT FROM pg_roles r WHERE r.rolname = 'picks_check' AND (r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls
                  OR EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid)
                  OR EXISTS (SELECT FROM pg_shdepend d WHERE d.refclassid = 'pg_authid'::regclass AND d.refobjid = r.oid AND d.deptype = 'o'))) THEN
    RAISE EXCEPTION '081: a role picks_check exists with rights that are not this file''s';
  END IF;
EXCEPTION WHEN duplicate_object OR unique_violation THEN
  NULL;
END $$;

CREATE TABLE IF NOT EXISTS derived.pick_checks (
  run_id           uuid        NOT NULL,
  period           text        NOT NULL CONSTRAINT pick_checks_period CHECK (period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'),
  ranked_on        date        NOT NULL,
  ranking_read_at  timestamptz NOT NULL,
  symbol           text        NOT NULL CONSTRAINT pick_checks_symbol CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,15}$'),
  second_source    text        CONSTRAINT pick_checks_second CHECK (second_source IN ('agrees', 'differs')),
  being_bought     boolean     NOT NULL,
  found            text[]      NOT NULL CONSTRAINT pick_checks_found CHECK (array_position(found, NULL) IS NULL),
  still_open       text[]      NOT NULL CONSTRAINT pick_checks_open CHECK (array_position(still_open, NULL) IS NULL),
  headlines_unread integer     NOT NULL CONSTRAINT pick_checks_unread CHECK (headlines_unread >= 0),
  answers_known    integer     NOT NULL CONSTRAINT pick_checks_answers CHECK (answers_known >= 0),
  code_version     text        NOT NULL CONSTRAINT pick_checks_version CHECK (code_version ~ '^([0-9a-f]{40}|unknown)$'),
  checked_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT pick_checks_pkey PRIMARY KEY (run_id, symbol),
  -- A stock that no second source spoke for is never said to be wholly checked.
  CONSTRAINT pick_checks_no_word CHECK (second_source IS NOT NULL OR cardinality(still_open) > 0)
);
CREATE INDEX IF NOT EXISTS pick_checks_by_month ON derived.pick_checks (period, ranking_read_at, checked_at DESC);

-- What a reader said of a stock's headlines. It counts only while the headlines are those it was given for: `headlines` is how many there were and a mark of their text.
CREATE TABLE IF NOT EXISTS derived.pick_headline_answers (
  symbol      text        NOT NULL CONSTRAINT pick_headline_answers_symbol CHECK (symbol ~ '^[A-Z][A-Z0-9.-]{0,9}$'),
  headlines   text        NOT NULL CONSTRAINT pick_headline_answers_headlines CHECK (headlines ~ '^[1-9][0-9]{0,3}-[0-9a-f]{8}$'),
  kind        text        NOT NULL CONSTRAINT pick_headline_answers_kind CHECK (kind IN ('buyout', 'notice', 'dividend', 'renamed', 'talk', 'nothing')),
  words       text        NOT NULL CONSTRAINT pick_headline_answers_words CHECK (words ~ '\S'),
  answered_by text        NOT NULL CONSTRAINT pick_headline_answers_by CHECK (answered_by ~ '\S'),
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
  IF (SELECT count(*) FROM pg_constraint WHERE convalidated AND contype IN ('c', 'p')
         AND conrelid IN ('derived.pick_checks'::regclass, 'derived.pick_headline_answers'::regclass) AND conname IN (
           'pick_checks_period', 'pick_checks_symbol', 'pick_checks_second', 'pick_checks_found', 'pick_checks_open', 'pick_checks_unread', 'pick_checks_answers',
           'pick_checks_version', 'pick_checks_pkey', 'pick_checks_no_word', 'pick_headline_answers_symbol', 'pick_headline_answers_headlines',
           'pick_headline_answers_kind', 'pick_headline_answers_words', 'pick_headline_answers_by', 'pick_headline_answers_pkey')) <> 16
     OR (SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'derived.pick_checks'::regclass AND conname = 'pick_checks_second')
        <> 'CHECK ((second_source = ANY (ARRAY[''agrees''::text, ''differs''::text])))' THEN
    RAISE EXCEPTION '081: a table exists without the rules on what it holds';
  END IF;
END $$;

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
