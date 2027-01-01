# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 046
# Rights: marketstore loses ALL on practice_ranking_runs practice_ranking_lists practice_ranking_models practice_ranking_scores
echo "== a practice ranking is stored whole, by its own login, and never changed (046)"
pr="practice_ranking_lists practice_ranking_models practice_ranking_runs practice_ranking_scores"
[ "$(reads practice_ranking_writer SELECT)" = "$pr" ] || fail "046: practice_ranking_writer reads $(reads practice_ranking_writer SELECT)"
[ "$(reads practice_ranking_writer INSERT)" = "$pr" ] || fail "046: practice_ranking_writer inserts into $(reads practice_ranking_writer INSERT)"
[ "$(reads practice_ranking_writer 'UPDATE, DELETE, TRUNCATE')" = "" ] || fail "046: practice_ranking_writer can change something"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'practice_ranking_writer'")" = 0 ] || fail "046: practice_ranking_writer is a member of a role"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('practice_ranking_writer', oid, 'CREATE')")" = 0 ] || fail "046: practice_ranking_writer can create in a schema"
[ "$(reads practice_ranking_checker SELECT)" = "$pr security_id_runs security_symbols" ] || fail "046: practice_ranking_checker reads $(reads practice_ranking_checker SELECT)"
[ "$(reads practice_ranking_checker 'INSERT, UPDATE, DELETE, TRUNCATE')" = "" ] || fail "046: practice_ranking_checker can write"
[ "$(sql "SELECT rolcanlogin OR rolsuper OR EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid) FROM pg_roles r WHERE rolname = 'practice_ranking_checker'")" = f ] ||
  fail "046: practice_ranking_checker can log in, is a superuser or is a member of a role"
# The main Grafana reads them; no other login does, the private Grafana's and the store's included.
who046="$(sql "SELECT string_agg(DISTINCT r.rolname, ' ' ORDER BY r.rolname) FROM pg_roles r CROSS JOIN unnest(string_to_array('$pr', ' ')) t
  WHERE NOT r.rolsuper AND r.rolname !~ '^pg_' AND has_table_privilege(r.oid, 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")"
[ "$who046" = "grafana practice_ranking_checker practice_ranking_writer" ] || fail "046: the tables are reached by $who046"
[ "$(sql "SELECT bool_or(has_table_privilege('grafana', 'public.' || t, 'INSERT, UPDATE, DELETE, TRUNCATE')) FROM unnest(string_to_array('$pr', ' ')) t")" = f ] || fail "046: grafana can write"
run046() { # id lists models [ids_as_of] [tags] [subscriptions] [stored_at]
  echo "INSERT INTO practice_ranking_runs (run_id, session, made_at, code_sha, lists, models, ids_as_of, vendor_tags, subscription_ids, document, document_sha256, stored_at)
    VALUES ('$1', '2099-01-05', now(), 'c0de', $2, $3, ${4:-NULL}, ${5:-ARRAY['free:schwab']}, ${6:-ARRAY[]::text[]}, '{\"kind\": \"preview\", \"practice\": true}', sha256('$1'), ${7:-now()})"
}
list046() { echo "INSERT INTO practice_ranking_lists (run_id, list_no, list_id, names) VALUES ('$1', $2, 'l$2', $3)"; }
model046() { # id place list_no [stock_list]
  echo "INSERT INTO practice_ranking_models (run_id, place, file, mix, model_id, model, price_basis, list_no, names, stock_list)
    VALUES ('$1', $2, 'f$2', false, 'f$2', 'elastic_net', '{split}', $3, '{AAA}', ${4:-NULL})"
}
score046() { echo "INSERT INTO practice_ranking_scores (run_id, list_no, rank, symbol, score, security_id) VALUES ('$1', $2, $3, '$4', ${5:-0.5}, ${6:-NULL})"; }
pw046() { sql "SET ROLE practice_ranking_writer; BEGIN; $1; COMMIT"; }
bad046() { # what, expected text, statements
  if out="$(pw046 "$3" 2>&1)"; then fail "046: took $1"; fi
  grep -q "$2" <<<"$out" || fail "046: $1 refused for another reason: $out"
}
P1=46000000-0000-0000-0000-000000000001 P2=46000000-0000-0000-0000-000000000002
whole046="$(run046 $P1 1 1); $(list046 $P1 1 2); $(model046 $P1 1 1); $(score046 $P1 1 1 AAA); $(score046 $P1 1 2 BBB)"
pw046 "$whole046" || fail "046: a whole run was refused"
start046="$(run046 $P2 1 1); $(list046 $P2 1 2); $(model046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a list one name short" "another number of names" "$start046"
bad046 "a list one name long" "place 3 of 2" "$start046; $(score046 $P2 1 2 BBB); $(score046 $P2 1 3 CCC)"
bad046 "a name added once the whole was checked" "place 3 of 2" "$start046; $(score046 $P2 1 2 BBB); SET CONSTRAINTS ALL IMMEDIATE; $(score046 $P2 1 3 CCC)"
bad046 "a score before its list, in one statement" "a list that is not there" "$(run046 $P2 1 1); WITH l AS ($(list046 $P2 1 1)) $(score046 $P2 1 1 AAA)"
bad046 "a list with a place left out" "another number of names" "$(run046 $P2 1 1); $(list046 $P2 1 2); $(model046 $P2 1 1); $(score046 $P2 1 2 AAA)"
bad046 "a list of no model" "a list that no model ranked" "$(run046 $P2 1 0); $(list046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a run without its model" "another number of lists or models" "$(run046 $P2 1 1); $(list046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a second list of one" "place 2 of 1" "$(run046 $P2 1 1); $(list046 $P2 1 1); $(list046 $P2 2 1)"
bad046 "a score of a list that is not there" "a list that is not there" "$(run046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a row for a run already stored" "in the transaction that inserted it" "$(score046 $P1 1 2 CCC)"
bad046 "a licensed row's run" "practice_ranking_runs_free" "$(run046 $P2 0 0 NULL "ARRAY['licensed:acme']" "ARRAY['acme/1']")"
bad046 "a time of its own" "own time" "$(run046 $P2 0 0 NULL '' '' "'2020-01-01'")"
bad046 "a score that is no number" "violates check constraint" "$start046; $(score046 $P2 1 2 BBB "'NaN'")"
bad046 "ids of a listing that was not read" "was not read" "$(run046 $P2 0 0 "'2199-01-01'")"
some_id="$(sql "SELECT min(security_id) FROM securities")" read046="$(sql "SELECT max(snapshot_date) FROM security_id_runs WHERE NOT skipped")"
bad046 "an id with no day" "did not have on no day" "$start046; $(score046 $P2 1 2 BBB 0.4 "$some_id")"
bad046 "an id its symbol did not have" "did not have on" "$(run046 $P2 1 1 "'$read046'"); $(list046 $P2 1 1); $(model046 $P2 1 1); $(score046 $P2 1 1 NOSUCH46 0.5 "$some_id")"
bad046 "a run whose document is no preview" "violates check constraint" "$(run046 $P2 0 0 | sed 's/{"kind": "preview", "practice": true}/{}/')"
# Two runs on two listing days: one company renamed, one symbol handed to another company, one name gone and one new.
P3=46000000-0000-0000-0000-000000000003 P4=46000000-0000-0000-0000-000000000004
sql "INSERT INTO security_id_runs (snapshot_date, run_id, listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous)
     SELECT d, gen_random_uuid(), 3, 0, 0, 0, 0, 0, 0, 0 FROM unnest(ARRAY[DATE '2091-01-01', DATE '2091-01-02']) d"
made046() { sql "INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for) VALUES ('$1', 'common', '2091-01-01', gen_random_uuid(), 'new_symbol') RETURNING security_id"; }
named046() { sql "INSERT INTO security_symbols (security_id, source, symbol, valid_from, valid_to) VALUES ($1, 'schwab', '$2', '$3', $4)"; }
r46="$(made046 R)" s46="$(made046 S)" t46="$(made046 T)" u46="$(made046 U)"
named046 "$r46" RENA 2091-01-01 "'2091-01-01'"
named046 "$r46" RENB 2091-01-02 NULL
named046 "$s46" STAY 2091-01-01 NULL
named046 "$t46" HAND 2091-01-01 "'2091-01-01'"
named046 "$u46" HAND 2091-01-02 NULL
pw046 "$(run046 $P3 1 1 "'2091-01-01'"); $(list046 $P3 1 4); $(model046 $P3 1 1 "'2091-01-01'"); $(score046 $P3 1 1 RENA 4 "$r46"); $(score046 $P3 1 2 STAY 3 "$s46"); $(score046 $P3 1 3 LEFT 2); $(score046 $P3 1 4 HAND 1 "$t46")" ||
  fail "046: a run with its symbols' own ids was refused"
pw046 "$(run046 $P4 1 1 "'2091-01-02'"); $(list046 $P4 1 4); $(model046 $P4 1 1 "'2091-01-02'"); $(score046 $P4 1 1 STAY 4 "$s46"); $(score046 $P4 1 2 RENB 3 "$r46"); $(score046 $P4 1 3 JOIN 2); $(score046 $P4 1 4 HAND 1 "$u46")" ||
  fail "046: the later run with its symbols' own ids was refused"
bad046 "an id of the day before" "did not have on 2091-01-02" "$(run046 $P2 1 1 "'2091-01-02'"); $(list046 $P2 1 1); $(model046 $P2 1 1 "'2091-01-02'"); $(score046 $P2 1 1 HAND 1 "$t46")"
bad046 "an id left out" "leaves out the security id its symbol had on 2091-01-02" "$(run046 $P2 1 1 "'2091-01-02'"); $(list046 $P2 1 2); $(model046 $P2 1 1 "'2091-01-02'"); $(score046 $P2 1 1 STAY 1 "$s46"); $(score046 $P2 1 2 HAND 1)"
bad046 "ids of another day than the list's" "ranked from another day's stock list" "$(run046 $P2 1 1 "'2091-01-02'"); $(list046 $P2 1 1); $(model046 $P2 1 1 "'2091-01-01'"); $(score046 $P2 1 1 HAND 1 "$u46")"
moved046="$(sql "SELECT concat_ws(' ', in_both, rank_correlation, kept_top_10, joined, gone) FROM practice_ranking_change('$P3', '$P4')")"
[ "$moved046" = "2 -1 2 {JOIN,HAND} {LEFT,HAND}" ] || fail "046: the change between two runs reads as $moved046"
for write in "UPDATE practice_ranking_runs SET image = 'x'" "DELETE FROM practice_ranking_scores" "TRUNCATE practice_ranking_runs CASCADE"; do
  if out="$(sql "$write" 2>&1)"; then fail "046: the owner may run: $write"; fi
  grep -q 'insert-only' <<<"$out" || fail "046: $write failed for another reason: $out"
done
[ "$(sql "SET ROLE grafana; SELECT files || ARRAY[in_both::text, kept_top_10::text, rank_correlation::text] FROM practice_ranking_change('$P1', '$P1')")" = "{f1,2,2,1}" ] ||
  fail "046: grafana's comparison: $(sql "SET ROLE grafana; SELECT * FROM practice_ranking_change('$P1', '$P1')")"
[ "$(sql "SELECT count(*) FROM pg_constraint WHERE contype = 'f' AND ((conrelid::regclass::text LIKE 'practice%' AND confrelid::regclass::text LIKE 'forward%')
  OR (conrelid::regclass::text LIKE 'forward%' AND confrelid::regclass::text LIKE 'practice%'))")" = 0 ] || fail "046: a key joins the practice rankings and the forward log"
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid::regclass::text = ANY (string_to_array('$pr', ' ')) AND attnum > 0
             AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "046: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '046_practice_rankings.sql'"
out="$(migrate 2>&1)" || fail "046 re-run: $out"
[ "$(sql "SELECT (SELECT count(*) FROM practice_ranking_runs) || ' ' || (SELECT count(*) FROM practice_ranking_scores)")" = "3 10" ] || fail "046 re-run changed the rows"
# A checker role that something can become is refused, and so is its function with a grant of its own.
for given in "GRANT practice_ranking_checker TO marketstore|REVOKE practice_ranking_checker FROM marketstore|has a power or a membership" \
  "GRANT EXECUTE ON FUNCTION practice_ranking_whole() TO marketstore|REVOKE EXECUTE ON FUNCTION practice_ranking_whole() FROM marketstore|is granted to, another role"; do
  IFS='|' read -r do046 undo046 why046 <<<"$given"
  sql "$do046"
  sql "DELETE FROM migrations.schema_migrations WHERE name = '046_practice_rankings.sql'"
  if out="$(migrate 2>&1)"; then fail "046 ran after: $do046"; fi
  grep -q "$why046" <<<"$out" || fail "046 refused for another reason after $do046: $out"
  sql "$undo046"
done
out="$(migrate 2>&1)" || fail "046 did not apply again: $out"
