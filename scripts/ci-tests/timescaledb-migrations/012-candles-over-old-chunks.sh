# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 004 005 007 008 012
echo "== candles, once chunks older than 30 days are compressed: the feed's upsert, the merge jobs and a re-run still succeed"
# Two bars 400 and 800 days back: a fresh cluster's chunks are a year long, so each sits in its own chunk that ended more than 30 days ago.
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES
       (date_trunc('minute', now() - INTERVAL '400 days'), 'TZ', '5m', 1, 2, 0.5, 1.5, 10, 't'),
       (date_trunc('day', now() - INTERVAL '800 days'), 'TZ', '1d', 1, 2, 0.5, 1.5, 10, 't')"
sql "SELECT compress_chunk(c) FROM show_chunks('candles', older_than => INTERVAL '30 days') c" >/dev/null
[ "$(sql "SELECT count(*) FROM timescaledb_information.chunks WHERE hypertable_name = 'candles' AND is_compressed")" -ge 2 ] || fail "no compressed candles chunks"
upsert="INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source)
        SELECT time, symbol, frequency, open, high, low, close, volume + 5, source FROM candles WHERE symbol = 'TZ'
        ON CONFLICT (time, symbol, frequency, source) DO UPDATE SET open = EXCLUDED.open, high = EXCLUDED.high,
          low = EXCLUDED.low, close = EXCLUDED.close, volume = EXCLUDED.volume
        WHERE (candles.open, candles.high, candles.low, candles.close, candles.volume)
          IS DISTINCT FROM (EXCLUDED.open, EXCLUDED.high, EXCLUDED.low, EXCLUDED.close, EXCLUDED.volume)"
sql "SET ROLE marketstore; $upsert"
[ "$(sql "SELECT string_agg(volume::text, ',' ORDER BY frequency) FROM candles WHERE symbol = 'TZ'")" = "15,15" ] || fail "a changed candle was not written into a compressed chunk"
[ "$(sql "SELECT count(*) FROM candles WHERE symbol = 'TZ'")" = 2 ] || fail "a duplicate candle in a compressed chunk"
merge
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "re-run over compressed candles: $out"
[ "$(policy candles)" = "30 days" ] || fail "candles policy after re-run: $(policy candles)"

echo "== a function an application role puts in the way of add_compression_policy is never run"
# An exact match for the call, so it beats the extension's "any" argument whenever public is searched.
sql "SET ROLE papertrader; CREATE FUNCTION public.add_compression_policy(regclass, interval, if_not_exists boolean) RETURNS integer LANGUAGE plpgsql AS \$f\$ BEGIN RAISE EXCEPTION 'the planted function ran as %', current_user; END \$f\$"
# 012 alone first, so its own guard is what stops: 007 would otherwise fail before the runner reaches it.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '012'"
if out="$(migrate 2>&1)"; then fail "012 accepted a planted add_compression_policy: $out"; fi
grep -q "did not resolve to the timescaledb function" <<<"$out" || fail "012: wrong failure for the planted function: $out"
if grep -q "the planted function ran" <<<"$out"; then fail "012: the planted function ran: $out"; fi
# The wrappers are temporary; migration 021's create_restricted_schema is the one function kept there.
[ "$(sql "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'migrations' AND p.proname <> 'create_restricted_schema'")" = 0 ] || fail "012: a wrapper was left behind"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '012'")" = 0 ] || fail "012 was recorded after failing"
# Only the files that guard the call are made pending: 004 and 005 are applied files without it.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('007', '008')"
if out="$(migrate 2>&1)"; then fail "007 accepted a planted add_compression_policy: $out"; fi
grep -q "did not resolve to the timescaledb function" <<<"$out" || fail "wrong failure for the planted function: $out"
if grep -q "the planted function ran" <<<"$out"; then fail "the planted function ran: $out"; fi
[ "$(sql "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'migrations' AND p.proname <> 'create_restricted_schema'")" = 0 ] || fail "a wrapper was left behind"
sql "DROP FUNCTION public.add_compression_policy(regclass, interval, boolean)"
out="$(migrate)" || fail "run after dropping the overload: $out"

echo "== a compression policy on candles with other arguments is not accepted as done"
sql "SELECT remove_compression_policy('candles')" >/dev/null
sql "SELECT add_compression_policy('candles', INTERVAL '3 days')" >/dev/null
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '012'"
if out="$(migrate 2>&1)"; then fail "012 accepted a 3-day candles policy: $out"; fi
grep -q "exactly one compression policy, at 30 days" <<<"$out" || fail "wrong failure for a conflicting policy: $out"
[ "$(policy candles)" = "3 days" ] || fail "012 changed the conflicting policy: $(policy candles)"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '012'")" = 0 ] || fail "012 was recorded after failing"
# A paused 30-day policy is not accepted either: add_compression_policy leaves it paused.
sql "SELECT remove_compression_policy('candles'); SELECT add_compression_policy('candles', INTERVAL '30 days')" >/dev/null
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' AND hypertable_name = 'candles'" >/dev/null
if out="$(migrate 2>&1)"; then fail "012 accepted a paused candles policy: $out"; fi
grep -q "exactly one compression policy, at 30 days and scheduled" <<<"$out" || fail "wrong failure for a paused policy: $out"
sql "SELECT alter_job(job_id, scheduled => true) FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' AND hypertable_name = 'candles'" >/dev/null
# The same 30 days written by another IntervalStyle (stored as P30D) is accepted.
sql "SELECT remove_compression_policy('candles'); SET intervalstyle = 'iso_8601'; SELECT add_compression_policy('candles', INTERVAL '30 days')" >/dev/null
[ "$(policy candles)" = "P30D" ] || fail "fixture: candles policy is $(policy candles)"
out="$(migrate)" || fail "012 rejected a 30-day policy stored as P30D: $out"
sql "SELECT remove_compression_policy('candles'); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '012'" >/dev/null
out="$(migrate)" || fail "run after removing the conflicting policy: $out"
[ "$(policy candles)" = "30 days" ] || fail "candles policy after the fix: $(policy candles)"
