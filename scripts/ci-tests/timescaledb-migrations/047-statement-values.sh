# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 047
# Rights: marketstore loses UPDATE,DELETE on statement_fetches statement_submissions statement_concepts statement_values statement_filing_counts statement_fetch_counts
# Rights: marketstore loses INSERT,UPDATE,DELETE on statement_facts
# Rights: rig_reader reads statement_facts statement_fetch_counts
echo "== statement values: the store appends, a reader gets each value from when it was public (047)"
st047() { sql "SET ROLE marketstore; $1"; }
st047 "INSERT INTO statement_fetches (fetch_id, source, files, received_at) VALUES
         ('00000000-0000-8000-8000-000000000471', 'bulk', '[]', '2026-01-05 12:00+00'),
         ('00000000-0000-8000-8000-000000000472', 'filer', '[]', '2026-02-05 12:00+00');
       INSERT INTO statement_concepts (taxonomy, concept) VALUES ('us-gaap', 'Assets');
       INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no) VALUES
         (47, 4725000001, '10-Q', '2025-01-31', '2025-01-31 22:30+00', '{}', 1),   -- Friday 5:30 PM New York: public then
         (47, 4725000002, '10-Q', '2025-02-03', '2025-01-31 22:30:01+00', '{}', 1), -- a second later: Monday's open
         (47, 4725000003, '10-Q', '2025-01-31', '2025-01-31 23:00+00', '{}', 1),   -- late, filing date not moved: a week later
         (47, 4725000004, '10-Q', '2025-07-07', '2025-07-03 22:00+00', '{}', 1)    -- before a holiday weekend, in summer time
      " >/dev/null || fail "047: the store cannot add rows"
val047() { # val047 ACCESSION PERIOD_END FETCH_NO VALUE REVISED REMOVED
  st047 "INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
         SELECT 47, $1, concept_id, 'USD', '-infinity', '$2', 0, $3, $4, '2025-01-31', $5, $6 FROM statement_concepts WHERE concept = 'Assets'" >/dev/null
}
val047 4725000001 2024-12-31 1 10.50 false false && val047 4725000002 2024-12-31 1 11 false false &&
  val047 4725000003 2023-12-31 1 9 false false && val047 4725000004 2025-06-30 1 12 false false &&
  val047 4725000009 2025-06-30 1 99 false false && val047 4725000003 2023-12-31 2 NULL true true || fail "047: the store cannot add values"
known047() { sql "SET timezone = 'UTC'; SELECT coalesce(to_char(known_at, 'YYYY-MM-DD HH24:MI:SS'), 'never') FROM statement_facts WHERE cik = 47 AND accession = '$1' ORDER BY fetch_no DESC LIMIT 1"; }
[ "$(known047 0000000047-25-000001)" = "2025-01-31 22:30:00" ] || fail "047: a filing accepted by 5:30 PM is known $(known047 0000000047-25-000001)"
[ "$(known047 0000000047-25-000002)" = "2025-02-03 14:30:00" ] || fail "047: a later one is known $(known047 0000000047-25-000002)"
[ "$(known047 0000000047-25-000004)" = "2025-07-07 13:30:00" ] || fail "047: one before a holiday is known $(known047 0000000047-25-000004)"
[ "$(known047 0000000047-25-000009)" = never ] || fail "047: a filing with no acceptance time is known $(known047 0000000047-25-000009)"
[ "$(known047 0000000047-25-000003)" = "2026-02-05 12:00:00" ] || fail "047: a later version is known before its fetch: $(known047 0000000047-25-000003)"
[ "$(sql "SET timezone = 'UTC'; SELECT min(known_at) = '2025-02-07 14:30+00' FROM statement_facts WHERE cik = 47 AND accession = '0000000047-25-000003'")" = t ] ||
  fail "047: a late filing whose date did not move is not known a week later"
asof047() { sql "SET ROLE rig_reader; SELECT coalesce(string_agg(period_end || '=' || value, ' ' ORDER BY period_end), 'nothing') FROM statement_facts_as_of(47, '$1')"; }
[ "$(asof047 '2025-01-31 22:29:59+00')" = "nothing" ] || fail "047: known before it was accepted: $(asof047 '2025-01-31 22:29:59+00')"
[ "$(asof047 '2025-01-31 22:30+00')" = "2024-12-31=10.50" ] || fail "047: $(asof047 '2025-01-31 22:30+00')"
[ "$(asof047 '2025-02-03 14:30+00')" = "2024-12-31=11" ] || fail "047: the newer filing does not replace the value: $(asof047 '2025-02-03 14:30+00')"
[ "$(asof047 '2025-02-07 14:30+00')" = "2023-12-31=9 2024-12-31=11" ] || fail "047: $(asof047 '2025-02-07 14:30+00')"
[ "$(asof047 '2026-02-05 12:00+00')" = "2024-12-31=11 2025-06-30=12" ] || fail "047: a fact the SEC withdrew is still there, or an undated one appeared: $(asof047 '2026-02-05 12:00+00')"
# A load read before the live path's fetch and stored after it: the higher number is the older reading.
st047 "INSERT INTO statement_fetches (fetch_id, source, files, received_at) VALUES ('00000000-0000-8000-8000-000000000473', 'bulk', '[]', '2026-02-04 12:00+00')" >/dev/null &&
  val047 4725000004 2025-06-30 2 13 true false && val047 4725000004 2025-06-30 3 12.5 true false || fail "047: the store cannot add a third fetch"
[ "$(asof047 '2026-02-04 12:00+00')" = "2023-12-31=9 2024-12-31=11 2025-06-30=12.5" ] || fail "047: $(asof047 '2026-02-04 12:00+00')"
[ "$(asof047 '2026-02-05 12:00+00')" = "2024-12-31=11 2025-06-30=13" ] || fail "047: a version is ordered by its fetch's number, not its time: $(asof047 '2026-02-05 12:00+00')"
for write in "UPDATE statement_values SET value = 0" "DELETE FROM statement_values" "TRUNCATE statement_values" "DELETE FROM statement_filing_counts" \
  "UPDATE statement_submissions SET accepted_at = now()" "UPDATE statement_concepts SET concept = 'x'" "UPDATE statement_fetch_counts SET declared = 0"; do
  if out="$(st047 "$write" 2>&1)"; then fail "047: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "047: $write failed for another reason: $out"
done
st047 "UPDATE statement_concepts SET label = 'Assets', description = 'x' WHERE concept = 'Assets'" >/dev/null || fail "047: the store cannot describe a concept"
for words in "label = 'Other'" "description = NULL"; do
  if out="$(st047 "UPDATE statement_concepts SET $words WHERE concept = 'Assets'" 2>&1)"; then fail "047: a concept's words were replaced: $words"; fi
  grep -q 'already has its words' <<<"$out" || fail "047: $words refused for another reason: $out"
done
# A late filing with an unmoved date is known after every closure that could follow it: in 2020 the SEC was
# closed from Thursday December 24 to Sunday the 27th.
late047() { sql "INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no) VALUES (48, $1, '10-K', '$2', '$2 23:00+00', '{}', 1);
  INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
    SELECT 48, $1, concept_id, 'USD', '-infinity', '2024-12-31', 0, 1, 1, '$2', false, false FROM statement_concepts WHERE concept = 'Assets';
  SELECT to_char(known_at AT TIME ZONE 'America/New_York', 'YYYY-MM-DD HH24:MI') FROM statement_facts WHERE cik = 48 AND accession LIKE '%' || lpad('$1', 6, '0')"; }
n=0
for days in "2020-12-23 2020-12-30" "2025-07-03 2025-07-10" "2025-06-28 2025-07-05"; do
  n=$((n + 1))
  got="$(late047 "$n" "${days% *}")"
  [ "$got" = "${days#* } 09:30" ] || fail "047: accepted late on ${days% *}, known $got"
done
# A recent filing's acceptance time may be New York time marked as UTC: it counts from the later reading, or from
# when it had been read. An older one is UTC.
st047 "INSERT INTO statement_fetches (fetch_id, source, files, received_at) VALUES ('00000000-0000-8000-8000-000000000474', 'filer', '[]', '2026-03-02 22:00+00')" >/dev/null
clock047() { sql "SET timezone = 'UTC';
  INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no)
    SELECT 49, $1, '10-Q', '$2', '$3+00', '{}', fetch_no FROM statement_fetches WHERE fetch_id = '00000000-0000-8000-8000-000000000474';
  INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
    SELECT 49, $1, concept_id, 'USD', '-infinity', '2025-12-31', 0, fetch_no, 1, '$2', false, false FROM statement_concepts, statement_fetches
    WHERE concept = 'Assets' AND fetch_id = '00000000-0000-8000-8000-000000000474';
  SELECT to_char(known_at, 'YYYY-MM-DD HH24:MI') FROM statement_facts WHERE cik = 49 AND accession LIKE '%' || lpad('$1', 6, '0')"; }
n=0
while IFS='|' read -r filed accepted known; do
  n=$((n + 1))
  got="$(clock047 "$n" "$filed" "$accepted" </dev/null)"
  [ "$got" = "$known" ] || fail "047: accepted $accepted, known $got, not $known"
done <<'CASES'
2026-03-02|2026-03-02 21:30|2026-03-02 22:00
2026-02-02|2026-02-02 16:30|2026-02-02 21:30
2026-02-03|2026-02-02 22:31|2026-02-03 14:30
2026-02-03|2026-02-02 18:00|2026-02-03 14:30
2025-10-01|2025-10-01 16:30|2025-10-01 16:30
2025-10-02|2025-10-01 18:00|2025-10-02 13:30
CASES
if out="$(st047 "INSERT INTO statement_fetch_counts (fetch_no, cik, whole, filings, declared, stored, unchanged, removed) VALUES (1, 47, true, 1, 5, 4, 0, 0)" 2>&1)"; then
  fail "047: a filer one fact short was taken as whole"
fi
[ "$(sql "SELECT has_column_privilege('pricereader', 'securities', 'cik', 'SELECT')::text || has_column_privilege('pricereader', 'securities', 'security_id', 'SELECT')
          || has_table_privilege('pricereader', 'statement_fetch_counts', 'SELECT') || has_table_privilege('pricereader', 'statement_fetch_counts', 'INSERT, UPDATE, DELETE')")" = truefalsetruefalse ] ||
  fail "047: pricereader's rights"
[ "$(sql "SELECT has_table_privilege('rig_reader', 'statement_facts', 'SELECT')::text || has_table_privilege('rig_reader', 'statement_values', 'SELECT')")" = truefalse ] ||
  fail "047: the rig reads something else than the view"
[ -z "$(sql "SELECT c.relname || '.' || a.attname FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
             WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'v') AND c.relname LIKE 'statement\_%' AND a.attnum > 0 AND NOT a.attisdropped
             AND col_description(a.attrelid, a.attnum) IS NULL")" ] || fail "047: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '047_statement_values.sql'"
out="$(migrate 2>&1)" || fail "047 re-run: $out"
[ "$(sql "SELECT count(*) FROM statement_values WHERE cik = 47")" = 8 ] || fail "047 re-run changed the rows"
