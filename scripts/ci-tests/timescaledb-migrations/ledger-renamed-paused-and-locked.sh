# shellcheck shell=bash disable=SC2034,SC2154
# Tests: none
echo "== renaming an applied migration is refused, not re-run"
cp -R "$chart/migrations" "$work/renamed" && mv "$work/renamed/001_candle_reconciliation_views.sql" "$work/renamed/001_views_renamed.sql"
if out="$(migrate "$work/renamed" 2>&1)"; then fail "a renamed migration was accepted: $out"; fi
grep -q "cannot be renamed" <<<"$out" || fail "wrong failure for rename: $out"

echo "== a job paused with next_start = infinity is not accepted either"
sql "DROP SCHEMA migrations CASCADE"
sql "SELECT alter_job(job_id, next_start => 'infinity') FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles'" >/dev/null
if out="$(migrate 2>&1)"; then fail "a paused job was accepted: $out"; fi
grep -q "not exactly as expected" <<<"$out" || fail "wrong failure for paused job: $out"
sql "SELECT alter_job(job_id, next_start => now()) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles'" >/dev/null
out="$(migrate)" || fail "run after unpausing: $out"

echo "== application roles cannot touch the ledger"
for stmt in "INSERT INTO migrations.schema_migrations (name, checksum) VALUES ('x', 'y')" \
  "UPDATE migrations.schema_migrations SET checksum = 'z'" \
  "DELETE FROM migrations.schema_migrations"; do
  for role in marketstore papertrader; do
    n="$(psql --no-psqlrc -Atq -d "$db" -c "SET ROLE $role" -c "$stmt RETURNING 1" 2>&1 | grep -c '^1$' || true)"
    [ "$n" = 0 ] || fail "$role could run: $stmt"
  done
done
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations")" = "$all" ] || fail "ledger changed"
