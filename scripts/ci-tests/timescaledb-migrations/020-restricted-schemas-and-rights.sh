# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 020 021 022
echo "== restricted schemas (020, 021): no login reads everything, and the grants check holds"
export PGDATABASE="$db" EXPECT_DB="$db" # checks/restricted-grants.sh connects through the environment
# 020 and 022: with pg_read_all_data and pg_write_all_data gone, grafana and marketstore keep exactly what
# those roles gave them on every relation in public, less the four private ones (data-boundaries phase 2).
private020="'kalshi_trade_log', 'kalshi_trade_results', 'operator_pick_entries', 'operator_pick_lines'"
privs020() { # role
  sql "SELECT coalesce(string_agg(c.relname || ':' || p, ' ' ORDER BY c.relname, p), '')
       FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
       CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE')) v(p)
       WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND c.relname NOT IN ($private020)
         AND has_table_privilege('$1', c.oid, p)"
}
seqs020() { sql "SELECT coalesce(string_agg(c.relname || ':' || p, ' ' ORDER BY c.relname, p), '') FROM pg_class c
                 JOIN pg_namespace n ON n.oid = c.relnamespace CROSS JOIN (VALUES ('USAGE'), ('SELECT'), ('UPDATE')) v(p)
                 WHERE n.nspname = 'public' AND c.relkind = 'S' AND has_sequence_privilege('$1', c.oid, p)"; }
# The reference is what the predefined roles alone give, not the logins' state after 020 ran: two
# roles that hold only read-all, or read-all and write-all. Each login must match its reference exactly,
# so 020 neither keeps less nor adds more than read-all gave (sequences included).
sql "CREATE ROLE rt_ref_ra NOLOGIN IN ROLE pg_read_all_data; CREATE ROLE rt_ref_rw NOLOGIN IN ROLE pg_read_all_data, pg_write_all_data"
g_before="$(privs020 rt_ref_ra)" m_before="$(privs020 rt_ref_rw)" gs_before="$(seqs020 rt_ref_ra)" ms_before="$(seqs020 rt_ref_rw)"
sql "DROP ROLE rt_ref_ra; DROP ROLE rt_ref_rw"
# Less what later migrations take away from the two logins, as each one's own file says ("# Rights:").
m_before="$(without "$m_before" marketstore)"
g_before="$(without "$g_before" grafana)"
counts020() { sql "SELECT (SELECT count(*) FROM price_daily) || ' ' || (SELECT count(*) FROM quotes) || ' ' || (SELECT count(*) FROM candles)"; }
c_before="$(counts020)"
# 022 takes read-all away. Given back as the bootstrap gave it before 022, the check names both logins,
# and 022 run again revokes it (a live database had the memberships when 022 first ran).
readall022() { sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid JOIN pg_roles r ON r.oid = m.member
                    WHERE r.rolname IN ('grafana', 'marketstore') AND g.rolname IN ('pg_read_all_data', 'pg_write_all_data')"; }
[ "$(readall022)" = 0 ] || fail "022: a login still holds read-all after the migrations ran"
sql "GRANT pg_read_all_data, pg_write_all_data TO marketstore; GRANT pg_read_all_data TO grafana"
out="$("$chart/checks/restricted-grants.sh" "$chart/restricted-schemas.yaml" 2>&1)" && fail "the grants check passed with read-all logins: $out"
grep -q "privileged-role | grafana | member of pg_read_all_data" <<<"$out" || fail "the grants check missed grafana's read-all: $out"
grep -q "privileged-role | marketstore | member of pg_read_all_data, member of pg_write_all_data" <<<"$out" || fail "the grants check missed marketstore's: $out"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '022'"
out="$(migrate 2>&1)" || fail "022 run again: $out"
[ "$(readall022)" = 0 ] || fail "022 left a read-all membership"
[ "$(privs020 grafana)" = "$g_before" ] || fail "020: grafana without read-all differs: $(diff <(tr ' ' '\n' <<<"$g_before") <(tr ' ' '\n' <<<"$(privs020 grafana)"))"
[ "$(privs020 marketstore)" = "$m_before" ] || fail "020: marketstore without read-all/write-all differs: $(diff <(tr ' ' '\n' <<<"$m_before") <(tr ' ' '\n' <<<"$(privs020 marketstore)"))"
[ "$(seqs020 marketstore)" = "$ms_before" ] || fail "020: marketstore's sequence rights differ: $(seqs020 marketstore) (read-all and write-all gave: $ms_before)"
[ "$(seqs020 grafana)" = "$gs_before" ] || fail "020: grafana's sequence rights differ: $(seqs020 grafana) (read-all gave: $gs_before)"
[ -n "$ms_before" ] || fail "020: no sequence in public to compare"
[ -n "$g_before" ] && [ -n "$m_before" ] || fail "020: no privileges were compared"
# Compressed chunks (019 compressed price_daily's) and chunks created after 020 read and write the same.
[ "$(sql "SET ROLE grafana; SELECT (SELECT count(*) FROM price_daily) || ' ' || (SELECT count(*) FROM quotes) || ' ' || (SELECT count(*) FROM candles)")" = "$c_before" ] ||
  fail "020: grafana reads other counts than postgres"
sql "SET ROLE marketstore; INSERT INTO quotes (time, symbol, price, volume, source) VALUES (TIMESTAMPTZ '2099-06-01 15:00:00+00', 'RT020', 1, 1, 't')"
[ "$(sql "SET ROLE grafana; SELECT count(*) FROM quotes WHERE symbol = 'RT020'")" = 1 ] || fail "020: grafana cannot read a row in a chunk created after 020"
[ "$(sql "SET ROLE marketstore; SELECT count(*) FROM price_daily")" = "${c_before%% *}" ] || fail "020: marketstore cannot read compressed price_daily"
for t in kalshi_trade_log operator_pick_entries operator_pick_lines; do
  for role in grafana marketstore; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "020: $role can read $t"; fi
  done
done
if out="$(sql "SET ROLE grafana; SELECT count(*) FROM migrations.schema_migrations" 2>&1)"; then fail "020: grafana can read the ledger"; fi
# A table and sequence papertrader makes after 020, as EnsureSchema does, reach both logins as read-all did.
sql "SET ROLE papertrader; CREATE TABLE public.rt_pt020 (id bigserial PRIMARY KEY, v int)"
[ "$(privs020 marketstore | tr ' ' '\n' | grep -c '^rt_pt020:')" = 4 ] || fail "020: marketstore lacks rights on a table papertrader made later: $(privs020 marketstore | tr ' ' '\n' | grep '^rt_pt020:')"
[ "$(privs020 grafana | tr ' ' '\n' | grep '^rt_pt020:')" = "rt_pt020:SELECT" ] || fail "020: grafana's rights on a table papertrader made later differ"
[ "$(seqs020 marketstore | tr ' ' '\n' | grep '^rt_pt020_id_seq:' | paste -sd ' ' -)" = "rt_pt020_id_seq:SELECT rt_pt020_id_seq:UPDATE" ] || fail "020: marketstore's rights on papertrader's later sequence: $(seqs020 marketstore)"
[ "$(seqs020 grafana | tr ' ' '\n' | grep '^rt_pt020_id_seq:')" = "rt_pt020_id_seq:SELECT" ] || fail "020: grafana's rights on papertrader's later sequence: $(seqs020 grafana)"
sql "DROP TABLE public.rt_pt020"
# Both logins reach public through their own USAGE, not PUBLIC's.
sql "REVOKE USAGE ON SCHEMA public FROM PUBLIC"
[ "$(sql "SET ROLE grafana; SELECT count(*) FROM public.quotes")" = "$(sql "SELECT count(*) FROM public.quotes")" ] || fail "020: grafana cannot read public without PUBLIC's USAGE"
sql "SET ROLE marketstore; INSERT INTO public.quotes (time, symbol, price, volume, source) VALUES (TIMESTAMPTZ '2099-06-02 15:00:00+00', 'RT020', 1, 1, 't')" ||
  fail "020: marketstore cannot write public without PUBLIC's USAGE"
sql "GRANT USAGE ON SCHEMA public TO PUBLIC"
# No login reads everything now, and nothing is declared: the check passes on the migrated database.
out="$("$chart/checks/restricted-grants.sh" "$chart/restricted-schemas.yaml" 2>&1)" || fail "the grants check on the migrated database: $out"

# 021: the function refuses what would weaken a set, and builds the layout.
sql "CREATE ROLE rt_reader NOLOGIN; CREATE ROLE rt_writer NOLOGIN; CREATE ROLE rt_outsider NOLOGIN"
for bad in "'public', 'rtest_owner', ARRAY['rt_reader']::name[]" "'_timescaledb_x', 'rtest_owner', ARRAY['rt_reader']::name[]" \
  "'rtest', 'grafana', ARRAY['rt_reader']::name[]" "'rtest', 'rtest_owner', ARRAY['no_such_role']::name[]" \
  "'rtest', 'rtest_owner', ARRAY['postgres']::name[]" "'rtest', 'rtest_owner', '{}'::name[]" "'rtest', 'rtest_owner', ARRAY['pg_monitor']::name[]" "'Rtest', 'rtest_owner', ARRAY['rt_reader']::name[]"; do
  if out="$(sql "SELECT migrations.create_restricted_schema($bad)" 2>&1)"; then fail "021 accepted ($bad)"; fi
done
# A reader with members would hand the set to them; an owner that exists already may carry defaults.
sql "CREATE ROLE rt_grp NOLOGIN; GRANT rt_grp TO rt_outsider"
if out="$(sql "SELECT migrations.create_restricted_schema('rtest', 'rtest_owner', ARRAY['rt_grp']::name[])" 2>&1)"; then fail "021 accepted a reader with members"; fi
grep -q "has members" <<<"$out" || fail "021: wrong refusal for a reader with members: $out"
if out="$(sql "SELECT migrations.create_restricted_schema('rtest', 'rt_writer', ARRAY['rt_reader']::name[])" 2>&1)"; then fail "021 accepted an existing role as a new set's owner"; fi
grep -q "a new set needs a new owner" <<<"$out" || fail "021: wrong refusal for an existing owner: $out"
# A schema made some other way may already carry grants: it is not taken over.
sql "CREATE ROLE rtest4_owner NOLOGIN NOINHERIT; CREATE SCHEMA rtest4 AUTHORIZATION rtest4_owner; GRANT USAGE ON SCHEMA rtest4 TO rt_outsider"
if out="$(sql "SELECT migrations.create_restricted_schema('rtest4', 'rtest4_owner', ARRAY['rt_reader']::name[])" 2>&1)"; then fail "021 took over a schema it did not make"; fi
grep -q "was not made by create_restricted_schema" <<<"$out" || fail "021: wrong refusal for a schema it did not make: $out"
sql "DROP SCHEMA rtest4"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE nspname = 'rtest'")" = 0 ] || fail "021: a refused call left a schema"
for role in grafana marketstore notify rt_reader; do
  [ "$(sql "SELECT has_function_privilege('$role', 'migrations.create_restricted_schema(name, name, name[], name[])', 'EXECUTE')")" = f ] ||
    fail "021: $role can run create_restricted_schema"
done
rts="SELECT migrations.create_restricted_schema('rtest', 'rtest_owner', ARRAY['rt_reader']::name[], ARRAY['rt_writer']::name[])"
sql "$rts"
sql "$rts" # idempotent
sql "SET ROLE rtest_owner;
     CREATE TABLE rtest.ledger (time timestamptz NOT NULL, v int NOT NULL);
     SELECT create_hypertable('rtest.ledger', 'time', chunk_time_interval => INTERVAL '1 day');
     CREATE TABLE rtest.plain (id int PRIMARY KEY);
     CREATE VIEW rtest.ledger_v AS SELECT time, v FROM rtest.ledger;
     INSERT INTO rtest.ledger VALUES ('2099-01-01', 1), ('2099-01-02', 2), ('2099-01-03', 3)" >/dev/null
# The aggregate as the owner, before compression.
out="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -Atq -d "$db" -c "SET ROLE rtest_owner" \
  -c "CREATE MATERIALIZED VIEW rtest.ledger_daily WITH (timescaledb.continuous) AS SELECT time_bucket('1 day', time) AS day, sum(v) AS v FROM rtest.ledger GROUP BY 1 WITH NO DATA" 2>&1)" ||
  fail "021 fixture: the continuous aggregate: $out"
# Compression is set as postgres, as a migration does after RESET ROLE (docs/timescaledb-migrations.md).
psql --no-psqlrc -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -Atq -d "$db" \
  -c "ALTER TABLE rtest.ledger SET (timescaledb.compress, timescaledb.compress_orderby = 'time DESC')" >/dev/null
if ! out="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -Atq -d "$db" \
  -c "SELECT compress_chunk(c) FROM show_chunks('rtest.ledger') c ORDER BY c LIMIT 1" 2>&1)"; then
  diag="$(sql "SELECT h.id, h.schema_name || '.' || h.table_name, c.relacl, (SELECT string_agg(a.attname || coalesce(':' || a.attacl::text, ''), ',' ORDER BY a.attnum) FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped)
               FROM _timescaledb_catalog.hypertable h JOIN pg_class c ON c.oid = format('%I.%I', h.schema_name, h.table_name)::regclass
               WHERE h.id = (SELECT id FROM _timescaledb_catalog.hypertable WHERE table_name = 'ledger') OR h.id = (SELECT compressed_hypertable_id FROM _timescaledb_catalog.hypertable WHERE table_name = 'ledger')" 2>&1)"
  fail "021 fixture: compress_chunk on rtest.ledger: $out; hypertables: $diag"
fi
decl021() { # extra YAML lines for the rtest set
  {
    echo "restricted_sets:"
    echo "  - {schema: rtest, owner: rtest_owner, readers: [rt_reader], writers: [rt_writer], why: CI fixture${1:+, $1}}"
  } >"$work/decl021.yaml"
}
check021() { "$chart/checks/restricted-grants.sh" "$work/decl021.yaml" 2>&1; }
breach021() { # kind description setup-sql undo-sql [declaration extra]
  local out
  out="$(sql "$3" 2>&1)" || fail "021: setting up $2 failed: $out"
  decl021 "${5:-}"
  if out="$(check021)"; then fail "the grants check missed $2: $out"; fi
  grep -q "^$1 | " <<<"$out" || fail "the grants check reported $2 as something else: $out"
  out="$(sql "$4" 2>&1)" || fail "021: undoing $2 failed: $out"
  decl021
  out="$(check021)" || fail "after undoing $2 the check still fails: $out"
}
decl021
out="$(check021)" || fail "the grants check on the rtest fixture: $out"
# What the layout gives: readers read, compressed chunks too; writers write; nobody else gets anything.
[ "$(sql "SET ROLE rt_reader; SELECT count(*) FROM rtest.ledger")" = 3 ] || fail "021: the reader cannot read the set"
[ "$(sql "SET ROLE rt_reader; SELECT count(*) FROM rtest.ledger_v")" = 3 ] || fail "021: the reader cannot read the set's view"
if out="$(sql "SET ROLE rt_reader; INSERT INTO rtest.ledger VALUES ('2099-01-04', 4)" 2>&1)"; then fail "021: the reader can write"; fi
sql "SET ROLE rt_writer; INSERT INTO rtest.ledger VALUES ('2099-02-01', 5)" # a new chunk, created by a writer
[ "$(sql "SET ROLE rt_reader; SELECT count(*) FROM rtest.ledger")" = 4 ] || fail "021: the reader cannot read the writer's new chunk"
chunk="$(sql "SELECT c FROM show_chunks('rtest.ledger') c ORDER BY c LIMIT 1")"
for role in grafana marketstore notify rig_reader monthly_report rt_outsider; do
  for t in rtest.ledger rtest.ledger_v rtest.plain rtest.ledger_daily "$chunk"; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "021: $role can read $t"; fi
  done
done
out="$(check021)" || fail "the grants check after new chunks and the aggregate: $out"
# Each way around the set, one at a time: the check names it, and passes again once it is undone.
breach021 relation-access "a table grant to an outsider" "GRANT SELECT ON rtest.plain TO rt_outsider" "REVOKE SELECT ON rtest.plain FROM rt_outsider"
# On a plain table: TimescaleDB 2.19.3 passes a column grant on a compressed hypertable on to its compressed
# table, and fails there (column "v" of relation "_compressed_hypertable_N" does not exist).
breach021 relation-access "a column grant to an outsider" "GRANT SELECT (id) ON rtest.plain TO rt_outsider" "REVOKE SELECT (id) ON rtest.plain FROM rt_outsider"
breach021 relation-access "a grant on one chunk" "GRANT SELECT ON $chunk TO rt_outsider" "REVOKE SELECT ON $chunk FROM rt_outsider"
breach021 relation-public "a grant to PUBLIC" "GRANT SELECT ON rtest.ledger TO PUBLIC" "REVOKE SELECT ON rtest.ledger FROM PUBLIC"
breach021 relation-reader-writes "a write grant to a reader" "GRANT INSERT ON rtest.plain TO rt_reader" "REVOKE INSERT ON rtest.plain FROM rt_reader"
breach021 relation-grant-option "a reader that may grant" "GRANT SELECT ON rtest.plain TO rt_reader WITH GRANT OPTION" "REVOKE GRANT OPTION FOR SELECT ON rtest.plain FROM rt_reader"
breach021 relation-owner "a relation another role owns" "ALTER TABLE rtest.plain OWNER TO rt_writer" "ALTER TABLE rtest.plain OWNER TO rtest_owner"
breach021 privileged-role "a login that reads everything" "GRANT pg_read_all_data TO rt_outsider" "REVOKE pg_read_all_data FROM rt_outsider"
breach021 privileged-role "a role that bypasses row security" "ALTER ROLE rt_outsider BYPASSRLS" "ALTER ROLE rt_outsider NOBYPASSRLS"
breach021 can-become "an outsider who is a member of a reader" "GRANT rt_reader TO rt_outsider" "REVOKE rt_reader FROM rt_outsider"
breach021 owner-member "an outsider who can act as the owner" "GRANT rtest_owner TO rt_outsider" "REVOKE rtest_owner FROM rt_outsider"
breach021 schema-usage "schema usage for an outsider" "GRANT USAGE ON SCHEMA rtest TO rt_outsider" "REVOKE USAGE ON SCHEMA rtest FROM rt_outsider"
breach021 schema-public "schema usage for PUBLIC" "GRANT USAGE ON SCHEMA rtest TO PUBLIC" "REVOKE USAGE ON SCHEMA rtest FROM PUBLIC"
breach021 unreleased-view "a view outside the set" "CREATE VIEW public.rt_leak AS SELECT * FROM rtest.ledger" "DROP VIEW public.rt_leak"
breach021 unreleased-function "a SECURITY DEFINER function anyone can run" \
  "CREATE FUNCTION public.rt_leak() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'" "DROP FUNCTION public.rt_leak()"
breach021 release-path "a reader that can write outside" "GRANT INSERT ON public.quotes TO rt_reader" "REVOKE INSERT ON public.quotes FROM rt_reader"
breach021 release-path "a writer that can create outside" "GRANT CREATE ON SCHEMA public TO rt_writer" "REVOKE CREATE ON SCHEMA public FROM rt_writer"
breach021 release-path "a writer that can create schemas" "GRANT CREATE ON DATABASE $db TO rt_writer" "REVOKE CREATE ON DATABASE $db FROM rt_writer"
breach021 release-path "a reader that owns a large object" "SELECT lo_create(424242); ALTER LARGE OBJECT 424242 OWNER TO rt_reader" "SELECT lo_unlink(424242)"
breach021 release-path "a reader that can SET ROLE to an outside writer" \
  "CREATE ROLE rt_outw NOLOGIN; CREATE TABLE public.rt_out2 (x int); GRANT INSERT ON public.rt_out2 TO rt_outw; GRANT rt_outw TO rt_reader WITH INHERIT FALSE" \
  "DROP TABLE public.rt_out2; DROP ROLE rt_outw"
breach021 release-path "a reader that can update another role's large object" \
  "SELECT lo_create(424243); ALTER LARGE OBJECT 424243 OWNER TO rt_outsider; GRANT UPDATE ON LARGE OBJECT 424243 TO rt_reader" "SELECT lo_unlink(424243)"
breach021 unreleased-function "a SECURITY DEFINER function a view calls" \
  "CREATE FUNCTION public.rt_vf() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'; REVOKE ALL ON FUNCTION public.rt_vf() FROM PUBLIC; CREATE VIEW public.rt_fv AS SELECT public.rt_vf() AS n" \
  "DROP VIEW public.rt_fv; DROP FUNCTION public.rt_vf()"
breach021 relation-access "sequence USAGE for an outsider" \
  "CREATE SEQUENCE rtest.rt_seq; ALTER SEQUENCE rtest.rt_seq OWNER TO rtest_owner; GRANT USAGE ON SEQUENCE rtest.rt_seq TO rt_outsider" "DROP SEQUENCE rtest.rt_seq"
breach021 unreleased-function "a SECURITY DEFINER function in a schema the outsider cannot use" \
  "CREATE FUNCTION rtest.rt_hidden() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'; ALTER FUNCTION rtest.rt_hidden() OWNER TO rtest_owner; GRANT EXECUTE ON FUNCTION rtest.rt_hidden() TO rt_outsider" \
  "DROP FUNCTION rtest.rt_hidden()"
breach021 unreleased-function "a SECURITY DEFINER aggregate component" \
  "CREATE FUNCTION public.rt_sfn(bigint, int) RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'; REVOKE ALL ON FUNCTION public.rt_sfn(bigint, int) FROM PUBLIC; CREATE AGGREGATE public.rt_agg(int) (SFUNC = public.rt_sfn, STYPE = bigint, INITCOND = '0')" \
  "DROP AGGREGATE public.rt_agg(int); DROP FUNCTION public.rt_sfn(bigint, int)"
breach021 relation-reader-writes "sequence USAGE for a reader" \
  "CREATE SEQUENCE rtest.rt_seq2; ALTER SEQUENCE rtest.rt_seq2 OWNER TO rtest_owner; GRANT SELECT, USAGE ON SEQUENCE rtest.rt_seq2 TO rt_reader" "DROP SEQUENCE rtest.rt_seq2"
breach021 release-path "a reader that can delete outside" \
  "CREATE TABLE public.rt_out3 (x int); GRANT DELETE ON public.rt_out3 TO rt_reader" "DROP TABLE public.rt_out3"
breach021 foreign-server "a foreign server" "CREATE FOREIGN DATA WRAPPER rt_fdw; CREATE SERVER rt_srv FOREIGN DATA WRAPPER rt_fdw" "DROP SERVER rt_srv; DROP FOREIGN DATA WRAPPER rt_fdw"
breach021 can-become "a reader that can SET ROLE to the writer" "GRANT rt_writer TO rt_reader WITH INHERIT FALSE" "REVOKE rt_writer FROM rt_reader"
breach021 default-privilege "a default privilege for an outsider" \
  "ALTER DEFAULT PRIVILEGES FOR ROLE rtest_owner IN SCHEMA rtest GRANT SELECT ON TABLES TO rt_outsider" \
  "ALTER DEFAULT PRIVILEGES FOR ROLE rtest_owner IN SCHEMA rtest REVOKE SELECT ON TABLES FROM rt_outsider"
breach021 relation-reader-writes "a reader that may add triggers" "GRANT TRIGGER ON rtest.plain TO rt_reader" "REVOKE TRIGGER ON rtest.plain FROM rt_reader"
breach021 privileged-role "a login that sees other sessions' queries" "GRANT pg_monitor TO rt_outsider" "REVOKE pg_monitor FROM rt_outsider"
printf 'restricted_sets:\n  - {schema: rtest, owner: rtest_owner, readers: [rt_reader, rt_ghost], writers: [rt_writer], why: x}\n' >"$work/ghost021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/ghost021.yaml" 2>&1)"; then fail "the grants check missed a declared role that does not exist"; else rc=$?; fi
[ "$rc" = 1 ] && grep -q "^role-missing | rtest | rt_ghost" <<<"$out" || fail "a declared role that does not exist: exit $rc, $out"
breach021 publication "a publication of the set" "CREATE PUBLICATION rt_pub FOR TABLE rtest.plain" "DROP PUBLICATION rt_pub"
breach021 publication "a publication of the schema" "CREATE PUBLICATION rt_pub FOR TABLES IN SCHEMA rtest" "DROP PUBLICATION rt_pub"
breach021 publication "a publication of the chunks' schema" "CREATE PUBLICATION rt_pub FOR TABLES IN SCHEMA _timescaledb_internal" "DROP PUBLICATION rt_pub"
breach021 relation-parent "a parent outside the set" \
  "CREATE TABLE public.rt_parent (id int); ALTER TABLE rtest.plain INHERIT public.rt_parent" \
  "ALTER TABLE rtest.plain NO INHERIT public.rt_parent; DROP TABLE public.rt_parent"
breach021 relation-grant-option "a column grant a reader may pass on" "GRANT SELECT (id) ON rtest.plain TO rt_reader WITH GRANT OPTION" "REVOKE SELECT (id) ON rtest.plain FROM rt_reader; GRANT SELECT ON rtest.plain TO rt_reader"
breach021 release-path "a reader that can write one column outside" \
  "CREATE TABLE public.rt_out (x int); GRANT UPDATE (x) ON public.rt_out TO rt_reader" "DROP TABLE public.rt_out"
breach021 unreleased-function "a SECURITY DEFINER trigger nobody may execute" \
  "CREATE TABLE public.rt_trg_t (n bigint); CREATE FUNCTION public.rt_trg() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS 'BEGIN NEW.n := (SELECT count(*) FROM rtest.ledger); RETURN NEW; END'; REVOKE ALL ON FUNCTION public.rt_trg() FROM PUBLIC; CREATE TRIGGER rt_trg BEFORE INSERT ON public.rt_trg_t FOR EACH ROW EXECUTE FUNCTION public.rt_trg()" \
  "DROP TABLE public.rt_trg_t; DROP FUNCTION public.rt_trg()"
# A view in another restricted set is not a way out either.
sql "SELECT migrations.create_restricted_schema('rtest3', 'rtest3_owner', ARRAY['rt_outsider']::name[]); CREATE VIEW rtest3.leak AS SELECT * FROM rtest.ledger" >/dev/null
decl021
echo "  - {schema: rtest3, owner: rtest3_owner, readers: [rt_outsider], why: CI fixture}" >>"$work/decl021.yaml"
if out="$(check021)"; then fail "the grants check missed a view in another set: $out"; fi
grep -q "^unreleased-view | rtest3.leak" <<<"$out" || fail "the grants check reported a view in another set as something else: $out"
sql "DROP SCHEMA rtest3 CASCADE" >/dev/null
decl021
out="$(check021)" || fail "after dropping rtest3 the check still fails: $out"
# A check that cannot run, or stops early, is never a pass.
if out="$(PSQL=false "$chart/checks/restricted-grants.sh" "$work/decl021.yaml" 2>&1)"; then fail "the grants check passed without a database"; else rc=$?; fi
[ "$rc" = 2 ] || fail "the grants check without a database exited $rc, not 2: $out"
# A clean result from a database other than the one declared is not a pass.
if out="$(EXPECT_DB=market_elsewhere "$chart/checks/restricted-grants.sh" "$work/decl021.yaml" 2>&1)"; then fail "the grants check passed in the wrong database"; else rc=$?; fi
[ "$rc" = 2 ] || fail "the grants check in the wrong database exited $rc, not 2: $out"
breach021 undeclared-set "a set created and not declared" \
  "SELECT migrations.create_restricted_schema('rtest2', 'rtest2_owner', ARRAY['rt_reader']::name[])" \
  "DROP SCHEMA rtest2"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" \
  -c "CREATE MATERIALIZED VIEW public.rt_leak_daily WITH (timescaledb.continuous) AS SELECT time_bucket('1 day', time) AS day, count(*) AS n FROM rtest.ledger GROUP BY 1 WITH NO DATA" >/dev/null
decl021
if out="$(check021)"; then fail "the grants check missed an aggregate outside the set: $out"; fi
grep -q "^unreleased-aggregate | public.rt_leak_daily" <<<"$out" || fail "the grants check reported the aggregate as something else: $out"
sql "DROP MATERIALIZED VIEW public.rt_leak_daily" >/dev/null
# A released view is the way out, once declared.
sql "CREATE VIEW public.rt_summary AS SELECT count(*) AS n FROM rtest.ledger" >/dev/null
decl021 "released: [public.rt_summary]"
out="$(check021)" || fail "a declared released view still fails the check: $out"
decl021 "released: [public.rt_missing]"
sql "DROP VIEW public.rt_summary" >/dev/null
if out="$(check021)"; then fail "the grants check accepted a released object that does not exist"; fi
grep -q "^released-missing | " <<<"$out" || fail "a missing released object was reported as something else: $out"
# The declaration file itself is checked before anything connects.
printf 'restricted_sets:\n  - {schema: rtest, owner: rtest_owner, readers: [rt_reader]}\n' >"$work/bad021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/bad021.yaml" 2>&1)"; then fail "a set with no why passed"; fi
printf 'restricted_sets:\n  - {schema: rtest, owner: rtest_owner, readers: [pg_monitor], why: x}\n' >"$work/bad021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/bad021.yaml" 2>&1)"; then fail "a predefined role as a reader passed"; fi
printf 'restricted_sets:\n  - schema: rtest\n    owner: rtest_owner\n    readers: [rt_reader]\n    readers: [rt_reader, rt_outsider]\n    why: x\n' >"$work/bad021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/bad021.yaml" 2>&1)"; then fail "a declaration with a repeated key passed"; fi
grep -q "duplicate key 'readers'" <<<"$out" || fail "a repeated key was refused for another reason: $out"
