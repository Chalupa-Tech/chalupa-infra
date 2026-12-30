-- Prints one row per way a restricted data set can be read, or written, by a role it does not name.
-- No rows: every declared set is readable only by its owner, its readers and writers, and postgres.
-- Run by checks/restricted-grants.sh (CI and the live check), never by the migration Job. Read-only.
--
-- Input: psql variable decl, the JSON form of restricted-schemas.yaml's restricted_sets:
--   [{"schema", "owner", "readers": [], "writers": [], "released": [], "release_paths": []}]
-- Output: kind | object | detail
--
-- What is checked (chalupa-brain workstreams/data-boundaries/briefs/2026-12-restricted-data-rule.md):
--   privileged-role    a role other than postgres that is superuser, BYPASSRLS, CREATEROLE or REPLICATION
--                      (CloudNativePG's streaming_replica may have REPLICATION only), or a member of a role
--                      that reads or writes everything (pg_read_all_data, pg_write_all_data, the
--                      server-file roles, pg_read_all_stats and pg_monitor, which see other sessions' query
--                      text with its literals) or of a superuser. Checked whether or not any set is declared.
--   role-missing       a declared reader, writer or release path that does not exist
--   undeclared-set     a schema migrations.create_restricted_schema marked (its comment) that the file does
--                      not declare, or the reverse
--   schema-*, owner-*  the schema's owner, PUBLIC on the schema, USAGE or CREATE for undeclared roles
--   relation-parent    a relation outside the set that a set relation inherits from: reading the parent
--                      reads the child's rows under the parent's grants
--   relation-*         on every relation in the schema, every inheritance child (TimescaleDB chunks are
--                      children, wherever they live), the compressed hypertable and its chunks, and the
--                      materialization and internal views of every continuous aggregate over them: any privilege, column
--                      privileges included, for an undeclared role or PUBLIC; writes for a reader; grant
--                      options; an owner other than the set's owner
--   can-become         an undeclared role that is a member of a declared reader or writer, or a reader
--                      that is a member of the set's writer or owner (SET ROLE needs no INHERIT)
--   default-privilege  a default privilege in the set's schema, or the owner's anywhere, for a role the
--                      set does not name or for PUBLIC: it reaches the next relation made
--   unreleased-*       a view, materialized view or continuous aggregate outside the set (another set's
--                      schema included) that reads it; a SECURITY DEFINER function whose owner can read
--                      it that an undeclared role can execute, or that a trigger outside the set fires
--                      (a trigger needs no EXECUTE from the role whose write fires it); not in released
--   release-path       a reader or writer that can write, or create (a schema in the database too), outside
--                      restricted schemas, or owns a large object, and is not listed in release_paths
--   foreign-server     any foreign server: a user mapping can log in as a declared role
--   publication        a publication that includes any of the set's relations, however it names them
--                      (pg_publication_tables expands schemas and partitions)
-- Not checked, and so not protected against: a reader or writer passing values out through setval on a
-- sequence outside the set, NOTIFY, timing, or a large object it has yet to make (any role can make one;
-- one already made or writable is a release-path row); a foreign key from outside into the set, which lets the
-- outside table's writers test whether a key exists; SECURITY DEFINER functions that belong to an
-- extension. A postgres-owned SECURITY DEFINER function that another role can execute is reported for
-- every set, since the check cannot tell what it reads: release it in each set, or give it a narrower owner.
-- Superusers are skipped in the per-role checks: postgres reads everything by design, and any other
-- superuser is already a privileged-role row.
SET search_path = pg_catalog, pg_temp;

WITH RECURSIVE
decl_in AS (
  SELECT d->>'schema' AS schema, d->>'owner' AS owner,
         ARRAY(SELECT jsonb_array_elements_text(coalesce(d->'readers', '[]'))) AS readers,
         ARRAY(SELECT jsonb_array_elements_text(coalesce(d->'writers', '[]'))) AS writers,
         ARRAY(SELECT jsonb_array_elements_text(coalesce(d->'released', '[]'))) AS released,
         ARRAY(SELECT jsonb_array_elements_text(coalesce(d->'release_paths', '[]'))) AS release_paths
  FROM jsonb_array_elements(:'decl'::jsonb) d
),
decl AS (  -- the privilege functions raise on a role that does not exist: those are role-missing rows
  SELECT schema, owner,
         ARRAY(SELECT x FROM unnest(readers) x WHERE x IN (SELECT rolname FROM pg_roles)) AS readers,
         ARRAY(SELECT x FROM unnest(writers) x WHERE x IN (SELECT rolname FROM pg_roles)) AS writers,
         released, release_paths
  FROM decl_in
),
nsp AS (
  SELECT d.*, n.oid AS nspoid FROM decl d JOIN pg_namespace n ON n.nspname = d.schema
),
marked AS (  -- schemas create_restricted_schema made: its comment names the owner
  SELECT n.nspname, substring(c.description FROM '^restricted data set, owner (.+)$') AS owner
  FROM pg_namespace n JOIN pg_description c ON c.objoid = n.oid AND c.classoid = 'pg_namespace'::regclass AND c.objsubid = 0
  WHERE c.description LIKE 'restricted data set, owner %'
),
ordinary AS (  -- non-superuser roles, PUBLIC's grants reach each of them
  -- The two predefined roles that hold every table by definition are left out: a member of either is
  -- a privileged-role row. Every other predefined role stays in, so a grant to pg_monitor is caught.
  SELECT oid, rolname FROM pg_roles WHERE NOT rolsuper AND rolname NOT IN ('pg_read_all_data', 'pg_write_all_data')
),
allowed AS (
  SELECT d.schema, x.role FROM decl d, unnest(d.readers || d.writers || ARRAY[d.owner]) AS x(role)
),
ht AS (  -- the set's hypertables, and the materialization of every continuous aggregate over them, any depth
  SELECT n.schema, h.id, h.compressed_hypertable_id
  FROM nsp n JOIN _timescaledb_catalog.hypertable h ON h.schema_name = n.schema
  UNION
  SELECT ht.schema, m.id, m.compressed_hypertable_id
  FROM ht JOIN _timescaledb_catalog.continuous_agg ca ON ca.raw_hypertable_id = ht.id
          JOIN _timescaledb_catalog.hypertable m ON m.id = ca.mat_hypertable_id
),
seed AS (
  SELECT n.schema, c.oid FROM nsp n JOIN pg_class c ON c.relnamespace = n.nspoid
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
  UNION  -- each hypertable and its compressed hypertable, wherever they live
  SELECT ht.schema, format('%I.%I', h.schema_name, h.table_name)::regclass::oid
  FROM ht JOIN _timescaledb_catalog.hypertable h ON h.id IN (ht.id, ht.compressed_hypertable_id)
  UNION  -- a continuous aggregate's internal views
  SELECT ht.schema, format('%I.%I', iv.s, iv.n)::regclass::oid
  FROM ht JOIN _timescaledb_catalog.continuous_agg ca ON ca.raw_hypertable_id = ht.id
  CROSS JOIN LATERAL (VALUES (ca.partial_view_schema, ca.partial_view_name), (ca.direct_view_schema, ca.direct_view_name)) iv(s, n)
),
rels AS (
  SELECT schema, oid FROM seed
  UNION
  SELECT r.schema, i.inhrelid FROM rels r JOIN pg_inherits i ON i.inhparent = r.oid
),
princ AS (  -- release-path principals: a declared reader or writer not in release_paths, and each role it can become
  SELECT d.schema, x.r, m.oid AS m,
         x.r || CASE WHEN m.rolname <> x.r THEN ' (as ' || m.rolname || ')' ELSE '' END AS who
  FROM decl d CROSS JOIN unnest(d.readers || d.writers) x(r) JOIN pg_roles m ON pg_has_role(x.r, m.oid, 'MEMBER')
  WHERE x.r <> ALL (d.release_paths)
),
priv(p) AS (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')),
v AS (
  -- privileged-role
  SELECT 'privileged-role' AS kind, r.rolname::text AS object, f.flags AS detail
  FROM pg_roles r
  CROSS JOIN LATERAL (
    SELECT concat_ws(', ',
      CASE WHEN r.rolsuper THEN 'superuser' END,
      CASE WHEN r.rolbypassrls THEN 'bypassrls' END,
      CASE WHEN r.rolcreaterole THEN 'createrole' END,
      CASE WHEN r.rolreplication AND r.rolname <> 'streaming_replica' THEN 'replication' END,
      (SELECT string_agg('member of ' || p.rolname, ', ' ORDER BY p.rolname) FROM pg_roles p
        WHERE p.rolname IN ('pg_read_all_data', 'pg_write_all_data', 'pg_read_server_files',
                            'pg_write_server_files', 'pg_execute_server_program', 'pg_read_all_stats', 'pg_monitor')
          AND pg_has_role(r.oid, p.oid, 'MEMBER')),
      (SELECT string_agg('member of superuser ' || s.rolname, ', ' ORDER BY s.rolname) FROM pg_roles s
        WHERE s.rolsuper AND s.oid <> r.oid AND pg_has_role(r.oid, s.oid, 'MEMBER'))
    ) AS flags
  ) f
  WHERE r.rolname <> 'postgres' AND r.rolname NOT LIKE 'pg\_%' AND f.flags <> ''

  -- role-missing
  UNION ALL
  SELECT 'role-missing', d.schema, x || ' is declared but does not exist'
  FROM decl_in d CROSS JOIN unnest(d.readers || d.writers || d.release_paths) x
  WHERE x NOT IN (SELECT rolname FROM pg_roles)

  -- undeclared-set
  UNION ALL
  SELECT 'undeclared-set', m.nspname::text, 'marked by create_restricted_schema, not in restricted-schemas.yaml'
  FROM marked m WHERE m.nspname NOT IN (SELECT schema FROM decl)
  UNION ALL
  SELECT 'undeclared-set', d.schema, 'declared, but not marked by create_restricted_schema'
  FROM decl d WHERE d.schema NOT IN (SELECT nspname FROM marked)
  UNION ALL
  SELECT 'undeclared-set', d.schema, 'declared owner ' || d.owner || ', marked ' || m.owner
  FROM decl d JOIN marked m ON m.nspname = d.schema WHERE m.owner <> d.owner

  -- schema-*, owner-*
  UNION ALL
  SELECT 'schema-missing', d.schema, 'declared but does not exist' FROM decl d WHERE d.schema NOT IN (SELECT schema FROM nsp)
  UNION ALL
  SELECT 'schema-owner', n.schema, 'owned by ' || pg_get_userbyid(n2.nspowner) || ', not ' || n.owner
  FROM nsp n JOIN pg_namespace n2 ON n2.oid = n.nspoid WHERE pg_get_userbyid(n2.nspowner) <> n.owner
  UNION ALL
  SELECT 'owner-role', n.owner, 'can log in or holds a role attribute'
  FROM nsp n JOIN pg_roles o ON o.rolname = n.owner
  WHERE o.rolcanlogin OR o.rolsuper OR o.rolbypassrls OR o.rolcreaterole OR o.rolcreatedb OR o.rolreplication
  UNION ALL
  SELECT 'owner-member', n.owner, r.rolname || ' can act as the owner'
  FROM nsp n JOIN pg_roles o ON o.rolname = n.owner JOIN ordinary r ON r.oid <> o.oid
  WHERE pg_has_role(r.oid, o.oid, 'MEMBER')
  UNION ALL
  SELECT 'schema-public', n.schema, 'PUBLIC holds ' || a.privilege_type
  FROM nsp n JOIN pg_namespace n2 ON n2.oid = n.nspoid CROSS JOIN LATERAL aclexplode(n2.nspacl) a WHERE a.grantee = 0
  UNION ALL
  SELECT 'schema-usage', n.schema, r.rolname || ' holds ' || p.p
  FROM nsp n CROSS JOIN ordinary r CROSS JOIN (VALUES ('USAGE'), ('CREATE')) p(p)
  WHERE has_schema_privilege(r.oid, n.nspoid, p.p)
    AND (r.rolname NOT IN (SELECT role FROM allowed a WHERE a.schema = n.schema)
         OR (p.p = 'CREATE' AND r.rolname <> n.owner))

  -- relation-parent
  UNION ALL
  SELECT 'relation-parent', x.oid::regclass::text, 'inherits from ' || i.inhparent::regclass::text
  FROM rels x JOIN pg_inherits i ON i.inhrelid = x.oid
  WHERE i.inhparent NOT IN (SELECT oid FROM rels r WHERE r.schema = x.schema)

  -- relation-*
  UNION ALL
  SELECT 'relation-access', x.oid::regclass::text, r.rolname || ' holds ' || pr.p
  FROM rels x JOIN decl d ON d.schema = x.schema CROSS JOIN ordinary r CROSS JOIN priv pr
  WHERE r.rolname NOT IN (SELECT role FROM allowed a WHERE a.schema = x.schema)
    AND (has_table_privilege(r.oid, x.oid, pr.p)
         OR (pr.p IN ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES') AND has_any_column_privilege(r.oid, x.oid, pr.p)))
  UNION ALL  -- a sequence's USAGE shows its last value in pg_sequences, schema USAGE or not
  SELECT 'relation-access', x.oid::regclass::text, r.rolname || ' holds USAGE'
  FROM rels x JOIN pg_class c ON c.oid = x.oid AND c.relkind = 'S' CROSS JOIN ordinary r
  WHERE r.rolname NOT IN (SELECT role FROM allowed a WHERE a.schema = x.schema)
    AND has_sequence_privilege(r.oid, x.oid, 'USAGE')
  UNION ALL
  SELECT 'relation-public', x.oid::regclass::text, 'PUBLIC holds ' || a.privilege_type
  FROM rels x JOIN pg_class c ON c.oid = x.oid CROSS JOIN LATERAL aclexplode(c.relacl) a WHERE a.grantee = 0
  UNION ALL
  SELECT 'relation-public', x.oid::regclass::text, 'PUBLIC holds ' || a.privilege_type || ' on column ' || att.attname
  FROM rels x JOIN pg_attribute att ON att.attrelid = x.oid AND att.attnum > 0 AND NOT att.attisdropped
  CROSS JOIN LATERAL aclexplode(att.attacl) a WHERE a.grantee = 0
  UNION ALL
  SELECT 'relation-reader-writes', x.oid::regclass::text, r || ' holds ' || pr.p
  FROM rels x JOIN decl d ON d.schema = x.schema CROSS JOIN unnest(d.readers) r CROSS JOIN priv pr
  WHERE r <> ALL (d.writers) AND pr.p <> 'SELECT'
    AND (has_table_privilege(r, x.oid, pr.p)
         OR (pr.p IN ('INSERT', 'UPDATE', 'REFERENCES') AND has_any_column_privilege(r, x.oid, pr.p)))
  UNION ALL  -- a sequence's own privilege: USAGE lets a reader advance it
  SELECT 'relation-reader-writes', x.oid::regclass::text, r || ' holds USAGE'
  FROM rels x JOIN pg_class c ON c.oid = x.oid AND c.relkind = 'S' JOIN decl d ON d.schema = x.schema CROSS JOIN unnest(d.readers) r
  WHERE r <> ALL (d.writers) AND has_sequence_privilege(r, x.oid, 'USAGE')
  UNION ALL
  SELECT 'relation-grant-option', x.oid::regclass::text, r || ' may grant USAGE'
  FROM rels x JOIN pg_class c ON c.oid = x.oid AND c.relkind = 'S' JOIN decl d ON d.schema = x.schema CROSS JOIN unnest(d.readers || d.writers) r
  WHERE has_sequence_privilege(r, x.oid, 'USAGE WITH GRANT OPTION')
  UNION ALL
  SELECT 'relation-grant-option', x.oid::regclass::text, r || ' may grant ' || pr.p
  FROM rels x JOIN decl d ON d.schema = x.schema CROSS JOIN unnest(d.readers || d.writers) r CROSS JOIN priv pr
  WHERE has_table_privilege(r, x.oid, pr.p || ' WITH GRANT OPTION')
     OR (pr.p IN ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES') AND has_any_column_privilege(r, x.oid, pr.p || ' WITH GRANT OPTION'))
  UNION ALL
  SELECT 'relation-owner', x.oid::regclass::text, 'owned by ' || pg_get_userbyid(c.relowner) || ', not ' || d.owner
  FROM rels x JOIN decl d ON d.schema = x.schema JOIN pg_class c ON c.oid = x.oid
  WHERE pg_get_userbyid(c.relowner) <> d.owner

  -- can-become
  UNION ALL
  SELECT 'can-become', d.schema, r.rolname || ' is a member of ' || a
  FROM decl d CROSS JOIN unnest(d.readers || d.writers) a JOIN pg_roles ar ON ar.rolname = a CROSS JOIN ordinary r
  WHERE r.oid <> ar.oid AND pg_has_role(r.oid, ar.oid, 'MEMBER')
    AND r.rolname NOT IN (SELECT role FROM allowed al WHERE al.schema = d.schema)
  UNION ALL
  SELECT 'can-become', d.schema, 'reader ' || r || ' is a member of ' || w
  FROM decl d CROSS JOIN unnest(d.readers) r CROSS JOIN unnest(d.writers || ARRAY[d.owner]) w
  WHERE r <> ALL (d.writers) AND r <> w AND w IN (SELECT rolname FROM pg_roles)
    AND pg_has_role(r, w, 'MEMBER')

  -- default-privilege
  UNION ALL
  SELECT 'default-privilege', d.schema,
         'for ' || pg_get_userbyid(da.defaclrole) || coalesce(' in ' || dn.nspname, ' everywhere') || ': '
         || CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || ' gets ' || a.privilege_type
         || ' on ' || CASE da.defaclobjtype WHEN 'r' THEN 'tables' WHEN 'S' THEN 'sequences' WHEN 'f' THEN 'functions'
                                            WHEN 'T' THEN 'types' WHEN 'n' THEN 'schemas' ELSE da.defaclobjtype::text END
  FROM nsp d JOIN pg_default_acl da ON da.defaclnamespace = d.nspoid
                                     OR (da.defaclnamespace = 0 AND pg_get_userbyid(da.defaclrole) = d.owner)
  LEFT JOIN pg_namespace dn ON dn.oid = da.defaclnamespace
  CROSS JOIN LATERAL aclexplode(da.defaclacl) a
  WHERE da.defaclobjtype IN ('r', 'S')
    AND (a.grantee = 0 OR pg_get_userbyid(a.grantee) NOT IN (SELECT role FROM allowed al WHERE al.schema = d.schema))

  -- unreleased-*
  UNION ALL
  SELECT DISTINCT 'unreleased-view', vw.oid::regclass::text, 'reads ' || x.oid::regclass::text
  FROM rels x JOIN decl d ON d.schema = x.schema
  JOIN pg_depend dep ON dep.refclassid = 'pg_class'::regclass AND dep.refobjid = x.oid AND dep.classid = 'pg_rewrite'::regclass
  JOIN pg_rewrite rw ON rw.oid = dep.objid JOIN pg_class vw ON vw.oid = rw.ev_class
  WHERE vw.oid NOT IN (SELECT oid FROM rels r WHERE r.schema = x.schema)
    AND vw.relnamespace NOT IN (SELECT nspoid FROM nsp n WHERE n.schema = x.schema)
    AND vw.oid::regclass::text <> ALL (d.released)
  UNION ALL
  SELECT 'unreleased-aggregate', format('%I.%I', ca.user_view_schema, ca.user_view_name), 'aggregates ' || d.schema
  FROM ht JOIN decl d ON d.schema = ht.schema
  JOIN _timescaledb_catalog.continuous_agg ca ON ca.raw_hypertable_id = ht.id
  WHERE ca.user_view_schema <> d.schema AND format('%I.%I', ca.user_view_schema, ca.user_view_name) <> ALL (d.released)
  UNION ALL
  SELECT DISTINCT 'unreleased-function', p.oid::regprocedure::text, 'SECURITY DEFINER as ' || pg_get_userbyid(p.proowner)
         || ', executable by ' || r.rolname
  FROM decl d JOIN pg_proc p ON pg_get_userbyid(p.proowner) = ANY (d.readers || d.writers || ARRAY[d.owner, 'postgres'])
  JOIN pg_namespace pn ON pn.oid = p.pronamespace
  CROSS JOIN ordinary r
  WHERE p.prosecdef
    AND pn.nspname NOT IN ('pg_catalog', 'information_schema')
    AND NOT EXISTS (SELECT FROM pg_depend e WHERE e.classid = 'pg_proc'::regclass AND e.objid = p.oid AND e.deptype = 'e')
    AND r.rolname NOT IN (SELECT role FROM allowed a WHERE a.schema = d.schema)
    -- No schema USAGE needed: a wrapper whose body is bound at creation calls it without a name lookup.
    AND has_function_privilege(r.oid, p.oid, 'EXECUTE')
    AND p.oid::regprocedure::text <> ALL (d.released)
  UNION ALL
  SELECT DISTINCT 'unreleased-function', p.oid::regprocedure::text, 'SECURITY DEFINER as ' || pg_get_userbyid(p.proowner)
         || ', fired by trigger ' || t.tgname || ' on ' || t.tgrelid::regclass::text
  FROM decl d JOIN pg_proc p ON pg_get_userbyid(p.proowner) = ANY (d.readers || d.writers || ARRAY[d.owner, 'postgres'])
  JOIN pg_trigger t ON t.tgfoid = p.oid AND NOT t.tgisinternal
  WHERE p.prosecdef
    AND NOT EXISTS (SELECT FROM pg_depend e WHERE e.classid = 'pg_proc'::regclass AND e.objid = p.oid AND e.deptype = 'e')
    AND t.tgrelid NOT IN (SELECT oid FROM rels r WHERE r.schema = d.schema)
    AND p.oid::regprocedure::text <> ALL (d.released)
  UNION ALL  -- a view calls its functions as the view's owner, so the viewer needs no EXECUTE
  SELECT DISTINCT 'unreleased-function', p.oid::regprocedure::text, 'SECURITY DEFINER as ' || pg_get_userbyid(p.proowner)
         || ', called by view ' || vw.oid::regclass::text
  FROM decl d JOIN pg_proc p ON pg_get_userbyid(p.proowner) = ANY (d.readers || d.writers || ARRAY[d.owner, 'postgres'])
  JOIN pg_depend dep ON dep.refclassid = 'pg_proc'::regclass AND dep.refobjid = p.oid AND dep.classid = 'pg_rewrite'::regclass
  JOIN pg_rewrite rw ON rw.oid = dep.objid JOIN pg_class vw ON vw.oid = rw.ev_class
  WHERE p.prosecdef
    AND NOT EXISTS (SELECT FROM pg_depend e WHERE e.classid = 'pg_proc'::regclass AND e.objid = p.oid AND e.deptype = 'e')
    AND vw.relnamespace NOT IN (SELECT nspoid FROM nsp n WHERE n.schema = d.schema)
    AND p.oid::regprocedure::text <> ALL (d.released) AND vw.oid::regclass::text <> ALL (d.released)
  UNION ALL  -- an aggregate runs its component functions without the caller's EXECUTE on them
  SELECT DISTINCT 'unreleased-function', p.oid::regprocedure::text, 'SECURITY DEFINER as ' || pg_get_userbyid(p.proowner)
         || ', a component of aggregate ' || ag.aggfnoid::regprocedure::text
  FROM decl d JOIN pg_proc p ON pg_get_userbyid(p.proowner) = ANY (d.readers || d.writers || ARRAY[d.owner, 'postgres'])
  JOIN pg_aggregate ag ON p.oid IN (ag.aggtransfn, ag.aggfinalfn, ag.aggcombinefn, ag.aggserialfn, ag.aggdeserialfn,
                                    ag.aggmtransfn, ag.aggminvtransfn, ag.aggmfinalfn)
  WHERE p.prosecdef
    AND NOT EXISTS (SELECT FROM pg_depend e WHERE e.classid = 'pg_proc'::regclass AND e.objid = p.oid AND e.deptype = 'e')
    AND p.oid::regprocedure::text <> ALL (d.released) AND ag.aggfnoid::regprocedure::text <> ALL (d.released)
  UNION ALL
  SELECT 'released-missing', d.schema, 'released ' || rl || ' does not exist'
  FROM decl d CROSS JOIN unnest(d.released) rl
  WHERE to_regclass(rl) IS NULL AND (rl NOT LIKE '%(%' OR to_regprocedure(rl) IS NULL)

  -- release-path: each declared reader or writer, as itself and as every role it can SET ROLE to
  UNION ALL
  SELECT DISTINCT 'release-path', p.schema, p.who || ' can write ' || c.oid::regclass::text
  FROM princ p
  JOIN pg_class c ON c.relkind IN ('r', 'p', 'v', 'f')
  JOIN pg_namespace cn ON cn.oid = c.relnamespace
  WHERE cn.nspname NOT IN ('pg_catalog', 'information_schema') AND cn.nspname NOT LIKE 'pg\_%'
    -- TimescaleDB's catalog and cache tables are its own bookkeeping; a write through a hypertable
    -- outside the set is counted on the hypertable.
    AND cn.nspname NOT LIKE '\_timescaledb%' AND cn.nspname NOT LIKE 'timescaledb\_%'
    AND c.oid NOT IN (SELECT oid FROM rels) AND cn.oid NOT IN (SELECT nspoid FROM nsp)
    AND (has_table_privilege(p.m, c.oid, 'INSERT') OR has_table_privilege(p.m, c.oid, 'UPDATE')
         OR has_table_privilege(p.m, c.oid, 'DELETE') OR has_table_privilege(p.m, c.oid, 'TRUNCATE')
         OR has_any_column_privilege(p.m, c.oid, 'INSERT') OR has_any_column_privilege(p.m, c.oid, 'UPDATE'))
  UNION ALL
  SELECT 'release-path', p.schema, p.who || ' can create in schema ' || n.nspname
  FROM princ p CROSS JOIN pg_namespace n
  WHERE n.oid NOT IN (SELECT nspoid FROM nsp)
    AND n.nspname NOT LIKE 'pg\_temp\_%' AND n.nspname NOT LIKE 'pg\_toast\_temp\_%'
    AND has_schema_privilege(p.m, n.oid, 'CREATE')
  UNION ALL
  SELECT 'release-path', p.schema, p.who || ' can create schemas in the database'
  FROM princ p WHERE has_database_privilege(p.m, current_database(), 'CREATE')
  UNION ALL  -- any role can make a large object, so this finds one made, not one that could be
  SELECT DISTINCT 'release-path', p.schema, p.who || ' owns or can update large object ' || lo.oid
  FROM princ p JOIN pg_largeobject_metadata lo
    ON lo.lomowner = p.m OR EXISTS (SELECT FROM aclexplode(lo.lomacl) a WHERE a.grantee IN (p.m, 0) AND a.privilege_type = 'UPDATE')

  -- foreign-server
  UNION ALL
  SELECT 'foreign-server', fs.srvname::text, 'a user mapping on it can log in as any role'
  FROM pg_foreign_server fs WHERE EXISTS (SELECT FROM decl)

  -- publication
  UNION ALL
  SELECT DISTINCT 'publication', pt.pubname::text, 'publishes ' || format('%I.%I', pt.schemaname, pt.tablename)
  FROM pg_publication_tables pt
  WHERE format('%I.%I', pt.schemaname, pt.tablename)::regclass::oid IN (SELECT oid FROM rels)
  UNION ALL  -- publish_via_partition_root: a set relation published through its parent
  SELECT DISTINCT 'publication', pb.pubname::text, 'publishes ' || x.oid::regclass::text || ' through a parent'
  FROM pg_publication pb CROSS JOIN rels x
  WHERE pb.pubviaroot AND EXISTS (SELECT FROM pg_partition_ancestors(x.oid) a
                                  JOIN pg_publication_tables pt ON pt.pubname = pb.pubname
                                   AND format('%I.%I', pt.schemaname, pt.tablename)::regclass = a.relid)
  UNION ALL
  SELECT 'publication', pb.pubname::text, 'publishes all tables' FROM pg_publication pb
  WHERE pb.puballtables AND EXISTS (SELECT FROM decl)
)
SELECT kind, object, detail FROM v ORDER BY kind, object, detail;
-- The runner requires this last line: without it the audit did not run to the end.
-- It names the database audited, so the runner can refuse a clean result from another one.
SELECT 'restricted-grants-complete', current_database(), '';
