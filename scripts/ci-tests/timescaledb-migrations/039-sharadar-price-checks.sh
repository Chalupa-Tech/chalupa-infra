# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 039
echo "== the price comparison's rows count days, of ten stocks or more (039)"
row039() { # value population securities grouping [measure] [unit] [check]
  echo "SET ROLE sharadar_compare; INSERT INTO derived.sharadar_checks (run_id, check_name, measure, grouping, value, population, unit, securities, pull, compared_on, code_version)
    VALUES ('00000000-0000-0000-0000-000000000039', '${7:-prices}', '${5:-stock_days}', '$4', $1, $2, '${6:-days}', $3, 3, '2026-12-14', 'unknown')"
}
bad039() { bad038 "$1 (039)" "$2" "$3"; }
sql "$(row039 5 220000 5409 '{"month": "2024-02", "class": "unexplained_day"}')"
sql "$(row039 0 10 10 '{"band": "under_1", "class": "equal"}'); $(row039 7 900 300 '{"cause": "dividend", "explained": true}' price_changes); $(row039 7 900 300 '{"withheld": "volume", "class": "equal"}' volume_days)"
sql "$(row039 7 20 NULL '{"year": "2008"}' covered securities); $(row039 7 20 NULL '{"withheld": "status"}' covered securities)"
bad039 "days of nine stocks" "sharadar_checks_population" "$(row039 1 5000 9 '{}')"
bad039 "days without their stocks" "sharadar_checks_population" "$(row039 1 5000 NULL '{}')"
bad039 "fewer days than stocks" "sharadar_checks_population" "$(row039 1 11 12 '{}')"
bad039 "securities of a count of securities" "sharadar_checks_population" "$(row039 1 20 20 '{}' covered securities)"
bad039 "a unit of its own" "sharadar_checks_" "$(row039 1 5000 10 '{}' stock_days weeks)"
bad039 "days as securities" "sharadar_checks_words" "$(row039 1 20 NULL '{"month": "2024-02"}' covered securities)"
bad039 "a measure of days as securities" "sharadar_checks_words" "$(row039 1 20 NULL '{}' stock_days securities)"
bad039 "a ticker as the check" "sharadar_checks_words" "$(row039 1 5000 10 '{}' stock_days days AAPL)"
for g in '{"month": "AAPL"}' '{"month": "2024-13"}' '{"month": "2024-02 AAPL"}' '{"month": 202402}' '{"class": "AAPL"}' '{"class": null}' '{"band": "AAPL"}' '{"volume": "AAPL"}' \
  '{"cause": "AAPL"}' '{"explained": "AAPL"}' '{"explained": 1}' '{"withheld": "AAPL"}' '{"withheld": true}' '{"ours": "common"}' '{"ticker": "AAPL"}' '["AAPL"]'; do
  bad039 "the group $g" "sharadar_checks_words" "$(row039 1 5000 10 "$g")"
done
for g in '{"year": "AAPL"}' '{"year": 2008}' '{"year": "20081"}' '{"year": null}' '{"status": "AAPL"}' '{"withheld": "AAPL"}' '{"withheld": "month"}'; do
  bad039 "the group $g" "sharadar_checks_words" "$(row039 1 20 NULL "$g" covered securities)"
done
sql "SET ROLE sharadar_compare; SELECT count(*) FROM public.price_series('AAPL', now()); SELECT count(*) FROM public.price_fetches_complete" >/dev/null || fail "039: sharadar_compare cannot read the prices"
bad039 "a price of its own" "permission denied" "SET ROLE sharadar_compare; INSERT INTO public.price_daily (symbol) VALUES ('AAPL')"
rules039() { sql "SELECT string_agg(conname || ' ' || pg_get_constraintdef(oid), chr(10) ORDER BY conname) FROM pg_constraint WHERE conrelid = 'derived.sharadar_checks'::regclass"; }
before039="$(rules039)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('038', '039', '055', '056', '057', '059')"
out="$(migrate 2>&1)" || fail "038, 039, 055, 056, 057 and 059 re-run: $out"
[ "$(rules039)" = "$before039" ] || fail "039 re-run changed the rules"
[ "$(sql "SELECT count(*) FROM derived.sharadar_checks")" = 6 ] || fail "039 re-run changed the rows"
sql "DELETE FROM derived.sharadar_checks"
