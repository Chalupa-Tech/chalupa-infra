# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 040
# Rights: marketstore loses INSERT,UPDATE,DELETE on nyse_closures
# Rights: forward_log_writer reads nyse_closures
echo "== the NYSE's closures are a table go-notify's two logins read and neither writes (040)"
closed() { sql "SET ROLE ${2:-notify}; SELECT count(*) FROM nyse_closures WHERE closed_on = '$1'"; }
for role in notify monthly_report; do
  [ "$(closed 2026-12-25 "$role")" = 1 ] || fail "040: $role does not see Christmas 2026 as a closure"
  [ "$(closed 2026-12-28 "$role")" = 0 ] || fail "040: an ordinary Monday is a closure"
  [ "$(closed 2026-12-24 "$role")" = 0 ] || fail "040: a half day is a closure"
  [ "$(sql "SELECT has_table_privilege('$role', 'nyse_closures', 'INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "040: $role can write the closures"
done
# 020's default privileges would give marketstore writes on a new table; 040 takes them back.
[ "$(sql "SELECT has_table_privilege('marketstore', 'nyse_closures', 'INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] ||
  fail "040: marketstore can write the closures"
echo "== 040 refuses a calendar table an application role made"
sql "DROP VIEW price_series_stopped, simple_list_v; DROP TABLE nyse_closures" # the views of 078 and 083 read it, so those run again too
sql "SET ROLE papertrader; CREATE TABLE public.nyse_closures (closed_on date PRIMARY KEY)"
sql "DELETE FROM migrations.schema_migrations WHERE name IN ('040_nyse_closures.sql', '078_price_gaps.sql', '083_simple_list.sql')"
if out="$(migrate 2>&1)"; then fail "040 adopted papertrader's table: $out"; fi
grep -q 'is not a table this migration made' <<<"$out" || fail "040 failed for another reason: $out"
sql "DROP TABLE nyse_closures"
out="$(migrate 2>&1)" || fail "040 did not apply again: $out"
