# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 042
echo "== go-market-store's login reads which migrations have run, and nothing else in that schema; no other login does (042)"
all042="$(sql "SELECT string_agg(name, ',' ORDER BY name COLLATE \"C\") FROM migrations.schema_migrations")"
# As the PreSync Job of k8s/apps/schwab/go-market-store asks.
[ "$(sql "SET ROLE marketstore; SELECT name FROM migrations.schema_migrations" | LC_ALL=C sort | paste -sd , -)" = "$all042" ] ||
  fail "042: marketstore does not see every applied migration"
for stmt in "SELECT checksum FROM migrations.schema_migrations" "SELECT applied_at FROM migrations.schema_migrations" \
  "SELECT * FROM migrations.schema_migrations" \
  "INSERT INTO migrations.schema_migrations (name, checksum) VALUES ('999_x.sql', 'y')" \
  "UPDATE migrations.schema_migrations SET name = name" "DELETE FROM migrations.schema_migrations" \
  "TRUNCATE migrations.schema_migrations" "CREATE TABLE migrations.x (i int)"; do
  if out="$(sql "SET ROLE marketstore; $stmt" 2>&1)"; then fail "042: marketstore could run: $stmt"; fi
  grep -q 'permission denied' <<<"$out" || fail "042: marketstore was refused '$stmt' for another reason: $out"
done
[ "$(sql "SELECT has_function_privilege('marketstore', 'migrations.create_restricted_schema(name, name, name[], name[])', 'EXECUTE')")" = f ] ||
  fail "042: marketstore may create a restricted schema"
# Every other login the Cluster manages (here they are made NOLOGIN, so the chart is asked).
others042="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
c = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "Cluster"][0]
print(*sorted(r["name"] for r in c["spec"]["managed"]["roles"] if r.get("login") and r["name"] != "marketstore"))')"
[ "$(wc -w <<<"$others042" | tr -d ' ')" -ge 9 ] || fail "042: only these other logins were found: $others042"
for role in $others042; do
  if out="$(sql "SET ROLE $role; SELECT name FROM migrations.schema_migrations" 2>&1)"; then fail "042: $role can read the ledger"; fi
  grep -q 'permission denied' <<<"$out" || fail "042: $role was refused for another reason: $out"
done
# The only thing in the schema that is not the superuser's alone is that one column.
[ "$(sql "SELECT coalesce(string_agg(DISTINCT c.relname || coalesce('.' || a.attname, ''), ','), '') FROM pg_class c
          LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attacl IS NOT NULL
          WHERE c.relnamespace = 'migrations'::regnamespace AND (a.attname IS NOT NULL
            OR EXISTS (SELECT FROM aclexplode(c.relacl) x WHERE x.grantee <> c.relowner))")" = schema_migrations.name ] ||
  fail "042: something else in schema migrations is granted"
echo "== 042 can run again, and the Job still records a migration"
sql "DELETE FROM migrations.schema_migrations WHERE name = '042_read_applied_migrations.sql'"
if [ "$(sql "SET ROLE marketstore; SELECT count(*) FROM migrations.schema_migrations WHERE name = '042_read_applied_migrations.sql'")" != 0 ]; then
  fail "042: marketstore sees a migration that is not recorded"
fi
out="$(migrate 2>&1)" || fail "042 did not apply again: $out"
[ "$(sql "SET ROLE marketstore; SELECT count(*) FROM migrations.schema_migrations")" = "$all" ] || fail "042: marketstore does not see it after the second run"
