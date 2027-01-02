# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 043
# Rights: marketstore loses UPDATE,DELETE on instrument_snapshots
echo "== a day's Schwab fundamentals: the store adds rows and changes none, the feed reads them (043)"
inst043() { sql "SET ROLE ${1}; $2"; }
row043="INSERT INTO public.instrument_snapshots (source, symbol, snapshot_date, observed_at, received_at, market_cap, raw)"
inst043 marketstore "$row043 VALUES ('t', 'BRK.B', '2026-12-22', now(), now(), 1.5e12, '{\"a\": 1}')" >/dev/null || fail "043: the store cannot add a row"
inst043 marketstore "$row043 VALUES ('t', 'BRK.B', '2026-12-22', now(), now(), 2, '{}') ON CONFLICT (source, symbol, snapshot_date) DO NOTHING" >/dev/null ||
  fail "043: a repeat is an error"
for write in "UPDATE public.instrument_snapshots SET market_cap = 0" "DELETE FROM public.instrument_snapshots" "TRUNCATE public.instrument_snapshots"; do
  if out="$(inst043 marketstore "$write" 2>&1)"; then fail "043: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "043: $write failed for another reason: $out"
done
[ "$(sql "SET ROLE pricereader; SELECT symbol || ' ' || market_cap FROM public.instrument_snapshots WHERE snapshot_date = '2026-12-22' AND source = 't'")" = "BRK.B 1500000000000" ] ||
  fail "043: the feed's login does not read the first row of the day"
[ "$(sql "SELECT has_table_privilege('pricereader', 'instrument_snapshots', 'INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "043: pricereader can write"
[ -z "$(sql "SELECT attname FROM pg_attribute WHERE attrelid = 'public.instrument_snapshots'::regclass AND attnum > 0 AND NOT attisdropped
             AND col_description(attrelid, attnum) IS NULL")" ] || fail "043: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '043_instrument_snapshots.sql'"
out="$(migrate 2>&1)" || fail "043 re-run: $out"
[ "$(sql "SELECT count(*) FROM public.instrument_snapshots")" = 1 ] || fail "043 re-run changed the rows"
echo "== 043 refuses a table an application role made"
sql "DROP TABLE public.instrument_snapshots"
sql "SET ROLE papertrader; CREATE TABLE public.instrument_snapshots (symbol text)"
sql "DELETE FROM migrations.schema_migrations WHERE name = '043_instrument_snapshots.sql'"
if out="$(migrate 2>&1)"; then fail "043 adopted papertrader's table: $out"; fi
grep -q 'refusing to adopt relations' <<<"$out" || fail "043 failed for another reason: $out"
sql "DROP TABLE public.instrument_snapshots"
echo "== 043 refuses a table without the key the store's insert names"
sql "CREATE TABLE public.instrument_snapshots (source text, symbol text, snapshot_date date, PRIMARY KEY (symbol, source, snapshot_date))"
if out="$(migrate 2>&1)"; then fail "043 took a table with another key: $out"; fi
grep -q 'without the primary key' <<<"$out" || fail "043 failed for another reason: $out"
sql "DROP TABLE public.instrument_snapshots"
out="$(migrate 2>&1)" || fail "043 did not apply again: $out"
