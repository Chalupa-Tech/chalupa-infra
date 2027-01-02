# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 052 075
# Rights: marketstore loses ALL on forward_log_models_v forward_log_ranking_v forward_log_head_v forward_log_record_v
# Rights: grafana loses SELECT on forward_log_entries forward_log_lines forward_log_rankings forward_log_message_lines forward_log_events forward_log_models_v forward_log_ranking_v forward_log_head_v forward_log_record_v monthly_report_v
# Rights: grafana_schwab_ddowell reads forward_log_head_v forward_log_models_v forward_log_ranking_v forward_log_record_v
echo "== the monthly page (052): the private Grafana's login reads the month and the record, the main one's nothing of the forward log"
page() { PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -P null=NULL -d "$db" -c "$1"; }
[ "$(page "SELECT string_agg(concat_ws('|', book, name, stage, names_shown, picks, ranked), ',' ORDER BY book, number) FROM forward_log_models_v WHERE period = '2099-04'")" \
  = "contribution|1: 1m lightgbm|untested|t|1|1,contribution|2: equal weight mix|untested|t|1|1" ] ||
  fail "052: the month's models: $(page "SELECT string_agg(concat_ws('|', book, name, stage, names_shown, picks, ranked), ',' ORDER BY book, number) FROM forward_log_models_v WHERE period = '2099-04'")"
[ "$(page "SELECT count(*) FROM (SELECT period, book, name FROM forward_log_models_v GROUP BY 1, 2, 3 HAVING count(*) > 1) d")" = 0 ] || fail "052: two entries of a month share a name"
[ "$(page "SELECT count(*) FROM forward_log_models_v")" = "$(sql "SELECT count(*) FROM forward_log_entries WHERE book <> 'comparator'")" ] || fail "052: the models view lost or doubled an entry"
[ "$(page "SELECT string_agg(concat_ws('|', book, name, rank, symbol), ',' ORDER BY book) FROM forward_log_ranking_v WHERE period = '2099-01'")" \
  = "contribution|1: 12m elastic net|1|AAA,roth_monthly|1: 1m elastic net|1|BBB" ] || fail "052: the ranking: $(page "SELECT * FROM forward_log_ranking_v WHERE period = '2099-01'")"
[ "$(page "SELECT entries || ' ' || head FROM forward_log_head_v")" = "$(sql "SELECT count(*) FROM forward_log_entries") $(rep note "section = 'head'")" ] || fail "052: the log head: $(page "SELECT * FROM forward_log_head_v")"
# An entry with a tag that is not free (the table refuses one, so its check goes for this transaction only) shows as
# recorded and gives no name.
[ "$(sql "BEGIN; ALTER TABLE forward_log_entries DROP CONSTRAINT forward_log_entries_free;
      SET ROLE forward_log_writer; $(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)" "ARRAY['sharadar:x']"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1);
      SET ROLE grafana_schwab_ddowell;
      SELECT (SELECT string_agg(names_shown::text || ranked, ',') FROM forward_log_models_v WHERE period = '2099-05') || ' ' || (SELECT count(*) FROM forward_log_ranking_v WHERE period = '2099-05');
      ROLLBACK")" = "false1 0" ] || fail "052: a licensed entry's names reached the page"
# 075: a list made of Sharadar's data is taken with names and places alone. Every statement is rolled back.
dtags="ARRAY['derived:sharadar', 'free:rig', 'free:schwab']" dsaid="'sharadar_ideas', false, ARRAY['not_named'], 101"
# As py-ranking-rig's forwardlog.places_entry writes it (tests/test_forwardlog_places.py holds it to the same words).
hex64="$(printf 'b%.0s' $(seq 64))"
dpanels='[{"mode": "production", "derived_from": "sharadar", "version": "v1", "inputs_sha": "'"$hex64"'", "book_names": "1", "made_of": ["sec"], "unpriced": []}, {"prices_as_of": "2099-04-30T22:00:00+00:00"}]'
may99="timestamptz '2099-05-15 12:00-04'"
dentry() { panels="${panels:-$dpanels}" code="${code:-repeat('c', 40)}" criteria="${criteria:-repeat('a', 64)}" entry "$E5" 2099-05 "${1:-contribution}" "${2:-'sharadar-ideas'}" "${3:-12}" NULL "$(hx 99)" "$(hx ab)" "${4:-$dtags}" "${5:-$dsaid}"; }
dline_of() { echo "INSERT INTO forward_log_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date, ref_fetch_id)
       VALUES ('$E5', $1, 'AAA', $2, 10, $r0, '00000000-0000-0000-0000-0000000000ff')"; }
dline="$(dline_of 1 1)"
drank="INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1), ('$E5', 'BBB', 2)"
[ "$(sql "BEGIN; SET ROLE forward_log_writer; $(dentry); $dline; $drank; SET CONSTRAINTS ALL IMMEDIATE;
      SET ROLE grafana_schwab_ddowell;
      SELECT (SELECT string_agg(names_shown::text || picks || ranked, ',') FROM forward_log_models_v WHERE period = '2099-05') || ' ' || (SELECT count(*) FROM forward_log_ranking_v WHERE period = '2099-05');
      SET ROLE monthly_report;
      SELECT string_agg(section || ':' || status || ':' || coalesce(symbol, '-'), ',') FROM monthly_report_v WHERE label = 'sharadar-ideas' OR period = '2099-05';
      SET ROLE pg_monitor; ${month_query//now()/$may99};
      ROLLBACK" | sed -E 's/^2099-05\|.*\|([0-9]+)$/count \1/' | paste -sd ' ' -)" = "false12 0 entry:withheld:- count 0" ] ||
  fail "075: a derived list is not recorded, names a stock on the page or in the report, or counts as the month's ranking"
fw_refused "$(dentry); $dline; $(ranking "$E5" AAA 1)" "075: a derived ranking with a score" "written without scores"
fw_refused "$(dentry); $(line "$E5" 1 AAA 10 "$r0"); $drank" "075: a derived line with a score" "written without scores"
fw_refused "$(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)"); $(line "$E5" 1 AAA 10 "$r0"); $drank" "075: a free ranking without its scores" "written with its scores"
# Under a name and a kind of our own models, which the check of a list's shape lets by: only the tags can refuse these.
ours="'elastic_net', false, ARRAY['split'], 5"
fw_refused "$(dentry contribution "'m9'" 12 "ARRAY['derived:sharadar', 'licensed:sharadar']" "$ours"); $dline; $drank" "075: a licensed tag beside the derived one" "forward_log_entries_free"
fw_refused "$(dentry contribution "'m9'" 12 "ARRAY['derived:other', 'free:schwab']" "$ours"); $dline; $drank" "075: a list derived from another vendor" "forward_log_entries_free"
fw_refused "$(dentry roth_monthly); $dline; $drank" "075: a derived Roth book" "forward_log_entries_derived"
fw_refused "$(dentry); $(dline_of 1 0.6137); $drank" "075: a weight that is not one over the names held" "at one weight"
fw_refused "$(dentry); $(dline_of 2 1); $drank" "075: a line past the names held" "at one weight"
fw_refused "$(dentry); $dline; INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1), ('$E5', 'BBB', 48213)" "075: a figure for a place" "by its places"
fw_refused "$(dentry); $dline; INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 2)" "075: places that do not start at 1" "by its places"
fw_refused "$(dentry contribution "'three-ideas'"); $dline; $drank" "075: a list under a name like our own models'" "forward_log_entries_derived"
# As the login itself (038's way): what it had refused, at once or at commit, reaches the server's log without the names.
sql "ALTER ROLE forward_log_writer LOGIN PASSWORD 'writer-test'"
as075() { PGPASSWORD=writer-test psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -h "${PGHOST:-localhost}" -U forward_log_writer -d "$db" -c "$1"; }
[ "$(as075 "SHOW log_min_messages")" = "panic" ] || fail "075: a refused row's names would reach the server's log"
if out="$(as075 "SET log_min_messages = 'warning'" 2>&1)"; then fail "075: the writer can turn its logging back on"; fi
marked() { echo "$(panels="${dpanels/\"unpriced\": []/\"unpriced\": [\"$1\"]}" dentry contribution "" 12 "$dtags" "'sharadar_ideas', false, ARRAY['not_named'], $2"); $dline; $drank"; }
if docker inspect pg >/dev/null 2>&1; then
  fw_refused "$(marked MARK075OWNER 5)" "075: a marked list, by the owner's session" "forward_log_entries_derived"
  if out="$(as075 "$(marked MARK075NOW 5)" 2>&1)"; then fail "075: a marked list at place 5 was accepted"; fi
  grep -q "forward_log_entries_derived" <<<"$out" || fail "075: the login's list: wrong failure at once: $out"
  if out="$(as075 "$(marked MARK075LATE 101)" 2>&1)"; then fail "075: a marked list with a name past its book was accepted"; fi
  grep -q "is its first names, each with a line" <<<"$out" || fail "075: the login's list: wrong failure at commit: $out"
  sleep 1
  log="$(docker logs pg 2>&1)"
  grep -q MARK075OWNER <<<"$log" || fail "075: the server's log does not hold a refused list, so this shows nothing"
  if grep -qE 'MARK075(NOW|LATE)' <<<"$log"; then fail "075: a name of a list the writer had refused is in the server's log"; fi
elif [ -n "${CI:-}" ]; then
  fail "075: no container pg to read the server's log from"
fi
sql "ALTER ROLE forward_log_writer NOLOGIN PASSWORD NULL"
for at in 0001-01-01T00:00:00 2099-04-20T22:00:00 2099-05-20T22:00:00 9999-12-31T23:59:59.482130; do
  fw_refused "$(panels="${dpanels/2099-04-30T22:00:00/$at}" dentry); $dline; $drank" "075: a figure as the time of the prices: $at" "of the days around its first open"
done
fw_refused "$(panels="${dpanels/2099-04-30T22/2099-04-31T22}" dentry); $dline; $drank" "075: a day that does not exist" "out of range"
fw_refused "$(dentry); $dline; $drank; $(msg "$E5" ranked 48213 AAA)" "075: a derived list with a message line" "has no message line"
fw_refused "$(dentry contribution "'m9'" 12 "ARRAY['derived:sharadar', 'free:roe=0.31']" "$ours"); $dline; $drank" "075: a figure for a source" "forward_log_entries_free"
fw_refused "$(dentry contribution "" 12 "$dtags" "'elastic_net', false, ARRAY['not_named'], 101"); $dline; $drank" "075: a list under a kind of our own models" "forward_log_entries_derived"
fw_refused "$(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)" "" "'sharadar_ideas', false, ARRAY['split'], 5"); $(line "$E5" 1 AAA 10 "$r0"); $(ranking "$E5" AAA 1)" "075: a model of ours under a list's kind, which the alert's count leaves out" "forward_log_entries_derived"
fw_refused "$(entry "$E5" 2099-05 contribution "'sharadar-ideas'" 12 NULL "$(hx 99)" "$(hx ab)"); $(line "$E5" 1 AAA 10 "$r0"); $(ranking "$E5" AAA 1)" "075: a model of ours under a list's name" "forward_log_entries_derived"
for at in 5 100 10000 48213; do
  fw_refused "$(dentry contribution "" 12 "$dtags" "'sharadar_ideas', false, ARRAY['not_named'], $at"); $dline; $drank" "075: a list at place $at" "forward_log_entries_derived"
done
staged="$(dentry)"
fw_refused "${staged/untested/paper}; $dline; $drank" "075: a list of another stage" "forward_log_entries_derived"
# The book is the ranking's first names, each with its line or said to have no price. Two held, of three ranked.
two075="${dpanels/\"book_names\": \"1\"/\"book_names\": \"2\"}"
book075() { # names without a price, then lines "rank symbol weight"; the ranking is AAA, BBB, CCC
  local said="${two075/\"unpriced\": []/\"unpriced\": [$1]}" l; shift
  panels="$said" dentry
  echo "; INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1), ('$E5', 'BBB', 2), ('$E5', 'CCC', 3)"
  for l in "$@"; do
    set -- $l
    echo "; INSERT INTO forward_log_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date, ref_fetch_id) VALUES ('$E5', $1, '$2', $3, 10, $r0, '00000000-0000-0000-0000-0000000000ff')"
  done
}
for good075 in '|1 AAA 0.5|2 BBB 0.5' '"BBB"|1 AAA 0.5'; do
  IFS='|' read -r -a parts <<<"$good075"
  fw "BEGIN; $(book075 "${parts[@]}"); SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK" >/dev/null || fail "075: a whole book is refused: $good075"
done
for bad in '|1 AAA 0.5' '|2 BBB 0.5' '|1 AAA 0.5|2 CCC 0.5' '|1 BBB 0.5|2 AAA 0.5' '"CCC"|1 AAA 0.5' '"BBB", "CCC"|1 AAA 0.5' '"BBB", "BBB"|1 AAA 0.5'; do
  IFS='|' read -r -a parts <<<"$bad"
  fw_refused "BEGIN; $(book075 "${parts[@]}"); COMMIT" "075: a book that is not the ranking's first names: $bad" "is its first names, each with a line"
done
fw_refused "BEGIN; $(book075 '"BBB"' '1 AAA 0.5' '2 BBB 0.5'); COMMIT" "075: a line of a name said to have no price" "first names that have a price"
fw_refused "$(panels="$two075" dentry); INSERT INTO forward_log_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date, ref_fetch_id) VALUES ('$E5', 1, 'AAA', 0.5, 10, $r0, '00000000-0000-0000-0000-0000000000ff'), ('$E5', 2, 'BBB', 0.5, 10, $r0, '00000000-0000-0000-0000-0000000000ff'); INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1)" "075: more held than ranked" "is its first names, each with a line"
# Each other shape of what the list says of itself, a figure written as text among them.
derived_panels() { sql "SELECT public.forward_log_derived_panels($1)"; }
[ "$(derived_panels "'$dpanels'")" = t ] || fail "075: the shape the rig writes is refused"
[ "$(derived_panels "jsonb_set('$dpanels', '{0,unpriced}', '[\"BRK.B\", \"AAA\"]')")" = t ] || fail "075: names without a price are refused"
[ "$(derived_panels "jsonb_set('$dpanels', '{1,prices_as_of}', '\"2099-04-30T22:00:00.123456+00:00\"')")" = t ] || fail "075: a time with its fraction is refused"
while IFS='|' read -r at value; do
  [ "$(derived_panels "jsonb_set('$dpanels', '{$at}', '$value')")" = f ] || fail "075: panels with $value at $at are taken"
done <<'BAD'
0,score|"0.5"
0,score|0.5
0,version|"0.5"
0,version|"roe0-31"
0,version|0.5
0,version|null
0,mode|"0.5"
0,derived_from|"norgate"
0,inputs_sha|"0.5"
0,book_names|"0"
0,book_names|"1000"
0,book_names|"1.5"
0,book_names|1
0,made_of|"sec"
0,made_of|["roe=0.31"]
0,made_of|["roe31"]
0,made_of|["___"]
0,made_of|[0.31]
0,unpriced|"AAA"
0,unpriced|["0.5"]
0,unpriced|[0.5]
0,unpriced|["AAA", null]
0,unpriced|[["AAA"]]
1,prices_as_of|"0.5"
1,prices_as_of|null
1,roe|"0.31"
0|"AAA"
1|7
2|{"roe": "0.31"}
BAD
for bad in "NULL" "'null'" "'{}'" "'[]'" "'7'" "'\"0.5\"'" "'[{}, {}]'" "'$dpanels'::jsonb - 1" "'$dpanels'::jsonb #- '{0,book_names}'"; do
  [ "$(derived_panels "$bad")" = f ] || fail "075: panels $bad are taken"
done
fw_refused "$(panels='[{"score": "0.5"}]' dentry); $dline; $drank" "075: a figure as text in what a derived list says of itself" "forward_log_entries_derived"
fw_refused "$(dentry contribution "'0.5'"); $dline; $drank" "075: a figure for a derived list's model" "forward_log_entries_derived"
fw_refused "$(code="'0.5'" dentry); $dline; $drank" "075: a figure for a derived list's code" "forward_log_entries_derived"
fw_refused "$(criteria="'0.5'" dentry); $dline; $drank" "075: a figure for a derived list's definition" "forward_log_entries_derived"
fw_refused "$(panels="$mixdef" dentry contribution "$mix" NULL "$dtags" "'equal_weight_mix', false, ARRAY['not_named'], 101"); $dline; $drank" "075: a derived mix, which breaks several parts of the shape" "forward_log_entries_derived"
# 075 again, as after a lost ledger, changes nothing; and a function of its names that an application role owns is not adopted.
rules() { sql "SELECT md5(string_agg(d, '|' ORDER BY d)) FROM (
  SELECT conname || pg_get_constraintdef(oid) AS d FROM pg_constraint WHERE conrelid::regclass::text LIKE 'forward_log%'
  UNION ALL SELECT tgrelid::regclass::text || pg_get_triggerdef(oid) || tgenabled::text FROM pg_trigger WHERE tgrelid::regclass::text LIKE 'forward_log%' AND NOT tgisinternal
  UNION ALL SELECT pg_get_functiondef(oid) || coalesce(proacl::text, '') FROM pg_proc WHERE proname LIKE 'forward_log%' AND prokind = 'f'
  UNION ALL SELECT attrelid::regclass::text || attname || attnotnull::text FROM pg_attribute WHERE attrelid::regclass::text LIKE 'forward_log%' AND attnum > 0) x"; }
before="$(snapshot) $(rules)"
again075() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '075'"
  migrate 2>&1
}
out="$(again075)" || fail "075 re-run: $out"
[ "$(snapshot) $(rules)" = "$before" ] || fail "the re-run of 075 changed the forward log or a rule of it"
for f in "forward_log_tags_derived(text[], text[])" "forward_log_derived_panels(jsonb)" "forward_log_score_guard()" "forward_log_derived_whole()"; do
  sql "ALTER FUNCTION $f OWNER TO marketstore"
  if out="$(again075)"; then fail "075 adopted $f, which marketstore owns"; fi
  grep -q "refusing to replace functions not owned by" <<<"$out" || fail "075: wrong refusal of marketstore's function: $out"
  sql "ALTER FUNCTION $f OWNER TO CURRENT_USER"
done
out="$(again075)" || fail "075 re-run: $out"
if out="$(sql "BEGIN; ALTER TABLE forward_log_entries DISABLE TRIGGER USER; UPDATE forward_log_entries SET subscription_ids = ARRAY['sharadar/x'], vendor_tags = $dtags WHERE entry_id = '$E1'; ROLLBACK" 2>&1)"; then fail "075: a derived entry names a subscription"; fi
grep -q forward_log_entries_free <<<"$out" || fail "075: a derived entry with a subscription: wrong failure: $out"
# Every query of the page, as that login: a month with entries, and one with none.
page_sql() { # month
  DASH="$chart/../../../platform/observability/files/private-orgs/monthly-ranking.json" MONTH="$1" python3 -I - <<'PY'
import json, os
d = json.load(open(os.environ["DASH"]))
panels = [q for p in d["panels"] for q in [p, *p.get("panels", [])]]   # those inside the closed row too
queries = [v["query"] for v in d["templating"]["list"]] + [t["rawSql"] for p in panels for t in p.get("targets", [])]
assert len(queries) == 23, len(queries)
for q in queries:
    q = q.replace("$period", os.environ["MONTH"])
    assert "$" not in q, q
    print(q + ";")
PY
}
for month in 2099-04 1999-01; do
  page_sql "$month" >"$work/page052.sql" || fail "052: reading the page's queries"
  PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page052.sql" >"$work/page052.$month" || fail "052: a query of the page fails as the login"
done
grep -q "^$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM')")$" "$work/page052.1999-01" || fail "052: the current month is not offered"
[ "$(grep -c 'no ranking recorded for this month' "$work/page052.1999-01")" = 2 ] || fail "052: an empty month does not say so for both books"
[ "$(grep -c 'no ranking recorded for this month' "$work/page052.2099-04")" = 1 ] || fail "052: the Roth book without a ranking does not say so"
grep -q '^New money|[0-9]*: 12m elastic net|untested|12.89|' "$work/page052.2099-04" ||
  fail "052: the record: $(cat "$work/page052.2099-04")"
grep -q '|2099-01|m1$' "$work/page052.2099-04" || fail "052: the record does not say which model and month a line is: $(cat "$work/page052.2099-04")"
grep -q '^New money|[0-9]*: 12m elastic net|.*|1m: 1|' "$work/page052.2099-04" || fail "052: the record does not count its months: $(cat "$work/page052.2099-04")"
# The operator's picks are scored in the report (above) and nowhere in what this login can read.
[ "$(page "SELECT string_agg(DISTINCT book, ',' ORDER BY book) FROM forward_log_record_v")" = "contribution,roth_monthly" ] || fail "052: the record's books: $(page "SELECT string_agg(DISTINCT book, ',') FROM forward_log_record_v")"
[ "$(sql "SELECT count(*) FROM (SELECT book, label, horizon_months, points, entries, status FROM forward_log_report() WHERE section = 'record' AND book <> 'operator' EXCEPT ALL SELECT book, label, horizon_months, points, entries, status FROM forward_log_record_v) d")" = 0 ] || fail "052: the record differs from the report"
for q in "SELECT count(*) FROM monthly_report_v" "SELECT count(*) FROM forward_log_report()"; do
  if out="$(page "$q" 2>&1)"; then fail "052: the private Grafana can run: $q"; fi
  grep -q "permission denied" <<<"$out" || fail "052: $q failed otherwise: $out"
done
if out="$(sql "SET ROLE grafana; SELECT count(*) FROM forward_log_record()" 2>&1)"; then fail "052: the main Grafana runs the record"; fi
for t in forward_log_entries forward_log_lines forward_log_rankings forward_log_message_lines forward_log_events monthly_report_v \
  forward_log_models_v forward_log_ranking_v forward_log_head_v forward_log_record_v; do
  if out="$(sql "SET ROLE grafana; SELECT count(*) FROM $t" 2>&1)"; then fail "052: the main Grafana reads $t"; fi
  grep -q "permission denied" <<<"$out" || fail "052: reading $t failed otherwise: $out"
done
if out="$(sql "SET ROLE grafana; SELECT count(*) FROM forward_log_report()" 2>&1)"; then fail "052: the main Grafana runs the report"; fi
for t in forward_log_entries forward_log_rankings forward_log_lines kalshi_trade_log operator_pick_entries operator_pick_lines; do
  if out="$(page "SELECT count(*) FROM $t" 2>&1)"; then fail "052: the private Grafana reads the table $t"; fi
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '052'"
out="$(migrate)" || fail "052 re-run: $out"
