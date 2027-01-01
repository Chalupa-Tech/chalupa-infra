# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 001 002
echo "== a drifted view is repaired by running the file instead of baselining it; a missing job is added"
sql "DROP SCHEMA migrations CASCADE"
sql "CREATE OR REPLACE VIEW candle_backfill_gaps AS SELECT time, symbol, frequency, close AS quote_close, now() - time AS age FROM candles WHERE false"
sql "SELECT delete_job(job_id) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1d'" >/dev/null
out="$(migrate)" || fail "repair run: $out"
[ "$(grep -c '^applied$' <<<"$out")" -eq "$all" ] || fail "drift should have run every file: $out"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name LIKE 'merge\_quote\_candles%' AND scheduled")" = 3 ] || fail "job not restored"

echo "== a changed job is never altered: the migration fails and leaves it as found"
sql "DROP SCHEMA migrations CASCADE"
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1h'" >/dev/null
if out="$(migrate 2>&1)"; then fail "a disabled job was accepted: $out"; fi
grep -q "not exactly as expected" <<<"$out" || fail "wrong failure: $out"
[ "$(sql "SELECT scheduled FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1h'")" = f ] || fail "job was altered"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations")" = 1 ] || fail "failed 002 must not be recorded (001 may be)"
sql "SELECT alter_job(job_id, scheduled => true) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1h'" >/dev/null
out="$(migrate)" || fail "run after fixing the job: $out"
