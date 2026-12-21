-- The names behind the counts of the weekly comparison (data-estate phase 3m; chalupa-brain data-estate brief
-- 2026-12-schwab-sharadar-reconciliation). A finding names a stock and how the two sources differ on it, so it is
-- licensed data and stays in this database; the counts go to the market database's derived.sharadar_checks.
--
-- A set of its own, not a table in `sharadar`: sharadar_checks reads that set and must write in none of it, and the
-- grants check (the market chart's checks/restricted-grants.sql) fails a reader that can.
SELECT migrations.create_restricted_schema('sharadar_findings', 'sharadar_findings_owner',
  ARRAY[]::name[], ARRAY['sharadar_checks']::name[]);
SET LOCAL ROLE sharadar_findings_owner;
-- Append-only, as the first set: the function's default is SELECT, INSERT, UPDATE and DELETE.
ALTER DEFAULT PRIVILEGES IN SCHEMA sharadar_findings REVOKE UPDATE, DELETE ON TABLES FROM sharadar_checks;

-- Run again (a lost ledger), it finds its own table: the function above refuses a schema it did not make.
CREATE TABLE IF NOT EXISTS sharadar_findings.check_findings (
  run_id      uuid        NOT NULL,   -- the run in derived.sharadar_checks
  check_name  text        NOT NULL,
  finding     text        NOT NULL,
  symbol      text        NOT NULL,   -- our symbol, or Sharadar's ticker where only it has the stock; '' for neither
  permaticker bigint,
  details     jsonb       NOT NULL CHECK (jsonb_typeof(details) = 'object'),
  recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS check_findings_by_run ON sharadar_findings.check_findings (run_id, finding);
RESET ROLE;
