# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 038
echo "== the weekly comparison with Sharadar reads what it needs and adds counts, never fewer than ten securities (038)"
reads038="$(sql "SELECT string_agg(n.nspname || '.' || c.relname, ' ' ORDER BY n.nspname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^_?timescaledb'
    AND has_any_column_privilege('sharadar_compare', c.oid, 'SELECT')")"
[ "$reads038" = "public.listing_snapshots_latest public.option_snapshots public.price_daily public.price_fetches public.price_fetches_complete public.security_symbols" ] ||
  fail "038: sharadar_compare reads $reads038"
[ "$(sql "SELECT string_agg(c.oid::regclass::text || ':' || p, ' ') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN (VALUES ('INSERT'), ('UPDATE')) v(p) WHERE c.relkind IN ('r', 'p', 'v', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^_?timescaledb' AND has_any_column_privilege('sharadar_compare', c.oid, p)")" = "derived.sharadar_checks:INSERT" ] || fail "038: sharadar_compare writes elsewhere"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('sharadar_compare', oid, 'CREATE')")" = 0 ] || fail "038: sharadar_compare can create in a schema"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'sharadar_compare'")" = 0 ] || fail "038: sharadar_compare is a member of a role"
[ "$(sql "SELECT count(*) FROM pg_roles WHERE rolname IN ('grafana', 'marketstore', 'papertrader', 'notify') AND has_schema_privilege(rolname, 'derived', 'USAGE')")" = 0 ] || fail "038: another login reaches derived"
row038() { # value population grouping [measure] [code]
  echo "SET ROLE sharadar_compare; INSERT INTO derived.sharadar_checks (run_id, check_name, measure, grouping, value, population, pull, compared_on, code_version)
    VALUES ('00000000-0000-0000-0000-000000000038', 'types', '${4:-pair}', '$3', $1, $2, 3, '2026-12-14', '${5:-unknown}')"
}
bad038() { # what, constraint or message, statement
  if out="$(sql "$3" 2>&1)"; then fail "038: took $1"; fi
  grep -q "$2" <<<"$out" || fail "038: $1 refused for another reason: $out"
}
sql "$(row038 0 10 '{"ours": "common"}')"
[ "$(sql "SELECT value || ' ' || population || ' ' || (recorded_at > now() - INTERVAL '1 minute') FROM derived.sharadar_checks")" = "0 10 true" ] || fail "038: the row as stored"
bad038 "a count over nine securities" "sharadar_checks_population" "$(row038 1 9 '{}')"
bad038 "an id as the population" "sharadar_checks_population" "$(row038 1 199059 '{}')"
bad038 "an id as the pull" "sharadar_checks_pull" "$(row038 1 10 '{}' | sed "s/, 3, '2026-12-14'/, 199059, '2026-12-14'/")"
bad038 "a count below zero" "sharadar_checks_value" "$(row038 -1 10 '{}')"
bad038 "a count above its population" "sharadar_checks_value" "$(row038 11 10 '{}')"
for g in '{"symbol": "AAPL"}' '["AAPL"]' '"AAPL"' '{"ours": "AAPL"}' '{"ours": null}' '{"ours": ["common"]}' '{"category": "AAPL"}' '{"exchange": "AAPL"}' \
  '{"types": "AAPL"}' '{"withheld": "AAPL"}' '{"withheld": null}'; do
  bad038 "the group $g" "sharadar_checks_words" "$(row038 1 10 "$g")"
done
bad038 "a ticker as the measure" "sharadar_checks_words" "$(row038 1 10 '{}' aapl)"
sql "BEGIN; $(row038 1 10 '{"ours": "adr", "types": "live", "category": "ADR Common Stock", "exchange": "NYSE"}'); $(row038 1 10 '{"withheld": true}'); ROLLBACK"
bad038 "another text as the version" "sharadar_checks_version" "$(row038 1 10 '{}' pair AAPL)"
bad038 "one count twice" "sharadar_checks_pkey" "$(row038 5 10 '{"ours": "common"}')"
bad038 "a time of its own" "permission denied" "SET ROLE sharadar_compare; INSERT INTO derived.sharadar_checks (run_id, check_name, measure, grouping, value, population, pull, compared_on, code_version, recorded_at) VALUES (gen_random_uuid(), 'types', 'pair', '{}', 1, 10, 3, '2026-12-14', 'unknown', '2020-01-01')"
bad038 "a read of the counts" "permission denied" "SET ROLE sharadar_compare; SELECT count(*) FROM derived.sharadar_checks"
for f in "lo_creat(-1)" "lo_create(0)" "lo_from_bytea(0, 'x')"; do
  bad038 "a large object by $f" "permission denied" "SET ROLE sharadar_compare; SELECT $f"
done
bad038 "a change" "permission denied" "SET ROLE sharadar_compare; UPDATE derived.sharadar_checks SET value = 1"
bad038 "a deletion" "permission denied" "SET ROLE sharadar_compare; DELETE FROM derived.sharadar_checks"
bad038 "a read of an account table" "permission denied" "SET ROLE sharadar_compare; SELECT count(*) FROM orders"
# As the login itself (SET ROLE takes no role settings): what it had refused reaches the server's log without the row.
sql "ALTER ROLE sharadar_compare LOGIN PASSWORD 'compare-test'"
as038() { PGPASSWORD=compare-test psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -h "${PGHOST:-localhost}" -U sharadar_compare -d "$db" -c "$1"; }
[ "$(as038 "SHOW log_min_messages")" = "panic" ] || fail "038: what sharadar_compare has refused would be logged"
if out="$(as038 "SET log_min_messages = 'warning'" 2>&1)"; then fail "038: sharadar_compare can turn its logging back on"; fi
# The log itself, where the test can read it (CI runs the server in a container named pg): the superuser's refused value is
# there and this login's is not, whether the type or a rule refused it.
if docker inspect pg >/dev/null 2>&1; then
  if sql "SELECT 'MARK038OWNER'::int" >/dev/null 2>&1; then fail "038: a word as a number"; fi
  for s in "SELECT 'MARK038JOB'::int" "$(row038 1 10 '{"ours": "MARK038JOB"}' | sed 's/^SET ROLE sharadar_compare; //')"; do
    if as038 "$s" >/dev/null 2>&1; then fail "038: the login ran $s"; fi
  done
  sleep 1
  log="$(docker logs pg 2>&1)"
  grep -q MARK038OWNER <<<"$log" || fail "038: the server's log does not hold a refused value, so this shows nothing"
  if grep -q MARK038JOB <<<"$log"; then fail "038: a value sharadar_compare had refused is in the server's log"; fi
elif [ -n "${CI:-}" ]; then
  fail "038: no container pg to read the server's log from"
fi
sql "ALTER ROLE sharadar_compare NOLOGIN PASSWORD NULL"
# A lost ledger runs 038 again over its own table and rows; another role's table is refused.
rerun038() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '038'"
  migrate 2>&1
}
out="$(rerun038)" || fail "038 re-run: $out"
[ "$(sql "SELECT count(*) FROM derived.sharadar_checks")" = 1 ] || fail "038 re-run changed the rows"
sql "ALTER TABLE derived.sharadar_checks OWNER TO grafana"
if out="$(rerun038)"; then fail "038 adopted another role's table"; fi
grep -q "belongs to another role" <<<"$out" || fail "038 refused another role's table for another reason: $out"
sql "ALTER TABLE derived.sharadar_checks OWNER TO postgres"
words038="$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'sharadar_checks_words'")"
sql "ALTER TABLE derived.sharadar_checks DROP CONSTRAINT sharadar_checks_words"
if out="$(rerun038)"; then fail "038 took a table without its word list"; fi
grep -q "without the rules" <<<"$out" || fail "038 refused the table without its word list for another reason: $out"
sql "ALTER TABLE derived.sharadar_checks ADD CONSTRAINT sharadar_checks_words $words038"
out="$(rerun038)" || fail "038 after the owner was put back: $out"
sql "DELETE FROM derived.sharadar_checks"
