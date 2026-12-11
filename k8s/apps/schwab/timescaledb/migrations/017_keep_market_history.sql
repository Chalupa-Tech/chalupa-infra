-- Keep market history (market-data phase 24): remove every retention policy on quotes, movers, orders
-- and transactions. Removing a policy deletes no rows; it only stops the job that would.
-- The data is kept for training models and evaluating strategies, and the feeds cannot re-serve it.
-- orders and transactions are account records, kept for ever too (data-estate rule, 2026-12-08).
-- Live before this file: movers 90 days, orders 1 year, transactions 2 years. quotes had no live job,
-- but a cluster bootstrapped from the init SQL before this change has a 30-day one.
-- if_exists, so a cluster that never had a policy (a fresh one, which now declares none) is unchanged.

SET LOCAL lock_timeout = '3s';

-- Same guard as 007 and 012: public out of the search path, the call bound once in a function whose
-- SQL body is parsed as it is created, the bound function checked to be timescaledb's, then run.
-- The wrapper is created and dropped inside this file's transaction, so no other session sees it.
SET LOCAL search_path = pg_catalog, pg_temp;

CREATE FUNCTION migrations.remove_retention(target regclass) RETURNS void
  LANGUAGE sql
BEGIN ATOMIC
  SELECT public.remove_retention_policy(target, if_exists => true);
END;

DO $$
BEGIN
  -- Exactly one function is bound, and the timescaledb extension owns it.
  IF (SELECT count(*) FILTER (WHERE x.extname = 'timescaledb') || '/' || count(*)
        FROM pg_depend d
        LEFT JOIN pg_depend m ON m.classid = d.refclassid AND m.objid = d.refobjid AND m.deptype = 'e'
        LEFT JOIN pg_extension x ON m.refclassid = 'pg_extension'::regclass AND x.oid = m.refobjid
       WHERE d.classid = 'pg_proc'::regclass AND d.objid = 'migrations.remove_retention(regclass)'::regprocedure
         AND d.refclassid = 'pg_proc'::regclass) IS DISTINCT FROM '1/1' THEN
    RAISE EXCEPTION 'remove_retention_policy did not resolve to the timescaledb function: refusing to run it';
  END IF;
  PERFORM migrations.remove_retention('public.quotes'::regclass);
  PERFORM migrations.remove_retention('public.movers'::regclass);
  PERFORM migrations.remove_retention('public.orders'::regclass);
  PERFORM migrations.remove_retention('public.transactions'::regclass);
  -- None is left, whatever form it had.
  IF EXISTS (SELECT FROM timescaledb_information.jobs
              WHERE proc_name = 'policy_retention' AND hypertable_schema = 'public'
                AND hypertable_name IN ('quotes', 'movers', 'orders', 'transactions')) THEN
    RAISE EXCEPTION 'a retention job is still on quotes, movers, orders or transactions';
  END IF;
END $$;

DROP FUNCTION migrations.remove_retention(regclass);
