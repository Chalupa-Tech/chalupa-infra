# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 054
echo "== the check's login reads who holds a report, and not the counts (054)"
[ "$(sql "SELECT has_column_privilege('pricereader', 'statement_filing_counts', 'cik', 'SELECT') AND has_column_privilege('pricereader', 'statement_filing_counts', 'accession', 'SELECT')
  AND NOT has_column_privilege('pricereader', 'statement_filing_counts', 'facts', 'SELECT') AND NOT has_table_privilege('pricereader', 'statement_filing_counts', 'INSERT, UPDATE, DELETE')")" = t ] ||
  fail "054: pricereader's rights on statement_filing_counts"
