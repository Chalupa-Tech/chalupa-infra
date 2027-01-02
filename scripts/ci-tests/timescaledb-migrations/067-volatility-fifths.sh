# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 067
# Rights: marketstore loses ALL on volatility_fifth_history_v volatility_fifth_outcomes
# Rights: grafana loses SELECT on volatility_fifth_history_v volatility_fifth_outcomes
# Rights: forward_log_writer adds to volatility_fifth_outcomes
# Rights: grafana_schwab_ddowell reads volatility_fifth_history_v
echo "== how each fifth of volatility turned out (067): written whole and once by the log's writer, and never changed"
[ "$(sql "SELECT count(*) FROM volatility_fifth_outcomes")" = 0 ] || fail "067: figures in the migration"
out67() { # fifth months figures [source] [day it was made]
  echo "INSERT INTO volatility_fifth_outcomes (fifth, months, first_month, last_month, doubled, lost_half, middle, average, source, made_at) VALUES ($1, $2, '1998-03', '2016-12', $3, '${4:-a test}', TIMESTAMPTZ '2020-01-0${5:-1} 00:00:00+00')"
}
day67="TIMESTAMPTZ '2020-01-01 00:00:00+00'"
set67() { # [when it was made] [source]
  echo "INSERT INTO volatility_fifth_outcomes (source, made_at, fifth, months, first_month, last_month, doubled, lost_half, middle, average)
        SELECT '${2:-a result}', ${1:-$day67}, f, m, '1998-03', '2016-12', 0.1, 0.1, 0, 0 FROM generate_series(1, 5) f, unnest(ARRAY[12, 36]) m"
}
now67="SET CONSTRAINTS ALL IMMEDIATE" # what a commit would check
[ "$(fw "BEGIN; $(set67); $now67; SELECT count(*) FROM volatility_fifth_outcomes; ROLLBACK")" = 10 ] || fail "067: a whole result is refused"
[ "$(fw "BEGIN; $(set67); $(set67 "$day67" another); $now67; SELECT count(*) FROM volatility_fifth_outcomes; ROLLBACK")" = 20 ] || fail "067: a second result is refused"
# Each limit is itself allowed: all lost, none doubled, all doubled, and one month alone.
[ "$(fw "BEGIN; INSERT INTO volatility_fifth_outcomes SELECT 'x', now(), f, m, '2016-12', '2016-12', d, 1 - d, -1, -1 FROM generate_series(1, 5) f, unnest(ARRAY[12, 36], ARRAY[0, 1]) u (m, d);
  $now67; SELECT count(*) FROM volatility_fifth_outcomes; ROLLBACK")" = 10 ] || fail "067: figures at their limits are refused"
fw_refused "BEGIN; $(set67) LIMIT 9; $now67; COMMIT" "067: nine rows of ten" "five fifths at 12 and at 36 months"
fw_refused "BEGIN; $(set67 "$day67 + f * INTERVAL '1 day'"); $now67; COMMIT" "067: a result made at five times" "all made at one time"
for ahead67 in "TIMESTAMPTZ 'infinity'" "now() + INTERVAL '1 second'"; do fw_refused "$(set67 "$ahead67")" "067: a result made at $ahead67" "check constraint"; done
for i67 in 0 1 4 5 6 7 8 9; do # every column but the two of the key that say which row
  row67=("'x'" "$day67" 5 12 "'1998-03'" "'2016-12'" 0.1 0.1 0.1 0.1)
  row67[i67]=NULL
  fw_refused "INSERT INTO volatility_fifth_outcomes VALUES ($(
    IFS=,
    echo "${row67[*]}"
  ))" "067: a row without its value $i67" "not-null constraint"
done
fw_refused "BEGIN; $(set67); $(set67); COMMIT" "067: a result twice" "duplicate key"
fw_refused "INSERT INTO volatility_fifth_outcomes VALUES ('x', '2020-01-01', 5, 12, '1998-03', '2016-12', 0, 0, 0, 0, now() - INTERVAL '1 day')" "067: an earlier time" "own time"
fw_refused "INSERT INTO volatility_fifth_outcomes VALUES ('x', '2020-01-01', 5, 12, '1998-03', '2016-12', 0, 0, 0, 0, now() + INTERVAL '1 day')" "067: a time to come" "own time"
for change in "UPDATE volatility_fifth_outcomes SET doubled = 0" "DELETE FROM volatility_fifth_outcomes" "TRUNCATE volatility_fifth_outcomes"; do
  fw_refused "$change" "067: $change by the writer" "permission denied"
  if out="$(sql "$change" 2>&1)"; then fail "067: the owner ran $change"; fi
  grep -q "insert-only" <<<"$out" || fail "067: $change failed otherwise: $out"
done
if out="$(sql "BEGIN; GRANT INSERT ON volatility_fifth_outcomes TO marketstore; SET LOCAL ROLE marketstore; INSERT INTO volatility_fifth_outcomes VALUES ('x', '2020-01-01', 5, 12, '1998-03', '2016-12', 0, 0, 0, 0, '2020-01-02'); ROLLBACK" 2>&1)"; then fail "067: the store wrote the history"; fi
grep -q "is written only by forward_log_writer" <<<"$out" || fail "067: the store was refused for another reason: $out"
for bad in "0 12 0.1, 0.1, 0, 0" "5 12 0.1, 0.1, 'Infinity', 0" "5 12 0.1, 0.1, 0, 'Infinity'" "6 12 0.1, 0.1, 0, 0" "5 24 0.1, 0.1, 0, 0" "5 12 -0.1, 0.1, 0, 0" "5 12 0.1, -0.1, 0, 0" "5 12 0.6, 0.6, 0, 0" \
  "5 12 0.1, 0.1, -1.1, 0" "5 12 0.1, 0.1, 0, -1.1" "5 12 0.1, 0.1, 'NaN', 0" "5 12 0.1, 0.1, 0, 'NaN'"; do
  read -r f67 m67 rest67 <<<"$bad"
  if out="$(sql "$(out67 "$f67" "$m67" "$rest67")" 2>&1)"; then fail "067: history of $bad"; fi
  grep -q "check constraint" <<<"$out" || fail "067: $bad failed otherwise: $out"
done
for bad in "'1998-13', '2016-12', 0.1, 0.1, 0, 0, 'a'" "'1998-00', '2016-12', 0.1, 0.1, 0, 0, 'a'" "'1998-03', '2016-13', 0.1, 0.1, 0, 0, 'a'" "'1998-03', '2016', 0.1, 0.1, 0, 0, 'a'" "'2016-12', '1998-03', 0.1, 0.1, 0, 0, 'a'" "'1998-03', '2016-12', 0.1, 0.1, 0, 0, ' '"; do
  if out="$(sql "INSERT INTO volatility_fifth_outcomes (fifth, months, first_month, last_month, doubled, lost_half, middle, average, source, made_at) VALUES (5, 12, $bad, '2020-01-01')" 2>&1)"; then fail "067: history of $bad"; fi
  grep -q "check constraint" <<<"$out" || fail "067: $bad failed otherwise: $out"
done
for role in marketstore grafana grafana_schwab_ddowell; do # the page reads the view of 068
  [ "$(sql "SELECT has_table_privilege('$role', 'volatility_fifth_outcomes', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "067: $role has a right on the history"
done
[ "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE TRIGGER|CREATE CONSTRAINT TRIGGER|REVOKE ALL|GRANT SELECT)|refusing to adopt" \
  "$chart/migrations/067_volatility_fifth_outcomes.sql" | uniq | paste -sd ',' -)" \
  = "CREATE TABLE,CREATE OR REPLACE FUNCTION,LOCK TABLE,refusing to adopt,CREATE TRIGGER,CREATE CONSTRAINT TRIGGER,REVOKE ALL,GRANT SELECT" ] ||
  fail "067: ownership is not asked between making the objects and using them" # as 066's
for theirs in "TABLE volatility_fifth_outcomes" "FUNCTION volatility_fifth_outcomes_guard()" "FUNCTION volatility_fifth_outcomes_whole()"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/067_volatility_fifth_outcomes.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "067: adopts the store's $theirs"; fi
  grep -q '067: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "067: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '067'"
out="$(migrate 2>&1)" || fail "067 re-run: $out"
