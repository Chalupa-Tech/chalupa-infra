# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 073
# Rights: marketstore loses ALL on forward_log_chance forward_log_chance_v forward_log_final_test forward_log_final_test_v forward_log_past_against_list
# Rights: grafana loses SELECT on forward_log_chance forward_log_chance_v forward_log_final_test forward_log_final_test_v forward_log_past_against_list
# Rights: forward_log_writer adds to forward_log_chance forward_log_final_test forward_log_past_against_list
# Rights: grafana_schwab_ddowell reads forward_log_chance_v forward_log_final_test_v
echo "== the past beside it, and where the final test stands (073): written by the log's writer, and no word of either in the migration"
is73() { [ "$2" = "$3" ] || fail "073: $1: $2"; }
is73 "figures in the migration" "$(sql "SELECT (SELECT count(*) FROM forward_log_past_against_list) + (SELECT count(*) FROM forward_log_final_test) + (SELECT count(*) FROM forward_log_chance)")" 0
day73="TIMESTAMPTZ '2026-12-31 12:00:00+00'"
set73() { # [source] [when it was made] [the return of the picks]
  echo "INSERT INTO forward_log_past_against_list (source, made_at, model, horizon_months, months_held, first_month, last_month, months_behind, picks_return, list_return, picks_stopped, listed_stopped, picks_taken_over, picks_failed)
        SELECT '${1:-a}', ${2:-$day73}, m, h, k, '2006-12', '2018-12', 145, ${3:-0.05}, 0.09, 0.2, 0.05, 0.5, 0.125 FROM (VALUES ('all', 0), ('elastic_net', 1), ('elastic_net', 12), ('lightgbm', 1), ('lightgbm', 12)) x (m, h), unnest(ARRAY[1, 3, 12, 36]) k"
}
now73="SET CONSTRAINTS ALL IMMEDIATE"
is73 "a whole result" "$(fw "BEGIN; $(set73); $now73; SELECT count(*) FROM forward_log_past_against_list; ROLLBACK")" 20
fw_refused "BEGIN; $(set73) LIMIT 19; $now73; COMMIT" "073: nineteen rows of twenty" "at 1, 3, 12 and 36 months"
fw_refused "BEGIN; $(set73) WHERE m <> 'all'; $now73; COMMIT" "073: a result without all the models together" "at 1, 3, 12 and 36 months"
fw_refused "BEGIN; $(set73) WHERE m = 'all'; $now73; COMMIT" "073: a result without any model by itself" "every model of the results before it"
fw_refused "BEGIN; $(set73); $now73; $(set73 b) WHERE (m, h) <> ('lightgbm', 12); COMMIT" "073: a result that lost a model" "every model of the results before it"
fw_refused "BEGIN; $(set73 a "$day73 - k * INTERVAL '1 day'"); $now73; COMMIT" "073: a result made at four times" "all made at one time"
fw_refused "$(set73 a "now() + INTERVAL '1 second'")" "073: a result made later" "check constraint"
fw_refused "$(set73 a "'infinity'")" "073: a result made at no time" "check constraint"
fw_refused "BEGIN; $(set73); $(set73); COMMIT" "073: a result twice" "duplicate key"
row73() { echo "INSERT INTO forward_log_past_against_list (source, made_at, model, horizon_months, months_held, first_month, last_month, months_behind, picks_return, list_return, picks_stopped, listed_stopped, picks_taken_over, picks_failed, recorded_at) VALUES ($1, ${2:-now()})"; }
fw_refused "$(row73 "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "now() - INTERVAL '1 day'")" "073: an earlier time" "own time"
for bad73 in "' ', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 12, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'lightgbm', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 6, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2019-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-13', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 0, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, -1.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 'NaN', 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 1.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, -0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, NULL" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.6, 0.5" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 1.1"; do
  fw_refused "$(row73 "$bad73")" "073: a row of $bad73" "check constraint"
done
# The page's table: the past alone, then beside the live months, until a live year is there; of two past results the one made last, whichever was copied last.
page73="SELECT string_agg(concat_ws('|', part, months_held, round(picks_return, 2), round(points, 1), months_behind), ',' ORDER BY part DESC, months_held) FROM forward_log_page_against_list_v WHERE model = 'all'"
is73 "nothing of either" "$(page "SELECT count(*) || '|' || string_agg(DISTINCT part, ',') || '|' || max(months_behind) FROM forward_log_page_against_list_v")" "12|live|0"
is73 "the past alone, the one made last" "$(sql "BEGIN; $(set73 b "$day73 + INTERVAL '1 hour'" 0.07); $(set73 a); SET LOCAL ROLE grafana_schwab_ddowell; $page73; ROLLBACK")" "past|1|0.07|-2.0|145,past|3|0.07|-2.0|145,past|12|0.07|-2.0|145,past|36|0.07|-2.0|145"
live73="ALTER TABLE forward_log_against_list DISABLE TRIGGER guard; $(a69 2099-01 all 1 1 10 1 100 5 0.10 0.05); $(a69 2099-01 m1 12 1 10 1 100 5 0.10 0.05)"
is73 "the past beside a live month" "$(sql "BEGIN; $(set73); $live73; SET LOCAL ROLE grafana_schwab_ddowell; $page73; ROLLBACK")" "past|1|0.05|-4.0|145,past|3|0.05|-4.0|145,past|12|0.05|-4.0|145,past|36|0.05|-4.0|145,live|1|0.10|5.0|1"
is73 "a live year" "$(sql "BEGIN; $(set73); $live73; $(a69 2099-01 all 12 1 10 1 100 5 0.10 0.05); SET LOCAL ROLE grafana_schwab_ddowell; $page73; ROLLBACK")" "live|1|0.10|5.0|1,live|3|0,live|12|0.10|5.0|1,live|36|0"
{
  echo "BEGIN; $(set73); $live73; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: a query of the page fails"
grep -qE '^Past, not live: 2006 to 2019\|1 year later\|0\.05\|0\.09\|-4\.00*\|145\|at least 20% of the picks; 5% of the list\|taken over: at least 50%, failed: at least 12%$' "$work/page073" || fail "073: the page's past line: $(cat "$work/page073")"
grep -qE '^Past, not live: 2006 to 2021\|3 years later\|' "$work/page073" || fail "073: the years of a past line: $(cat "$work/page073")"
grep -qE '^Live\|1 month later\|0\.100*\|0\.050*\|5\.00*\|1\|1 of 10 picks; 5 of 100 on the list\|' "$work/page073" || fail "073: the page's live line: $(cat "$work/page073")"
if grep -qE '^Live\|3 months later' "$work/page073"; then fail "073: an empty live line beside the past"; fi
for held73 in "NULL, NULL, NULL, NULL||" "0.2, 0.05, NULL, NULL|at least 20% of the picks; 5% of the list|too few to say" "0.2, NULL, NULL, NULL|at least 20% of the picks|too few to say" "0.2, 0.05, 0.9, 0|at least 20% of the picks; 5% of the list|taken over: at least 90%, failed: too few to say"; do
  {
    echo "BEGIN; ALTER TABLE forward_log_past_against_list DISABLE TRIGGER whole; $(row73 "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.05, 0.09, ${held73%%|*}"); SET LOCAL ROLE grafana_schwab_ddowell;"
    page_sql 2099-01
    echo "ROLLBACK;"
  } |
    psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: a query of the page fails for $held73"
  [ "$(grep '^Past' "$work/page073" | cut -d '|' -f 7-)" = "${held73#*|}" ] || fail "073: how the past picks ended, of $held73: $(cat "$work/page073")"
done

# The line on chance (made-up figures): once a result, there with the table's first figure, of the result made last.
luck73() { echo "INSERT INTO forward_log_chance (source, made_at, stocks, first_month, until_month, ahead_month, tenth_month, ahead_year, tenth_year, tenth_12_month, tenth_12_year, tenth_12_year_kept) VALUES ('${1:-a}', ${2:-$day73}, 20, '${3:-1990-12}', '1999-12', 0.514, 0.0123, ${4:-0.505}, 0.1, 0.0045, 0.02, 0.0349)"; }
page_luck73() { {
  echo "BEGIN; $1; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: a query of the page fails beside chance"; }
page_luck73 "$(luck73)"
if grep -qi 'by chance' "$work/page073"; then fail "073: a line on chance under a table without a figure"; fi
page_luck73 "$(set73); $(luck73 b "$day73 + INTERVAL '1 hour'"); $(luck73 a "" 1980-01 0.9)"
while IFS= read -r want73; do
  [ "$(grep -cxF -- "$want73" "$work/page073")" = 1 ] || fail "073: the page does not say once: $want73: $(cat "$work/page073")"
done <<'ROWS'
**How far chance alone can go:** from December 1990 to December 1999, before trading costs, 51 of 100 lists of 20 stocks picked by chance from our list did better than the whole list over a year, and the best tenth were ahead by about 10.0 points or more. So one good or bad year says little about skill. This is no test of our picks.
How far chance alone can go. From December 1990 to December 1999, before trading costs, 51 of 100 lists of 20 stocks picked by chance from our list of each month did better than that whole list over a month. The best tenth were ahead by about 1.2 points or more. Over a year it was 51 of 100, and about 10.0 points.
The average of 12 monthly lists strays less. Held a month each, the best tenth were ahead by about 0.5 points or more. Held a year each, it was about 2.0 points when every list had new names, and about 3.5 when many names stayed.
This is no test of our picks: it shows only how far chance went in those years.
ROWS
fw_refused "BEGIN; $(luck73); $(luck73); COMMIT" "073: a result on chance twice" "duplicate key"
fw_refused "$(luck73 a "now() + INTERVAL '1 second'")" "073: a result on chance made later" "check constraint"
fw_refused "$(luck73 a "" 1999-12)" "073: a result on chance of no months" "check constraint"
for bad73 in 1.1 "'NaN'" -0.1; do fw_refused "$(luck73 a "" "" "$bad73")" "073: a share of $bad73" "check constraint"; done

# The final test: its looks in turn, of one model, none after one that was passed; and the top line that each makes, the same day.
today73="(now() AT TIME ZONE 'America/New_York')::date"
said73="$(sql "SELECT to_char($today73, 'FMMonth FMDD, YYYY')")"
to73() { echo "(date_trunc('month', now() AT TIME ZONE 'America/New_York') - make_interval(months => $1) - INTERVAL '1 day')::date"; } # the end of a month: 0 is last month's
look73() {                                                                                                                             # look passed [model] [day] [when it was added] [the month's end it read to: 72 months before the last at the opening]
  echo "INSERT INTO forward_log_final_test (finding, look, found_on, model_id, passed, source, recorded_at, read_to) VALUES ('look', $1, ${4:-$today73}, '${3:-m1}', $2, 'a run', ${5:-now()}, ${6:-$(to73 "72 - 12 * coalesce($1, 0)")})"
}
year73() { echo "INSERT INTO forward_log_final_test (finding, found_on, model_id, passed, source, read_to) VALUES ('live_year', $today73, '${2:-m1}', $1, 'a run', $(to73 0))"; }
log73() { # how many months up to last month have an entry of m1
  echo "ALTER TABLE forward_log_entries DISABLE TRIGGER USER;
        INSERT INTO forward_log_entries (entry_id, period, book, model_id, horizon_months, code_sha, panels, stage, vendor_tags, prev_hash, entry_hash, model, counted, price_basis, place, criteria_sha)
        SELECT gen_random_uuid(), to_char($(to73 0) - make_interval(months => i), 'YYYY-MM'), 'contribution', 'm1', 12, 'c0de', '[]', 'untested', ARRAY['free:schwab'], sha256(('p' || i)::bytea), sha256(('e' || i)::bytea), 'elastic_net', false, ARRAY['split_special'], 1, repeat('a', 40)
          FROM generate_series(0, $1 - 1) i"
}
missed73="$(look73 0 false)"
for k in 1 2 3 4; do missed73+="; $(look73 "$k" false)"; done
line73() { # what, statements, the state, the top line, the sentence under it
  {
    echo "BEGIN; $(log73 12); SET LOCAL ROLE forward_log_writer; $2; SET LOCAL ROLE grafana_schwab_ddowell; SELECT 'state ' || state || ' ' || looks || CASE WHEN opened <> (looks > 0) THEN ' wrong' ELSE '' END FROM forward_log_final_test_v;"
    page_sql 2099-01
    echo "ROLLBACK;"
  } |
    psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: $1: a query fails"
  for want73 in "state $3" "$4" "$5"; do [ "$(grep -cxF -- "$want73" "$work/page073")" = 1 ] || fail "073: $1: not once: $want73: $(cat "$work/page073")"; done
}
line73 "before the opening" "SELECT" "not opened 0" "Not known yet. This page is not yet a reason to buy." "The final test, on years no model has seen, has not been opened yet."
line73 "opened, not passed" "$(look73 0 false)" "missed 1" "The model did not pass the final test when it was opened on $said73. This page is not a reason to buy." \
  "This is not the last word: the same test is looked at once a year for five years, and only the last look is final. Looks taken: 1 of 6."
line73 "four yearly looks, none passed" "$missed73" "missed 5" "The model has not passed the final test, last looked at on $said73. This page is not a reason to buy." \
  "This is not the last word: the same test is looked at once a year for five years, and only the last look is final. Looks taken: 5 of 6."
line73 "passed at the opening" "$(look73 0 true)" "passed 1" "Not known yet, but the model passed the final test on $said73. This page is not yet a reason to buy." "Still missing: 12 months of live picks in the range the test predicts."
line73 "passed, and a live year out of the range" "$(look73 0 true); $(year73 false)" "passed 1" "Not known yet, but the model passed the final test on $said73. This page is not yet a reason to buy." "Still missing: 12 months of live picks in the range the test predicts."
line73 "passed at the last look, and a live year in the range" "$missed73; $(look73 5 true); $(year73 false); $(year73 true)" "yes 6" "Yes, so far. The model passed the final test on $said73, and its live picks do as the test predicts." "Yes is about the model: real money stays a decision of its own."
line73 "not passed at any look" "$missed73; $(look73 5 false)" "no 6" "No. The model did not pass the final test at any of its six looks." "The last look was on $said73."
fw_refused "$(look73 1 false)" "073: a yearly look before the opening" "taken in turn"
fw_refused "BEGIN; $(look73 0 false); $(look73 2 false); COMMIT" "073: a look left out" "taken in turn"
fw_refused "BEGIN; $(look73 0 false); $(look73 0 true); COMMIT" "073: the opening twice" "taken in turn"
fw_refused "BEGIN; $(look73 0 true); $(look73 1 true); COMMIT" "073: a look after one that was passed" "taken in turn"
fw_refused "BEGIN; $missed73; $(look73 5 false); $(look73 6 true); COMMIT" "073: a seventh look" "check constraint"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 true m2); COMMIT" "073: another model" "of one model"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 true m1 "$today73 - 1"); COMMIT" "073: a look before the last" "older than the last"
fw_refused "$(look73 0 true m1 "" "" "$(to73 -2)")" "073: an opening that reads up to next month" "was not over"
fw_refused "BEGIN; $(look73 0 false m1 "" "" "$(to73 10)"); $(look73 1 true m1 "" "" "$(to73 -2)"); COMMIT" "073: a yearly look before its year is over" "was not over"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 true m1 "" "" "$(to73 61)"); COMMIT" "073: a yearly look at eleven months" "reads up to 12 months after"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 false); $(look73 2 true m1 "" "" "$(to73 60)"); COMMIT" "073: a second look at the first's months" "reads up to 24 months after"
fw_refused "$(look73 0 true m1 "" "" "$(to73 3) - 1")" "073: a look up to the middle of a month" "check constraint"
fw_refused "$(look73 0 true m1 "$(to73 0) - 10" "" "$(to73 0)")" "073: a look found before its months were over" "was not over"
if out="$(sql "BEGIN; $(log73 11); SET LOCAL ROLE forward_log_writer; $(look73 0 true); $(year73 true); ROLLBACK" 2>&1)"; then fail "073: a live year of eleven months"; fi
grep -q "fewer than 12 months" <<<"$out" || fail "073: eleven live months failed otherwise: $out"
fw_refused "$(look73 0 true m1 "$today73 + 1")" "073: a look of tomorrow" "a day to come"
fw_refused "$(look73 0 true m1 "$today73" "now() - INTERVAL '1 day'")" "073: a look added at another time" "own time"
fw_refused "$(year73 true)" "073: a live year before the test" "a test that was passed"
fw_refused "BEGIN; $(look73 0 false); $(year73 true); COMMIT" "073: a live year of a test not passed" "a test that was passed"
fw_refused "$(look73 NULL true)" "073: a look without its number" "check constraint"
fw_refused "INSERT INTO forward_log_final_test (finding, look, found_on, model_id, passed, source, read_to) VALUES ('live_year', 0, $today73, 'm1', true, 'a run', $(to73 0))" "073: a live year with a look's number" "a test that was passed"
for table73 in forward_log_past_against_list forward_log_final_test forward_log_chance; do
  for change in "UPDATE $table73 SET source = 'x'" "DELETE FROM $table73" "TRUNCATE $table73"; do
    fw_refused "$change" "073: $change by the writer" "permission denied"
    if out="$(sql "$change" 2>&1)"; then fail "073: the owner ran $change"; fi
    grep -q "insert-only" <<<"$out" || fail "073: $change failed otherwise: $out"
  done
done
for into73 in "forward_log_past_against_list|$(row73 "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1")" "forward_log_final_test|$(look73 0 true)" "forward_log_chance|$(luck73)"; do
  if out="$(sql "BEGIN; GRANT SELECT, INSERT ON ${into73%%|*} TO marketstore; SET LOCAL ROLE marketstore; ${into73#*|}; ROLLBACK" 2>&1)"; then fail "073: the store wrote into ${into73%%|*}"; fi
  grep -q "is written only by forward_log_writer" <<<"$out" || fail "073: the store was refused for another reason: $out"
done
for t in forward_log_past_against_list forward_log_final_test forward_log_chance forward_log_page_against_list_v forward_log_final_test_v forward_log_chance_v; do
  for role in marketstore grafana monthly_report rig_reader; do
    is73 "$role on $t" "$(sql "SELECT has_table_privilege('$role', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
  done
done
for t in forward_log_past_against_list forward_log_final_test forward_log_chance; do is73 "the page's login on $t" "$(sql "SELECT has_table_privilege('grafana_schwab_ddowell', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f; done
is73 "the order of the ownership check" "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE CONSTRAINT TRIGGER|CREATE OR REPLACE VIEW|REVOKE ALL|GRANT SELECT)|refusing to adopt" \
  "$chart/migrations/073_monthly_page_past_and_verdict.sql" | uniq | paste -sd ',' -)" \
  "CREATE TABLE,CREATE OR REPLACE FUNCTION,CREATE OR REPLACE VIEW,LOCK TABLE,refusing to adopt,CREATE CONSTRAINT TRIGGER,REVOKE ALL,GRANT SELECT" # as 066's
for theirs in "TABLE forward_log_past_against_list" "TABLE forward_log_final_test" "TABLE forward_log_chance" "VIEW forward_log_chance_v" "FUNCTION forward_log_past_against_list_guard()" "FUNCTION forward_log_past_against_list_whole()" "FUNCTION forward_log_final_test_guard()" \
  "VIEW forward_log_page_against_list_v" "VIEW forward_log_final_test_v"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/073_monthly_page_past_and_verdict.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "073: adopts the store's $theirs"; fi
  grep -q '073: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "073: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '073'"
out="$(migrate 2>&1)" || fail "073 re-run: $out"
