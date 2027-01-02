# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 065
# Rights: marketstore loses UPDATE,DELETE on annual_report_wording
# Rights: rig_reader reads annual_report_wording
echo "== annual reports' wording: the store adds rows and changes none, and a row has a value or a reason (065)"
w065() { sql "SET ROLE marketstore; INSERT INTO annual_report_wording (cik, accession, company_name, form, fiscal_year_end, filed_on, words, exhibit_13, year_before, changed, blank, code_version)
  VALUES (7, '$1', 'TST INC', '$2', '2004-12-31', '$3', 5000, false, $4, 'c')"; }
w065 0000000007-05-000001 10-K 2005-03-01 "'0000000007-04-000001', 0.01, NULL" >/dev/null || fail "065: the store cannot add a row"
w065 0000000007-05-000002 10-K405 2019-12-31 "NULL, NULL, 'no_year_before'" >/dev/null || fail "065: the store cannot add a blank"
if out="$(w065 0000000007-05-000001 10-K 2005-03-01 "NULL, NULL, 'no_period'" 2>&1)"; then fail "065: took the same filing twice"; fi
while IFS='|' read -r acc form filed rest; do
  if out="$(w065 "$acc" "$form" "$filed" "$rest" 2>&1)"; then fail "065: took $acc $form $filed $rest"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "065: refused for another reason: $out"
done <<'ROWS'
0000000007-05-000003|10-K|2005-03-01|'0000000007-04-000001', NULL, NULL
0000000007-05-000003|10-K|2005-03-01|'0000000007-04-000001', 0.01, 'too_short'
0000000007-05-000003|10-K|2005-03-01|'0000000007-04-000001', 1.01, NULL
0000000007-05-000003|10-K|2005-03-01|NULL, 0.01, NULL
0000000007-05-000003|10-K|2005-03-01|NULL, NULL, 'other'
0000000007-05-000003|10-K/A|2005-03-01|NULL, NULL, 'no_period'
0000000007-05-000003|10-K|2020-01-01|NULL, NULL, 'no_period'
000000000705000003|10-K|2005-03-01|NULL, NULL, 'no_period'
ROWS
for change in "DELETE FROM annual_report_wording" "TRUNCATE annual_report_wording"; do
  if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "065: the store ran $change"; fi
done
[ "$(sql "SELECT has_any_column_privilege('marketstore', 'annual_report_wording', 'UPDATE')")" = f ] || fail "065: the store may change a column"
[ "$(sql "SET ROLE rig_reader; SELECT string_agg(coalesce(w.changed::text, w.blank), ' ' ORDER BY w.accession) || ' ' || count(w.*) FROM annual_report_wording w")" = "0.01 no_year_before 2" ] ||
  fail "065: rig_reader cannot read it"
# A table of the same name without the key, without a check, or with another in its place, is not taken for this one.
for less in "DROP CONSTRAINT annual_report_wording_pkey" "DROP CONSTRAINT annual_report_wording_words_check" \
  "DROP CONSTRAINT annual_report_wording_check, ADD CONSTRAINT annual_report_wording_check CHECK (words < 100000000)"; do
  if out="$( (
    echo "BEGIN; ALTER TABLE public.annual_report_wording $less;"
    cat "$chart/migrations/065_annual_report_wording.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "065: adopted a table after $less"; fi
  grep -qE 'refusing to adopt public.annual_report_wording: without (PRIMARY KEY|CHECK)' <<<"$out" || fail "065: after $less: $out"
done
sql "DELETE FROM annual_report_wording"
