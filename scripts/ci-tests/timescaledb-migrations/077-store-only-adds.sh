# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 077
# Rights: marketstore loses UPDATE,DELETE on events option_snapshots quotes movers finra_short_interest listing_snapshots listing_snapshot_runs account_snapshots position_snapshots order_status_history account_message_rejects
# Rights: marketstore loses INSERT,UPDATE,DELETE on events_current finra_short_interest_latest listing_snapshot_complete_runs earnings_forecast_age
echo "== the store adds to eleven tables and changes no row, through a view neither; the older of the newest earnings and the newest sales forecast (077)"
option077="INSERT INTO option_snapshots (snapshot_at, received_at, symbol, expiry, strike, type, trigger, source) VALUES (TIMESTAMPTZ '2098-03-02 20:45+00', now(), 'T077', '2098-04-17', 10, 'C', 'close', 't') ON CONFLICT DO NOTHING"
event077() { echo "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash) VALUES ($1, 'T077', 'earnings_scheduled', 'finnhub', '$2', $1, '$3', '\\x00')"; }
sql "SET ROLE marketstore; $option077; $(event077 "TIMESTAMPTZ '2098-03-02 12:00+00'" earnings:T077:2098Q1 '{}')" >/dev/null || fail "077: the store cannot add a row"
# Still so in a compressed chunk, the repeat of a row included.
for t in option_snapshots events; do
  sql "SELECT compress_chunk(c) FROM show_chunks('$t', newer_than => TIMESTAMPTZ '2098-01-01', older_than => TIMESTAMPTZ '2098-12-31') c" >/dev/null || fail "077: could not compress $t"
done
sql "SET ROLE marketstore; $option077; $(event077 "TIMESTAMPTZ '2098-03-02 13:00+00'" earnings:T077:2098Q2 '{}')" >/dev/null || fail "077: the store cannot add to a compressed chunk"
[ "$(sql "SELECT (SELECT count(*) FROM option_snapshots WHERE symbol = 'T077') || ' ' || (SELECT count(*) FROM events WHERE symbol = 'T077')")" = "1 2" ] || fail "077: other rows than were added"
for t in events option_snapshots quotes movers finra_short_interest listing_snapshots listing_snapshot_runs account_snapshots \
  position_snapshots order_status_history account_message_rejects events_current listing_snapshot_complete_runs; do
  column="$(sql "SELECT attname FROM pg_attribute WHERE attrelid = '$t'::regclass AND attnum > 0 AND NOT attisdropped AND attidentity = '' AND attgenerated = '' ORDER BY attname <> 'symbol', attnum LIMIT 1")"
  for change in "UPDATE $t SET $column = $column" "DELETE FROM $t"; do
    if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "077: the store ran $change"; fi
    grep -q "permission denied for" <<<"$out" || fail "077: $change was refused for another reason: $out"
  done
done
# No UPDATE reaches this view, a DISTINCT ON, whatever the rights are: so the rights themselves.
[ "$(sql "SELECT has_any_column_privilege('marketstore', 'finra_short_interest_latest', 'INSERT, UPDATE') OR has_table_privilege('marketstore', 'finra_short_interest_latest', 'DELETE')")" = f ] ||
  fail "077: the store has a write on finra_short_interest_latest"
# The chunks too, those made since the migration ran among them.
[ "$(sql "SELECT count(*) > 3 AND bool_and(NOT has_table_privilege('marketstore', i.inhrelid, 'UPDATE, DELETE')) FROM pg_inherits i
          WHERE i.inhparent IN ('events'::regclass, 'option_snapshots'::regclass, 'quotes'::regclass, 'movers'::regclass, 'position_snapshots'::regclass)")" = t ] || fail "077: the store may change a chunk"
# Run again over the rights as they were, and TRUNCATE, with a compressed chunk there: all of them go, from its storage too.
again077() { (
  echo "BEGIN; $1"
  cat "$chart/migrations/077_store_only_adds.sql"
  echo "${2:-}"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -tA -d "$db" 2>&1; }
tables077="public.events, public.option_snapshots, public.quotes, public.movers, public.finra_short_interest, public.listing_snapshots, public.listing_snapshot_runs, public.account_snapshots, public.position_snapshots, public.order_status_history, public.account_message_rejects"
storage077="$(sql "SELECT s.compress_relid::regclass FROM _timescaledb_catalog.compression_settings s JOIN pg_inherits i ON i.inhrelid = s.relid WHERE i.inhparent = 'events'::regclass AND s.compress_relid IS NOT NULL LIMIT 1")"
[ -n "$storage077" ] || fail "077: no compressed storage to look at"
had077="SELECT 'storage ' || has_table_privilege('marketstore', '$storage077', 'UPDATE');"
left077="SELECT 'left ' || count(*) FILTER (WHERE has_table_privilege('marketstore', r.t, 'UPDATE, DELETE, TRUNCATE')) || ' of ' || (count(*) > 12) FROM (SELECT unnest(string_to_array('$tables077', ', ')::regclass[]) AS t UNION ALL SELECT i.inhrelid::regclass FROM pg_inherits i WHERE i.inhparent = ANY (string_to_array('$tables077', ', ')::regclass[]) UNION ALL SELECT '$storage077'::regclass) r;"
out="$(again077 "GRANT UPDATE, DELETE, TRUNCATE ON $tables077 TO marketstore; $had077" "$left077")" || fail "077: did not run again: $out"
grep -qx 'left 0 of true' <<<"$out" || fail "077: run again it leaves: $out"
grep -qx 'storage true' <<<"$out" || fail "077: the storage had no right to take away: $out"
# It refuses to finish while the login has the right by another way: through a role, by becoming one, or on the storage alone.
chunk077="$(sql "SELECT i.inhrelid::regclass FROM pg_inherits i WHERE i.inhparent = 'events'::regclass LIMIT 1")"
rights077=("DELETE ON movers" "TRUNCATE ON movers" "UPDATE (symbol) ON movers" "TRUNCATE ON $storage077" "UPDATE ON $chunk077")
for t in ${tables077//,/} events_current finra_short_interest_latest listing_snapshot_complete_runs; do rights077+=("UPDATE ON $t"); done
for how in "" "WITH INHERIT FALSE"; do for right in "${rights077[@]}"; do
  if out="$(again077 "CREATE ROLE rt077 NOLOGIN; GRANT $right TO rt077; GRANT rt077 TO marketstore $how;")"; then fail "077: finished with $right left through a role $how"; fi
  grep -q '077: marketstore still changes rows of' <<<"$out" || fail "077: with a role that has $right $how: $out"
done; done
# A role it belongs to and can neither use nor become is no way.
out="$(again077 "CREATE ROLE rt077 NOLOGIN; GRANT UPDATE ON movers TO rt077; GRANT rt077 TO marketstore WITH INHERIT FALSE, SET FALSE;")" || fail "077: stopped at a role the login cannot use: $out"
sql "SELECT decompress_chunk(c, true) FROM show_chunks('option_snapshots', newer_than => TIMESTAMPTZ '2098-01-01') c; SELECT decompress_chunk(c, true) FROM show_chunks('events', newer_than => TIMESTAMPTZ '2098-01-01') c" >/dev/null
sql "DELETE FROM option_snapshots WHERE symbol = 'T077'; DELETE FROM events WHERE symbol = 'T077'"
if out="$( (
  echo "BEGIN; ALTER VIEW public.earnings_forecast_age OWNER TO pg_monitor;"
  cat "$chart/migrations/077_store_only_adds.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "077: took over another role's view"; fi
grep -q '077: public.earnings_forecast_age belongs to another role' <<<"$out" || fail "077: with another role's view: $out"
# The age, in days: of the older of the two forecasts, 14 when one of them has not come in 14 days.
age077() { # rows to add
  sql "BEGIN; DELETE FROM events WHERE source = 'finnhub' AND source_event_id LIKE 'earnings:%'; $1; SET ROLE pg_monitor; SELECT 'age ' || round(age_seconds::numeric / 86400, 2) FROM ($query077) q; ROLLBACK" | grep '^age '
}
query077="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["earnings_forecast"]["query"])')"
row077() { event077 "now() - INTERVAL '$1 days'" "earnings:T077:2098Q$1" "$2"; } # days ago, payload
is077() {                                                                        # the age, what the case is, the rows
  local got
  got="$(age077 "$3")"
  [ "$got" = "age $1" ] || fail "077: $2: $got"
}
both='{"epsEstimate": 1.5, "revenueEstimate": 7}'
is077 14.00 "no row at all" "SELECT 1"
is077 14.00 "the last forecasts 20 days ago" "$(row077 20 "$both")"
is077 14.00 "no sales forecast in 14 days" "$(row077 1 '{"epsEstimate": 1.5}')"
is077 14.00 "no earnings forecast in 14 days" "$(row077 1 '{"revenueEstimate": 7}')"
is077 2.00 "a row without a forecast after one with both" "$(row077 2 "$both"); $(row077 1 '{"epsEstimate": null, "revenueEstimate": null}')"
is077 5.00 "the sales forecast became a text" "$(row077 5 "$both"); $(row077 1 '{"epsEstimate": 1.5, "revenueEstimate": "7"}')"
is077 5.00 "the earnings forecast became a text" "$(row077 5 "$both"); $(row077 1 '{"epsEstimate": "1.5", "revenueEstimate": 7}')"
is077 1.00 "a loss and no sales are forecasts too" "$(row077 5 "$both"); $(row077 1 '{"epsEstimate": -1.5, "revenueEstimate": 0}')"
other077="$(row077 1 "$both")"
is077 5.00 "another source's row" "$(row077 5 "$both"); ${other077/finnhub/t077}"
is077 5.00 "another type of row" "$(row077 5 "$both"); ${other077/earnings_scheduled/t077}"
is077 5.00 "a row that is none of the calendar's" "$(row077 5 "$both"); ${other077/earnings:T077/t077:T077}"
is077 5.00 "a row whose id comes before the calendar's" "$(row077 5 "$both"); ${other077/earnings:T077/a:T077}"
got="$(sql "BEGIN; DELETE FROM events WHERE source = 'finnhub' AND source_event_id LIKE 'earnings:%'; $(row077 5 '{"epsEstimate": 1.5}'); $(row077 3 '{"revenueEstimate": 7}'); $(row077 1 '{}');
  SELECT 'days ' || concat_ws(' ', now()::date - earnings_at::date, now()::date - sales_at::date, now()::date - row_at::date) FROM earnings_forecast_age; ROLLBACK" | grep '^days ')"
[ "$got" = "days 5 3 1" ] || fail "077: the newest of each: $got"
