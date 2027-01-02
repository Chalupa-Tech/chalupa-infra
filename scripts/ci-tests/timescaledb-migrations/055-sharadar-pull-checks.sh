# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 055
echo "== the checks after each pull count a table's rows by year and kind (055)"
sql "$(row039 1 20 NULL '{}' on_both securities sp500)" # 039's third check, still taken
sql "$(row039 0 100 10 '{"table": "stocks", "year": "1998"}' duplicate_keys days invariants)"
for m in nonpositive_price high_below_low; do
  sql "$(row039 1 100 10 '{"table": "funds", "year": "2024"}' "$m" days invariants)"
done
sql "$(row039 1 100 10 '{"table": "fundamentals", "year": "2024"}' no_known_at days invariants)"
for m in rows_added rows_retired rows_silent; do
  sql "$(row039 1 100 10 '{"table": "fundamentals", "year": "2024"}' "$m" days pulls)"
done
for k in price volume other; do sql "$(row039 1 100 10 "{\"table\": \"funds\", \"year\": \"2024\", \"kind\": \"$k\"}" rows_reversioned days pulls)"; done
sql "$(row039 1 100 10 '{"table": "events", "year": "2024", "kind": "other"}' rows_reversioned days pulls)"
# Each refusal below is wrong in one way only.
for g in '{}' '{"table": "stocks"}' '{"year": "2024"}' '{"table": "AAPL", "year": "2024"}' '{"table": null, "year": "2024"}' '{"table": "stocks", "year": 2024}' \
  '{"table": "stocks", "year": "2024", "ticker": "AAPL"}' '{"table": "stocks", "year": "2024", "kind": "other"}'; do
  bad038 "the group $g (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" rows_added days pulls)"
done
for g in '{"table": "stocks", "year": "2024"}' '{"table": "stocks", "year": "2024", "kind": "AAPL"}' '{"table": "stocks", "year": "2024", "kind": null}' \
  '{"table": "insiders", "year": "2024", "kind": "price"}'; do
  bad038 "the re-versioned group $g (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" rows_reversioned days pulls)"
done
g='{"table": "stocks", "year": "2024"}'
bad038 "a pull's count under prices (055)" "sharadar_checks_words" "$(row039 1 100 10 '{}' rows_added days prices)"
bad038 "a price count under invariants (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" stock_days days invariants)"
bad038 "an invariant under pulls (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" high_below_low days pulls)"
bad038 "a kind of invariant (055)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "stocks", "year": "2024", "kind": "other"}' high_below_low days invariants)"
bad038 "a price rule on a table without prices (055)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "daily", "year": "2024"}' high_below_low days invariants)"
bad038 "a silent count without a stamp (055)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "events", "year": "2024"}' rows_silent days pulls)"
bad038 "securities of an after-pull check (055)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" duplicate_keys securities invariants)"
bad038 "rows of nine securities (055)" "sharadar_checks_population" "$(row039 1 100 9 "$g" rows_added days pulls)"
