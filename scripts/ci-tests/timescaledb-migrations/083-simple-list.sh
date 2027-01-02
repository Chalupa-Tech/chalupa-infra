# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 083
# Rights: marketstore loses ALL on simple_list_names simple_list_v
# Rights: grafana loses SELECT on simple_list_names simple_list_v
# Rights: forward_log_writer inserts into simple_list_names
# Rights: grafana_schwab_ddowell reads simple_list_v
echo "== a month's simple list (083): names and places alone, written whole and once by the log's writer, and shown by the page's login"
[ "$(sql "SELECT count(*) FROM simple_list_names")" = 0 ] || fail "083: names in the migration"
[ "$(sql "SELECT string_agg(attname, ' ' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'simple_list_names'::regclass AND attnum > 0 AND NOT attisdropped")" \
  = "list period ranked_on made_at place symbol held fingerprint recorded_at" ] || fail "083: another column: a figure of licensed data may not be here"
hash083="$(printf 'ab%.0s' {1..32})"
# The values of a row, each of which a case below may replace: list period ranked_on made_at place symbol held fingerprint.
row083() { # [column=value ...]
  local list="'three_ideas'" period="'2027-01'" ranked_on="'2026-12-31'" made_at="'2027-01-01 22:08+00'" place=1 symbol="'AAA'" held=3 fingerprint="'$hash083'" over
  for over in "$@"; do local "${over%%=*}"="${over#*=}"; done
  echo "INSERT INTO simple_list_names (list, period, ranked_on, made_at, place, symbol, held, fingerprint) VALUES ($list, $period, $ranked_on, $made_at, $place, $symbol, $held, $fingerprint);"
}
list083() {
  row083 "$@"
  row083 place=2 "symbol='BRK.B'" "$@"
  row083 place=3 "symbol='CCC'" "$@"
}
now083="SET CONSTRAINTS ALL IMMEDIATE"
past083="ALTER TABLE simple_list_names DROP CONSTRAINT IF EXISTS simple_list_names_check1" # made_at <= recorded_at, for the cases whose day is to come
[ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'simple_list_names'::regclass AND conname = 'simple_list_names_check1'")" = "CHECK ((made_at <= recorded_at))" ] ||
  fail "083: simple_list_names_check1 is another rule"
[ "$(fw "BEGIN; $(list083 "made_at=now()"); $now083; RESET ROLE; SELECT string_agg(place || symbol, ' ' ORDER BY place) FROM simple_list_names; ROLLBACK")" = "1AAA 2BRK.B 3CCC" ] || fail "083: a whole list is refused"
[ "$(fw "BEGIN; $(list083 "made_at=now()"); $(list083 "made_at=now()" "period='2026-12'" "ranked_on='2026-11-30'"); $now083; SELECT count(*) FROM simple_list_names; ROLLBACK")" = 6 ] || fail "083: a second month is refused"
whole083="a list is written whole"
fw_refused "BEGIN; $(row083 "made_at=now()"); $(row083 "made_at=now()" place=3 "symbol='CCC'"); $now083; COMMIT" "083: a list with a gap" "$whole083"
fw_refused "BEGIN; $(list083 "made_at=now()" held=4); $now083; COMMIT" "083: three names of four" "$whole083"
fw_refused "BEGIN; $(row083 "made_at=now()" held=2); $(row083 "made_at=now()" held=3 place=2 "symbol='BBB'"); $(row083 "made_at=now()" held=3 place=3 "symbol='CCC'"); $now083; COMMIT" "083: two lengths" "$whole083"
fw_refused "BEGIN; $(row083 "made_at=now()" held=2); $(row083 "made_at=now()" held=2 place=2 "symbol='BBB'" "fingerprint='${hash083//a/c}'"); $now083; COMMIT" "083: two fingerprints" "$whole083"
fw_refused "BEGIN; $(row083 "made_at=now()" held=2); $(row083 "made_at=now() - INTERVAL '1 hour'" held=2 place=2 "symbol='BBB'"); $now083; COMMIT" "083: made at two times" "$whole083"
fw_refused "BEGIN; $(row083 "made_at=now()" held=2); $(row083 "made_at=now()" held=2 place=2 "symbol='BBB'" "ranked_on='2026-12-30'"); $now083; COMMIT" "083: made of two days" "$whole083"
fw_refused "BEGIN; $(row083 "made_at=now()" held=2); $(row083 "made_at=now()" held=2 place=2); COMMIT" "083: a symbol twice" "duplicate key"
fw_refused "BEGIN; $(row083 "made_at=now()" held=2); $(row083 "made_at=now()" held=2 "symbol='BBB'"); COMMIT" "083: a place twice" "duplicate key"
# The first and the last day a list of the month may be made from, each allowed: one day further is below.
for day083 in 2026-12-22 2026-12-31; do
  [ "$(fw "BEGIN; $(row083 "made_at=now()" held=1 "ranked_on='$day083'") $now083; SELECT count(*) FROM simple_list_names; ROLLBACK")" = 1 ] || fail "083: a list made from $day083 is refused"
done
for bad083 in "list='another'" "ranked_on='-infinity'" "period='2027-13'" "period='2027-1'" "ranked_on='2027-01-01'" "ranked_on='2026-12-21'" "ranked_on='infinity'" "place=0" "place=4" "symbol='aaa'" "symbol='AAA 1.5'" "symbol=''" \
  "held=0" "held=501" "fingerprint='ab'" "fingerprint='${hash083//a/A}'" "made_at=now() + INTERVAL '1 second'" "made_at='infinity'"; do
  fw_refused "$(row083 "made_at=now()" held=1 "$bad083")" "083: a row with $bad083" "check constraint"
done
# Only a list the log no longer took: for January 2027 that is from January 1, a Friday and a holiday, at 9:30 in New York.
[ "$(fw "BEGIN; $(row083 held=1 "made_at='2027-01-01 09:30-05'") $now083; SELECT count(*) FROM simple_list_names; ROLLBACK")" = 1 ] || fail "083: a list made as the log closed is refused"
fw_refused "$(row083 held=1 "made_at='2027-01-01 09:29:59-05'")" "083: a list the log would have taken" "belongs in the log"
for none083 in list period ranked_on made_at place symbol held fingerprint; do
  fw_refused "$(row083 "made_at=now()" held=1 "$none083=NULL")" "083: a row without its $none083" "not-null constraint"
done
fw_refused "INSERT INTO simple_list_names VALUES ('three_ideas', '2027-01', '2026-12-31', now() - INTERVAL '2 days', 1, 'AAA', 1, '$hash083', now() - INTERVAL '1 day')" "083: an earlier time" "own time"
fw "$(list083 "made_at=now() - INTERVAL '1 minute'")"
[ "$(sql "SELECT count(*) FROM simple_list_names")" = 3 ] || fail "083: a list is not kept"
# The month is there: neither the list again, nor a name more.
fw_refused "$(list083 "made_at=now()")" "083: a list twice" "the month has its list"
# A name that is on it and one that is not are refused alike, or the writer could ask for each name in turn.
for name083 in AAA DDD; do
  fw_refused "$(row083 "made_at=now()" place=4 held=4 "symbol='$name083'")" "083: $name083 added later" "the month has its list"
  for level083 in "REPEATABLE READ" SERIALIZABLE; do
    fw_refused "BEGIN ISOLATION LEVEL $level083; $(row083 "made_at=now()" place=4 held=4 "symbol='$name083'") COMMIT" "083: $name083 at $level083" "written at read committed"
  done
done
for change in "UPDATE simple_list_names SET symbol = 'ZZZ'" "DELETE FROM simple_list_names" "TRUNCATE simple_list_names"; do
  fw_refused "$change" "083: $change by the writer" "permission denied"
  if out="$(sql "$change" 2>&1)"; then fail "083: the owner ran $change"; fi
  grep -q "insert-only" <<<"$out" || fail "083: $change failed otherwise: $out"
done
if out="$(sql "BEGIN; GRANT INSERT ON simple_list_names TO marketstore; SET LOCAL ROLE marketstore; $(row083 "made_at=now()" "period='2027-02'" "ranked_on='2027-01-29'" held=1) ROLLBACK" 2>&1)"; then fail "083: the store wrote a list"; fi
grep -q "is written only by forward_log_writer" <<<"$out" || fail "083: the store was refused for another reason: $out"
# The writer's login is the ranking rig's too: it sees that a month is there, and no name.
[ "$(fw "SELECT count(DISTINCT fingerprint) FROM simple_list_names WHERE list = 'three_ideas' AND period = '2027-01'")" = 1 ] || fail "083: the writer cannot see that a month is there"
fw_refused "SELECT symbol FROM simple_list_names" "083: a name read by the writer" "permission denied"
fw_refused "SELECT symbol FROM simple_list_v" "083: a name read by the writer through the view" "permission denied"
for role in marketstore grafana monthly_report rig_reader; do # no message may name it, and nothing ranks with it
  for t in simple_list_names simple_list_v; do
    [ "$(sql "SELECT has_any_column_privilege('$role', '$t', 'SELECT, INSERT, UPDATE') OR has_table_privilege('$role', '$t', 'DELETE, TRUNCATE')")" = f ] || fail "083: $role has a right on $t"
  done
done
[ "$(sql "SELECT has_table_privilege('grafana_schwab_ddowell', 'simple_list_names', 'SELECT')")" = f ] || fail "083: the page's login reads the table itself"
# The company is the one that had the symbol on the day of the list, whoever has it now; its name is cut as 068 cuts it.
company083="INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for) SELECT n, 'common', '2026-12-08', '00000000-0000-0000-0000-000000000083', 'new_symbol' FROM unnest(ARRAY['Then Co. - Common Stock', 'Now Co. Common Stock', 'Later Inc. Class A Common Stock']) n;
  INSERT INTO security_symbols (security_id, source, symbol, valid_from, valid_to)
    SELECT y.security_id, 'listing', v.symbol, v.since, v.until FROM (VALUES ('Then%', 'AAA', DATE '2026-12-08', DATE '2026-12-31'), ('Now%', 'AAA', DATE '2027-01-01', NULL::date), ('Later%', 'CCC', DATE '2026-12-31', NULL)) v(who, symbol, since, until)
      JOIN securities y ON y.first_run_id = '00000000-0000-0000-0000-000000000083' AND y.name LIKE v.who;"
got083="$(sql "BEGIN; DELETE FROM security_symbols WHERE source = 'listing' AND symbol IN ('AAA', 'BRK.B', 'CCC'); $company083
  SET LOCAL ROLE grafana_schwab_ddowell; SELECT string_agg(concat_ws('|', place, symbol, coalesce(company, '-')), ',' ORDER BY place) FROM simple_list_v WHERE period = '2027-01'; ROLLBACK")"
[ "$got083" = "1|AAA|Then Co.,2|BRK.B|-,3|CCC|Later Inc." ] || fail "083: the companies: $got083"
# Made before the month's first session opened: January 4, 2027, a Monday, at 9:30 in New York; February 1, a Monday too.
while IFS='|' read -r period083 day083 made083 want083; do
  got083="$(sql "BEGIN; ALTER TABLE simple_list_names DISABLE TRIGGER USER; $past083; TRUNCATE simple_list_names;
    $(row083 "period='$period083'" "ranked_on='$day083'" "made_at='$made083'" held=1) SELECT before_trading FROM simple_list_v; ROLLBACK")"
  [ "$got083" = "$want083" ] || fail "083: a list of $period083 made at $made083 is before trading: $got083"
done <<'MADE'
2027-01|2026-12-31|2027-01-01 15:08-07|t
2027-01|2026-12-31|2027-01-04 09:29:59-05|t
2027-01|2026-12-31|2027-01-04 09:30-05|f
2027-01|2026-12-30|2027-01-01 15:08-07|t
2027-02|2027-01-29|2027-02-01 09:29:59-05|t
2027-02|2027-01-29|2027-02-01 09:30-05|f
2030-12|2030-11-29|2030-12-02 09:29:59-05|t
2031-01|2030-12-31|2031-01-01 15:08-07|
MADE
[ "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE (FUNCTION|VIEW)|LOCK TABLE|CREATE TRIGGER|CREATE CONSTRAINT TRIGGER|REVOKE ALL|GRANT SELECT)|refusing to adopt" \
  "$chart/migrations/083_simple_list.sql" | uniq | paste -sd ',' -)" \
  = "CREATE TABLE,CREATE OR REPLACE FUNCTION,CREATE OR REPLACE VIEW,LOCK TABLE,refusing to adopt,CREATE TRIGGER,CREATE CONSTRAINT TRIGGER,REVOKE ALL,GRANT SELECT" ] ||
  fail "083: ownership is not asked between making the objects and using them" # as 066's
for theirs in "TABLE simple_list_names" "VIEW simple_list_v" "FUNCTION simple_list_names_guard()" "FUNCTION simple_list_names_whole()"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/083_simple_list.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "083: adopts the store's $theirs"; fi
  grep -q '083: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "083: $theirs: $out"
done
# A lost ledger runs 083 again over its own rows.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '083'"
out="$(migrate 2>&1)" || fail "083 re-run: $out"
[ "$(sql "SELECT count(*) FROM simple_list_names")" = 3 ] || fail "083 re-run changed the rows"
# A month that has a simple list and no ranking is in the page's list of months.
months083="$(python3 -I -c 'import json, sys; print(next(v["query"] for v in json.load(open(sys.argv[1]))["templating"]["list"] if v["name"] == "period"))' "$chart/../../../platform/observability/files/private-orgs/monthly-ranking.json")"
got083="$(sql "BEGIN; ALTER TABLE simple_list_names DISABLE TRIGGER USER; $(row083 "period='2026-12'" "ranked_on='2026-11-30'" held=1) SET LOCAL ROLE grafana_schwab_ddowell; $months083; ROLLBACK")"
grep -qxF '2026-12' <<<"$got083" || fail "083: the page does not offer a month with a simple list alone: $got083"
# The page's own queries, with a list and without one.
{
  echo "SET ROLE grafana_schwab_ddowell;"
  page_sql 2027-01
  page_sql 2099-09
} >"$work/page083.sql"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page083.sql" >"$work/page083" || fail "083: a query of the page fails"
[ "$(grep -cE "^Made on .*, after trading in the month had begun, from prices up to December 31, 2026\. It came after the permanent record's own deadline, so it is not in that record\.$|^Made on .*, before the month's first trading, from prices up to December 31, 2026\. It came after the permanent record's own deadline, so it is not in that record\.$" "$work/page083")" = 1 ] ||
  fail "083: when the list was made: $(grep 'Made on' "$work/page083")"
grep -qE '^2\|BRK\.B\|' "$work/page083" || fail "083: the page's list: $(cat "$work/page083")"
sql "BEGIN; ALTER TABLE simple_list_names DISABLE TRIGGER USER; DELETE FROM simple_list_names; ALTER TABLE simple_list_names ENABLE TRIGGER USER; COMMIT"
