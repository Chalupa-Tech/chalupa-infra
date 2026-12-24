-- A pull that is not to be loaded (data-estate phase 3zp; py-ranking-rig scripts/sharadar_load `load.py reject`).
-- A later pull is loaded in one transaction, so one that stopped left only its record in `pulls`, and that record
-- blocks every pull after it. This takes out such a record and nothing else: not a verified pull, not one with a
-- table loaded. Its number is free again, since no row names it. No version, retirement or load record changes.
-- Owned by the migrating user, as `verify_pull` is (002): `pull_lock` is executable by that owner and the loader.

CREATE FUNCTION sharadar.drop_unloaded_pull(p_pull text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
  PERFORM sharadar.pull_lock();
  DELETE FROM sharadar.pulls p
  WHERE pull = p_pull AND verified_at IS NULL
    AND NOT EXISTS (SELECT FROM sharadar.pull_tables t WHERE t.pull_no = p.pull_no);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'no unloaded pull of that name' USING ERRCODE = 'check_violation';
  END IF;
END $fn$;
REVOKE ALL ON FUNCTION sharadar.drop_unloaded_pull(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sharadar.drop_unloaded_pull(text) TO sharadar_loader;
