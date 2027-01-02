# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 051
echo "== two reports stored under Entergy Arkansas go, and nothing else does (051)"
report051() { sql "INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no) VALUES ($1, $2, '10-Q', '2026-07-31', '2026-07-31 12:00+00', '{}', 1);
  INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
    SELECT $1, $2, concept_id, 'USD', '-infinity', d::date, 0, 1, $3, '2026-07-31', false, false FROM statement_concepts, unnest(ARRAY['2025-06-30', '2026-06-30']) d WHERE concept = 'Assets';
  INSERT INTO statement_filing_counts (fetch_no, cik, accession, facts, stored, unchanged, removed) VALUES (1, $1, $2, 2, 2, 0, 0)" >/dev/null; }
again051() {
  sql "DELETE FROM migrations.schema_migrations WHERE name = '051_entergy_arkansas_reports.sql'" >/dev/null
  migrate 2>&1
}
rows051() { sql "SELECT (SELECT count(*) FROM statement_values WHERE cik = $1) || ' ' || (SELECT count(*) FROM statement_submissions WHERE cik = $1)
  || ' ' || (SELECT count(*) FROM statement_filing_counts WHERE cik = $1) || ' ' || (SELECT count(*) FROM statement_fetch_counts WHERE cik = $1)"; }
all051="$(sql "SELECT count(*) FROM statement_values")"
report051 7323 6598426000283 5
report051 7323 6598426000325 6
report051 65984 6598426000283 5
sql "INSERT INTO statement_fetch_counts (fetch_no, cik, whole, filings, declared, stored, unchanged, removed) VALUES (1, 7323, true, 2, 4, 4, 0, 0)"
if out="$(again051)"; then fail "051: deleted a report its owner does not hold"; fi
grep -q 'does not hold 2 of the 4 values' <<<"$out" || fail "051: $out"
report051 65984 6598426000325 7
if out="$(again051)"; then fail "051: deleted a report whose values its owner does not hold"; fi
sql "UPDATE statement_values SET value = 6 WHERE cik = 65984 AND accession = 6598426000325"
# The parent's copy withdrawn later, then one that was another value first: neither is what a reader had.
sql "INSERT INTO statement_values SELECT cik, accession, concept_id, unit, period_start, period_end, seq, 2, NULL, fy, fp, form, filed, frame, true, true FROM statement_values WHERE cik = 65984 AND accession = 6598426000325"
if out="$(again051)"; then fail "051: deleted a report its owner no longer holds"; fi
sql "UPDATE statement_values SET value = 9 WHERE cik = 65984 AND accession = 6598426000325 AND fetch_no = 1;
     UPDATE statement_values SET value = 6, removed = false WHERE cik = 65984 AND accession = 6598426000325 AND fetch_no = 2"
if out="$(again051)"; then fail "051: deleted a report its owner first held with other values"; fi
sql "DELETE FROM statement_values WHERE cik = 65984 AND accession = 6598426000325 AND fetch_no = 2; UPDATE statement_values SET value = 6 WHERE cik = 65984 AND accession = 6598426000325"
report051 7323 732326000001 1
if out="$(again051)"; then fail "051: deleted beside a report of the company's own"; fi
grep -q 'holds other reports than the two' <<<"$out" || fail "051: $out"
[ "$(rows051 7323)" = "6 3 3 1" ] || fail "051: a refused run changed rows: $(rows051 7323)"
sql "DELETE FROM statement_values WHERE accession = 732326000001; DELETE FROM statement_submissions WHERE accession = 732326000001; DELETE FROM statement_filing_counts WHERE accession = 732326000001"
sql "SELECT compress_chunk(c, if_not_compressed => true) FROM show_chunks('public.statement_values') c" >/dev/null
for run in first second; do
  out="$(again051)" || fail "051, $run run: $out"
  [ "$(rows051 7323)" = "0 0 0 0" ] && [ "$(rows051 65984)" = "4 2 2 0" ] && [ "$(sql "SELECT count(*) FROM statement_values")" = "$((all051 + 4))" ] ||
    fail "051, $run run: the subsidiary has $(rows051 7323), the parent $(rows051 65984)"
done
