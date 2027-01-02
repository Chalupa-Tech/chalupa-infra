# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 059
echo "== the weekly market cap check counts daily's rows by year (059)"
g='{"table": "daily", "year": "2024"}'
for m in daily_differs daily_uncompared; do sql "$(row039 1 100 10 "$g" "$m" days daily)"; done
for g in '{"table": "daily"}' '{"year": "2024"}' '{"table": "stocks", "year": "2024"}' '{"table": "daily", "year": 2024}' \
  '{"table": "daily", "year": "AAPL"}' '{"table": "daily", "year": "2024", "band": "5_up"}' '{"table": "daily", "year": "2024", "ticker": "AAPL"}'; do
  bad038 "the group $g (059)" "sharadar_checks_words" "$(row039 1 100 10 "$g" daily_differs days daily)"
done
g='{"table": "daily", "year": "2024"}'
bad038 "a ticker as the measure (059)" "sharadar_checks_words" "$(row039 1 100 10 "$g" aapl days daily)"
bad038 "a market cap count under closeadj (059)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "stocks", "year": "2024", "band": "5_up"}' daily_differs days closeadj)"
bad038 "a market cap count as securities (059)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" daily_differs securities daily)"
bad038 "more rows than ten securities have in a year (059)" "sharadar_checks_words" "$(row039 1 3661 10 "$g" daily_differs days daily)"
bad038 "rows of nine securities (059)" "sharadar_checks_population" "$(row039 1 100 9 "$g" daily_differs days daily)"
sql "DELETE FROM derived.sharadar_checks"
