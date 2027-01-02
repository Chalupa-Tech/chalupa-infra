# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 064
# Rights: marketstore loses UPDATE,DELETE on sec_company_names
# Rights: marketstore loses INSERT,UPDATE,DELETE on sec_companies_to_read security_id_jobs security_id_joins security_id_pointers security_rule_lists security_rule_facts security_rule_ids security_rule_symbols security_rule_runs
# Rights: rig_reader reads security_id_pointers
echo "== a renamed stock keeps its id: pointers from lists read again, withdrawn when a fact changes, read as of any evening (064)"
[ "$(sql "SELECT count(*) FROM security_id_pointers")" = 0 ] || fail "064: a section before this one left pointers"
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name IN ('assign_security_ids', 'point_security_ids')" >/dev/null
# replica: earlier sections' practice rankings and forward log still name securities, and nothing after this reads them.
sql "SET session_replication_role = replica; DELETE FROM security_symbols; DELETE FROM security_id_runs; DELETE FROM securities; DELETE FROM listing_snapshot_runs; DELETE FROM listing_snapshots; RESET session_replication_role"
sql "CREATE SCHEMA t064; CREATE TABLE t064.now (symbol text PRIMARY KEY, name text, class text, cik bigint)"
# One evening: the list as t064.now has it, read by today's job and then by the rule. The first row is the other exchange list's.
sql "CREATE FUNCTION t064.list(day date, done timestamptz DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS \$\$
DECLARE run uuid := gen_random_uuid();
BEGIN
  INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES (run, day, 'loading');
  INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, is_etf, is_test_issue, security_class, raw, received_at)
    SELECT run, day, CASE WHEN n.symbol = 'AAA' THEN 'otherlisted' ELSE 'nasdaqlisted' END, n.symbol, n.name, false, false, n.class, '{}', now() FROM t064.now n;
  INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, cik, security_class, raw, received_at)
    SELECT run, day, 'sec_company_tickers', replace(n.symbol, '.', '-'), n.name, n.cik, 'other', '{}', now() FROM t064.now n WHERE n.cik IS NOT NULL;
  IF done IS NOT NULL THEN   -- 014's trigger gives a completed run the time of now
    ALTER TABLE listing_snapshot_runs DISABLE TRIGGER listing_snapshot_runs_guard;
  END IF;
  INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
    SELECT run, day, (SELECT jsonb_object_agg(c.source, c.n) FROM (SELECT l.source, count(*) n FROM listing_snapshots l WHERE l.run_id = run GROUP BY 1) c), 'complete', coalesce(done, now());
  ALTER TABLE listing_snapshot_runs ENABLE TRIGGER listing_snapshot_runs_guard;
END \$\$"
day064() {
  sql "SELECT t064.list('$1'); SELECT assign_security_ids(NULL, '{\"first_min\": 1}')" >/dev/null
  sql "SELECT point_security_ids(NULL, ${2:-NULL})" >/dev/null
}
days064() { sql "SELECT to_char(d, 'YYYY-MM-DD') FROM generate_series(DATE '$1', DATE '$2', INTERVAL '1 day') d"; }
through064() {
  local d
  for d in $(days064 "$1" "$2"); do day064 "$d"; done
}
now064() { sql "SELECT clock_timestamp()"; }
# The security a ticker named on a day, by what was recorded at a moment (default now), as the first ticker published for it.
who064() {
  local at="now()"
  [ -z "${3:-}" ] || at="'$3'"
  sql "SELECT coalesce((SELECT y.symbol FROM security_symbols y WHERE y.security_id = l.security_id AND y.source = 'listing' ORDER BY y.valid_from LIMIT 1), 'none')
                  FROM security_listings_as_of($at) l WHERE l.symbol = '$1' AND l.valid_from <= '$2' AND (l.valid_to IS NULL OR l.valid_to >= '$2')" | paste -sd, -
}
is064() {
  local got
  got="$(who064 "$1" "$2" "${4:-}")"
  [ "$got" = "$3" ] || fail "064: $1 on $2 is ${got:-nothing}, not $3: $5"
}
change064() { sql "$1" >/dev/null; }
new064() { change064 "DELETE FROM t064.now WHERE symbol = '$1'; INSERT INTO t064.now VALUES ('$2', '$3', '$4', ${5:-NULL})"; } # OLD NEW name class number
change064 "INSERT INTO t064.now VALUES
  ('AAA', 'Quiet Inc', 'common', 1), ('LATE', 'Fulcrum Inc', 'common', 10), ('CORR', 'Mistaken Inc', 'common', 20), ('OTHR', 'Other Corp', 'common', 21),
  ('BRF', 'Target Inc', 'common', 25), ('BLNK', 'Blank Check Acquisition', 'common', 30), ('BLNKW', 'Blank Check Acquisition Warrants', 'warrant', NULL), ('BLNKZ', 'Blank Check Acquisition Series Z Warrants', 'warrant', 30),
  ('TWIC', 'First Name Inc', 'common', 40), ('AWAY', 'Away Inc', 'common', 50), ('RECD', 'Research Alliance Corp', 'common', 60), ('RECDU', 'Research Alliance Corp Units', 'unit', NULL), ('RECDW', 'Research Alliance Corp Warrants', 'warrant', NULL), ('RECDX', 'Quality Bond Fund', 'other', NULL), ('RECDAW', 'Recda Corp Warrants', 'warrant', NULL), ('OAKHA', 'Oakhurst Adams Corp', 'common', 91), ('RECDB', 'Recdb Corp', 'common', 92), ('RECDBW', 'Recdb Corp Warrants', 'warrant', NULL), ('REVK', 'Revoked Corp', 'common', 65), ('UNDT', 'Undated Corp', 'common', 66), ('TWCE', 'Twice Renamed Corp', 'common', 67), ('PREF', 'Preferred Payer Inc', 'common', 70), ('PREF\$A', 'Preferred Payer Inc Series A Preferred', 'preferred', NULL),
  ('SWPA', 'Falconara Inc', 'common', 80), ('SWPB', 'Lumenium Inc', 'common', 81)"
through064 2091-01-01 2091-01-03
[ "$(sql "SELECT count(*) FROM security_id_pointers")" = 0 ] || fail "064: a quiet market has pointers"

# January 4: names and tickers change on one day and the SEC has no number yet.
new064 LATE SLTE "Slate Medicines Inc" common
new064 CORR WRNG "Someone Else Inc" common
new064 BRF BUYR "Buyer Holdings Inc" common # the buyer, soon shown under its target's number for three lists
new064 BLNK MRGD "Merged Robotics Inc" common 30
new064 BLNKW MRGDW "Merged Robotics Inc Warrants" warrant 30 # the old warrant had no number, and another warrant that ended the same day has the company's
change064 "DELETE FROM t064.now WHERE symbol = 'BLNKZ'"
new064 TWIC TWO "Second Name Inc" common
change064 "DELETE FROM t064.now WHERE symbol = 'AWAY'"
new064 RECD OAKH "Oak Hill Bio Inc" common
new064 RECDU OAKHU "Oak Hill Bio Inc Units" unit
new064 RECDW OAKHW "Oak Hill Bio Inc Warrants" warrant      # soon given another company's number
new064 RECDAW OAKHAW "Oakhurst Adams Corp Warrants" warrant # OAKHA's, whose ticker only begins like OAKH
new064 RECDBW OAKHBW "Oak Hill Bio Inc B Warrants" warrant  # the old one was RECDB's
new064 RECDX OAKHX "Daily Oil Fund" other                   # two funds whose tickers end alike by chance
new064 REVK RVKD "Wrongly Linked Inc" common
new064 TWCE TWCF "Twice Second Inc" common # renamed again later, on a record without dates
new064 UNDT UNDN "Undated New Inc" common  # its record will not say which of two former names came first
new064 PREF PAYR "Payer Renamed Inc" common
new064 'PREF$A' 'PAYR$B' "Payer Renamed Inc Series B Preferred" preferred                                                                    # series A ends and series B begins: not the same security
change064 "UPDATE t064.now SET name = CASE symbol WHEN 'SWPA' THEN 'Lumenium Inc' ELSE 'Falconara Inc' END WHERE symbol IN ('SWPA', 'SWPB')" # the numbers follow two days later
through064 2091-01-04 2091-01-05
is064 SLTE 2091-01-04 SLTE "" "no number yet, so a stock of its own"
[ "$(sql "SELECT string_agg(cik::text, ',' ORDER BY cik) FROM sec_companies_to_read")" = "10,20,25,30,40,50,60,65,66,67,70" ] || fail "064: the companies to read are $(sql "SELECT string_agg(cik::text, ',' ORDER BY cik) FROM sec_companies_to_read")"
early="$(now064)"
change064 "UPDATE t064.now SET cik = CASE symbol WHEN 'SLTE' THEN 10 WHEN 'WRNG' THEN 20 WHEN 'BUYR' THEN 25 WHEN 'OAKHW' THEN 99 WHEN 'TWO' THEN 40 WHEN 'PAYR' THEN 70 WHEN 'SWPA' THEN 81 WHEN 'SWPB' THEN 80 END WHERE symbol IN ('SLTE', 'WRNG', 'BUYR', 'OAKHW', 'TWO', 'PAYR', 'SWPA', 'SWPB')"
through064 2091-01-06 2091-01-08
change064 "UPDATE t064.now SET cik = 26 WHERE symbol = 'BUYR'" # the SEC corrects it
day064 2091-01-09
is064 SLTE 2091-01-06 SLTE "" "its number has stood for four lists, not five"
between="$(now064)"
day064 2091-01-10
is064 SLTE 2091-01-04 LATE "" "the number stood for five lists: the same stock from its first day"
is064 SLTE 2091-01-10 LATE "" "and on every day after"
is064 LATE 2091-01-03 LATE "" "the old ticker as before"
is064 SLTE 2091-01-04 SLTE "$between" "asked as of the evening before the fifth list"
is064 SLTE 2091-01-04 SLTE "$early" "asked as of two days after the rename"
is064 WRNG 2091-01-04 CORR "" "joined by a number that will be corrected"
is064 BUYR 2091-01-04 BUYR "" "a number that stood for three lists joins nothing late"
[ "$(sql "SELECT count(*) FROM security_id_pointers WHERE symbol = 'BUYR'")" = 0 ] || fail "064: BUYR was joined by a number that stood for three lists"
is064 TWO 2091-01-04 TWIC "" "the first of two renames"
is064 'PAYR$B' 2091-01-04 'PAYR$B' "" "another series is another security"
is064 PAYR 2091-01-04 PREF "" "the company it belongs to"
is064 MRGD 2091-01-04 BLNK "" "a rename with its number at once"
is064 MRGDW 2091-01-04 BLNKW "" "the warrant with the same ending, though another retired one carries the number"
is064 SWPB 2091-01-04 SWPA "" "two companies swapped tickers"
is064 SWPA 2091-01-04 SWPB "" "two companies swapped tickers"
is064 SWPA 2091-01-03 SWPA "" "before the swap"
is064 OAKH 2091-01-10 OAKH "" "no number and no record read"

# The SEC's record of the old company, read on the 10th, has the new name after the old one; its number never comes. A former name without an end proves nothing and stops nothing.
sql "SET ROLE marketstore; INSERT INTO sec_company_names (cik, read_at, name, former_names) VALUES
       (60, '2091-01-10 22:00-05', 'OAK HILL BIO, INC. /DE/', '[{\"name\": \"RESEARCH ALLIANCE CORP\", \"from\": \"2088-01-01T05:00:00.000Z\", \"to\": \"2091-01-02T05:00:00.000Z\"}]'),
       (67, '2091-01-10 22:00-05', 'Twice Second Inc', '[{\"name\": \"Twice Renamed Corp\", \"to\": \"\"}]'),
       (66, '2091-01-10 22:00-05', 'Undated Third Inc', '[{\"name\": \"Undated Corp\", \"to\": \"\"}, {\"name\": \"Undated New Inc\", \"to\": \"2091-01-05\"}]'),
       (65, '2091-01-10 22:00-05', 'Wrongly Linked Inc', '[{\"name\": \"Revoked Corp\", \"from\": \"2088-01-01\", \"to\": \"2091-01-02\"}]'),
       (20, '2091-01-10 22:00-05', 'Mistaken Inc', '[{\"name\": \"Mistake Corp\", \"from\": \"\", \"to\": \"\"}, {\"name\": \"Mistook Corp\", \"from\": null, \"to\": null}]')"
unread="$(now064)"
sql "SELECT point_security_ids(NULL, NULL)" >/dev/null
is064 OAKH 2091-01-04 RECD "" "the company's own record says it was renamed"
is064 OAKH 2091-01-04 OAKH "$unread" "not known before the record was read"
is064 OAKHU 2091-01-04 RECDU "" "its units follow by the same ending"
is064 OAKHW 2091-01-04 OAKHW "" "a warrant with another company's number does not"
is064 OAKHAW 2091-01-04 OAKHAW "" "a warrant follows its own company, not a shorter ticker"
is064 OAKHBW 2091-01-04 OAKHBW "" "nor does it take the id of another company's old warrant"
is064 OAKHX 2091-01-04 OAKHX "" "a fund does not follow a company it has nothing to do with"
is064 RVKD 2091-01-04 REVK "" "joined by a record that the SEC will correct"
is064 UNDN 2091-01-04 UNDN "" "a former name without an end does not say that it came first"
[ "$(sql "SELECT listed_company_words('Preferred Bank Common Stock') || ',' || listed_company_words('Oak Hill, Inc. - Class A')")" = "preferred bank,oak hill inc" ] || fail "064: a company called Preferred"
[ "$(sql "SELECT because || ' ' || old_symbol || ' ' || old_cik || ' ' || in_force || ' ' || right(sec_page, 14) FROM security_id_joins WHERE new_symbol = 'OAKH'")" = "company_record RECD 60 true CIK=0000000060" ] ||
  fail "064: the readable row of OAKH: $(sql "SELECT * FROM security_id_joins WHERE new_symbol = 'OAKH'")"
if out="$(sql "SET ROLE marketstore; UPDATE sec_company_names SET name = 'x'" 2>&1)"; then fail "064: the store changed a company's record"; fi
for bad in '{}' 'null' '[null]' '[{}]' '[{"name": " ", "to": ""}]' '[{"name": "A", "to": "0000-01-01T00:00:00Z"}]' '[{"name": "A", "to": "infinity"}]' '[{"name": "A", "to": "soon"}]' '[{"name": "A", "to": "2090-02-30"}]'; do
  if out="$(sql "SET ROLE marketstore; INSERT INTO sec_company_names (cik, read_at, name, former_names) VALUES (99, '2091-01-10 22:00-05', 'Bad Corp', '$bad')" 2>&1)"; then fail "064: a record the rule cannot read was stored: $bad"; fi
done
if out="$(sql "DELETE FROM security_id_pointers" 2>&1)"; then fail "064: a pointer was deleted"; fi
grep -q "rows are added and never changed" <<<"$out" || fail "064: wrong refusal of a deleted pointer: $out"

# The SEC corrects WRNG's number: the pointer is withdrawn, and a reader of the evening between still gets it. TWO is renamed again.
joined="$(now064)"
sql "SET ROLE marketstore; INSERT INTO sec_company_names (cik, read_at, name, former_names) VALUES (65, '2091-01-11 22:00-05', 'Revoked Corp', '[]'),
  (67, '2091-01-11 23:00-05', 'Twice Third Inc', '[{\"name\": \"Twice Second Inc\", \"to\": \"2091-01-11\"}, {\"name\": \"Twice Renamed Corp\", \"to\": \"2091-01-11\"}]'),
  (67, '2091-01-11 22:00-05', 'Twice Third Inc', '[{\"name\": \"Twice Second Inc\", \"to\": \"2091-01-11\"}, {\"name\": \"Twice Renamed Corp\", \"to\": \"\"}]')" # the former name is gone
change064 "UPDATE t064.now SET cik = 22 WHERE symbol = 'WRNG'"
new064 TWO THRE "Third Name Inc" common
through064 2091-01-11 2091-01-13
change064 "UPDATE t064.now SET cik = 40 WHERE symbol = 'THRE'"
through064 2091-01-14 2091-01-19
is064 WRNG 2091-01-04 WRNG "" "the number it was joined by was wrong"
is064 WRNG 2091-01-19 WRNG "" "and is on every day after"
is064 WRNG 2091-01-04 CORR "$joined" "what was published in between stays readable"
is064 WRNG 2091-01-04 WRNG "$early" "and what was before it"
[ "$(sql "SELECT string_agg(because, ',' ORDER BY pointer_id) FROM security_id_pointers WHERE symbol = 'WRNG'")" = "late_number,withdrawn" ] || fail "064: WRNG's rows"
is064 THRE 2091-01-11 TWIC "" "renamed twice in eight days: one stock"
is064 TWO 2091-01-05 TWIC "" "the first rename stands after the second"
is064 OAKH 2091-01-19 RECD "" "a join by the record stands while no number has come"
is064 RVKD 2091-01-04 RVKD "" "the SEC's record no longer has the former name"
is064 RVKD 2091-01-04 REVK "$joined" "and did when it was joined"
is064 TWCF 2091-01-04 TWCE "" "a later record that leaves the order open takes nothing back"
[ "$(sql "SELECT count(*) FROM security_id_pointers q WHERE q.security_id <> q.means_id AND EXISTS (SELECT 1 FROM security_id_pointers z WHERE z.security_id = q.means_id AND z.from_day <= q.from_day AND z.means_id <> z.security_id) AND q.symbol NOT IN ('SWPA', 'SWPB')")" = 0 ] ||
  fail "064: a pointer leads to an id that itself points on"

# Nothing new: nothing is written, also when the rule reads everything again.
rows064() { sql "SELECT count(*) || ' ' || (SELECT count(*) FROM security_rule_runs) FROM security_id_pointers"; }
was="$(rows064)"
sql "SELECT point_security_ids(NULL, NULL)" >/dev/null
[ "$(rows064)" = "$was" ] || fail "064: a second reading wrote something: $was, then $(rows064)"
sql "SELECT point_security_ids(NULL, '{\"again\": true}')" >/dev/null
[ "$(rows064 | cut -d' ' -f1)" = "${was% *}" ] || fail "064: reading it all again added pointers"
if out="$(sql "SELECT point_security_ids(NULL, '{\"stnad\": 3}')" 2>&1)"; then fail "064: a mistyped option was taken"; fi
if out="$(sql "SELECT point_security_ids(NULL, '{\"stand\": 1}')" 2>&1)"; then fail "064: a run by hand under another rule was taken"; fi
# More pointers at once than allowed is a broken file: none is written.
new064 AAA AAB "Quiet Renamed Inc" common
new064 OTHR OTHS "Other Renamed Corp" common
change064 "INSERT INTO t064.now VALUES ('AAA', 'Stand In Inc', 'common', 2)"
day064 2091-01-20
change064 "UPDATE t064.now SET cik = CASE symbol WHEN 'AAB' THEN 1 WHEN 'OTHS' THEN 21 END WHERE symbol IN ('AAB', 'OTHS')"
through064 2091-01-21 2091-01-24
sql "SELECT t064.list('2091-01-25'); SELECT assign_security_ids(NULL, NULL)" >/dev/null
was="$(rows064)"
if out="$(sql "SELECT point_security_ids(NULL, '{\"allow\": 1}')" 2>&1)"; then fail "064: two pointers were written where one is allowed"; fi
grep -q "2 pointer rows" <<<"$out" || fail "064: wrong refusal of two pointers: $out"
[ "$(rows064)" = "$was" ] || fail "064: a refused run left something"
sql "SELECT point_security_ids(NULL, NULL)" >/dev/null
is064 AAB 2091-01-20 AAA "" "the old ticker is another company's from that very day"
is064 OTHS 2091-01-20 OTHR "" "the rest of the refused run"

# A ticker comes back after 100 days under its old name and number, long after its last list was settled.
for d in 2091-02-10 2091-03-01 2091-03-20 2091-04-10; do day064 "$d"; done
change064 "INSERT INTO t064.now VALUES ('AWAY', 'Away Inc', 'common', 50)"
through064 2091-04-14 2091-04-15
is064 AWAY 2091-04-14 AWAY "" "back after 100 days"
[ "$(sql "SELECT count(DISTINCT security_id) FROM security_symbols WHERE symbol = 'AWAY' AND source = 'listing'")" = 1 ] || fail "064: AWAY has two published ids"
[ "$(sql "SELECT count(*) FROM security_id_pointers WHERE symbol = 'AWAY'")" = 0 ] || fail "064: AWAY has a pointer"
# Its second stretch is settled a month later: the rule itself gave it the security it had.
through064 2091-05-20 2091-05-21
[ "$(sql "SELECT count(*) || ' ' || count(DISTINCT rule_id) FROM security_rule_symbols WHERE symbol = 'AWAY'")" = "2 1" ] || fail "064: the rule's own AWAY: $(sql "SELECT * FROM security_rule_symbols WHERE symbol = 'AWAY'")"
# The rule's state made again from the first list says the same.
was="$(rows064 | cut -d' ' -f1) $(sql "SELECT md5(string_agg(y.symbol || y.from_no || coalesce(y.to_no, 0) || i.name, ',' ORDER BY y.symbol, y.from_no)) FROM security_rule_symbols y JOIN security_rule_ids i USING (rule_id)")"
sql "DELETE FROM security_rule_symbols; DELETE FROM security_rule_ids; DELETE FROM security_rule_facts; DELETE FROM security_rule_lists; SELECT point_security_ids(NULL, '{\"again\": true}')" >/dev/null
[ "$(rows064 | cut -d' ' -f1) $(sql "SELECT md5(string_agg(y.symbol || y.from_no || coalesce(y.to_no, 0) || i.name, ',' ORDER BY y.symbol, y.from_no)) FROM security_rule_symbols y JOIN security_rule_ids i USING (rule_id)")" = "$was" ] || fail "064: the state made again differs"
is064 SLTE 2091-04-15 LATE "" "a join made months ago"
is064 OAKH 2091-04-15 RECD "" "a join by the record, its number never given"
is064 WRNG 2091-01-05 CORR "$joined" "what was published in January, asked in April"
[ "$(sql "SELECT security_id_meant(p.security_id, '2091-04-15') = p.means_id AND security_id_meant(p.security_id, '2091-01-03') = p.security_id FROM security_id_pointers p WHERE p.symbol = 'SLTE'")" = t ] || fail "064: security_id_meant on SLTE"

# Who may read and write what.
sql "SET ROLE rig_reader; SELECT count(*) FROM security_listings_as_of(); SELECT security_id_meant(1, CURRENT_DATE)" >/dev/null || fail "064: rig_reader cannot follow a pointer"
sql "SET ROLE pricereader; SELECT count(*) FROM sec_companies_to_read" >/dev/null || fail "064: the feed's login cannot read which companies to ask for"
for t in security_id_pointers security_rule_facts security_rule_lists security_rule_ids security_rule_symbols security_rule_runs; do
  [ "$(sql "SELECT has_table_privilege('marketstore', 'public.$t', 'INSERT, UPDATE, DELETE') OR has_table_privilege('pricereader', 'public.$t', 'SELECT')")" = f ] || fail "064: a login has more on $t than it needs"
done
for f in "point_security_ids(integer, jsonb)" "security_rule_day(integer)" "security_rule_numbers(integer, date, integer)"; do
  [ "$(sql "SELECT has_function_privilege('marketstore', 'public.$f', 'EXECUTE')")" = f ] || fail "064: the store can run $f"
done

# On these few tickers a run is a fraction of a second; seconds would be a plan or a compiler that the live lists pay for 400 times over.
echo "   a run of the rule: $(sql "SELECT count(*) || ' runs, ' || to_char(avg(took), 'SS.MS') || ' s on average, ' || to_char(max(took), 'SS.MS') || ' s at most' FROM security_rule_runs")"
[ "$(sql "SELECT max(took) < INTERVAL '5 seconds' FROM security_rule_runs")" = t ] || fail "064: a run of the rule takes seconds on thirty tickers"

# The exporter's query for SecurityIdsNotRead, as it runs. The dates above are not of the last week, so nothing waits until one is.
jobs_query="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["security_id_jobs"]["query"])')"
jobs064() { sql "SELECT string_agg(database_job || ' ' || (waiting_seconds > 7200), ',' ORDER BY database_job) FROM security_id_jobs"; }
sql "SET ROLE pg_monitor; $jobs_query" >/dev/null || fail "064: the query as exported"
[ "$(jobs064)" = "assign_security_ids false,point_security_ids false" ] || fail "064: the jobs wait for something: $(jobs064)"
# A list of today completed three hours ago: no job reads a date before the last it read, so it waits for the first, and once that has it, for the second.
today="$(sql "SELECT (now() AT TIME ZONE 'America/New_York')::date")"
sql "SELECT t064.list('$today', now() - INTERVAL '3 hours')" >/dev/null
[ "$(jobs064)" = "assign_security_ids true,point_security_ids false" ] || fail "064: a list assign_security_ids never read: $(jobs064)"
sql "INSERT INTO security_id_runs (snapshot_date, run_id, listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous, processed_at)
       SELECT c.snapshot_date, c.run_id, 0, 0, 0, 0, 0, 0, 0, 0, now() - INTERVAL '3 hours' FROM listing_snapshot_complete_runs c WHERE c.snapshot_date = '$today'"
[ "$(jobs064)" = "assign_security_ids false,point_security_ids true" ] || fail "064: a list point_security_ids never read: $(jobs064)"
sql "UPDATE security_id_runs SET processed_at = now() WHERE snapshot_date = '$today'; INSERT INTO sec_company_names (cik, read_at, name, former_names, recorded_at) VALUES (98, now() - INTERVAL '3 hours', 'Unread Corp', '[]', now() - INTERVAL '3 hours')"
sql "UPDATE security_rule_runs SET names_read_at = now() - INTERVAL '4 hours'; INSERT INTO security_rule_lists SELECT max(list_no) + 1, '$today', gen_random_uuid() FROM security_rule_lists"
[ "$(jobs064)" = "assign_security_ids false,point_security_ids true" ] || fail "064: a company's record that no run saw: $(jobs064)"
# The purge as the migration's header gives it: no ticker, name or class of the lists stays in this migration's tables.
purge="$(sed -n '/^-- transaction and with this job paused/,/^-- What stays says/p' "$chart/migrations/064_security_id_pointers.sql" | sed '1d;$d;s/^-- *//')"
[ "$(sql "BEGIN; $purge SELECT (SELECT count(*) FROM security_rule_symbols) + (SELECT count(*) FROM security_rule_ids) + (SELECT count(*) FROM security_rule_facts)
          + (SELECT count(*) FROM security_id_pointers WHERE symbol <> '' OR means_symbol IS NOT NULL) || ' ' || (SELECT count(*) > 0 FROM security_id_pointers); ROLLBACK" | grep ' ')" = "0 true" ] || fail "064: the purge leaves something"
if out="$(sql "BEGIN; $purge SELECT point_security_ids(NULL, NULL); COMMIT" 2>&1)"; then fail "064: the job went on after a purge"; fi
grep -q 'the lists were purged' <<<"$out" || fail "064: after a purge: $out"
sql "DROP SCHEMA t064 CASCADE"
