# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 078
# Rights: marketstore loses UPDATE,DELETE on price_gaps
# Rights: marketstore loses INSERT,UPDATE,DELETE on price_gaps_open price_gaps_told price_series_stopped
echo "== the symbols a price load did not get: added and never changed, open until prices come or the stock leaves the lists, told twice (078)"
# gap078 RUN SYMBOL MISSED-AGO [SOURCE] [STORED-AGO]
gap078() { echo "INSERT INTO price_gaps (run_id, source, symbol, outcome, last_date, recorded_at, stored_at) VALUES ('00000000-0000-0000-0000-0000000780$1', '${4:-schwab}', '$2', 'no_history', NULL, now() - INTERVAL '$3', now() - INTERVAL '${5:-$3}')"; }
sql "SET ROLE marketstore; SET ROLE price_writer; $(gap078 01 KEPT '1 hour')" >/dev/null || fail "078: the store cannot add a gap as price_writer"
for change in "UPDATE price_gaps SET outcome = 'x'" "DELETE FROM price_gaps"; do
  if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "078: the store's own login ran $change"; fi
  grep -q 'permission denied for' <<<"$out" || fail "078: $change was refused for another reason: $out"
done
for change in "UPDATE price_gaps SET outcome = 'x'" "DELETE FROM price_gaps"; do
  if out="$(sql "SET ROLE price_writer; $change" 2>&1)"; then fail "078: price_writer ran $change"; fi
  if out="$(sql "$change" 2>&1)"; then fail "078: the owner ran $change"; fi
  grep -q -e 'append-only' -e 'are not deleted' <<<"$out" || fail "078: the owner's $change was refused for another reason: $out"
done
for bad in "'', 'S', 'x'" "'schwab', '', 'x'" "'schwab', 'S', ''"; do
  if out="$(sql "INSERT INTO price_gaps (run_id, source, symbol, outcome, recorded_at) VALUES (gen_random_uuid(), $bad, now())" 2>&1)"; then fail "078: took a gap of $bad"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "078: a gap of $bad failed for another reason: $out"
done
# Asked of the catalog: a view with a WITH refuses a write before its rights are looked at.
[ "$(sql "SELECT bool_or(has_table_privilege('marketstore', v, 'INSERT, UPDATE, DELETE')) FROM unnest(ARRAY['price_gaps_open', 'price_gaps_told', 'price_series_stopped']) v")" = f ] || fail "078: the store may write a view"
[ "$(sql "SELECT has_table_privilege('pricereader', 'price_gaps', 'SELECT') AND NOT has_table_privilege('pricereader', 'price_gaps', 'INSERT, UPDATE, DELETE')")" = t ] || fail "078: pricereader's rights"
sql "SET price.allow_delete = on; DELETE FROM price_gaps" >/dev/null
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid = 'public.price_gaps'::regclass AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] ||
  fail "078: a column has no comment"
# What a reader sees of a list and fetches made here, rolled back. replica: the rows need none of the guards' loading first.
# fetch078 SYMBOL KIND STATUS ROWS COMPLETED-AGO LAST-DATE [SOURCE]
fetch078() { echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at, completed_at)
  VALUES (gen_random_uuid(), '${7:-schwab}', '$1', '$2', CASE '$2' WHEN 'append' THEN gen_random_uuid() END, $6, $6, $4, '$3', now() - INTERVAL '$5', CASE '$3' WHEN 'complete' THEN now() - INTERVAL '$5' END)"; }
list078() { # day, source, class, etf, symbols
  echo "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, security_class, is_etf, is_test_issue, raw, received_at)
    SELECT '00000000-0000-0000-0000-00000078000$1', DATE '2100-01-0$1', '$2', s, '$3', $4, false, '{}', now() FROM unnest(string_to_array('$5', ' ')) s"
}
done078() { echo "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at) VALUES ('00000000-0000-0000-0000-00000078000$1', '2100-01-0$1', '{}', 'complete', now())"; }
see078() { # rows, query, role
  sql "BEGIN; SET LOCAL session_replication_role = replica; DELETE FROM listing_snapshots; DELETE FROM listing_snapshot_runs; DELETE FROM price_fetches;
    $1; SET LOCAL session_replication_role = origin; SET LOCAL ROLE ${3:-pricereader}; SELECT 'got ' || coalesce(($2), ''); ROLLBACK" | sed -n 's/^got //p'
}
open078="SELECT string_agg(symbol || ' ' || round(extract(epoch FROM now() - first_missed_at) / 3600) || ' ' || round(extract(epoch FROM now() - last_missed_at) / 3600) || ' ' || runs, ', ' ORDER BY symbol COLLATE \"C\") FROM price_gaps_open"
lists078="$(list078 1 nasdaqlisted common false 'LEFT'); $(done078 1); $(list078 2 nasdaqlisted common false 'AGAIN CLOSED EMPTY FAILS NEW OTHER TWICE'); $(list078 2 otherlisted other true FUND)
  ; $(list078 2 sec_company_tickers other NULL 'SECONLY'); $(done078 2)
  ; $(list078 3 nasdaqlisted common false 'LEFT'); $(list078 3 sec_company_tickers other NULL 'SECONLY'); $(done078 3)" # 3 lacks an exchange: 2 stays the list
rows078="$lists078
  ; $(gap078 02 NEW '1 hour'); $(gap078 02 FUND '1 hour'); $(gap078 02 LEFT '1 hour'); $(gap078 02 SECONLY '1 hour')
  ; $(gap078 03 TWICE '200 hours'); $(gap078 04 TWICE '30 hours')
  ; $(gap078 05 CLOSED '50 hours'); $(fetch078 CLOSED append complete 3 '49 hours' "DATE '2026-12-31'")
  ; $(gap078 05 AGAIN '50 hours'); $(fetch078 AGAIN full complete 3 '40 hours' "DATE '2026-12-31'"); $(gap078 06 AGAIN '20 hours')
  ; $(gap078 05 EMPTY '50 hours'); $(fetch078 EMPTY full complete 0 '49 hours' NULL)
  ; $(gap078 05 FAILS '50 hours'); $(fetch078 FAILS full failed 3 '49 hours' "DATE '2026-12-31'")
  ; $(gap078 05 OTHER '50 hours'); $(fetch078 OTHER full complete 3 '49 hours' "DATE '2026-12-31'" t078)"
got="$(see078 "$rows078" "$open078")"
[ "$got" = "AGAIN 20 20 1, EMPTY 50 50 1, FAILS 50 50 1, FUND 1 1 1, NEW 1 1 1, OTHER 50 50 1, TWICE 200 30 2" ] || fail "078: the open gaps: $got"
# The exporter's query, as it runs: one row a run, three hours long, and again a week later.
told078="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["price_gaps"]["query"])')"
is078() { # what is told, what the case is, the gaps
  local got
  got="$(see078 "$(list078 2 nasdaqlisted common false "A B C $(seq -f 'N%02g' -s ' ' 1 23)"); $(list078 2 otherlisted other true ETF); $(done078 2); $3" "SELECT string_agg(stage || ':' || symbols || ':' || gaps, ' | ' ORDER BY stage, symbols) FROM ($told078) q" pg_monitor)"
  [ "$got" = "$1" ] || fail "078: $2: $got"
}
is078 "opened::0 | week::0" "no gap" "SELECT 1"
is078 "opened:A, B:2 | week::0" "two gaps of one run" "$(gap078 02 B '1 hour'); $(gap078 02 A '1 hour')"
is078 "opened:A:1 | opened:B:1 | week::0" "the gaps of two runs" "$(gap078 02 A '1 hour'); $(gap078 03 B '2 hours')"
is078 "opened::0 | week::0" "a gap older than three hours, missed again" "$(gap078 02 A '181 minutes'); $(gap078 03 A '1 hour')"
is078 "opened:A:1 | week::0" "a gap the store took a day late" "$(gap078 02 A '25 hours' schwab '1 hour')"
[ "$(sql "BEGIN; INSERT INTO price_gaps (run_id, source, symbol, outcome, recorded_at) VALUES (gen_random_uuid(), 'schwab', 'S', 'x', now() - INTERVAL '1 day'); SELECT stored_at = now() FROM price_gaps; ROLLBACK" | grep -x -e t -e f)" = t ] || fail "078: a gap is not dated by when it was stored"
is078 "opened::0 | week::0" "a gap just under a week old" "$(gap078 02 A '167 hours')"
is078 "opened::0 | week:A:1" "a gap a week old, and one that has closed since" "$(gap078 02 A '169 hours'); $(gap078 02 B '169 hours'); $(fetch078 B full complete 3 '100 hours' "DATE '2026-12-31'")"
is078 "opened::0 | week::0" "a week and three hours" "$(gap078 02 A '171 hours 1 minute')"
many078=""
for n in $(seq -f 'N%02g' 1 23); do many078+="$(gap078 02 "$n" '1 hour'); "; done
is078 "opened:$(seq -f 'N%02g' -s ', ' 1 20) and 3 more:23 | week::0" "23 gaps of one run" "$many078 SELECT 1"
# Stocks whose prices ended: ten sessions before most others, by the NYSE's calendar; not a gap, a fund or one without prices.
stop078="$(list078 2 nasdaqlisted common false 'S1 S2 S3 S4 TEN NINE GAP NONE'); $(list078 2 otherlisted other true ETF); $(done078 2)"
for s in S1 S2 S3 S4; do stop078+="; $(fetch078 $s full complete 3 '9 days' "DATE '2026-12-01'"); $(fetch078 $s append complete 3 '1 day' "DATE '2026-12-31'")"; done
stop078+="; $(fetch078 TEN full complete 3 '1 day' "DATE '2026-12-16'"); $(fetch078 NINE full complete 3 '1 day' "DATE '2026-12-17'")
  ; $(fetch078 GAP full complete 3 '9 days' "DATE '2026-11-02'"); $(gap078 02 GAP '1 hour'); $(fetch078 ETF full complete 3 '1 day' "DATE '2026-11-02'")"
got="$(see078 "$stop078" "SELECT string_agg(symbol || ' ' || last_date || ' ' || others_last_date || ' ' || sessions_missing, ', ' ORDER BY symbol) FROM price_series_stopped")"
[ "$got" = "TEN 2026-12-16 2026-12-31 10" ] || fail "078: the stocks whose prices ended: $got"
sql "DELETE FROM migrations.schema_migrations WHERE name = '078_price_gaps.sql'; $(gap078 01 KEPT '1 hour')"
out="$(migrate 2>&1)" || fail "078 does not run again: $out"
[ "$(sql "SELECT count(*) FROM price_gaps")" = 1 ] || fail "078: run again it changed the rows"
if out="$( (
  echo "BEGIN; ALTER VIEW public.price_gaps_told OWNER TO pg_monitor;"
  cat "$chart/migrations/078_price_gaps.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "078: took over another role's view"; fi
grep -q '078: price_gaps_told belongs to another role' <<<"$out" || fail "078: with another role's view: $out"
sql "SET price.allow_delete = on; DELETE FROM price_gaps" >/dev/null
