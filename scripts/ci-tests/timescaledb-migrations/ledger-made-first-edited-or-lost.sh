# shellcheck shell=bash disable=SC2034,SC2154
# Tests: none
echo "== a table an application role made first is not adopted"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '009'"
sql "DROP TABLE account_snapshots"
sql "SET ROLE papertrader; CREATE TABLE public.account_snapshots (time timestamptz NOT NULL, source text NOT NULL, PRIMARY KEY (source, time))"
if out="$(migrate 2>&1)"; then fail "009 adopted a planted table: $out"; fi
grep -q "is not a table owned by" <<<"$out" || fail "wrong failure for the planted table: $out"
sql "DROP TABLE account_snapshots"
out="$(migrate)" || fail "run after dropping the planted table: $out"

echo "== an edited applied file fails the run"
cp -R "$chart/migrations" "$work/edited"
echo "-- edited" >>"$work/edited/001_candle_reconciliation_views.sql"
if out="$(migrate "$work/edited" 2>&1)"; then fail "edited migration was accepted"; fi
grep -q "edited after it was applied" <<<"$out" || fail "wrong failure: $out"

echo "== a ledger lost with the objects still live is baselined, not re-run"
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "baseline run: $out"
# 001 is baselined. 002's fingerprint no longer matches (006 replaced its functions), so 002 runs and 006 runs after it.
[ "$(grep -c 'baselined, not run' <<<"$out")" -eq 1 ] || fail "expected one baseline: $out"
[ "$(sql "SELECT string_agg(name, ',') FROM migrations.schema_migrations WHERE baseline")" = 001_candle_reconciliation_views.sql ] || fail "baseline rows"
[ "$(sql "SELECT count(*) FROM pg_proc WHERE proname LIKE 'merge\_quote\_candles%' AND prosrc LIKE '%NOT EXISTS%'")" = 3 ] || fail "functions not back at their latest definitions"
