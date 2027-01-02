# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 056
echo "== the identifiers after each pull are counted by table (056)"
g='{"table": "stocks"}'
for m in no_permaticker two_tickers no_security_id; do sql "$(row039 1 20 NULL "$g" "$m" securities identifiers)"; done
sql "$(row039 0 20 NULL '{"table": "sp500"}' no_permaticker securities identifiers)"
for g in '{}' '{"table": "AAPL"}' '{"table": null}' '{"table": "stocks", "year": "2024"}' '{"table": "stocks", "ticker": "AAPL"}'; do
  bad038 "the group $g (056)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" two_tickers securities identifiers)"
done
g='{"table": "stocks"}'
bad038 "a ticker as the measure (056)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" aapl securities identifiers)"
bad038 "an identifier count under types (056)" "sharadar_checks_words" "$(row039 1 20 NULL '{}' two_tickers securities types)"
bad038 "a security id looked up outside prices (056)" "sharadar_checks_words" "$(row039 1 20 NULL '{"table": "events"}' no_security_id securities identifiers)"
bad038 "identifiers as days (056)" "sharadar_checks_words" "$(row039 1 100 10 "$g" two_tickers days identifiers)"
sql "SET ROLE sharadar_compare; SELECT count(*) FROM public.security_symbols WHERE source = 'listing' AND valid_from <= CURRENT_DATE AND (valid_to IS NULL OR valid_to >= CURRENT_DATE)" >/dev/null ||
  fail "056: the listed symbols cannot be read"
bad038 "a read of the security ids (056)" "permission denied" "SET ROLE sharadar_compare; SELECT security_id FROM public.security_symbols"
sql "DELETE FROM derived.sharadar_checks"
