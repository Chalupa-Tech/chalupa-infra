# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 057
echo "== the adjusted close after each pull is counted by table, year and price band (057)"
for b in under_5 5_up; do sql "$(row039 1 100 10 "{\"table\": \"stocks\", \"year\": \"2024\", \"band\": \"$b\"}" closeadj_differs days closeadj)"; done
sql "$(row039 1 100 10 '{"table": "funds", "year": "1998", "band": "5_up"}' closeadj_uncompared days closeadj)"
for g in '{"table": "stocks", "year": "2024"}' '{"table": "stocks", "year": "2024", "band": "AAPL"}' '{"table": "stocks", "year": "2024", "band": null}' \
  '{"table": "daily", "year": "2024", "band": "5_up"}' '{"year": "2024", "band": "5_up"}' '{"table": "stocks", "band": "5_up"}' \
  '{"table": "stocks", "year": 2024, "band": "5_up"}' '{"table": "stocks", "year": "2024", "band": "5_up", "ticker": "AAPL"}'; do
  bad038 "the group $g (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" closeadj_differs days closeadj)"
done
bad038 "a total over the bands (057)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "stocks", "year": "2024"}' closeadj_uncompared days closeadj)"
g='{"table": "stocks", "year": "2024", "band": "5_up"}'
bad038 "a ticker as the measure (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" aapl days closeadj)"
bad038 "a pull's count under closeadj (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" rows_added days closeadj)"
bad038 "an adjusted close under pulls (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" closeadj_uncompared days pulls)"
bad038 "an adjusted close as securities (057)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" closeadj_uncompared securities closeadj)"
bad038 "more rows than ten securities have in a year (057)" "sharadar_checks_words" "$(row039 1 3661 10 "$g" closeadj_uncompared days closeadj)"
bad038 "rows of nine securities (057)" "sharadar_checks_population" "$(row039 1 100 9 "$g" closeadj_uncompared days closeadj)"
sql "DELETE FROM derived.sharadar_checks"
