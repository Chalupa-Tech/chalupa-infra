# shellcheck shell=bash disable=SC2034,SC2154
# Tests: none
echo "== the data register's catalog queries run on this database, with a planned job on no table and two tables with no chunk"
sql "CREATE PROCEDURE public.register_probe(job_id int, config jsonb) LANGUAGE sql AS 'SELECT 1'"
probe="$(sql "SELECT add_job('public.register_probe', INTERVAL '1 hour', initial_start => now() + INTERVAL '10 years')")"
[[ "$probe" =~ ^[0-9]+$ ]] || fail "add_job gave no job id: $probe"
# Two hypertables with no chunk: one with compression on, one without.
sql "CREATE TABLE public.register_on (at timestamptz NOT NULL); CREATE TABLE public.register_off (at timestamptz NOT NULL)"
sql "SELECT create_hypertable('public.register_on', 'at'), create_hypertable('public.register_off', 'at')" >/dev/null
sql "ALTER TABLE public.register_on SET (timescaledb.compress)"
register="$(cd "$(dirname "$0")/../data-register" && DATA_REGISTER_DB="$db" DATA_REGISTER_PROBE="$probe" go test -count=1 -v -run '^TestCatalogOnARealDatabase$' ./internal/collect 2>&1)" ||
  fail "the register's catalog queries: $register"
# A skipped test passes: only a run that says PASS is one.
grep -q -- '--- PASS: TestCatalogOnARealDatabase' <<<"$register" || fail "the register's catalog test did not run: $register"
