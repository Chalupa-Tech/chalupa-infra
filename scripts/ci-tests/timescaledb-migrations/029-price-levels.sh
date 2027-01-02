# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 029
echo "== price levels as known at a time (029)"
# Rows are placed at chosen times, which the triggers refuse (completed_at and recorded_at are the
# database's clock), so the fixture inserts with triggers off, as the superuser; the guards have their
# own sections above, and recorded_at's is below.
# SYM, SRC, ACTION and HOUR before a call change its symbol, source, action and time of day.
at() { echo "TIMESTAMPTZ '$1 ${HOUR:-12}:00:00+00'"; }
lv() { sql "SET session_replication_role = replica; $1"; }
lv_fetch() { # fetch_id kind day completed [base, or for a full fetch the one it replaced [rows]]: the fetch alone, its bars by lv_bar
  local sym="'${SYM:-LVL}'" base="NULL" details="NULL"
  [ "$2" = raw_daily ] && sym="NULL"
  [ "$2" = append ] && base="'$5'"
  [ "$2" = full ] && [ -n "${5:-}" ] && details="jsonb_build_object('loader', jsonb_build_object('previous_fetch_id', '$5'))"
  lv "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at, completed_at, recorded_at, details)
      VALUES ('$1', '${SRC:-schwab}', $sym, '$2', $base, '$3', '$3', ${6:-1}, 'complete', $(at "$4"), $(at "$4"), $(at "$4"), $details)"
}
lv_raw() { # day close: the day's raw fetch, complete that day, and its bar
  local id="00000000-0000-0000-0000-00000009${1:5:2}${1:8:2}"
  lv_fetch "$id" raw_daily "$1" "$1"
  lv_bar "$id" "$1" "$2" none
}
lv_bar() { # fetch_id day close adjustment: open, high and low are the close and 1, 2 and -3 tenths of it
  lv "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
      VALUES ('${SRC:-schwab}', '${SYM:-LVL}', '$2', $3 * 1.1, $3 * 1.2, $3 * 0.7, $3, 100, '$4', '$1', now(), (DATE '$2' + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex'))"
}
lv_split() { # effective latest(- when exact, ? when not given) ratio recorded previous new
  local d
  d="'previous_fetch_id', '$5', 'new_fetch_id', '$6', 'effective_date_exact', $([ "$2" = - ] && echo true || echo false)"
  case "$2" in - | '?') ;; *) d="$d, 'effective_date_latest', '$2'" ;; esac
  lv "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, details, known_at, recorded_at, row_hash)
      VALUES ('${SRC:-inferred}', '${SYM:-LVL}', '${ACTION:-split}', '$1', $3, jsonb_build_object($d), '$1', $(at "$4"), sha256('$1$3$5$6'::bytea))"
}
levels() { # as_of: date:close:volume:basis:adjustment in the function's own order, or date:[why it is missing]; BAD when the other columns do not follow
  sql "SELECT coalesce(string_agg(to_char(l.trade_date, 'MMDD') || ':' ||
           CASE WHEN l.missing IS NOT NULL AND num_nonnulls(l.open, l.high, l.low, l.close, l.volume, l.basis, l.adjustment, l.fetch_id, l.known_at) = 0 THEN '[' || l.missing || ']'
                WHEN l.missing IS NULL AND l.open = l.close * 1.1 AND l.high = l.close * 1.2 AND l.low = l.close * 0.7
                 AND (l.fetch_id, l.known_at, l.adjustment) = (SELECT f.fetch_id, f.completed_at, d.adjustment FROM price_fetches f JOIN price_daily d USING (fetch_id)
                       WHERE f.fetch_id = l.fetch_id AND d.trade_date = l.trade_date AND d.symbol = '${SYM:-LVL}')
                THEN trim_scale(l.close) || ':' || l.volume || ':' || l.basis || ':' || l.adjustment ELSE 'BAD' END, ' '), '')
       FROM price_levels('${SYM:-LVL}', $(at "$1")${2:+, '$2'}) l"
}
lacks() {
  local d
  for d in $2; do printf '%s:[the newest fetch lacks the split recorded for %s] ' "$d" "$1"; done
}
unsure() {
  local d
  for d in $2; do printf '%s:[the newest fetch is not known to hold the split recorded for %s] ' "$d" "$1"; done
}
rawonly() {
  local d
  for d in $2; do printf '%s:[the newest fetch does not have this date, and its unadjusted bar may be from before the split recorded for %s] ' "$d" "$1"; done
}
F=100:fetch:split_special R=100:raw:none
levels_are() {
  local got
  got="$(levels "$1")"
  [ "$got" = "${2% }" ] || fail "price_levels as of $1 ($3): $got, not $2"
}
floor5() { sql "SELECT close > 5 FROM price_levels('LVL', $(at "$1")) ORDER BY trade_date DESC LIMIT 1"; }
L1=00000000-0000-0000-0000-000000000401 L2=00000000-0000-0000-0000-000000000402 L3=00000000-0000-0000-0000-000000000403
L4=00000000-0000-0000-0000-000000000404 L5=00000000-0000-0000-0000-000000000405 L6=00000000-0000-0000-0000-000000000406
L7=00000000-0000-0000-0000-000000000407 L8=00000000-0000-0000-0000-000000000408 L9=00000000-0000-0000-0000-000000000409
M1=00000000-0000-0000-0000-000000000411 M3=00000000-0000-0000-0000-000000000413
M4=00000000-0000-0000-0000-000000000414 LOST=00000000-0000-0000-0000-000000000499 # LOST never completes
A1=00000000-0000-0000-0000-000000000421 T1=00000000-0000-0000-0000-000000000422 T2=00000000-0000-0000-0000-000000000423
# The first fetch, complete on 10 February 2020: bars of 3 and 4 February.
lv_fetch "$L1" full 2020-02-03 2020-02-10
lv_bar "$L1" 2020-02-03 6 split_special
lv_bar "$L1" 2020-02-04 7 split_special
levels_are 2020-02-07 "" "no level was known before the first fetch"
[ "$(sql "SELECT count(*) FROM price_series('LVL', $(at 2020-02-07))")" = 2 ] || fail "029: price_series no longer backdates the first fetch"
first="0203:6:$F 0204:7:$F"
levels_are 2020-02-11 "$first" "the first fetch"
# An append of two days, then raw bars of the second and of two days more: raw is served once its fetch is complete.
lv_fetch "$L2" append 2020-02-11 2020-02-14 "$L1"
lv_bar "$L2" 2020-02-11 7.5 split_special
lv_bar "$L2" 2020-02-12 8 split_special
levels_are 2020-02-13 "$first" "before the append"
levels_are 2020-02-15 "$first 0211:7.5:$F 0212:8:$F" "after the append"
lv_fetch "$L3" raw_daily 2020-02-12 2020-02-16
lv_bar "$L3" 2020-02-12 8.5 none
lv_fetch "$L4" raw_daily 2020-02-18 2020-02-19
lv_bar "$L4" 2020-02-18 9 none
levels_are 2020-02-15 "$first 0211:7.5:$F 0212:8:$F" "the raw bar is not known yet"
before="$first 0211:7.5:$F 0212:8.5:$R 0218:9:$R"
levels_are 2020-02-20 "$before" "raw before fetch"
# None of these is LVL's split or Schwab's price of it: an empty full fetch (it replaces nothing, as in
# price_series), another source's fetch, another symbol's bars and split, and a special dividend.
lv_fetch "$L5" full 2020-02-03 2020-02-17 "" 0
SRC=alpaca lv_fetch "$A1" full 2020-02-03 2020-02-17
SRC=alpaca lv_bar "$A1" 2020-02-03 60 split
SYM=OTH lv_fetch "$T1" full 2020-02-03 2020-02-17
SYM=OTH lv_bar "$T1" 2020-02-03 70 split_special
SYM=OTH lv_bar "$L4" 2020-02-18 71 none
SYM=OTH lv_split 2020-02-17 - 2 2020-02-17 "$T1" "$T2"
ACTION=special_dividend lv_split 2020-02-17 - NULL 2020-02-17 "$L1" "$T2"
levels_are 2020-02-20 "$before" "rows that are not its own"
[ "$(levels 2020-02-20 alpaca)" = "0203:60:100:fetch:split" ] || fail "029: another source: $(levels 2020-02-20 alpaca)"
[ "$(floor5 2020-02-20)" = t ] || fail "029: the last close of 9 is not above 5"
# C2b: a 3-for-1 split effective on 19 February, claimed known then and recorded on 25 February, as missing
# from the first fetch, changes no answer before its record.
lv_split 2020-02-19 - 3 2020-02-25 "$L1" "$L6"
levels_are 2020-02-20 "$before" "a split recorded later"
levels_are 2020-02-24 "$before" "the day before its record"
[ "$(floor5 2020-02-24)" = t ] || fail "029: a split recorded later changed the floor"
# Recorded, and the fetch that holds it not complete: no price from before it is served, and each says why.
levels_are 2020-02-26 "$(lacks 2020-02-19 "0203 0204 0211 0212")$(rawonly 2020-02-19 0218)" "the split recorded"
# Its fetch: Schwab's adjusted bars in place of the raw ones, and the floor sees the split.
lv_fetch "$L6" full 2020-02-03 2020-02-27 "$L1"
lv_bar "$L6" 2020-02-03 2 split_special
lv_bar "$L6" 2020-02-18 3 split_special
held="0203:2:$F $(rawonly 2020-02-19 0212)0218:3:$F"
levels_are 2020-02-28 "$held" "the fetch that holds the split"
[ "$(floor5 2020-02-28)" = f ] || fail "029: the recorded split did not reach the last close"
# An inexact split, effective from 10 to 12 March, with raw bars before, inside and after the window, and an
# append's bar inside it.
lv_raw 2020-03-09 8
lv_raw 2020-03-10 8.2
lv_raw 2020-03-11 4.1
lv_raw 2020-03-12 4.2
lv_fetch "$M4" append 2020-03-10 2020-03-11 "$L6"
lv_bar "$M4" 2020-03-10 8.1 split_special
levels_are 2020-03-12 "$held 0309:8:$R 0310:8.2:$R 0311:4.1:$R 0312:4.2:$R" "before the second split is recorded"
lv_split 2020-03-10 2020-03-12 2 2020-03-13 "$L6" "$L7"
levels_are 2020-03-14 "$(lacks 2020-03-10 0203)$(rawonly 2020-03-10 0212)$(lacks 2020-03-10 0218)$(rawonly 2020-03-10 0309)$(lacks 2020-03-10 0310)$(rawonly 2020-03-10 0311)0312:4.2:$R" "the second split recorded"
lv_fetch "$L7" full 2020-02-03 2020-03-15 "$L6"
lv_bar "$L7" 2020-02-03 1 split_special
lv_bar "$L7" 2020-03-09 4 split_special
lv_bar "$L7" 2020-03-10 4.15 split_special
lv_bar "$L7" 2020-03-11 4.1 split_special
levels_are 2020-03-16 "0203:1:$F $(rawonly 2020-03-10 "0212 0218")0309:4:$F 0310:4.15:$F 0311:4.1:$F 0312:4.2:$R" "the second split's fetch"
# A refetch published its split and never completed. The record has no latest date, so it is open to five
# days past its storing, the evening of 20 March in New York.
HOUR=02 lv_split 2020-03-19 '?' 2 2020-03-21 "$L7" "$LOST"
lv_raw 2020-03-24 3
lv_raw 2020-03-25 4
levels_are 2020-03-26 "$(lacks 2020-03-19 0203)$(rawonly 2020-03-19 "0212 0218")$(lacks 2020-03-19 "0309 0310 0311")$(rawonly 2020-03-19 "0312 0324")0325:4:$R" "the split of a fetch that never completed"
# Its retry completes, and the same split's record was dropped as a duplicate: nothing says the new fetch holds it.
lv_fetch "$L8" full 2020-02-03 2020-03-27 "$L7"
lv_bar "$L8" 2020-02-03 0.5 split_special
lv_bar "$L8" 2020-03-12 2.1 split_special
dropped="$(unsure 2020-03-19 0203)$(rawonly 2020-03-19 "0212 0218 0309 0310 0311")$(unsure 2020-03-19 0312)$(rawonly 2020-03-19 0324)0325:4:$R"
levels_are 2020-03-28 "$dropped" "a retry whose record was dropped"
# A retry that recorded the split with other dates does not say it for the failed save's record either; alone, it does.
lv_split 2020-03-18 2020-03-25 2 2020-03-29 "$L7" "$L8"
levels_are 2020-03-29 "$dropped" "a retry's own record beside the failed save's"
lv "DELETE FROM corporate_actions WHERE symbol = 'LVL' AND effective_date = '2020-03-19'"
levels_are 2020-03-29 "0203:0.5:$F $(rawonly 2020-03-18 "0212 0218 0309 0310 0311")0312:2.1:$F $(rawonly 2020-03-18 0324)0325:4:$R" "a split recorded after its fetch"
# Two loader runs at once replace the same fetch: the one that showed the split is read while it is the
# newest, and when the other completes last, its bars from before the split are not served.
lv_split 2020-03-26 - 2 2020-03-30 "$L8" "$L9"
lv_fetch "$L9" full 2020-02-03 2020-03-30 "$L8"
lv_bar "$L9" 2020-02-03 0.25 split_special
olds="0212 0218 0309 0310 0311 0312 0324 0325"
levels_are 2020-03-30 "0203:0.25:$F $(rawonly 2020-03-26 "$olds")" "the run that showed the split"
lv_fetch "$M3" full 2020-02-03 2020-03-31 "$L8"
lv_bar "$M3" 2020-02-03 0.5 split_special
lv_raw 2020-03-31 5
two="$(unsure 2020-03-26 0203)$(rawonly 2020-03-26 "$olds")0331:5:$R"
levels_are 2020-04-01 "$two" "two runs at once"
# Two full fetches complete at one instant: the higher id, as in price_series.
lv_fetch "$M1" full 2020-02-03 2020-03-31 "$L8"
lv_bar "$M1" 2020-02-04 0.6 split_special
levels_are 2020-04-01 "$two" "a tie in completion"
# Another source's split: nothing until it takes effect, then no bar from before it, whatever it claims to show.
SRC=vendor lv_split 2020-04-20 '?' 2 2020-04-04 "$L8" "$M3"
lv_raw 2020-04-15 10
lv_raw 2020-04-20 5.1
levels_are 2020-04-15 "$two 0415:10:$R" "a split announced and not yet effective"
levels_are 2020-04-21 "$(unsure 2020-04-20 0203)$(rawonly 2020-04-20 "$olds 0331 0415")0420:5.1:$R" "another source's split"
# Two splits of one ratio, a day apart, missing from one fetch: the save that showed the first failed, and the
# next one's record of the second says nothing of the first.
T3=00000000-0000-0000-0000-000000000431 T4=00000000-0000-0000-0000-000000000432
SYM=TWO lv_fetch "$T3" full 2020-05-04 2020-05-08
SYM=TWO lv_bar "$T3" 2020-05-04 16 split_special
SYM=TWO lv_bar "$T3" 2020-05-05 8 split_special
SYM=TWO lv_bar "$T3" 2020-05-06 4 split_special
SYM=TWO lv_split 2020-05-05 - 2 2020-05-09 "$T3" "$LOST"
SYM=TWO lv_split 2020-05-06 - 2 2020-05-10 "$T3" "$T4"
SYM=TWO lv_fetch "$T4" full 2020-05-04 2020-05-10 "$T3"
SYM=TWO lv_bar "$T4" 2020-05-04 8 split_special
SYM=TWO lv_bar "$T4" 2020-05-05 4 split_special
SYM=TWO lv_bar "$T4" 2020-05-06 4 split_special
SYM=TWO levels_are 2020-05-11 "$(unsure 2020-05-05 0504)0505:4:$F 0506:4:$F" "two splits of one ratio"
# A Monday's split, in Schwab's prices and recorded on the Saturday: Friday's raw bar gives way that day.
W1=00000000-0000-0000-0000-000000000441 W2=00000000-0000-0000-0000-000000000442
SYM=WKD lv_fetch "$W1" full 2020-05-14 2020-05-14
SYM=WKD lv_bar "$W1" 2020-05-14 8 split_special
SYM=WKD lv_raw 2020-05-15 8
SYM=WKD levels_are 2020-05-15 "0514:8:$F 0515:8:$R" "the Friday before a Monday's split"
SYM=WKD lv_split 2020-05-18 '?' 2 2020-05-16 "$W1" "$W2"
SYM=WKD lv_fetch "$W2" full 2020-05-14 2020-05-16 "$W1"
SYM=WKD lv_bar "$W2" 2020-05-14 4 split_special
SYM=WKD lv_bar "$W2" 2020-05-15 4 split_special
SYM=WKD levels_are 2020-05-17 "0514:4:$F 0515:4:$F" "a Monday's split on the Sunday"
# recorded_at is the database's clock: an insert that gives its own is refused, and one that leaves it is stored.
act="INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash"
if out="$(pw "$act, recorded_at) VALUES ('inferred', 'RCN', 'split', '2020-03-30', 2, now(), sha256('r'), now() - INTERVAL '1 day')" 2>&1)"; then fail "029: a recorded_at of the writer's own was stored"; fi
grep -q "recorded at its transaction's own time" <<<"$out" || fail "029: recorded_at: wrong failure: $out"
pw "$act) VALUES ('inferred', 'RCN', 'split', '2020-03-30', 2, now(), sha256('r'))"
[ "$(sql "SELECT count(*) FROM corporate_actions WHERE symbol = 'RCN'")" = 1 ] || fail "029: a plain insert was not stored"
# A time too close to now, later than it, or none is refused: a fetch completing now could change the answer.
for t in "now()" "now() - INTERVAL '59 seconds'" "now() + INTERVAL '1 day'" "'infinity'" "NULL"; do
  if out="$(sql "SELECT count(*) FROM price_levels('LVL', $t)" 2>&1)"; then fail "029: price_levels served as of $t"; fi
  grep -q "is not at least 60 seconds before this transaction began" <<<"$out" || fail "029: as of $t: wrong failure: $out"
done
for t in 60 61; do sql "SELECT count(*) FROM price_levels('LVL', now() - INTERVAL '$t seconds')" >/dev/null || fail "029: refused $t seconds ago"; done
# The readers of the tables can call it, with their own rights; a role without them cannot read through it.
for role in rig_reader pricereader; do
  [ "$(sql "SET ROLE $role; SELECT count(*) FROM price_levels('LVL', $(at 2020-02-20))")" = 5 ] || fail "029: $role cannot read price_levels"
done
if out="$(sql "SET ROLE rt_outsider; SELECT count(*) FROM price_levels('LVL', $(at 2020-02-20))" 2>&1)"; then fail "029: a role without the tables read price_levels"; fi
grep -q "permission denied" <<<"$out" || fail "029: rt_outsider: wrong failure: $out"
# A function of another role's under this name is not adopted; a lost ledger row re-runs 029 to the same end.
sql "DROP FUNCTION public.price_levels(text, timestamptz, text); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '029';
     CREATE FUNCTION public.price_levels(p_symbol text, p_as_of timestamptz, p_source text DEFAULT 'schwab') RETURNS TABLE (trade_date date, open numeric, high numeric, low numeric, close numeric, volume bigint, basis text, adjustment text, missing text, fetch_id uuid, known_at timestamptz) LANGUAGE sql AS 'SELECT NULL::date, 1::numeric, 1::numeric, 1::numeric, 1::numeric, 1::bigint, NULL::text, NULL::text, NULL::text, NULL::uuid, NULL::timestamptz';
     ALTER FUNCTION public.price_levels(text, timestamptz, text) OWNER TO marketstore"
if out="$(migrate 2>&1)"; then fail "029 adopted a function owned by marketstore"; fi
grep -q "029: refusing to replace public.price_levels" <<<"$out" || fail "029 over a foreign function: wrong failure: $out"
sql "DROP FUNCTION public.price_levels(text, timestamptz, text); ALTER FUNCTION public.corporate_action_recorded_now() OWNER TO marketstore"
if out="$(migrate 2>&1)"; then fail "029 adopted a trigger function owned by marketstore"; fi
grep -q "029: refusing to replace public.corporate_action_recorded_now" <<<"$out" || fail "029 over a foreign trigger function: wrong failure: $out"
sql "ALTER FUNCTION public.corporate_action_recorded_now() OWNER TO CURRENT_USER"
rows029="$(rows027)"
out="$(migrate 2>&1)" || fail "029 re-run: $out"
[ "$(rows027)" = "$rows029" ] || fail "029 changed the rows: $(rows027), was $rows029"
levels_are 2020-02-20 "$before" "after the re-run"
