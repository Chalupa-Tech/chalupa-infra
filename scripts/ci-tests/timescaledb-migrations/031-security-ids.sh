# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 031
# Rights: marketstore loses INSERT,UPDATE,DELETE on securities security_symbols security_id_runs
# Rights: rig_reader reads securities security_id_runs security_symbols
# Rights: forward_log_writer reads security_id_runs security_symbols
echo "== security ids (031): kept through renames and new numbers, minted for another company, one row a source"
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'assign_security_ids'" >/dev/null
sql "DELETE FROM security_symbols; DELETE FROM security_id_runs; DELETE FROM securities"
[ "$(sql "SELECT count(*) FROM listing_snapshot_complete_runs WHERE snapshot_date >= DATE '2090-01-01'")" = 0 ] || fail "031 fixture: listing runs after 2090 are there already"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs; DELETE FROM listing_snapshots"
listing031() { # date, then each row as symbol|name|class|cik ("" for none); T_ is a test issue
  local day="$1" run p symbol name class cik test src; shift
  run="$(sql "SELECT gen_random_uuid()")"
  sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$run', '$day', 'loading')"
  sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, is_etf, is_test_issue, security_class, raw, received_at)
       VALUES ('$run', '$day', 'otherlisted', 'ZXZZT', 'Test', false, true, 'common', '{}', now())"
  src=otherlisted # the first symbol is the other exchange list's, the rest Nasdaq's
  for p in "$@"; do
    IFS='|' read -r symbol name class cik <<<"$p"
    test=false
    [ "${symbol#ZZT}" = "$symbol" ] || test=true
    sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, is_etf, is_test_issue, security_class, raw, received_at)
         VALUES ('$run', '$day', '$src', '$symbol', '$name', false, $test, '$class', '{}', now())"
    src=nasdaqlisted
    [ -z "$cik" ] || sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, cik, security_class, raw, received_at)
         VALUES ('$run', '$day', 'sec_company_tickers', replace('$symbol', '.', '-'), '$name', $cik, 'other', '{}', now())"
  done
  sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
       SELECT '$run', '$day', (SELECT jsonb_object_agg(source, n) FROM (SELECT source, count(*) n FROM listing_snapshots WHERE run_id = '$run' GROUP BY 1) c), 'complete', now()"
}
assign031() { sql "SELECT assign_security_ids(NULL, ${1:-NULL})" >/dev/null; }
refused031() { # what, expected error text, config
  local out
  if out="$(sql "SELECT assign_security_ids(NULL, ${3:-NULL})" 2>&1)"; then fail "031: $1 was taken"; fi
  grep -q "$2" <<<"$out" || fail "031: wrong refusal of $1: $out"
}
id031() { sql "SELECT security_id FROM security_symbols WHERE source = '${3:-listing}' AND symbol = '$1' AND valid_from <= '$2' AND (valid_to IS NULL OR valid_to >= '$2')"; }
run031() { sql "SELECT concat_ws(' ', listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous) FROM security_id_runs WHERE snapshot_date = '$1'"; }
same031() {
  local a b
  a="$(id031 "$1" "$2")" b="$(id031 "$3" "$4")"
  [ -n "$a" ] && [ "$a" = "$b" ] || fail "031: $1 on $2 is id '$a', $3 on $4 is '$b': $5"
}
other031() {
  local a b
  a="$(id031 "$1" "$2")" b="$(id031 "$3" "$4")"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ] || fail "031: $1 on $2 and $3 on $4 are ids '$a' and '$b': $5"
}
keep=("KEEP|Keep Inc|common|1" "BRK.B|Berk Class B|common|2" "NE.A|Noble A|warrant|3" "NEA|Nuveen|other|4" "AGM\$G|Pref G|preferred|" "ZZT|Test|common|")
trust=("FA|Fund A|other|50" "FB|Fund B|other|50")
listing031 2090-01-02 "${keep[@]}" "${trust[@]}" "SYY|Sysco Holdings|common|96021" "OMEX|Minerals|common|7" "RYET|Formind|common|8" "HAND|Old Co|common|9" "AWAY|Away Co|common|10" "TWO|Twin|common|" "TWP|Twin|common|" "MOVE|Mover|common|20"
refused031 "a first list of 15 symbols" "one of its sources holds 1 symbols"
refused031 "a first list with one source cut short" "one of its sources holds 1 symbols" "'{\"first_min\": 2}'"
assign031 "'{\"first_min\": 1}'"
[ "$(run031 2090-01-02)" = "15 15 0 0 0 0 0 0" ] || fail "031: the first run: $(run031 2090-01-02)"
[ -z "$(id031 ZZT 2090-01-02)" ] || fail "031: a test issue has an id"
same031 BRK.B 2090-01-02 BRK.B 2090-01-02 "present"
for pair in "BRKB finra" "BRK-B sec" "BRK.B schwab"; do
  read -r s src <<<"$pair"
  [ "$(id031 "$s" 2090-01-02 "$src")" = "$(id031 BRK.B 2090-01-02)" ] || fail "031: $s in $src does not join BRK.B"
done
[ -z "$(id031 NEA 2090-01-02 finra)" ] || fail "031: FINRA's NEA names one of two securities"
[ -z "$(id031 "AGM\$G" 2090-01-02 schwab)" ] || fail "031: a preferred share has a schwab symbol by rule"
# Sysco's number alone; OMEX renamed with its name and no number yet; RYET renamed by its number under a new name;
# HAND to another company; MOVE's holder to MOVD on the day another company takes MOVE; one fund of a trust gone and one new; AWAY gone; one Twin for two that went.
listing031 2090-01-03 "${keep[@]}" "FA|Fund A|other|50" "FC|Fund C|other|50" "SYY|Sysco Holdings|common|2134688" "AOMC|Minerals|common|" "FMND|Formind Group|common|8" "HAND|New Co|common|11" "TWQ|Twin|common|" "MOVE|Taker|common|21" "MOVD|Mover|common|20"
assign031
[ "$(run031 2090-01-03)" = "14 4 3 0 6 3 2 1" ] || fail "031: the second run: $(run031 2090-01-03)"
same031 SYY 2090-01-02 SYY 2090-01-03 "a new number alone"
same031 OMEX 2090-01-02 AOMC 2090-01-03 "a rename the SEC has not filed yet"
same031 RYET 2090-01-02 FMND 2090-01-03 "a rename by company number"
other031 HAND 2090-01-02 HAND 2090-01-03 "a symbol given to another company"
same031 MOVE 2090-01-02 MOVD 2090-01-03 "renamed while its symbol was taken"
other031 MOVE 2090-01-02 MOVE 2090-01-03 "the taker of a symbol"
other031 FB 2090-01-02 FC 2090-01-03 "two funds of one trust"
other031 TWO 2090-01-02 TWQ 2090-01-03 "a match with two"
[ -z "$(id031 OMEX 2090-01-03)" ] || fail "031: OMEX is still open after its rename"
[ "$(sql "SELECT cik FROM securities WHERE security_id = $(id031 SYY 2090-01-03)")" = 2134688 ] || fail "031: the new number was not recorded"
[ "$(sql "SELECT minted_for FROM securities WHERE security_id = $(id031 HAND 2090-01-03)")" = handed_over ] || fail "031: HAND's reason"
# AWAY comes back as itself, OMEX as another company; the SEC's file skips BRK-B and its row stays.
listing031 2090-01-06 "${keep[@]/BRK.B|Berk Class B|common|2/BRK.B|Berk Class B|common|}" "FA|Fund A|other|50" "FC|Fund C|other|50" "SYY|Sysco Holdings|common|2134688" "AOMC|Minerals|common|7" "FMND|Formind Group|common|8" "HAND|New Co|common|11" "TWQ|Twin|common|" "AWAY|Away Co|common|10" "OMEX|Omega|common|12" "MOVE|Taker|common|21" "MOVD|Mover|common|20"
assign031
[ "$(run031 2090-01-06)" = "16 1 0 1 0 0 0 0" ] || fail "031: the third run: $(run031 2090-01-06)"
same031 AWAY 2090-01-02 AWAY 2090-01-06 "back after an absence"
other031 OMEX 2090-01-02 OMEX 2090-01-06 "a retired symbol taken by another company"
[ "$(id031 BRK-B 2090-01-06 sec)" = "$(id031 BRK.B 2090-01-02)" ] || fail "031: the SEC's symbol was dropped when its file skipped a day"
[ "$(sql "SELECT cik FROM securities WHERE security_id = $(id031 AOMC 2090-01-06)")" = 7 ] || fail "031: AOMC's number"
# Nothing new to read: nothing changes. Every open symbol has one id, and every id of a run one listing symbol.
state031() { sql "SELECT md5(string_agg(t::text, '' ORDER BY t::text)) FROM (SELECT y::text FROM security_symbols y UNION ALL SELECT s::text FROM securities s UNION ALL SELECT r::text FROM security_id_runs r) t"; }
before031="$(state031)"
assign031
job031() { sql "SELECT alter_job(job_id, scheduled => $1, schedule_interval => INTERVAL '$2') FROM timescaledb_information.jobs WHERE proc_name = 'assign_security_ids'" >/dev/null; }
# 041 and 044 replace 031's function, so a re-run of 031 is followed by one of each: every case here is read by 044's.
again031() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('031', '041', '044')"
  migrate 2>&1
}
for odd in "false 1_hour" "true 1_day"; do # a job someone paused or slowed is reported, not passed over
  read -r on every <<<"$odd"
  job031 "$on" "${every/_/ }"
  if out="$(again031)"; then fail "031 ran over a job with scheduled $on, every $every"; fi
  grep -q "another job than this file" <<<"$out" || fail "031: wrong refusal of a changed job: $out"
done
job031 true "1 hour"
# A function of this name that an application role owns is refused: the job would run it as the owner of the database.
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO marketstore"
if out="$(again031)"; then fail "031 adopted a function marketstore owns"; fi
grep -q "refusing to adopt functions" <<<"$out" || fail "031: wrong refusal of marketstore's function: $out"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO CURRENT_USER"
out="$(again031)" || fail "031 re-run: $out"
job031 false "1 hour"
[ "$(state031)" = "$before031" ] || fail "031: a second read of the same runs, or of the file, changed rows"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name = 'assign_security_ids'")" = 1 ] || fail "031: the job is there more than once"
[ "$(sql "SELECT count(*) FROM (SELECT security_id FROM security_symbols WHERE source = 'listing' AND valid_to IS NULL GROUP BY 1 HAVING count(*) > 1) x")" = 0 ] || fail "031: an id holds two symbols"
# The SEC's file late: LATE's new name comes a day before its new number, SWP's holder takes its number to SWQ while
# SWP's new company has none yet. RB's number changes alone. OLDA becomes OLDB.
name031() { sql "SELECT name FROM securities WHERE security_id = $1"; }
listing031 2090-01-07 "${keep[@]}" "LATE|Elder Works|common|30" "SYSH|Sysco Corporation|common|35" "FRST|First Alpha|common|37" "RB|Reb|common|31" "SWP|Swap Co|common|32" "OLDA|Alias|common|33"
listing031 2090-01-08 "${keep[@]}" "LATE|Junior Works|common|30" "SYSH|Sysco Holdings Corporation|common|35" "FRST|First Beta|common|38" "RB|Reb|common|31" "SWP|Swap Taker|common|" "SWQ|Swap Holder|common|32" "OLDB|Alias|common|33"
listing031 2090-01-09 "${keep[@]}" "LATE|Junior Works|common|40" "SYSH|Sysco Holdings Corporation|common|36" "RB|Reb|common|41" "SWP|Swap Taker|common|42" "SWQ|Swap Holder|common|32"
# Both of OLDA and OLDB back at once, and FB under another fund of its trust.
listing031 2090-01-10 "${keep[@]}" "LATE|Junior Works|common|40" "SYSH|Sysco Holdings Corporation|common|36" "RB|Reb|common|41" "OLDA|Alias|common|33" "OLDB|Alias|common|33" "FB|Fund Z|other|50"
assign031
same031 LATE 2090-01-07 LATE 2090-01-08 "a new name alone"
other031 LATE 2090-01-08 LATE 2090-01-09 "a new number a day after a new name"
[ "$(name031 "$(id031 LATE 2090-01-07)")/$(name031 "$(id031 LATE 2090-01-09)")" = "Elder Works/Junior Works" ] || fail "031: LATE's two companies are not named apart"
same031 RB 2090-01-07 RB 2090-01-09 "a new number alone, again"
same031 SYSH 2090-01-07 SYSH 2090-01-09 "a new parent under a name that starts the same"
other031 FRST 2090-01-07 FRST 2090-01-08 "two companies whose names start with a common word"
other031 SWP 2090-01-07 SWP 2090-01-08 "a symbol whose company took its number to another symbol"
same031 SWP 2090-01-07 SWQ 2090-01-08 "the company that moved"
same031 SWP 2090-01-08 SWP 2090-01-09 "the taker's number, when it comes"
same031 OLDA 2090-01-07 OLDB 2090-01-08 "renamed"
other031 OLDA 2090-01-07 OLDA 2090-01-10 "one id claimed by two symbols"
other031 OLDA 2090-01-10 OLDB 2090-01-10 "two symbols back at once"
other031 FB 2090-01-02 FB 2090-01-10 "another fund of one trust under a returning symbol"
[ "$(sql "SELECT ambiguous FROM security_id_runs WHERE snapshot_date = '2090-01-10'")" = 2 ] || fail "031: two claims on an id were not counted"
rejected031() { # what, statement, the constraint or message that must refuse it
  local out
  if out="$(sql "$2" 2>&1)"; then fail "031: $1 was taken"; fi
  grep -q "$3" <<<"$out" || fail "031: wrong refusal of $1: $out"
}
rb="$(id031 RB 2090-01-10)"
[ -n "$rb" ] || fail "031: RB has no id"
rejected031 "a second open listing symbol of one id" "INSERT INTO security_symbols (security_id, source, symbol, valid_from) VALUES ($rb, 'listing', 'RBX', '2090-01-10')" security_symbols_one_listing
rejected031 "a symbol that names two securities on a date" "INSERT INTO security_symbols (security_id, source, symbol, valid_from, valid_to) VALUES ($rb, 'listing', 'LATE', '2090-01-01', '2090-01-07')" "already names a security"
# Matched by name alone, then another number: PROV renamed to PROW, BACK gone a day. SAME's number agrees, and a new one
# later is SAME's own.
listing031 2090-01-11 "${keep[@]}" "RB|Reb|common|41" "PROV|Pro Co|common|60" "BACK|Bac Co|common|61" "SAME|Sam Co|common|62"
listing031 2090-01-12 "${keep[@]}" "RB|Reb|common|41" "PROW|Pro Co|common|" "SAMF|Sam Co|common|"
listing031 2090-01-13 "${keep[@]}" "RB|Reb|common|41" "PROW|Pro Co|common|70" "BACK|Bac Co|common|" "SAMF|Sam Co|common|62"
listing031 2090-01-14 "${keep[@]}" "RB|Reb|common|41" "PROW|Pro Co|common|70" "BACK|Bac Co|common|71" "SAMF|Sam Co|common|72"
assign031
same031 PROV 2090-01-11 PROW 2090-01-12 "renamed, by name alone"
other031 PROW 2090-01-12 PROW 2090-01-13 "a name match whose number was another"
same031 BACK 2090-01-11 BACK 2090-01-13 "back, by name alone"
other031 BACK 2090-01-13 BACK 2090-01-14 "a return whose number was another"
same031 SAME 2090-01-11 SAMF 2090-01-14 "a name match whose number agreed, and changed later"
# Two securities claim CNF at once: CNF's own holder back, and CNI renamed to it on the same day.
listing031 2090-01-15 "${keep[@]}" "RB|Reb|common|41" "CNF|Con Co|preferred|" "CNI|Con Two|common|"
listing031 2090-01-16 "${keep[@]}" "RB|Reb|common|41" "CNI|Con Two|common|"
assign031
sql "UPDATE securities SET name = 'Con Both', security_class = 'common' WHERE security_id IN ($(id031 CNF 2090-01-15), $(id031 CNI 2090-01-16))"
listing031 2090-01-17 "${keep[@]}" "RB|Reb|common|41" "CNF|Con Both|common|"
assign031
other031 CNF 2090-01-15 CNF 2090-01-17 "a symbol two securities claim: its own"
other031 CNI 2090-01-16 CNF 2090-01-17 "a symbol two securities claim: the renamed one"
[ "$(sql "SELECT ambiguous FROM security_id_runs WHERE snapshot_date = '2090-01-17'")" = 1 ] || fail "031: CNF's two claims were not counted"
# A cosmetic change after COSM's new name does not hide that another company has the symbol. OWN's first holder is back
# after a second one held it. ONE's company has two common shares today, so its number alone does not name ONF.
listing031 2090-01-18 "${keep[@]}" "RB|Reb|common|41" "COSM|Elder Works|common|80" "OWN|Own Co|common|82" "ONE|One Co|common|84" "TWE|Two Co|common|"
listing031 2090-01-19 "${keep[@]}" "RB|Reb|common|41" "COSM|Junior Works|common|80" "OWN|Pwn Co|common|83" "TWE|Two Co|common|84" "ONF|One Renamed|common|84"
listing031 2090-01-20 "${keep[@]}" "RB|Reb|common|41" "COSM|Junior Works Inc|common|80"
listing031 2090-01-21 "${keep[@]}" "RB|Reb|common|41" "COSM|Junior Works Inc|common|81" "OWN|Own Co|common|82"
assign031
same031 COSM 2090-01-18 COSM 2090-01-20 "two new names"
other031 COSM 2090-01-20 COSM 2090-01-21 "a new number after two new names"
other031 OWN 2090-01-18 OWN 2090-01-19 "a second holder"
same031 OWN 2090-01-18 OWN 2090-01-21 "the first holder, back after the second"
other031 ONE 2090-01-18 ONF 2090-01-19 "a number its company has on two securities"
# KIND's ordinary share replaces its ADR, GUESS's class is only guessed anew. HOLD's number moves to a new symbol while
# a company whose name starts the same takes HOLD. SOLE is back while its company lists a second common share.
listing031 2090-01-22 "${keep[@]}" "RB|Reb|common|41" "KIND|Kind Co ADR|adr|90" "GUESS|Guess Co|common|91" "HOLD|Holder One|common|92" "SOLE|Sole Co|common|93" "TURN|Turn Co PLC|common|95"
listing031 2090-01-23 "${keep[@]}" "RB|Reb|common|41" "KIND|Kind Co|common|90" "GUESS|Guess Co|other|91" "HOLD|Holder Two|common|94" "HOLE|Holder One|common|92" "TURN|Turn Co|other|95"
listing031 2090-01-24 "${keep[@]}" "RB|Reb|common|41" "GUESS|Guess Co|common|91" "SOLE|Sole A|common|93" "SOLF|Sole B|common|93" "TURN|Turn Co ADS|adr|95" "HOLG|Holder One|other|92"
assign031
other031 KIND 2090-01-22 KIND 2090-01-23 "another class and another name under one symbol"
same031 TURN 2090-01-22 TURN 2090-01-23 "a class the name no longer tells, again"
other031 TURN 2090-01-23 TURN 2090-01-24 "another class after one the name did not tell"
same031 HOLE 2090-01-23 HOLG 2090-01-24 "renamed while its class is not told"
same031 GUESS 2090-01-22 GUESS 2090-01-24 "a class the name no longer tells"
other031 HOLD 2090-01-22 HOLD 2090-01-23 "a symbol whose old number is on a new one"
same031 HOLD 2090-01-22 HOLE 2090-01-23 "the holder that moved"
other031 SOLE 2090-01-22 SOLE 2090-01-24 "a number two shares have on the day of the return"
# A date that has no listing, or was read, is no date to skip.
refused031 "the skip of a date that has no listing" "nothing was skipped" "'{\"skip\": \"2090-02-18\"}'"
refused031 "a mistyped skip" "unknown option" "'{\"skp\": \"2090-02-18\"}'"
refused031 "the skip of a date already read" "nothing was skipped" "'{\"skip\": \"2090-01-24\"}'"
# A run that lost a row since it completed is refused, the date before it kept; skipping it loses no other date.
for day in 20 21; do listing031 "2090-02-$day" "${keep[@]}" "RB|Reb|common|41"; done
for day in 22 23 24; do listing031 "2090-02-$day" "${keep[@]}"; done
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshots WHERE snapshot_date = '2090-02-21' AND symbol = 'RB' AND source = 'nasdaqlisted' OR snapshot_date = '2090-02-22' AND symbol = 'NEA' AND source = 'nasdaqlisted'"
refused031 "the skip of a date after a bad one" "2090-02-21 holds rows" "'{\"skip\": \"2090-02-23\"}'"
[ -z "$(run031 2090-02-20)" ] || fail "031: a refused skip kept a date"
assign031 2>/dev/null
[ -n "$(run031 2090-02-20)" ] || fail "031: the date before a bad one was lost"
refused031 "a run that lost a row" "holds rows"
assign031 "'{\"skip\": \"2090-02-21\"}'" # with the next date bad as well
refused031 "the next run that lost a row" "2090-02-22 holds rows"
assign031 "'{\"skip\": \"2090-02-22\"}'"
assign031
[ "$(sql "SELECT string_agg(snapshot_date || ' ' || skipped, ', ' ORDER BY snapshot_date) FROM security_id_runs WHERE snapshot_date > '2090-01-24'")" = "2090-02-20 false, 2090-02-21 true, 2090-02-22 true, 2090-02-23 false, 2090-02-24 false" ] || fail "031: the skip"
[ "$(sql "SELECT max(valid_to) FROM security_symbols WHERE source = 'listing' AND symbol = 'RB'")" = 2090-02-20 ] || fail "031: RB ends on a date that was not read"
# The forward log takes only the id a symbol had on the entry's reference date, once that date's listing was read.
# The writer before the column sends none, and is taken.
head031="decode('$(sql "SELECT encode(entry_hash, 'hex') FROM forward_log_entries e WHERE NOT EXISTS (SELECT 1 FROM forward_log_entries n WHERE n.prev_hash = e.entry_hash)")', 'hex')"
E31=20000000-0000-0000-0000-000000000031
log031() { # symbol, line's id, ranking's id, date, and what to add: the ranking is written first
  echo "BEGIN; $(entry "$E31" 2099-03 contribution "'m31'" 12 NULL "$head031" "$(hx 31)");
    INSERT INTO forward_log_rankings (entry_id, symbol, rank, score, security_id) VALUES ('$E31', '$1', 1, 0.5, $3);
    INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id, security_id)
      VALUES ('$E31', 1, '$1', 0.5, 1, 10, '$4', '00000000-0000-0000-0000-0000000000ff', $2); ${5:-}
    SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK"
}
was="$(id031 LATE 2090-01-08)" is="$(id031 LATE 2090-01-09)"
fw "$(log031 LATE "$is" "$is" 2090-01-09)" >/dev/null || fail "031: the log refused the right id"
fw "$(log031 NOID NULL NULL 2090-01-09)" >/dev/null || fail "031: the log refused a name without an id"
fw_refused "$(log031 LATE "$was" "$is" 2090-01-09)" "a pick with its symbol's old id" "forward_log_lines: LATE is written with security id $was"
fw_refused "$(log031 LATE "$is" "$was" 2090-01-09)" "a ranked name with its symbol's old id" "forward_log_rankings: LATE is written with security id $was"
fw "BEGIN; $(entry "$E31" 2099-03 contribution "'m31'" 12 NULL "$head031" "$(hx 31)");
    INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id)
      VALUES ('$E31', 1, 'LATE', 0.5, 1, 10, '2090-01-09', '00000000-0000-0000-0000-0000000000ff');
    INSERT INTO forward_log_rankings (entry_id, symbol, rank, score) VALUES ('$E31', 'LATE', 1, 0.5);
    SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK" >/dev/null || fail "031: the log refused the writer before the column"
keepid="$(id031 KEEP 2090-02-24)"
fw "$(log031 KEEP "$keepid" "$keepid" 2090-02-24)" >/dev/null || fail "031: the log refused an id of the last date read"
fw_refused "$(log031 KEEP "$keepid" "$keepid" 2090-02-25)" "an id on a date not read yet" "the listing of 2090-02-25 was not read"
fw_refused "$(log031 KEEP "$keepid" "$keepid" 2090-02-21)" "an id on a date passed over" "the listing of 2090-02-21 was not read"
fw_refused "$(log031 LATE "$is" "$is" 2090-01-09 "INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id)
      VALUES ('$E31', 2, 'KEEP', 0.4, 1, 10, '2090-01-08', '00000000-0000-0000-0000-0000000000ff');")" "picks of two dates" "closes of two dates"
for src in listing schwab sec finra; do # what ids are made from, and looked up in, is free
  rejected031 "a licensed row of $src" "INSERT INTO security_symbols (security_id, source, symbol, valid_from, vendor, subscription_id) VALUES ($keepid, '$src', 'LIC', '2090-02-20', 'acme', 'sub-1')" security_symbols_free_sources
done
# Two writers at once: the second waits for the first and then sees its row.
two031="INSERT INTO security_symbols (security_id, source, symbol, valid_from, valid_to, vendor, subscription_id) VALUES ($keepid, 'acme', 'RACE'"
sql "BEGIN; $two031, '2090-01-01', '2090-01-09', 'acme', 'sub-1'); SELECT pg_sleep(6); COMMIT" >/dev/null &
first031=$!
for _ in $(seq 50); do
  [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'")" = 0 ] || break
  sleep 0.1
done
rejected031 "an overlap written at the same time" "$two031, '2090-01-05', '2090-01-12', 'acme', 'sub-1')" "already names a security" &
second031=$!
waits=0
for _ in $(seq 30); do
  waits="$(sql "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted")"
  [ "$waits" = 0 ] || break
  sleep 0.1
done
[ "$waits" = 1 ] || fail "031: the second writer did not wait for the first"
rejected031 "a write that would not see another's" "BEGIN ISOLATION LEVEL REPEATABLE READ; $two031, '2090-02-01', '2090-02-02', 'acme', 'sub-1'); COMMIT" "written at read committed"
wait "$second031" || fail "031: the second of two writers"
wait "$first031" || fail "031: the first of two writers failed"
sql "DELETE FROM security_symbols WHERE vendor = 'acme'"
# A list without the numbers of 301 symbols, or cut short by 301, is refused whole until someone says it is real, and that
# counts for the first waiting date alone.
sql "INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for) SELECT 'X' || g, 'common', DATE '2090-01-06', gen_random_uuid(), 'new_symbol' FROM generate_series(1, 301) g;
     INSERT INTO security_symbols (security_id, source, symbol, valid_from) SELECT security_id, 'listing', name, first_seen FROM securities WHERE name ~ '^X[0-9]+$'"
sql "UPDATE securities SET cik = 1000000 + security_id WHERE name ~ '^X[0-9]+$'"
xs=()
for g in $(seq 1 301); do xs+=("X$g|X$g|common|"); done
listing031 2090-02-26 "${keep[@]}" "${xs[@]}"
refused031 "a list without 301 company numbers" "no company number for 301 symbols"
listing031 2090-02-27 "${keep[@]}"
refused031 "an allowance for no run" "go together" "'{\"allow_gone\": 5000}'"
allow031() { echo "'{\"allow_gone\": 5000, \"run\": \"$(sql "SELECT run_id FROM listing_snapshot_complete_runs WHERE snapshot_date = '$1'")\"}'"; }
none031="$(allow031 2090-02-26)"
refused031 "an allowance of nothing" "no company number for 301 symbols" "${none031/5000/null}"
assign031 "$(allow031 2090-02-26)" 2>/dev/null
[ -n "$(run031 2090-02-26)" ] || fail "031: the list was not taken when it was allowed"
refused031 "a list without 301 of the symbols" "not taken as the market"
refused031 "the next list, by an allowance sent again" "not taken as the market" "$(allow031 2090-02-26)"
[ -z "$(run031 2090-02-27)" ] || fail "031: the refused run was recorded"
assign031 "$(allow031 2090-02-27)"
[ -n "$(run031 2090-02-27)" ] || fail "031: the drop was not taken when it was allowed"
# After a purge of the listing symbols no list is read until the ids have them back; then KEEP is the same id. A preferred
# share, whose symbol no other source's row holds, starts again.
pref="$(id031 "AGM\$G" 2090-02-27)"
[ -n "$pref" ] || fail "031: AGM\$G has no id"
sql "UPDATE securities SET name = NULL, former_name = NULL, is_etf = NULL, security_class = 'other'; DELETE FROM security_symbols WHERE source = 'listing'"
listing031 2090-02-28 "${keep[@]}"
refused031 "a list after a purge" "to compare with (a purge)"
sql "INSERT INTO security_symbols (security_id, source, symbol, valid_from) SELECT security_id, 'listing', symbol, valid_from FROM security_symbols WHERE source = 'schwab' AND valid_to IS NULL"
assign031
[ "$(id031 KEEP 2090-02-28)" = "$keepid" ] || fail "031: KEEP has another id after a purge and its repair"
[ "$(id031 "AGM\$G" 2090-02-28)" -gt "$pref" ] || fail "031: AGM\$G did not start a new id after a purge"
# The names that list put back are no change of name: the next day's new company has KEEP. SLID's name changes twice, 27
# days apart, and its number 9 days after that. BLNK has no name for a list, then another company's. HOLP's holder moves
# to HOLQ under a name that tells no class.
listing031 2090-03-01 "${keep[@]:1}" "KEEP|Zeta Corp|common|999" "SLID|Alpha Works|common|96" "BLNK|Blank One|common|98" "HOLP|Palace One|common|110" "NUMB|Figure One|common|120" "FDA|Trust Growth|other|130" "QABC|Orion Corp|common|140"
listing031 2090-03-05 "${keep[@]:1}" "SLID|Beta Works|common|96" "BLNK||other|98" "HOLP|Palace Two|common|111" "HOLQ|Palace One|other|110" "NUMB|Figure One|common|121" "FDA|Trust Value|other|130" "FDB|Trust Growth|other|130" "QABC|Orion Corp Inc|common|140" "QXYZ|Orion Corp|common|"
listing031 2090-04-01 "${keep[@]:1}" "SLID|Gamma Works|common|96" "BLNK|Other Two|common|99" "NUMB|Digit Two|common|121"
listing031 2090-04-10 "${keep[@]:1}" "SLID|Gamma Works|common|97"
assign031
other031 KEEP 2090-02-28 KEEP 2090-03-01 "another company the day after a purge's repair"
same031 BLNK 2090-03-01 BLNK 2090-03-05 "a list without its name"
other031 BLNK 2090-03-05 BLNK 2090-04-01 "another company after a list without the name"
other031 HOLP 2090-03-01 HOLP 2090-03-05 "a symbol whose old number is on a new one of no told class"
other031 FDA 2090-03-01 FDA 2090-03-05 "another fund of the trust in its place"
same031 QABC 2090-03-01 QABC 2090-03-05 "a newcomer under its old name, with no number"
other031 QABC 2090-03-05 QXYZ 2090-03-05 "the newcomer"
same031 FDA 2090-03-01 FDB 2090-03-05 "the fund that moved"
same031 NUMB 2090-03-01 NUMB 2090-03-05 "a new number alone, once more"
other031 NUMB 2090-03-05 NUMB 2090-04-01 "a new name 27 days after a new number"
same031 HOLP 2090-03-01 HOLQ 2090-03-05 "the holder that moved, its class not told"
same031 SLID 2090-03-01 SLID 2090-04-01 "two new names 27 days apart"
other031 SLID 2090-04-01 SLID 2090-04-10 "a new number 9 days after the second"
