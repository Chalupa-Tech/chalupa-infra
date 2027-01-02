# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 082
# Rights: marketstore loses ALL on pick_checks_now pick_checks_v
# Rights: grafana loses SELECT on pick_checks_now pick_checks_v
# Rights: grafana_schwab_ddowell reads pick_checks_v
echo "== the monthly page shows the newest check of each month and what is open, and the alerts its counts (082)"
check082() { # run's last digits, period, checked_at, symbol, second_source, being_bought, found, still_open
  sql "INSERT INTO derived.pick_checks (run_id, period, ranked_on, ranking_read_at, symbol, second_source, being_bought, found, still_open, headlines_unread, answers_known, code_version, checked_at)
    VALUES ('00000000-0000-0000-0000-0000000000$1', '$2', '2027-01-29', '2027-01-30 02:00+00', '$4', $5, $6, '$7', '$8', 0, 0, 'unknown', '$3')"
}
check082 01 2027-02 '2027-01-30 03:00+00' AAA "'differs'" false '{old}' '{}'
check082 01 2027-02 '2027-01-30 03:00+00' GONE "'agrees'" false '{}' '{}'
check082 02 2027-02 '2027-01-30 04:00+00' AAA "'agrees'" false '{}' '{}'
check082 02 2027-02 '2027-01-30 04:00+00' BBB NULL true '{one,two}' '{not compared,three}'
check082 03 2027-01 '2027-01-31 04:00+00' AAA "'agrees'" false '{late}' '{}'
[ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT string_agg(concat_ws('/', period, symbol, checked, taken_over, coalesce(found, '-'), coalesce(still_open, '-')), ' | ' ORDER BY period, symbol) FROM public.pick_checks_v")" = \
  "2027-01/AAA/t/f/late/- | 2027-02/AAA/t/f/-/- | 2027-02/BBB/f/t/one; two/not compared; three" ] || fail "082: what the page is shown"
if sql "SET ROLE grafana_schwab_ddowell; SELECT 1 FROM derived.pick_checks" >/dev/null 2>&1; then fail "082: the page's login reads every check"; fi
for r in marketstore grafana; do
  [ "$(sql "SELECT bool_or(has_any_column_privilege('$r', v, 'SELECT, INSERT, UPDATE') OR has_table_privilege('$r', v, 'DELETE, TRUNCATE')) FROM unnest(ARRAY['public.pick_checks_v', 'public.pick_checks_now']) v")" = f ] || fail "082: $r reads or writes the check"
done
# The exporter's counts, as it runs them: the chart's query, as pg_monitor. The newest check alone, and one row with no check too.
query082="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["pick_checks"]["query"])')"
now082="SET ROLE pg_monitor; SELECT concat_ws('/', period = to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM'), period_number = to_char(now() AT TIME ZONE 'America/New_York', 'YYYYMM')::int, first_open = extract(epoch FROM public.forward_log_first_open(period))::float, stocks, differing) FROM ($query082) q"
sql "DELETE FROM derived.pick_checks"
[ "$(sql "$now082")" = "t/t/t/0/0" ] || fail "082: the counts of a month with no check: $(sql "$now082")"
month082="$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM')")"
for s in AAA BBB CCC DDD; do check082 04 "$month082" '2027-01-30 03:00+00' "$s" "'differs'" false '{x}' '{}'; done
[ "$(sql "$now082")" = "t/t/t/4/4" ] || fail "082: the counts of a check: $(sql "$now082")"
check082 05 "$month082" '2027-01-30 04:00+00' AAA "'differs'" false '{x}' '{}'
check082 05 "$month082" '2027-01-30 04:00+00' BBB "'agrees'" false '{}' '{}'
check082 05 "$month082" '2027-01-30 04:00+00' CCC NULL false '{}' '{not compared}'
check082 06 2020-01 '2027-01-30 05:00+00' AAA "'differs'" false '{x}' '{}'
[ "$(sql "$now082")" = "t/t/t/3/1" ] || fail "082: the counts are not the newest check's of this month: $(sql "$now082")"
if sql "SET ROLE pg_monitor; SELECT 1 FROM public.pick_checks_v" >/dev/null 2>&1; then fail "082: the exporter reads the stocks"; fi
sql "DELETE FROM derived.pick_checks; DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '082'"
out="$(migrate 2>&1)" || fail "082 re-run: $out"
if out="$( (
  echo "BEGIN; ALTER VIEW public.pick_checks_v OWNER TO pg_monitor;"
  cat "$chart/migrations/082_pick_checks_page.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "082: took over another role's view"; fi
grep -q '082: refusing to adopt' <<<"$out" || fail "082: with another role's view: $out"
