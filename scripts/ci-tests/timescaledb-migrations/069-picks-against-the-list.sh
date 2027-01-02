# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 069
# Rights: marketstore loses ALL on forward_log_against_list forward_log_against_list_v forward_log_page_against_list_v
# Rights: grafana loses SELECT on forward_log_against_list forward_log_against_list_v forward_log_page_against_list_v
# Rights: forward_log_writer adds to forward_log_against_list
# Rights: grafana_schwab_ddowell reads forward_log_against_list_v forward_log_page_against_list_v
echo "== the picks against the whole list (069): added once each by the log's writer, when they have come due, and averaged for the page"
[ "$(sql "SELECT count(*) FROM forward_log_against_list")" = 0 ] || fail "069: figures in the migration"
a69() { # period model_id months models picks picks_stopped listed listed_stopped picks_return list_return [recorded_at]
  echo "INSERT INTO forward_log_against_list (period, book, model_id, months, models, picks, picks_stopped, stopped, listed, listed_stopped, picks_return, list_return, code_sha, recorded_at)
        VALUES ('$1', 'contribution', '$2', $3, $4, $5, $6, ${names69:-ARRAY(SELECT 'S' || i FROM generate_series(1, $6) i)}, $7, $8, $9, ${10}, 'c0de', ${11:-now()})"
}
view69="SELECT string_agg(concat_ws('|', model, coalesce(horizon_months::text, '-'), months_held, coalesce(round(picks_return, 4)::text, '-'), coalesce(round(list_return, 4)::text, '-'), coalesce(round(points, 2)::text, '-'), months_behind, picks_stopped, listed_stopped), ',' ORDER BY model, horizon_months, months_held) FROM forward_log_against_list_v"
is69() { [ "$2" = "$3" ] || fail "069: $1: $2"; }
is69 "before any result" "$(page "$view69")" "all|-|1|-|-|-|0|0|0,all|-|3|-|-|-|0|0|0,all|-|12|-|-|-|0|0|0,all|-|36|-|-|-|0|0|0,elastic_net|12|1|-|-|-|0|0|0,elastic_net|12|3|-|-|-|0|0|0,elastic_net|12|12|-|-|-|0|0|0,elastic_net|12|36|-|-|-|0|0|0,lightgbm|1|1|-|-|-|0|0|0,lightgbm|1|3|-|-|-|0|0|0,lightgbm|1|12|-|-|-|0|0|0,lightgbm|1|36|-|-|-|0|0|0"
last69="$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York' - INTERVAL '1 month', 'YYYY-MM')")"
this69="$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM')")"
fw_refused "$(a69 2099-01 m1 1 1 1 0 1 0 0.1 0.1)" "069: a month still to come" "have not been held 1 months"
fw_refused "$(a69 "$this69" all 2 1 1 0 1 0 0.1 0.1)" "069: two months of a month that has begun" "have not been held 2 months"
fw_refused "$(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1)" "069: a month the log has no entry of" "the log has no entry of all"
fw_refused "$(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1 "now() - INTERVAL '1 day'")" "069: an earlier time" "own time"
# An entry of a month gone by cannot be made here through the log's own guards, so they are off for these transactions alone.
gone69="ALTER TABLE forward_log_entries DISABLE TRIGGER USER; ALTER TABLE forward_log_lines DISABLE TRIGGER USER; $(entry "$E66" "$last69" contribution "'m69'" 12 NULL "$head66" "$(hx c6)"); $(line "$E66" 1 S1 10 "$r0"); $(line "$E66" 2 S2 10 "$r0"); SET LOCAL ROLE forward_log_writer"
is69 "a month that has come due" "$(sql "BEGIN; $gone69; $(a69 "$last69" m69 1 1 1 0 2 1 -1 0.1); $(a69 "$last69" all 1 4 1 1 1 1 0.1 -1); SELECT count(*) FROM forward_log_against_list; ROLLBACK")" 2
bad69() { # what, expected error text, statements
  if out="$(sql "BEGIN; $gone69; $3; ROLLBACK" 2>&1)"; then fail "069: $1 was accepted"; fi
  grep -q "$2" <<<"$out" || fail "069: $1: wrong failure: $out"
}
bad69 "a model the month has no entry of" "the log has no entry of m70" "$(a69 "$last69" m70 1 1 1 0 1 0 0.1 0.1)"
bad69 "a result twice" "duplicate key" "$(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1)"
bad69of="$(
  names69="ARRAY['S1', 'S2']"
  a69 "$last69" all 1 1 5 1 5 1 0.1 0.1
)"
bad69 "two names for one that stopped" "check constraint" "$bad69of"
bad69 "a name that is null" "named twice, or was not picked" "$(
  names69="ARRAY[NULL]::text[]"
  a69 "$last69" all 1 1 5 1 5 1 0.1 0.1
)"
bad69 "a stopped pick named twice" "named twice, or was not picked" "$(
  names69="ARRAY['S1', 'S1']"
  a69 "$last69" all 1 1 5 2 5 2 0.1 0.1
)"
bad69 "a stopped stock that was not picked" "named twice, or was not picked" "$(
  names69="ARRAY['S3']"
  a69 "$last69" m69 1 1 5 1 5 1 0.1 0.1
)"
# A list made of licensed data beside the month's model: no result of its own, and its stocks are no picks of ours.
apart69="ALTER TABLE forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_derived; ${gone69%SET LOCAL ROLE forward_log_writer}"
apart69+="$(entry 20000000-0000-0000-0000-000000000691 "$last69" contribution "'sharadar-ideas'" 12 NULL "$(hx c6)" "$(hx c7)" "" "'sharadar_ideas', false, ARRAY['split_special'], 101"); $(line 20000000-0000-0000-0000-000000000691 1 S9 10 "$r0"); SET LOCAL ROLE forward_log_writer"
gone69="$apart69" bad69 "a result of a list made of licensed data" "the log has no entry of sharadar-ideas" "$(a69 "$last69" sharadar-ideas 1 1 1 0 1 0 0.1 0.1)"
gone69="$apart69" bad69 "a stopped stock that such a list alone has" "named twice, or was not picked" "$(
  names69="ARRAY['S9']"
  a69 "$last69" all 1 1 5 1 5 1 0.1 0.1
)"
# A month is over at the close of its last session, whatever weekend or closure follows it.
is69 "last sessions" "$(fw "SELECT string_agg(forward_log_last_session(d)::text, ' ' ORDER BY d) FROM unnest(ARRAY['2024-03-05', '2026-12-31', '2027-01-01', '2027-05-31', '2028-02-10']::date[]) d")" "2024-03-28 2026-12-31 2027-01-29 2027-05-28 2028-02-29"
ends69() { echo "CREATE OR REPLACE FUNCTION public.forward_log_last_session(of_day date) RETURNS date LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS 'SELECT CASE WHEN of_day = to_date(''$last69'', ''YYYY-MM'') THEN (now() AT TIME ZONE ''America/New_York'' - TIME ''16:00'')::date + $1 END'"; }
is69 "a month whose last session has closed" "$(sql "BEGIN; $(ends69 0); $gone69; $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); SELECT count(*) FROM forward_log_against_list; ROLLBACK")" 1
if out="$(sql "BEGIN; $(ends69 1); $gone69; $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); ROLLBACK" 2>&1)"; then fail "069: a month whose last session has not closed"; fi
grep -q "have not been held 1 months" <<<"$out" || fail "069: a month not over failed otherwise: $out"
bad69 "two models under one name" "check constraint" "$(a69 "$last69" m69 1 2 1 0 1 0 0.1 0.1)"
for row69 in "1 0 0 1 0 0.1 0.1" "1 1 2 2 2 0.1 0.1" "1 2 0 1 0 0.1 0.1" "1 1 1 2 0 0.1 0.1" "1 1 0 2 3 0.1 0.1" "0 1 0 1 0 0.1 0.1" "1 1 0 1 0 -1.1 0.1" "1 1 0 1 0 0.1 -1.1" \
  "1 1 0 1 0 'NaN' 0.1" "1 1 0 1 0 0.1 'NaN'" "1 1 0 1 0 'Infinity' 0.1" "1 1 0 1 0 0.1 'Infinity'"; do
  read -r -a of69 <<<"$row69"
  bad69 "a row of $row69" "check constraint" "$(a69 "$last69" all 1 "${of69[@]}")"
done
if out="$(sql "BEGIN; ALTER TABLE forward_log_against_list DISABLE TRIGGER guard; $(a69 2099-01 all 37 1 1 0 1 0 0.1 0.1); ROLLBACK" 2>&1)"; then fail "069: 37 months"; fi
grep -q "check constraint" <<<"$out" || fail "069: 37 months failed otherwise: $out"
if out="$(sql "BEGIN; GRANT INSERT ON forward_log_against_list TO marketstore; SET LOCAL ROLE marketstore; $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); ROLLBACK" 2>&1)"; then fail "069: the store wrote a result"; fi
grep -q "is written only by forward_log_writer" <<<"$out" || fail "069: the store was refused for another reason: $out"
for change in "UPDATE forward_log_against_list SET picks_return = 0" "DELETE FROM forward_log_against_list" "TRUNCATE forward_log_against_list"; do
  fw_refused "$change" "069: $change by the writer" "permission denied"
  if out="$(sql "$change" 2>&1)"; then fail "069: the owner ran $change"; fi
  grep -q "insert-only" <<<"$out" || fail "069: $change failed otherwise: $out"
done
act69() { echo "INSERT INTO corporate_actions (source, symbol, action, effective_date, amount, known_at, row_hash) VALUES ('manual', '$1', '$2', '$3', 1, now(), sha256('$1$2$3'))"; }
# A month counts once; m3 took m1's place and goes on with its record; what is held two months has no line.
some69="ALTER TABLE forward_log_against_list DISABLE TRIGGER guard; $(a69 2099-01 all 1 1 10 1 100 5 0.10 0.05); $(a69 2099-04 all 1 1 10 0 100 2 0.02 0.05); $(a69 2099-01 all 2 1 10 1 100 5 9 9);
  $(a69 2099-01 m1 1 1 10 1 100 5 0.10 0.05); $(a69 2099-03 m3 1 1 10 2 100 5 0.30 0.05); $(a69 2099-01 m1 12 1 10 3 100 9 0.40 0.50); $(act69 S1 delisting 2099-01-20);
  $(act69 S1 merger 2099-01-20); $(act69 S2 delisting 2099-04-10); $(act69 S3 merger 2100-02-01); $(act69 S3 merger 2098-12-24)"
is69 "averages" "$(sql "BEGIN; $some69; SET LOCAL ROLE grafana_schwab_ddowell; $view69 WHERE months_behind > 0; ROLLBACK")" \
  "all|-|1|0.0600|0.0500|1.00|2|1|7,elastic_net|12|1|0.2000|0.0500|15.00|2|3|10,elastic_net|12|12|0.4000|0.5000|-10.00|1|3|9"
# How a stopped pick ended is the operator's last word on it, for a day while it was held: S1 was taken over in January and is not known of from March, S3's days are both outside.
is69 "how the stopped picks ended" "$(sql "BEGIN; $some69; SET LOCAL ROLE grafana_schwab_ddowell; SELECT string_agg(concat_ws('|', model, months_held, picks, picks_stopped, picks_taken_over, picks_failed, listed, listed_stopped), ',' ORDER BY model, months_held)
  FROM forward_log_against_list_v WHERE months_behind > 0; ROLLBACK")" "all|1|20|1|1|0|200|7,elastic_net|1|20|3|1|1|200|10,elastic_net|12|10|3|1|1|100|9"
# The page's own queries: these averages, and a month of two models and the mix after a month of as many.
F69=20000000-0000-0000-0000-000000000069 G69=20000000-0000-0000-0000-00000000006a H69=20000000-0000-0000-0000-00000000006b I69=20000000-0000-0000-0000-00000000006c
{
  echo "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $some69; $(out67 1 36 "0.11, 0.05, 0, 0"); $(out67 5 36 "0.15, 0.27, 0, 0"); $three66;
    $(entry "$I69" 2099-09 contribution "'m68'" 1 NULL "$(hx c6)" "$(hx c7)" "" "'lightgbm', false, ARRAY['split_special'], 2"); $(line "$I69" 1 BBB 10 "$r0"); $(ranking "$I69" BBB 1);
    $(entry "$F69" 2099-10 contribution "'m69'" 12 NULL "$(hx c7)" "$(hx d1)"); $(line "$F69" 1 AAA 10 "$r0"); $(line "$F69" 2 CCC 10 "$r0"); $(ranking "$F69" AAA 1); $(ranking "$F69" CCC 2);
    $(entry "$G69" 2099-10 contribution "'m70'" 1 NULL "$(hx d1)" "$(hx d2)" "" "'lightgbm', false, ARRAY['split_special'], 2"); $(line "$G69" 1 AAA 10 "$r0"); $(ranking "$G69" AAA 1);
    $(panels="$mixdef" entry "$H69" 2099-10 contribution "$mix" NULL NULL "$(hx d2)" "$(hx d3)" "" "'equal_weight_mix', false, ARRAY['split_special'], 3"); $(line "$H69" 1 DDD 10 "$r0"); $(ranking "$H69" DDD 1);
    $(of66 "$F69" "$two" 0.1 NULL); $(name66 "$F69" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one', 'two'], 'x'"); $(name66 "$F69" CCC "1, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['three'], NULL");
    SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-10
  echo "ROLLBACK;"
} >"$work/page069.sql"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page069.sql" >"$work/page069" || fail "069: a query of the page fails"
while IFS= read -r want69; do
  [ "$(grep -cxF -- "$want69" "$work/page069")" = 1 ] || fail "069: the page does not say once: $want69: $(cat "$work/page069")"
done <<'ROWS'
1 stock
Simple model, 1 year ahead|1 of its 2 mainly because: one
Tree model, 1 month ahead|no reasons recorded
AAA||2 of 2|one|x|bumpiest||No check on record
CCC||1 of 2|three||calmest|new|No check on record
ROWS
grep -qE '^Live\|1 month later\|0\.0600*\|0\.0500*\|1\.00*\|2\|1 of 20 picks; 7 of 200 on the list\|taken over: 1, failed: 0, not known: 0$' "$work/page069" || fail "069: the page's record: $(cat "$work/page069")"
grep -qxF 'Live|3 years later||||0||' "$work/page069" || fail "069: an age nothing has reached: $(cat "$work/page069")"
grep -qE '^Simple model, 1 year ahead\|Live\|1 month later\|0\.2000*\|0\.0500*\|15\.00*\|2\|3 of 20 picks; 10 of 200 on the list\|taken over: 1, failed: 1, not known: 1$' "$work/page069" || fail "069: a model's record: $(cat "$work/page069")"
[ "$(grep -cE '^(Simple|Tree) model, 1 (year|month) ahead\|Live\|[13]+2? (month|months|year|years) later\|' "$work/page069")" = 8 ] || fail "069: two models at four ages each: $(cat "$work/page069")"
grep -qE '^Among the calmest\|0\.110*\|0\.050*$' "$work/page069" || fail "069: the risk of the calmest: $(cat "$work/page069")"
grep -qE '^All stocks\|0\.130*\|0\.160*$' "$work/page069" || fail "069: the risk of all stocks: $(cat "$work/page069")"
{
  echo "BEGIN; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 1999-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "069: a query of the page fails for an empty month"
grep -qxF '0 stocks' "$work/page069" || fail "069: an empty month: $(cat "$work/page069")"
if grep -q '^All stocks' "$work/page069"; then fail "069: a risk line without any history"; fi
{
  echo "BEGIN; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "069: a query of the page fails for the first month"
grep -qxF 'AAA||1 of 1|a phrase|another|bumpiest||No check on record' "$work/page069" || fail "069: the first month's pick: $(cat "$work/page069")"
if grep -q 'added later' "$work/page069"; then fail "069: reasons of the recording run said to be added later"; fi
# What the check of a pick found, what is open and of which day it is stand beside the pick, and a takeover in the table above too (082).
{
  echo "BEGIN; INSERT INTO derived.pick_checks (run_id, period, ranked_on, ranking_read_at, symbol, second_source, being_bought, found, still_open, headlines_unread, answers_known, code_version, checked_at)
    VALUES ('00000000-0000-0000-0000-000000000082', '2099-01', '2098-12-31', '2099-01-01 02:00+00', 'AAA', 'agrees', true, '{Agreed to be bought,slow}', '{unread}', 1, 0, 'unknown', '2099-01-02 02:00+00'); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "082: a query of the page fails for a checked month"
grep -qxF 'AAA||1 of 1|a phrase|another|bumpiest||Not fully checked (as of January 1). Found: Agreed to be bought; slow. Still open: unread' "$work/page069" || fail "082: the check beside the pick: $(cat "$work/page069")"
grep -qxF 'AAA||1|Agreed to be bought; slow|January 1' "$work/page069" || fail "082: the takeover: $(cat "$work/page069")"
{
  echo "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-09-01 12:00:00-04');
    $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], NULL"); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-09
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "069: a query of the page fails for late reasons"
grep -qxF "**This month's reasons were added later,** on September 1, 2099, from the prices the ranking was made with. The picks did not change." "$work/page069" || fail "069: late reasons are not said to be: $(cat "$work/page069")"
for role in marketstore grafana monthly_report rig_reader; do
  for t in forward_log_against_list forward_log_against_list_v; do
    is69 "$role on $t" "$(sql "SELECT has_table_privilege('$role', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
  done
done
is69 "the page's login on the table" "$(sql "SELECT has_table_privilege('grafana_schwab_ddowell', 'forward_log_against_list', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
is69 "the order of the ownership check" "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE TRIGGER|CREATE OR REPLACE VIEW|REVOKE ALL|GRANT SELECT)|refusing to adopt" \
  "$chart/migrations/069_forward_log_against_list.sql" | uniq | paste -sd ',' -)" \
  "CREATE TABLE,CREATE OR REPLACE FUNCTION,CREATE OR REPLACE VIEW,LOCK TABLE,refusing to adopt,CREATE TRIGGER,REVOKE ALL,GRANT SELECT" # as 066's
for theirs in "TABLE forward_log_against_list" "FUNCTION forward_log_against_list_guard()" "FUNCTION forward_log_last_session(date)" "VIEW forward_log_against_list_v"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/069_forward_log_against_list.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "069: adopts the store's $theirs"; fi
  grep -q '069: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "069: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '069'"
out="$(migrate 2>&1)" || fail "069 re-run: $out"
