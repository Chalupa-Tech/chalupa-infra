-- Schwab's adjustment, named (market-data phases 28g and 28h; chalupa-brain market-data brief
-- 2026-12-price-history-loader, "Special dividends and spin-offs", decisions P11 to P13).
--
-- Schwab's daily bars are divided by every later split, multiplied by one ratio for every later
-- spin-off, and lowered by every later special dividend's amount; regular dividends are not adjusted.
-- The series stored so far are labelled `split`, which says less than that. price_daily takes a new
-- value, `split_special`, for bars adjusted so; go-schwab-feed labels its rows with it from its phase-28g
-- release and fetches each series stored under another label in full again. The earlier versions stay,
-- so a read as of an earlier time is unchanged. corporate_actions takes `special_dividend` and
-- `spinoff`: a special dividend inferred from two fetches (source `inferred`, vendor `free`) and,
-- later, a vendor's events.
--
-- Order: none needed. go-schwab-feed's `feed prices` reads this check (pg_get_constraintdef) and
-- refuses to start until it accepts `split_special`, and go-market-store from its phase-28g release
-- retries, never terminates, a row either check refuses, so the three can deploy in any order. Two
-- rollbacks are not free: a go-market-store older than 28g terminates `split_special` rows (suspend
-- go-schwab-feed-prices first), and a go-schwab-feed older than 28g appends `split` rows, which
-- 015's guard refuses on a relabelled base ("not on its base's adjustment basis").
--
-- Only the two CHECK constraints change. Each is dropped and added again with the old values and the
-- new ones, NOT VALID: every stored row passed the old list, which the new one contains, so there is
-- nothing to validate, and no chunk is scanned or decompressed (42 of price_daily's 43 chunks were
-- compressed on 2026-12-16, and a compressed chunk's rows are not in the chunk's own heap). A NOT
-- VALID check still holds every row inserted or updated from now on. The chunks inherit the
-- hypertable's check (read on 2026-12-16: every chunk's copy has conislocal false), so the drop
-- and the add reach each of them, and chunks created later inherit the new one.
-- TimescaleDB 2.19.3 refused ADD CONSTRAINT on a hypertable with compressed heap chunks, NOT VALID
-- or not; 2.20.0 and later accept it (the cluster runs 2.32.3 from platform phase 132).
--
-- That no row needs checking holds only if the old checks were in place: so before either drop,
-- with both tables locked, the hypertable, every chunk and corporate_actions must each carry exactly
-- one check on the column, under its name, saying either the old list (015's) or the new one (a
-- re-run), validated or NOT VALID (015 made them validated; NOT VALID is how the DB test puts them
-- back over compressed chunks). Anything else (a missing check, a wider one, a second one) fails the
-- file before it changes anything, since rows outside the new list may have been written while it held.
-- The Job runs the file in one transaction: if a statement fails, nothing changes. The check at the
-- end refuses a result in which the hypertable or any chunk has another check on the column than the
-- new one.

SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '10s';

-- The ALTERs below take these locks anyway; taken first, nothing can change the checks between the
-- verification and the change.
LOCK TABLE public.price_daily, public.corporate_actions IN ACCESS EXCLUSIVE MODE;

-- TimescaleDB before 2.20.0 refuses the ADD CONSTRAINT below on compressed chunks; say so first.
DO $$
DECLARE
  v text := (SELECT extversion FROM pg_extension WHERE extname = 'timescaledb');
BEGIN
  IF v IS NULL OR string_to_array(split_part(v, '-', 1), '.')::int[] < ARRAY[2, 20] THEN
    RAISE EXCEPTION '025 needs TimescaleDB 2.20.0 or later to add a check over compressed chunks; this database has %', coalesce(v, 'none');
  END IF;
END
$$;

DO $$
DECLARE
  old_adj constant text := 'CHECK ((adjustment = ANY (ARRAY[''none''::text, ''split''::text, ''split_dividend''::text])))';
  new_adj constant text := 'CHECK ((adjustment = ANY (ARRAY[''none''::text, ''split''::text, ''split_dividend''::text, ''split_special''::text])))';
  old_act constant text := 'CHECK ((action = ANY (ARRAY[''split''::text, ''dividend''::text, ''delisting''::text, ''symbol_change''::text, ''merger''::text])))';
  new_act constant text := 'CHECK ((action = ANY (ARRAY[''split''::text, ''dividend''::text, ''delisting''::text, ''symbol_change''::text, ''merger''::text, ''special_dividend''::text, ''spinoff''::text])))';
  bad text;
BEGIN
  WITH rels AS (
    SELECT 'public.price_daily'::regclass AS rel
    UNION ALL
    SELECT i.inhrelid::regclass FROM pg_inherits i WHERE i.inhparent = 'public.price_daily'::regclass
  ), checks AS (
    SELECT r.rel, k.conname, regexp_replace(pg_get_constraintdef(k.oid), ' NOT VALID$', '') AS def
      FROM rels r
      JOIN pg_attribute a ON a.attrelid = r.rel AND a.attname = 'adjustment' AND NOT a.attisdropped
      LEFT JOIN pg_constraint k ON k.conrelid = r.rel AND k.contype = 'c' AND a.attnum = ANY (k.conkey)
  )
  SELECT string_agg(rel::text || ' (' || coalesce(defs, 'none') || ')', ', ' ORDER BY rel::text) INTO bad
    FROM (SELECT rel, string_agg(conname || ': ' || def, '; ' ORDER BY conname) AS defs FROM checks
           GROUP BY rel
          HAVING count(conname) <> 1 OR bool_or(conname IS DISTINCT FROM 'price_daily_adjustment_check')
              OR bool_or(def IS DISTINCT FROM old_adj AND def IS DISTINCT FROM new_adj)) b;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '025: before the change, these relations do not carry exactly the old or the new adjustment check: %', bad;
  END IF;

  SELECT string_agg(k.conname || ': ' || regexp_replace(pg_get_constraintdef(k.oid), ' NOT VALID$', ''), '; ' ORDER BY k.conname) INTO bad
    FROM pg_constraint k
    JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attname = 'action' AND a.attnum = ANY (k.conkey)
   WHERE k.conrelid = 'public.corporate_actions'::regclass AND k.contype = 'c';
  IF bad IS NULL OR bad NOT IN ('corporate_actions_action_check: ' || old_act,
                                'corporate_actions_action_check: ' || new_act) THEN
    RAISE EXCEPTION '025: before the change, corporate_actions does not carry exactly the old or the new action check: %', coalesce(bad, 'none');
  END IF;
END
$$;

-- A wider check replaces it in the same transaction.
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.price_daily DROP CONSTRAINT price_daily_adjustment_check;
ALTER TABLE public.price_daily ADD CONSTRAINT price_daily_adjustment_check
  CHECK (adjustment IN ('none', 'split', 'split_dividend', 'split_special')) NOT VALID;

-- A wider check replaces it in the same transaction.
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.corporate_actions DROP CONSTRAINT corporate_actions_action_check;
ALTER TABLE public.corporate_actions ADD CONSTRAINT corporate_actions_action_check
  CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger', 'special_dividend', 'spinoff')) NOT VALID;

DO $$
DECLARE
  want_adj constant text := 'CHECK ((adjustment = ANY (ARRAY[''none''::text, ''split''::text, ''split_dividend''::text, ''split_special''::text])))';
  want_act constant text := 'CHECK ((action = ANY (ARRAY[''split''::text, ''dividend''::text, ''delisting''::text, ''symbol_change''::text, ''merger''::text, ''special_dividend''::text, ''spinoff''::text])))';
  bad text;
BEGIN
  -- The hypertable and every chunk: exactly one check on the column, the new one. A chunk's
  -- columns can be numbered differently from the hypertable's, so the column is found by name.
  WITH rels AS (
    SELECT 'public.price_daily'::regclass AS rel
    UNION ALL
    SELECT i.inhrelid::regclass FROM pg_inherits i WHERE i.inhparent = 'public.price_daily'::regclass
  ), checks AS (
    SELECT r.rel, k.conname, regexp_replace(pg_get_constraintdef(k.oid), ' NOT VALID$', '') AS def
      FROM rels r
      JOIN pg_attribute a ON a.attrelid = r.rel AND a.attname = 'adjustment' AND NOT a.attisdropped
      LEFT JOIN pg_constraint k ON k.conrelid = r.rel AND k.contype = 'c' AND a.attnum = ANY (k.conkey)
  )
  SELECT string_agg(rel::text, ', ' ORDER BY rel::text) INTO bad
    FROM (SELECT rel FROM checks
           GROUP BY rel
          HAVING count(conname) <> 1 OR bool_or(conname IS DISTINCT FROM 'price_daily_adjustment_check')
              OR bool_or(def IS DISTINCT FROM want_adj)) b;
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION '025: these relations do not carry exactly the new adjustment check: %', bad;
  END IF;

  SELECT string_agg(k.conname || ': ' || pg_get_constraintdef(k.oid), '; ') INTO bad
    FROM pg_constraint k
    JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attname = 'action' AND a.attnum = ANY (k.conkey)
   WHERE k.conrelid = 'public.corporate_actions'::regclass AND k.contype = 'c'
     AND (k.conname <> 'corporate_actions_action_check'
          OR regexp_replace(pg_get_constraintdef(k.oid), ' NOT VALID$', '') <> want_act);
  IF bad IS NOT NULL OR NOT EXISTS (SELECT 1 FROM pg_constraint
                                     WHERE conrelid = 'public.corporate_actions'::regclass
                                       AND conname = 'corporate_actions_action_check') THEN
    RAISE EXCEPTION '025: corporate_actions does not carry exactly the new action check: %', coalesce(bad, 'none');
  END IF;
END
$$;
