-- sharadar_rig, the login of a ranking-rig trial (data-estate phase 3v; chalupa-brain
-- workstreams/data-estate/briefs/2026-12-sharadar-storage-design.md, section 14). It reads the set, as
-- sharadar_checks and sharadar_derived do, and writes nothing.

-- CloudNativePG's managed roles make it; its reconcile may not have run yet.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'sharadar_rig') THEN
    CREATE ROLE sharadar_rig LOGIN;
  END IF;
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO sharadar_rig', current_database());
END $$;

-- The new reader only: the function would give a writer named again UPDATE and DELETE on later tables, which 002 took away.
SELECT migrations.create_restricted_schema('sharadar', 'sharadar_owner', ARRAY['sharadar_rig']::name[]);
-- That reaches later tables; these are the ones there are.
SET LOCAL ROLE sharadar_owner;
GRANT SELECT ON ALL TABLES IN SCHEMA sharadar TO sharadar_rig;
RESET ROLE;
