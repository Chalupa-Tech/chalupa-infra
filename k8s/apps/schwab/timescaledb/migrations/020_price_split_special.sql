-- Schwab's adjustment, named (market-data phase 28g; chalupa-brain market-data brief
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
-- Order: this file, then go-market-store's phase-28g release, then go-schwab-feed's. A store that
-- accepts the new values before this file has run would have its rows refused by the old check,
-- a data error that terminates the message.
--
-- Only the two CHECK constraints change. Each is dropped and added again with the old values and the
-- new ones, NOT VALID: every stored row passed the old list, which the new one contains, so there is
-- nothing to validate, and no chunk is scanned or decompressed (42 of price_daily's 43 chunks were
-- compressed on 2026-12-15, and a compressed chunk's rows are not in the chunk's own heap). A NOT
-- VALID check still holds every row inserted or updated from now on. The chunks inherit the
-- hypertable's check (read on 2026-12-15: every chunk's copy has conislocal false), so the drop
-- and the add reach each of them, and chunks created later inherit the new one.
-- The Job runs the file in one transaction: if TimescaleDB refuses a statement on the compressed
-- hypertable, nothing changes. The check at the end refuses a result in which the hypertable or
-- any chunk has another check on the column than the new one.
-- A re-run (a lost ledger) drops and adds the same constraints again.

SET LOCAL search_path = pg_catalog;
SET LOCAL lock_timeout = '10s';

-- A wider check replaces it in the same transaction.
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.price_daily DROP CONSTRAINT IF EXISTS price_daily_adjustment_check;
ALTER TABLE public.price_daily ADD CONSTRAINT price_daily_adjustment_check
  CHECK (adjustment IN ('none', 'split', 'split_dividend', 'split_special')) NOT VALID;

-- A wider check replaces it in the same transaction.
-- squawk-ignore ban-drop-constraint
ALTER TABLE public.corporate_actions DROP CONSTRAINT IF EXISTS corporate_actions_action_check;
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
    RAISE EXCEPTION '020: these relations do not carry exactly the new adjustment check: %', bad;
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
    RAISE EXCEPTION '020: corporate_actions does not carry exactly the new action check: %', coalesce(bad, 'none');
  END IF;
END
$$;
