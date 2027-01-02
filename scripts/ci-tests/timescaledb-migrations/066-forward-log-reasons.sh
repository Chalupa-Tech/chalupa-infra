# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 066
# Rights: marketstore loses ALL on forward_log_reasons forward_log_reason_names
# Rights: grafana loses SELECT on forward_log_reasons forward_log_reason_names
# Rights: forward_log_writer adds to forward_log_reason_names forward_log_reasons
echo "== why each name is where it is (066): after the entry, whole, once, and only with parts that add up to its score"
# Of E1 (AAA alone, score 0.5), and of an entry of three names made here.
E66=20000000-0000-0000-0000-000000000066
head66="decode('$(sql "SELECT encode(entry_hash, 'hex') FROM forward_log_entries e WHERE NOT EXISTS (SELECT 1 FROM forward_log_entries n WHERE n.prev_hash = e.entry_hash)")', 'hex')"
of66() { echo "INSERT INTO forward_log_reasons (entry_id, inputs, base, why_none, code_sha) VALUES ('$1', $2, $3, $4, 'c0de')"; }
name66() { echo "INSERT INTO forward_log_reason_names (entry_id, symbol, fifth, parts, standings, in_favour, against) VALUES ('$1', '$2', $3)"; }
two="ARRAY['return_1m', 'volatility_1m']"
good="5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['a phrase'], 'another'"
# The entry of three is rolled back with what is tried on it, so the log after this section is the log before it.
three66="$(entry "$E66" 2099-09 contribution "'m66'" 12 NULL "$head66" "$(hx c6)"); $(line "$E66" 1 AAA 10 "$r0"); $(ranking "$E66" AAA 1); $(ranking "$E66" BBB 2); $(ranking "$E66" CCC 3)"
before="$(snapshot)"
bad66() { # what, expected error text, statements
  fw_refused "BEGIN; $3; COMMIT" "066: $1" "$2"
  [ "$(sql "SELECT count(*) FROM forward_log_reasons")" = 0 ] || fail "066: $1 left a row"
}
bad66 "parts that miss the score by more than 1e-8" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.20000002], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "parts that pass the score by more than 1e-8" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.19999998], ARRAY[0.9, 0.1], '{}', NULL")"
fw "BEGIN; $(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.200000005], ARRAY[0.9, 0.1], '{}', NULL"); ROLLBACK" # what rounding leaves is taken
# The kind sharadar_<name> is kept for such lists from 075 on, so that check, where it is there, is off for this transaction alone.
if out="$(sql "BEGIN; ALTER TABLE forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_derived; ALTER TABLE forward_log_entries DISABLE TRIGGER USER;
  UPDATE forward_log_entries SET model = 'sharadar_ideas' WHERE entry_id = '$E1'; SET LOCAL ROLE forward_log_writer; $(of66 "$E1" "'{}'" NULL "'why'"); $(name66 "$E1" AAA "5, NULL, NULL, NULL, NULL"); ROLLBACK" 2>&1)"; then
  fail "066: reasons of a list made of licensed data were accepted"
fi
grep -q "a list made of licensed data has no reasons" <<<"$out" || fail "066: reasons of a list made of licensed data: wrong failure: $out"
bad66 "a standing missing" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9], '{}', NULL")"
bad66 "a standing that is null" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, NULL], '{}', NULL")"
bad66 "a standing below 0" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, -0.1], '{}', NULL")"
bad66 "a reason for that is null" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY[NULL]::text[], NULL")"
bad66 "an input that is null" "check constraint" "$(of66 "$E1" "ARRAY['return_1m', NULL]" 0.1 NULL)"
for base66 in NaN Infinity -Infinity; do bad66 "a base of $base66" "forward_log_reasons_base_check" "$(of66 "$E1" "$two" "'$base66'" NULL)"; done
bad66 "a blank word on two inputs apart" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); INSERT INTO forward_log_reason_names (entry_id, symbol, fifth, parts, standings, in_favour, against, apart) VALUES ('$E1', 'AAA', $good, ' ')"
bad66 "two inputs apart without a split" "its fifth alone" "$(of66 "$E1" "'{}'" NULL "'why'"); INSERT INTO forward_log_reason_names (entry_id, symbol, apart) VALUES ('$E1', 'AAA', 'x')"
bad66 "a fifth of 0" "forward_log_reason_names_fifth_check" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "0, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "a time to come" "own time" "INSERT INTO forward_log_reasons (entry_id, inputs, why_none, code_sha, recorded_at) VALUES ('$E1', '{}', 'why', 'c', now() + INTERVAL '1 day'); $(name66 "$E1" AAA "5, NULL, NULL, NULL, NULL")"
bad66 "a blank commit" "check constraint" "INSERT INTO forward_log_reasons (entry_id, inputs, why_none, code_sha) VALUES ('$E1', '{}', 'why', ' ')"
bad66 "a part that is not a number" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, 'NaN'], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "a part missing" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.4], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "a part that is null" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.4, NULL], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "no words said of a split" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], NULL, NULL")"
bad66 "a standing above 1" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[1.1, 0.1], '{}', NULL")"
bad66 "a sixth fifth" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "6, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "four reasons" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['a', 'b', 'c', 'd'], NULL")"
bad66 "a blank reason for" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY[''], NULL")"
bad66 "a blank reason against" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', ' '")"
bad66 "an input without a name" "check constraint" "$(of66 "$E1" "ARRAY['return_1m', '']" 0.1 NULL)"
bad66 "a blank reason why there is none" "check constraint" "$(of66 "$E1" "'{}'" NULL "E'\\n'")"
bad66 "a name that was not ranked" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "$good"); $(name66 "$E1" BBB "$good")"
bad66 "a name not ranked, without a split" "foreign key" "$(of66 "$E1" "'{}'" NULL "'why'"); $(name66 "$E1" AAA "5, NULL, NULL, NULL, NULL"); $(name66 "$E1" BBB "5, NULL, NULL, NULL, NULL")"
for one66 in "ARRAY[0.6, -0.2], NULL, NULL, NULL" "NULL, ARRAY[0.9, 0.1], NULL, NULL" "NULL, NULL, '{}', NULL" "NULL, NULL, NULL, 'another'"; do
  bad66 "without a split, $one66" "its fifth alone" "$(of66 "$E1" "'{}'" NULL "'why'"); $(name66 "$E1" AAA "5, $one66")"
done
bad66 "a split with a reason why there is none" "forward_log_reasons_split" "$(of66 "$E1" "$two" 0.1 "'why'")"
bad66 "neither a split nor a reason" "forward_log_reasons_split" "$(of66 "$E1" "'{}'" NULL NULL)"
bad66 "inputs with neither a base nor a reason" "forward_log_reasons_split" "$(of66 "$E1" "$two" NULL NULL)"
bad66 "a split of no inputs" "forward_log_reasons_split" "$(of66 "$E1" "'{}'" 0.5 NULL)"
bad66 "a set without its names" "of every name a model ranked" "$(of66 "$E1" "$two" 0.1 NULL)"
bad66 "reasons in their entry's own transaction" "after their entry's own transaction" "$three66; $(of66 "$E66" "'{}'" NULL "'why'")"
bad66 "reasons in their entry's own statement" "after their entry's own transaction" "WITH e AS ($(entry "$E66" 2099-09 contribution "'m66'" 12 NULL "$head66" "$(hx c6)")) $(of66 "$E66" "'{}'" NULL "'why'")"
bad66 "reasons of no entry" "after their entry's own transaction" "$(of66 "$E66" "'{}'" NULL "'why'")"
# Two names of three: as the owner and without that guard, since the entry of three is never committed here.
if out="$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(of66 "$E66" "'{}'" NULL "'why'"); $(name66 "$E66" AAA "5, NULL, NULL, NULL, NULL"); $(name66 "$E66" CCC "1, NULL, NULL, NULL, NULL"); COMMIT" 2>&1)"; then fail "066: two names of three"; fi
grep -q "of every name a model ranked" <<<"$out" || fail "066: two names of three: wrong failure: $out"
bad66 "a fund's reasons" "of every name a model ranked" "$(of66 "$E2" "'{}'" NULL "'why'")"
bad66 "a time of its own" "own time" "INSERT INTO forward_log_reasons (entry_id, inputs, why_none, code_sha, recorded_at) VALUES ('$E1', '{}', 'why', 'c', now() - INTERVAL '1 day')"
# A whole set that the log's writer could store, so only the role is what is refused.
if out="$(sql "BEGIN; SET LOCAL ROLE marketstore; $(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "$good"); COMMIT" 2>&1)"; then fail "066: the store writes reasons"; fi
grep -q 'permission denied for table forward_log_reasons' <<<"$out" || fail "066: the store was refused for another reason: $out"
# One set with a split, one without, each after its entry; then nothing more of either.
fw "BEGIN; $(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "$good"); COMMIT"
fw "BEGIN; $(of66 "$E3" "'{}'" NULL "'why'"); $(name66 "$E3" BBB "NULL, NULL, NULL, NULL, NULL"); COMMIT"
[ "$(sql "SELECT string_agg(concat_ws('|', n.symbol, n.fifth, n.parts, n.in_favour, n.against, r.why_none), ',' ORDER BY n.symbol) FROM forward_log_reason_names n JOIN forward_log_reasons r USING (entry_id)")" \
  = 'AAA|5|{0.6,-0.2}|{"a phrase"}|another,BBB|why' ] || fail "066: stored: $(sql "SELECT * FROM forward_log_reason_names")"
fw_refused "$(of66 "$E1" "'{}'" NULL "'why'")" "066: a second set for an entry" "duplicate key"
fw_refused "$(name66 "$E1" AAA "$good")" "066: a name added to a set" "in the transaction that inserted it"
for change in "UPDATE forward_log_reasons SET why_none = 'x'" "DELETE FROM forward_log_reason_names" "TRUNCATE forward_log_reasons CASCADE"; do
  fw_refused "$change" "066: $change by the writer" "permission denied"
  if out="$(sql "$change" 2>&1)"; then fail "066: the owner ran $change"; fi
  grep -q "insert-only" <<<"$out" || fail "066: $change failed otherwise: $out"
done
[ "$(snapshot)" = "$before" ] || fail "066: the reasons changed the forward log"
for role in grafana marketstore grafana_schwab_ddowell monthly_report rig_reader; do
  for t in forward_log_reasons forward_log_reason_names; do
    [ "$(sql "SELECT has_table_privilege('$role', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "066: $role has a right on $t"
  done
done
# One of these names under another owner is not taken for this file's. It is asked of locked tables, after everything is made and
# before anything is bound or granted: another session's change between two statements cannot be tried here, so the order is read.
[ "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE CONSTRAINT TRIGGER|REVOKE ALL|GRANT SELECT)|refusing to adopt|CREATE TRIGGER a_writer" \
  "$chart/migrations/066_forward_log_reasons.sql" | uniq | paste -sd ',' -)" \
  = "CREATE TABLE,CREATE OR REPLACE FUNCTION,LOCK TABLE,refusing to adopt,CREATE TRIGGER a_writer,CREATE CONSTRAINT TRIGGER,REVOKE ALL,GRANT SELECT" ] ||
  fail "066: ownership is not asked between making the objects and using them"
for theirs in "TABLE public.forward_log_reason_names" "FUNCTION public.forward_log_reasons_whole()"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/066_forward_log_reasons.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "066: adopted $theirs"; fi
  grep -q '066: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "066: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '066'"
out="$(migrate 2>&1)" || fail "066 re-run: $out"
[ "$(sql "SELECT count(*) FROM forward_log_reason_names")" = 2 ] || fail "066: the re-run changed the reasons"
