# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 053
echo "== the report stored under Blackstone's feeder goes, and nothing else does (053)"
again053() {
  sql "DELETE FROM migrations.schema_migrations WHERE name = '053_blackstone_infrastructure_report.sql'" >/dev/null
  migrate 2>&1
}
all053="$(sql "SELECT count(*) FROM statement_values")"
report051 2050229 203077226000017 5
report051 2030772 203077226000008 4
sql "INSERT INTO statement_fetch_counts (fetch_no, cik, whole, filings, declared, stored, unchanged, removed) VALUES (1, 2050229, true, 1, 2, 2, 0, 0)"
if out="$(again053)"; then fail "053: deleted a report its owner does not hold"; fi
grep -q 'does not hold 2 of the 2 values' <<<"$out" || fail "053: $out"
report051 2030772 203077226000017 5
sql "DELETE FROM statement_submissions WHERE cik = 2030772 AND accession = 203077226000017"
if out="$(again053)"; then fail "053: deleted the only copy with an acceptance time"; fi
grep -q 'without an acceptance time' <<<"$out" || fail "053: $out"
sql "INSERT INTO statement_submissions SELECT 2030772, s.accession, s.form, s.filing_date, s.report_date, s.accepted_at, s.raw, s.first_fetch_no FROM statement_submissions s WHERE s.cik = 2050229 AND s.accession = 203077226000017"
report051 2050229 205022926000001 1
if out="$(again053)"; then fail "053: deleted beside a report of the company's own"; fi
grep -q 'holds other reports than the one' <<<"$out" || fail "053: $out"
[ "$(rows051 2050229)" = "4 2 2 1" ] || fail "053: a refused run changed rows: $(rows051 2050229)"
sql "DELETE FROM statement_values WHERE accession = 205022926000001; DELETE FROM statement_submissions WHERE accession = 205022926000001; DELETE FROM statement_filing_counts WHERE accession = 205022926000001"
for run in first second; do
  out="$(again053)" || fail "053, $run run: $out"
  [ "$(rows051 2050229)" = "0 0 0 0" ] && [ "$(rows051 2030772)" = "4 2 2 0" ] && [ "$(sql "SELECT count(*) FROM statement_values")" = "$((all053 + 4))" ] ||
    fail "053, $run run: the feeder has $(rows051 2050229), the partnership $(rows051 2030772)"
done
