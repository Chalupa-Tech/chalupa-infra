-- migrations.create_restricted_schema, the one way a restricted data set gets its schema: a copy of the
-- market database's migration 021 (k8s/apps/schwab/timescaledb/migrations), whose header explains each
-- step. CI fails when the function below differs from it.

CREATE OR REPLACE FUNCTION migrations.create_restricted_schema(
  p_schema name, p_owner name, p_readers name[], p_writers name[] DEFAULT '{}'
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
  r name;
  o pg_roles%ROWTYPE;
  ident constant text := '^[a-z][a-z0-9_]{0,62}$';
BEGIN
  IF p_schema !~ ident OR p_owner !~ ident THEN
    RAISE EXCEPTION 'restricted schema %: schema and owner must be lower-case identifiers', p_schema;
  END IF;
  IF p_schema IN ('public', 'migrations', 'information_schema') OR p_schema LIKE 'pg\_%'
     OR p_schema LIKE '\_timescaledb%' OR p_schema LIKE 'timescaledb\_%' THEN
    RAISE EXCEPTION 'restricted schema %: a reserved or shared schema cannot be restricted', p_schema;
  END IF;
  IF coalesce(cardinality(p_readers), 0) + coalesce(cardinality(p_writers), 0) = 0 THEN
    RAISE EXCEPTION 'restricted schema %: name at least one reader or writer', p_schema;
  END IF;

  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = p_owner) THEN
    EXECUTE format('CREATE ROLE %I NOLOGIN NOINHERIT', p_owner);
  ELSIF NOT EXISTS (SELECT FROM pg_namespace WHERE nspname = p_schema) THEN
    -- A new set gets a new owner: an existing role may own other objects or carry default privileges
    -- that would reach into this schema.
    RAISE EXCEPTION 'restricted schema %: owner % already exists; a new set needs a new owner', p_schema, p_owner;
  END IF;
  SELECT * INTO o FROM pg_roles WHERE rolname = p_owner;
  IF o.rolcanlogin OR o.rolsuper OR o.rolbypassrls OR o.rolcreaterole OR o.rolcreatedb OR o.rolreplication THEN
    RAISE EXCEPTION 'restricted schema %: owner % must be a NOLOGIN role with no attributes', p_schema, p_owner;
  END IF;
  IF EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid = o.oid) THEN
    RAISE EXCEPTION 'restricted schema %: owner % has members; no role may act as the owner', p_schema, p_owner;
  END IF;

  FOREACH r IN ARRAY coalesce(p_readers, '{}') || coalesce(p_writers, '{}') LOOP
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      RAISE EXCEPTION 'restricted schema %: role % does not exist yet', p_schema, r;
    END IF;
    -- A predefined role (pg_*) has members and rights the set cannot see.
    IF r = p_owner OR r LIKE 'pg\_%' OR (SELECT rolsuper FROM pg_roles WHERE rolname = r) THEN
      RAISE EXCEPTION 'restricted schema %: % cannot be a reader or writer', p_schema, r;
    END IF;
    -- A member of a reader or writer would get the set too, without being named.
    IF EXISTS (SELECT FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid WHERE g.rolname = r) THEN
      RAISE EXCEPTION 'restricted schema %: % has members, who would read the set unnamed', p_schema, r;
    END IF;
  END LOOP;

  IF EXISTS (SELECT FROM pg_namespace WHERE nspname = p_schema) THEN
    IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = p_schema) <> p_owner THEN
      RAISE EXCEPTION 'restricted schema %: exists and is not owned by %', p_schema, p_owner;
    END IF;
    -- Only a schema this function made is taken again: a schema made some other way may already carry
    -- grants, objects or default privileges that this function would not undo.
    IF obj_description((SELECT oid FROM pg_namespace WHERE nspname = p_schema), 'pg_namespace')
       IS DISTINCT FROM 'restricted data set, owner ' || p_owner THEN
      RAISE EXCEPTION 'restricted schema %: exists and was not made by create_restricted_schema', p_schema;
    END IF;
  ELSE
    EXECUTE format('CREATE SCHEMA %I AUTHORIZATION %I', p_schema, p_owner);
  END IF;
  EXECUTE format('COMMENT ON SCHEMA %I IS %L', p_schema, 'restricted data set, owner ' || p_owner);

  EXECUTE format('REVOKE ALL ON SCHEMA %I FROM PUBLIC', p_schema);
  EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC', p_owner);
  EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC', p_owner, p_schema);

  FOREACH r IN ARRAY coalesce(p_readers, '{}') LOOP
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', p_schema, r);
    EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT ON TABLES TO %I', p_owner, p_schema, r);
  END LOOP;
  FOREACH r IN ARRAY coalesce(p_writers, '{}') LOOP
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', p_schema, r);
    EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO %I',
                   p_owner, p_schema, r);
    EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT USAGE, SELECT ON SEQUENCES TO %I', p_owner, p_schema, r);
  END LOOP;
END
$fn$;

REVOKE ALL ON FUNCTION migrations.create_restricted_schema(name, name, name[], name[]) FROM PUBLIC;
