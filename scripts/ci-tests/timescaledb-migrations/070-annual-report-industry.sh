# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 070
# Rights: marketstore loses UPDATE,DELETE on annual_report_industry
# Rights: rig_reader reads annual_report_industry
echo "== annual reports' industry codes: the store adds rows and changes none, and a row has a code or a reason (070)"
w070() { sql "SET ROLE marketstore; INSERT INTO annual_report_industry (cik, accession, filed_on, sic, blank, code_version) VALUES (7, '$1', '$2', $3, 'c')"; }
w070 0000000007-05-000001 2005-03-01 "2835, NULL" >/dev/null || fail "070: the store cannot add a row"
w070 0000000007-05-000002 2019-12-31 "NULL, 'no_code'" >/dev/null || fail "070: the store cannot add a blank"
if out="$(w070 0000000007-05-000001 2005-03-01 "2836, NULL" 2>&1)"; then fail "070: took the same filing twice"; fi
while IFS='|' read -r acc filed rest; do
  if out="$(w070 "$acc" "$filed" "$rest" 2>&1)"; then fail "070: took $acc $filed $rest"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "070: refused for another reason: $out"
done <<'ROWS'
0000000007-05-000003|2005-03-01|NULL, NULL
0000000007-05-000003|2005-03-01|2835, 'no_code'
0000000007-05-000003|2005-03-01|0, NULL
0000000007-05-000003|2005-03-01|10000, NULL
0000000007-05-000003|2005-03-01|NULL, 'other'
0000000007-05-000003|2020-01-01|2835, NULL
000000000705000003|2005-03-01|2835, NULL
ROWS
for change in "DELETE FROM annual_report_industry" "TRUNCATE annual_report_industry"; do
  if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "070: the store ran $change"; fi
done
[ "$(sql "SELECT has_any_column_privilege('marketstore', 'annual_report_industry', 'UPDATE')")" = f ] || fail "070: the store may change a column"
[ "$(sql "SET ROLE rig_reader; SELECT string_agg(coalesce(i.sic::text, i.blank), ' ' ORDER BY i.accession) || ' ' || count(i.*) FROM annual_report_industry i")" = "2835 no_code 2" ] ||
  fail "070: rig_reader cannot read it"
# A table of the same name without the key, without a check, or with another in its place, is not taken for this one.
for less in "DROP CONSTRAINT annual_report_industry_pkey" "DROP CONSTRAINT annual_report_industry_sic_check" \
  "DROP CONSTRAINT annual_report_industry_check, ADD CONSTRAINT annual_report_industry_check CHECK (sic < 100000000)"; do
  if out="$( (
    echo "BEGIN; ALTER TABLE public.annual_report_industry $less;"
    cat "$chart/migrations/070_annual_report_industry.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "070: adopted a table after $less"; fi
  grep -qE 'refusing to adopt public.annual_report_industry: without (PRIMARY KEY|CHECK)' <<<"$out" || fail "070: after $less: $out"
done
again070() { (
  echo "BEGIN; $1"
  cat "$chart/migrations/070_annual_report_industry.sql"
  echo "${2:-}"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -tA -d "$db" 2>&1; }
for other in "ALTER COLUMN filed_on DROP NOT NULL" "ALTER COLUMN recorded_at DROP DEFAULT" "ALTER COLUMN cik TYPE integer" "ADD COLUMN more text"; do
  if out="$(again070 "ALTER TABLE public.annual_report_industry $other;")"; then fail "070: adopted a table after $other"; fi
  grep -q 'refusing to adopt public.annual_report_industry: its columns are' <<<"$out" || fail "070: after $other: $out"
done
# Run again it changes no value of any row, and takes back what the two logins had beyond this file's grants.
rows070="$(sql "SELECT count(*) || ' ' || md5(string_agg(i::text, ' ' ORDER BY i.cik, i.accession)) FROM annual_report_industry i")"
out="$(again070 "GRANT TRUNCATE, UPDATE ON public.annual_report_industry TO marketstore, rig_reader;" \
  "SELECT 'has ' || (SELECT count(*) || ' ' || md5(string_agg(i::text, ' ' ORDER BY i.cik, i.accession)) FROM public.annual_report_industry i) || ' ' || string_agg(grantee || ':' || privilege_type, ' ' ORDER BY grantee, privilege_type) FROM information_schema.role_table_grants WHERE table_name = 'annual_report_industry' AND grantee IN ('marketstore', 'rig_reader');")" ||
  fail "070: did not run again: $out"
grep -qx "has $rows070 marketstore:INSERT marketstore:SELECT rig_reader:SELECT" <<<"$out" || fail "070: run again it gives: $out"
sql "DELETE FROM annual_report_industry"
