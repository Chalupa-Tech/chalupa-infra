# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 019
echo "== early-close stamps (019): only full-fetch rows on early closes still at 16:00 move, to the close, compressed chunks too"
# Fixture rows written past the guards (replica), as the store wrote them before phase 37.
G=00000000-0000-0000-0000-000000000019 H=00000000-0000-0000-0000-00000000001a R=00000000-0000-0000-0000-00000000001b
ny() { echo "(DATE '$1' + TIME '$2') AT TIME ZONE 'America/New_York'"; }
ecl() { # fetch_id date assumed_known_at
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('schwab', 'ECL', DATE '$2', 1, 2, 3, 4, 5, 'split', '$1', TIMESTAMPTZ '2026-12-01 00:00:00.123456+00', $3, decode(repeat('ab', 32), 'hex'));"
}
done_at="TIMESTAMPTZ '2026-12-02 00:00:00+00'"
sql "SET session_replication_role = replica;
     INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at, completed_at)
       VALUES ('$G', 'schwab', 'ECL', 'full', NULL, DATE '1990-12-24', DATE '2024-07-03', 7, 'complete', $started, $done_at),
              ('$H', 'schwab', 'ECL', 'append', '$G', DATE '2024-11-29', DATE '2024-11-29', 1, 'complete', $started, $done_at),
              ('$R', 'schwab', NULL, 'raw_daily', NULL, DATE '2019-11-29', DATE '2019-11-29', 1, 'complete', $started, $done_at);
     $(ecl "$G" 1990-12-24 "$(ny 1990-12-24 16:00)") $(ecl "$G" 2002-07-03 "$(ny 2002-07-03 16:00)")
     $(ecl "$G" 2019-11-27 "$(ny 2019-11-27 16:00)") $(ecl "$G" 2019-11-29 "$(ny 2019-11-29 16:00)")
     $(ecl "$G" 2013-11-29 "$(ny 2013-11-29 15:00)")
     $(ecl "$G" 1992-11-27 "$(ny 1992-11-27 16:00)") $(ecl "$G" 2024-07-03 "$(ny 2024-07-03 16:00)")
     $(ecl "$H" 2024-11-29 "$(ny 2024-11-29 16:00)")
     $(ecl "$R" 2019-11-29 "$(ny 2019-11-29 16:00)")" >/dev/null
# Compress exactly the chunks that hold the early-close fixture rows, and check they are.
for d in 1990-12-24 1992-11-27 2013-11-29 2019-11-29 2024-07-03 2024-11-29; do
  sql "SELECT compress_chunk(c.chunk, if_not_compressed => true) FROM (SELECT format('%I.%I', chunk_schema, chunk_name)::regclass AS chunk
         FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND DATE '$d' >= range_start AND DATE '$d' < range_end) c" >/dev/null
  [ "$(sql "SELECT bool_and(is_compressed) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND DATE '$d' >= range_start AND DATE '$d' < range_end")" = t ] ||
    fail "019 fixture: the chunk holding $d is not compressed"
done
# Every column of every ECL row, timestamps to the microsecond.
rows019() { sql "SELECT string_agg(concat_ws('|', source, fetch_id, trade_date, open, high, low, close, volume, adjustment, received_at AT TIME ZONE 'UTC',
                   assumed_known_at AT TIME ZONE 'UTC', encode(row_hash, 'hex'), vendor, quote_nullable(subscription_id)), E'\n' ORDER BY trade_date, fetch_id) FROM price_daily WHERE symbol = 'ECL'"; }
want019() { # "fetch date stamp" per row, in rows019's order
  local out="" f d t
  while read -r f d t; do
    [ -n "$out" ] && out+=$'\n'
    out+="schwab|$f|$d|1|2|3|4|5|split|2026-12-01 00:00:00.123456|$d $t|$(printf 'ab%.0s' $(seq 32))|free|NULL"
  done
  printf '%s' "$out"
}
# The stamps as UTC: 16:00 New York is 21:00 in winter and 20:00 in summer.
before019="$G 1990-12-24 21:00:00
$G 1992-11-27 21:00:00
$G 2002-07-03 20:00:00
$G 2013-11-29 20:00:00
$G 2019-11-27 21:00:00
$G 2019-11-29 21:00:00
$R 2019-11-29 21:00:00
$G 2024-07-03 20:00:00
$H 2024-11-29 21:00:00"
# 1990-12-24 and 1992-11-27 closed at 14:00 EST, 2019-11-29 at 13:00 EST, 2024-07-03 at 13:00 EDT.
# 2002-07-03 had no early close, 2019-11-27 is ordinary, the 2013 row's stamp was not 16:00, and the
# append and raw_daily rows keep theirs.
after019="$G 1990-12-24 19:00:00
$G 1992-11-27 19:00:00
$G 2002-07-03 20:00:00
$G 2013-11-29 20:00:00
$G 2019-11-27 21:00:00
$G 2019-11-29 18:00:00
$R 2019-11-29 21:00:00
$G 2024-07-03 17:00:00
$H 2024-11-29 21:00:00"
[ "$(rows019)" = "$(want019 <<<"$before019")" ] || fail "019 fixture: $(rows019)"
# Rows elsewhere in the database (015's fixture is dated from today) can fall on an early close too: the
# file's own count must equal the full-fetch rows on its dates still at 16:00, ECL's four among them.
closes019="$(grep -o "(DATE '[0-9-]*', [0-9]*)" "$chart/migrations/019_price_early_close_stamps.sql" | paste -sd, -)"
[ "$(grep -o "DATE '" <<<"$closes019" | wc -l | tr -d ' ')" = 88 ] || fail "019 fixture: did not read 88 early closes from the file"
due019() { sql "WITH e(d, h) AS (VALUES $closes019) SELECT count(*) FROM price_daily p JOIN e ON e.d = p.trade_date
                WHERE p.assumed_known_at = (e.d + TIME '16:00') AT TIME ZONE 'America/New_York'
                  AND p.fetch_id IN (SELECT fetch_id FROM price_fetches WHERE kind = 'full')${1:-}"; }
[ "$(due019 " AND p.symbol = 'ECL'")" = 4 ] || fail "019 fixture: ECL rows due: $(due019 " AND p.symbol = 'ECL'")"
due="$(due019)"
# The role is only ever set LOCAL, so it cannot outlive the file's transaction.
if grep -Eiq "SET[[:space:]]+(SESSION[[:space:]]+)?session_replication_role" "$chart/migrations/019_price_early_close_stamps.sql"; then
  fail "019 sets session_replication_role without LOCAL"
fi
# In the file's own transaction, after it: the triggers are on again (rolled back, so nothing is applied yet).
role="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "BEGIN" -f "$chart/migrations/019_price_early_close_stamps.sql" \
  -c "SHOW session_replication_role" -c "ROLLBACK" 2>/dev/null | tail -1)"
[ "$role" = origin ] || fail "019 leaves session_replication_role at '$role' in its transaction"
[ "$(rows019)" = "$(want019 <<<"$before019")" ] || fail "019 fixture changed by the rolled-back run: $(rows019)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '019'"
# Under a decompression limit of one tuple: 019 must lift TimescaleDB's limit for itself to update compressed rows.
# (migrate.sh sets PGOPTIONS itself, so the limit is the scratch database's default for new sessions.)
sql "ALTER DATABASE \"$db\" SET timescaledb.max_tuples_decompressed_per_dml_transaction = 1"
out="$(migrate 2>&1)" || fail "019 run: $out"
sql "ALTER DATABASE \"$db\" RESET timescaledb.max_tuples_decompressed_per_dml_transaction"
[ "$(rows019)" = "$(want019 <<<"$after019")" ] || fail "019 rows: $(rows019)"
grep -q "re-stamped $due full-fetch rows" <<<"$out" || fail "019 did not report the $due rows due: $out"
[ "$(due019)" = 0 ] || fail "019 left $(due019) rows at 16:00"
# The triggers are on again after the file: an update is still refused.
if out="$(sql "UPDATE price_daily SET volume = 2 WHERE symbol = 'ECL'" 2>&1)"; then fail "an update was accepted after 019"; fi
grep -q "append-only" <<<"$out" || fail "019: wrong failure for an update: $out"
# A re-run updates nothing.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '019'"
out="$(migrate 2>&1)" || fail "019 re-run: $out"
grep -q "re-stamped 0 full-fetch rows" <<<"$out" || fail "019 re-run changed rows: $out"
[ "$(rows019)" = "$(want019 <<<"$after019")" ] || fail "019 re-run rows: $(rows019)"
