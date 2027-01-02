# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 018 034 035
# Rights: forward_log_writer adds to forward_log_entries forward_log_events forward_log_lines forward_log_message_lines forward_log_rankings kalshi_trade_log
echo "== forward log (018): entries stay whole and unchanged (T3), private rows stay private (T12)"
Z="decode(repeat('00', 32), 'hex')"
hx() { echo "decode(repeat('$1', 32), 'hex')"; }
fw() { sql "SET ROLE forward_log_writer; $1"; }
fw_refused() { # statement, what, expected error text
  if out="$(fw "$1" 2>&1)"; then fail "$2 was accepted"; fi
  grep -q "$3" <<<"$out" || fail "$2: wrong failure: $out"
}
entry() { # id period book model horizon comparator prev hash [tags] [model, counted, price_basis, place (035)]
  local said="NULL, NULL, NULL, NULL" sha="${criteria:-repeat('a', 40)}"
  if [ "$3" = comparator ]; then sha=NULL; else said="'elastic_net', false, ARRAY['split_special'], 1"; fi
  if [[ "${10:-}" == "'equal_weight_mix'"* ]]; then sha=NULL; fi
  echo "INSERT INTO forward_log_entries (entry_id, period, book, model_id, horizon_months, comparator, code_sha, panels, stage, vendor_tags, prev_hash, entry_hash, model, counted, price_basis, place, criteria_sha)
        VALUES ('$1', '$2', '$3', $4, $5, $6, ${code:-'c0de'}, '${panels:-[]}', 'untested', ${9:-ARRAY['free:schwab']}, $7, $8, ${10:-$said}, $sha)"
}
line() { # entry rank symbol ref_close ref_date
  echo "INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id)
        VALUES ('$1', $2, '$3', 0.5, 1, $4, $5, '00000000-0000-0000-0000-0000000000ff')"
}
ranking() { echo "INSERT INTO forward_log_rankings (entry_id, symbol, rank, score) VALUES ('$1', '$2', $3, 0.5)"; }
msg() { echo "INSERT INTO forward_log_message_lines (entry_id, section, position, symbol) VALUES ('$1', '$2', $3, '$4')"; }
# Price series for the holding scores: one complete full fetch per call, its rows (date, close).
load() { # fetch_id symbol first last n rows
  pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at) VALUES ('$1', 'schwab', '$2', 'full', NULL, NULL, NULL, 'loading', $started)"
  pw "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
      SELECT 'schwab', '$2', v.d, v.c, v.c, v.c, v.c, 100, 'split', '$1', now(), (v.d + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex')
        FROM (VALUES $6) AS v(d, c)"
  pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at) VALUES ('$1', 'schwab', '$2', 'full', $3, $4, $5, 'complete', $started)"
}
r0="(CURRENT_DATE - 100)" r1="((CURRENT_DATE - 100) + INTERVAL '1 month')::date" r5="(CURRENT_DATE - 95)"
load 10000000-0000-0000-0000-000000000001 SPY "$r0" "$r1" 2 "($r0, 100::numeric), ($r1, 102)"
load 10000000-0000-0000-0000-000000000002 AAA "$r0" "$r1" 2 "($r0, 10::numeric), ($r1, 11)"
load 10000000-0000-0000-0000-000000000003 BBB "$r0" "$r5" 2 "($r0, 10::numeric), ($r5, 10.5)"
E1=20000000-0000-0000-0000-000000000001 E2=20000000-0000-0000-0000-000000000002 E3=20000000-0000-0000-0000-000000000003
E4=20000000-0000-0000-0000-000000000004 E5=20000000-0000-0000-0000-000000000005 E9=20000000-0000-0000-0000-000000000009
# A whole entry and the fund's, in one transaction: lines, ranking and message lines with it.
fw "$(entry "$E1" 2099-01 contribution "'m1'" 12 NULL "$Z" "$(hx 11)"); $(line "$E1" 1 AAA 10 "$r0"); $(ranking "$E1" AAA 1); $(msg "$E1" ranked 1 AAA);
    $(entry "$E2" 2099-01 comparator NULL NULL "'sp500_fund'" "$(hx 11)" "$(hx 22)"); $(line "$E2" 1 SPY 100 "$r0")"
fw "$(entry "$E3" 2099-01 roth_monthly "'m2'" 1 NULL "$(hx 22)" "$(hx 33)"); $(line "$E3" 1 BBB 10 "$r0"); $(ranking "$E3" BBB 1); $(msg "$E3" held 1 BBB)"
[ "$(sql "SELECT count(*) FROM forward_log_entries")" = 3 ] || fail "the writer's entries were not recorded"
# The exporter's count of a month's rankings (034), as it runs: the chart's query, as pg_monitor.
month_query="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["forward_log_month"]["query"])')"
# The value is built first: bash 5 and bash 3 read quotes inside a substitution differently.
month_at() {
  local at="timestamptz '$1'"
  sql "SET ROLE pg_monitor; ${month_query//now()/$at}"
}
open99="$(sql "SELECT extract(epoch FROM timestamptz '2099-01-01 14:30+00')::float")"
[ "$(month_at '2099-01-31 23:59-05')" = "2099-01|209901|$(sql "SELECT extract(epoch FROM timestamptz '2099-01-01 05:00+00')::float")|$open99|2" ] ||
  fail "034: the month's two rankings and one fund read as $(month_at '2099-01-31 23:59-05')"
[ "$(month_at '2099-02-01 00:00-05' | cut -d'|' -f1,2,5)" = "2099-02|209902|0" ] || fail "034: a month without a ranking: $(month_at '2099-02-01 00:00-05')"
sql "SET ROLE pg_monitor; $month_query" >/dev/null || fail "034: the query as exported"
if out="$(sql "SET ROLE pg_monitor; SELECT model_id FROM forward_log_entries" 2>&1)"; then fail "034: pg_monitor reads more than the count needs"; fi
# Nothing is added to an entry afterwards, on time or late; nothing is changed or removed.
fw_refused "$(line "$E1" 2 CCC 10 "$r0")" "a line added to an existing entry" "in the transaction that inserted it"
fw_refused "$(ranking "$E1" CCC 2)" "a ranking row added to an existing entry" "in the transaction that inserted it"
fw_refused "$(msg "$E1" ranked 2 CCC)" "a message line added to an existing entry" "in the transaction that inserted it"
fw_refused "UPDATE forward_log_entries SET stage = 'paper'" "an update by the writer" "permission denied\|insert-only"
fw_refused "DELETE FROM forward_log_lines" "a delete by the writer" "permission denied\|not deleted"
fw_refused "TRUNCATE forward_log_rankings" "a truncate by the writer" "permission denied\|not deleted"
if out="$(sql "UPDATE forward_log_lines SET ref_close = 1" 2>&1)"; then fail "the owner updated a line"; fi
if out="$(sql "DELETE FROM forward_log_entries" 2>&1)"; then fail "the owner deleted an entry"; fi
if out="$(sql "SET forward_log.allow_delete = on; DELETE FROM forward_log_lines" 2>&1)"; then fail "a setting let the owner delete"; fi
if out="$(sql "SET ROLE marketstore; SET forward_log.allow_delete = on; DELETE FROM forward_log_lines" 2>&1)"; then fail "marketstore deleted a line"; fi
# Entries: recorded before the first open, at their own time, on the chain head, never twice, whole.
fw_refused "$(entry "$E4" 2020-01 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" \
  "a model entry recorded after its period's first open" "before the period's first open"
fw_refused "INSERT INTO forward_log_entries (entry_id, period, book, model_id, horizon_months, code_sha, panels, stage, vendor_tags, prev_hash, entry_hash, recorded_at)
            VALUES ('$E4', '2099-02', 'contribution', 'm1', 12, 'c', '[]', 'untested', ARRAY['free:schwab'], $(hx 33), $(hx 44), now() - INTERVAL '1 day')" \
  "an entry with a recorded_at of its own" "own time"
fw_refused "$(entry "$E4" 2099-02 contribution "'m1'" 12 NULL "$(hx 11)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" \
  "an entry off the chain head" "chain head"
fw_refused "$(entry "$E4" 2099-01 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" \
  "a second entry for the same period, book and model" "duplicate key"
fw_refused "$(entry "$E4" 2099-02 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0")" \
  "a model entry without its ranking" "with its lines and its ranking"
if out="$(sql "SET ROLE marketstore; $(entry "$E4" 2099-02 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" 2>&1)"; then
  fail "marketstore (pg_write_all_data) wrote an entry"
fi
# Free data only: an entry with a licensed tag is refused (nothing licensed ever needs purging).
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)" "ARRAY['free:schwab', 'licensed:x']"); $(line "$E5" 1 ZZZ 10 "$r0"); $(ranking "$E5" ZZZ 1)" \
  "an entry with a licensed tag" "forward_log_entries_free"
# A comparator takes one line and nothing else, even with its commit check run early.
fw_refused "$(entry "$E5" 2099-02 comparator NULL NULL "'aieq'" "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AIEQ 10 "$r0"); $(line "$E5" 2 SPY 10 "$r0")" \
  "a comparator with two lines" "exactly one line"
fw_refused "$(entry "$E5" 2099-02 comparator NULL NULL "'aieq'" "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AIEQ 10 "$r0"); SET CONSTRAINTS ALL IMMEDIATE; $(ranking "$E5" AIEQ 1)" \
  "a comparator given a ranking after its check ran early" "exactly one line"
# A reference close is a finite positive number.
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AAA "'NaN'" "$r0"); $(ranking "$E5" AAA 1)" \
  "a reference close that is not a number" "check constraint"
# Scores and weights are finite: NaN and Infinity pass `> 0` in PostgreSQL, so the checks bound both sides.
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AAA 10 "$r0"); INSERT INTO forward_log_rankings (entry_id, symbol, rank, score) VALUES ('$E5', 'AAA', 1, 'NaN')" \
  "a ranking score that is not a number" "check constraint"
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id) VALUES ('$E5', 1, 'AAA', 0.5, 'Infinity', 10, $r0, '00000000-0000-0000-0000-0000000000ff'); $(ranking "$E5" AAA 1)" \
  "a line weight of Infinity" "check constraint"
# Symbols are ticker syntax: nothing else reaches the message.
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 'buy now' 10 "$r0"); $(ranking "$E5" AAA 1)" \
  "a symbol that is not a ticker" "check constraint"
rep() { sql "SET ROLE monthly_report; SELECT $1 FROM monthly_report_v WHERE $2"; }
[ "$(rep "string_agg(period || ':' || book || ':' || status, ',' ORDER BY period, book)" "section = 'entry'")" = "2099-01:contribution:shown,2099-01:roth_monthly:shown" ] ||
  fail "entry rows: $(rep "string_agg(period || ':' || book || ':' || status, ',')" "section = 'entry'")"
[ "$(rep "string_agg(section || ':' || symbol, ',' ORDER BY section)" "period = '2099-01' AND section IN ('ranked', 'held')")" = "held:BBB,ranked:AAA" ] || fail "message lines for 2099-01"
[ "$(rep "count(*)" "symbol = 'ZZZ' OR period = '2099-02' AND section NOT IN ('entry')")" = 0 ] || fail "a licensed entry's lines reached the view"
[ "$(rep "note" "section = 'head'")" = "$(printf '33%.0s' $(seq 32))" ] || fail "the head row: $(rep "note" "section = 'head'")"
# Holding scores (T3): AAA +10% against SPY +2% over one month, both after 28.4%: (7.16 - 1.432) = 5.73 points.
score() { rep "coalesce(points::text, status)" "section = 'record' AND label = '$1' AND horizon_months = $2"; }
[ "$(score m1 1)" = "5.73" ] || fail "the one-month holding score: $(score m1 1)"
[ "$(score m1 3)" = "pending" ] || fail "an unreached horizon: $(score m1 3)"
# A revised full fetch that re-adjusts AAA for a split, and the split itself: the stored entry and the
# chain do not change, and the score does not move.
snapshot() { sql "SELECT md5(string_agg(e::text, '|' ORDER BY e::text)) FROM (SELECT x::text AS e FROM forward_log_entries x UNION ALL SELECT l::text FROM forward_log_lines l UNION ALL SELECT r::text FROM forward_log_rankings r) s"; }
before="$(snapshot)"
load 10000000-0000-0000-0000-000000000004 AAA "$r0" "$r1" 2 "($r0, 5::numeric), ($r1, 5.5)"
pw "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash) VALUES ('inferred', 'AAA', 'split', $r5, 2, now(), decode(repeat('00', 32), 'hex'))"
[ "$(snapshot)" = "$before" ] || fail "a revision changed a stored entry"
[ "$(score m1 1)" = "5.73" ] || fail "a pure split moved the holding score: $(score m1 1)"
# A real price change moves it: +20% gives (14.32 - 1.432) = 12.89.
load 10000000-0000-0000-0000-000000000005 AAA "$r0" "$r1" 2 "($r0, 5::numeric), ($r1, 6)"
[ "$(score m1 1)" = "12.89" ] || fail "a real price change did not move the score: $(score m1 1)"
# BBB's quotes stop: incomplete until its consideration is entered as source manual, with its filing.
[ "$(score m2 1)" = "incomplete" ] || fail "stopped quotes without a consideration: $(score m2 1)"
fw_refused "SELECT record_manual_action('BBB', 'delisting', $r5, 12, '', 'x')" "a manual action without its filing" "names the filing"
fw "SELECT record_manual_action('BBB', 'delisting', $r5, 12, 'https://www.sec.gov/example-8-k', 'test consideration')" >/dev/null
[ "$(sql "SELECT source || ':' || amount FROM corporate_actions WHERE symbol = 'BBB'")" = "manual:12" ] || fail "the manual action"
[ "$(score m2 1)" = "12.89" ] || fail "the delisted pick at its consideration: $(score m2 1)"
# Operator picks: written with their entry only.
sql "SET ROLE pick_recorder; INSERT INTO operator_pick_entries (entry_id, period) VALUES ('$E9', '2099-01'); INSERT INTO operator_pick_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date) VALUES ('$E9', 1, 'AAA', 1, 5, $r0)"
if out="$(sql "SET ROLE pick_recorder; INSERT INTO operator_pick_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date) VALUES ('$E9', 2, 'BBB', 1, 10, $r0)" 2>&1)"; then
  fail "an operator-pick line added to an existing entry"
fi
[ "$(score operator 1)" = "12.89" ] || fail "the operator's picks are not scored: $(score operator 1)"
# Comparator events: seeded with their sources.
[ "$(sql "SELECT string_agg(symbol || ':' || kind || ':' || event_date, ',' ORDER BY symbol) FROM forward_log_events")" = "AIED:strategy_change:2026-12-18,QRFT:closure:2026-07-24" ] ||
  fail "the seeded comparator events"
# Kalshi: a trade only while the market's latest collected row is open with its close ahead (however old
# the row: the collector writes only changes), never after settlement, and its result read from the
# collected rows.
kt() { echo "INSERT INTO kalshi_trade_log (trade_id, market_ticker, our_probability, prediction_source, kalshi_price, gap_after_fees, side, contracts, stake) VALUES ('$1', 'KXEPSTST-1', 0.6, 'operator_estimate', 0.5, 0.08, 'yes', 1, ${2:-0.5})"; }
kev() { # received_at payload hash-byte
  sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash)
       VALUES ($1, 'TST', 'market_price', 'kalshi', 'KXEPSTST-1', now(), '$2', decode(repeat('$3', 32), 'hex'))"
}
fw_refused "$(kt 30000000-0000-0000-0000-000000000001)" "a trade on a market never collected" "seen open"
kev "now() - INTERVAL '30 days'" '{"status": "active", "close_time": "2001-01-01T00:00:00Z"}' 01
fw_refused "$(kt 30000000-0000-0000-0000-000000000001)" "a trade on a market past its close time" "seen open"
kev "now() - INTERVAL '20 days'" '{"status": "active", "close_time": "2999-01-01T00:00:00Z"}' 02
fw_refused "$(kt 30000000-0000-0000-0000-000000000001 "'NaN'")" "a trade with a stake that is not a number" "check constraint"
fw "$(kt 30000000-0000-0000-0000-000000000001)"
fw_refused "INSERT INTO kalshi_trade_log (trade_id, market_ticker, our_probability, prediction_source, kalshi_price, gap_after_fees, side, contracts, stake) VALUES ('30000000-0000-0000-0000-000000000003', ' ', 0.6, 'operator_estimate', 0.5, 0.08, 'yes', 1, 0.5)" \
  "a blank market ticker" "seen open\|check constraint"
kev "now() - INTERVAL '10 days'" '{"status": "closed", "close_time": "2999-01-01T00:00:00Z"}' 03
fw_refused "$(kt 30000000-0000-0000-0000-000000000004)" "a trade on a closed market" "has settled\|seen open"
sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash)
     VALUES (now(), 'TST', 'market_price', 'kalshi', 'KXEPSTST-1', now(), '{\"status\": \"finalized\", \"result\": \"yes\"}', decode(repeat('00', 32), 'hex'))"
fw_refused "$(kt 30000000-0000-0000-0000-000000000002)" "a trade recorded after settlement" "has settled"
[ "$(sql "SELECT result || ':' || won FROM kalshi_trade_results")" = "yes:true" ] || fail "the trade's settlement"
# Private rows: pg_read_all_data (grafana, marketstore) reads none of the trades or operator picks.
for role in grafana marketstore; do
  for t in kalshi_trade_log kalshi_trade_results operator_pick_entries operator_pick_lines; do
    n="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>/dev/null || echo refused)"
    [ "$n" = 0 ] || [ "$n" = refused ] || fail "$role read $n rows of $t"
  done
done
[ "$(sql "SET ROLE forward_log_writer; SELECT count(*) FROM kalshi_trade_log")" = 1 ] || fail "the writer cannot read back its trade"
[ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid IN ('kalshi_trade_log'::regclass, 'operator_pick_entries'::regclass, 'operator_pick_lines'::regclass) AND attnum > 0 AND NOT attisdropped AND coalesce(attstattarget, -1) <> 0")" = 0 ] ||
  fail "a private column gathers planner statistics"
# A score's endpoint is a close at most 4 days before the horizon date: a series that stops before it and
# resumes after it is incomplete, not scored from an older close.
load 10000000-0000-0000-0000-000000000006 CCC "$r0" "($r1 + 40)" 2 "($r0, 10::numeric), ($r1 + 40, 12)"
E6=20000000-0000-0000-0000-000000000006 E7=20000000-0000-0000-0000-000000000007
fw "$(entry "$E6" 2099-03 contribution "'m3'" 12 NULL "$(hx 33)" "$(hx 66)"); $(line "$E6" 1 CCC 10 "$r0"); $(ranking "$E6" CCC 1);
    $(entry "$E7" 2099-03 comparator NULL NULL "'sp500_fund'" "$(hx 66)" "$(hx 77)"); $(line "$E7" 1 SPY 100 "$r0")"
[ "$(score m3 1)" = "incomplete" ] || fail "a series resumed after the horizon was scored: $(score m3 1)"
# 035: a book holds several models and the equal-weighted mix, each with its own record.
[ "$(score m1 1)" = "12.89" ] || fail "035: another model of the book changed m1's record: $(score m1 1)"
mix="'equal_weight_mix:00ff00ff00ff00ff'" mixdef='[{"mix": {"inputs": {"reversal": "daily_bars.return_1m"}}}]' basis="ARRAY['split_special']"
E8=20000000-0000-0000-0000-000000000008 EA=20000000-0000-0000-0000-00000000000a
for bad in "a model entry that says nothing of its model|12|NULL, NULL, NULL, NULL|kind" \
  "a model entry without its price basis|12|'elastic_net', false, NULL, 1|kind" \
  "a model without a horizon|NULL|'elastic_net', false, $basis, 1|kind" \
  "a mix with a horizon|12|'equal_weight_mix', false, $basis, 2|kind" \
  "a counted entry on split_special|12|'elastic_net', true, $basis, 1|counted" \
  "a counted entry on unlabelled prices|12|'elastic_net', true, ARRAY['split', 'unlabelled'], 1|counted" \
  "a counted mix|NULL|'equal_weight_mix', true, ARRAY['split'], 2|counted" \
  "an empty price basis|12|'elastic_net', false, ARRAY[]::text[], 1|price_basis" \
  "a kind of model that is a sentence|12|'buy now', false, $basis, 1|model" \
  "a model that calls itself the mix|NULL|'equal_weight_mix', false, $basis, 1|kind" \
  "a place of 0|12|'elastic_net', false, $basis, 0|place"; do
  IFS='|' read -r what months said constraint <<<"$bad"
  fw_refused "$(entry "$E8" 2099-04 contribution "'m4'" "$months" NULL "$(hx 77)" "$(hx 88)" "" "$said"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
    "035: $what" "forward_log_entries_${constraint}"
done
fw_refused "$(entry "$E8" 2099-04 comparator NULL NULL "'aieq'" "$(hx 77)" "$(hx 88)" "" "'elastic_net', false, $basis, 1"); $(line "$E8" 1 AIEQ 10 "$r0")" \
  "035: a fund that names a model" "forward_log_entries_kind"
fw_refused "$(entry "$E8" 2099-04 contribution "$mix" 12 NULL "$(hx 77)" "$(hx 88)"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix's id on a model" "forward_log_entries_kind"
fw_refused "$(entry "$E8" 2099-04 contribution "$mix" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix without its definition" "forward_log_entries_kind"
fw_refused "$(panels='[{"mix": {"inputs": {}}}]' entry "$E8" 2099-04 contribution "$mix" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix of no inputs" "forward_log_entries_kind"
fw_refused "$(criteria=NULL entry "$E8" 2099-04 contribution "'m4'" 12 NULL "$(hx 77)" "$(hx 88)"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a model without its criteria file's hash" "forward_log_entries_kind"
fw_refused "$(panels="$mixdef" entry "$E8" 2099-04 contribution "'equal_weight_mix:'" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix with a bare id" "forward_log_entries_kind"
# The mix alone is no ranking: the exporter's count stays 0, and the alert fires.
fw "$(panels="$mixdef" entry "$E8" 2099-04 contribution "$mix" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 BBB 10 "$r0"); $(ranking "$E8" BBB 1)"
[ "$(month_at '2099-04-15 12:00-04' | cut -d'|' -f5)" = 0 ] || fail "035: the mix counts as a ranking"
fw "$(entry "$EA" 2099-04 contribution "'m4'" 1 NULL "$(hx 88)" "$(hx 99)" "" "'lightgbm', true, ARRAY['split'], 1"); $(line "$EA" 1 AAA 5 "$r0"); $(ranking "$EA" AAA 1)"
fw "BEGIN; $(entry "$E5" 2099-04 contribution "'m5'" 1 NULL "$(hx 99)" "$(hx aa)" "" "'average', true, ARRAY['not_named'], 3"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1); SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK" >/dev/null ||
  fail "035: a counted entry whose panels have no basis to name was refused"
[ "$(month_at '2099-04-15 12:00-04' | cut -d'|' -f5)" = 1 ] || fail "035: the model beside the mix is not counted"
[ "$(rep "string_agg(concat_ws(':', position, note, horizon_months, label), ',' ORDER BY position)" "section = 'entry' AND period = '2099-04'")" \
  = "1:lightgbm:1:m4,2:equal_weight_mix:equal_weight_mix:00ff00ff00ff00ff" ] || fail "035: entry rows: $(rep "string_agg(concat_ws(':', position, note, horizon_months, label), ',')" "section = 'entry' AND period = '2099-04'")"
[ "$(rep "string_agg(DISTINCT book || ':' || label, ',' ORDER BY book || ':' || label)" "section = 'record'")" \
  = "contribution:equal_weight_mix:00ff00ff00ff00ff,contribution:m1,contribution:m3,contribution:m4,operator:operator,roth_monthly:m2" ] ||
  fail "035: the records: $(rep "string_agg(DISTINCT book || ':' || label, ',')" "section = 'record'")"
# T12: each login reaches exactly its own relations; none reaches the account or operator-pick tables.
reads() { # role privilege
  sql "SELECT coalesce(string_agg(c.relname, ' ' ORDER BY c.relname), '') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'v', 'm', 'p', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
          AND n.nspname NOT LIKE '\\_timescaledb%' AND n.nspname NOT LIKE 'timescaledb\\_%'
          AND has_table_privilege('$1', c.oid, '$2')"
}
fl="$(gains forward_log_writer "adds to|inserts into")"
# and the public ids its guard on each row compares (031)
[ "$(reads forward_log_writer SELECT)" = "$(gains forward_log_writer "adds to|reads")" ] || fail "forward_log_writer reads: $(reads forward_log_writer SELECT)"
[ "$(reads forward_log_writer INSERT)" = "$fl" ] || fail "forward_log_writer inserts into: $(reads forward_log_writer INSERT)"
[ "$(reads forward_log_writer 'UPDATE, DELETE, TRUNCATE')" = "" ] || fail "forward_log_writer can change: $(reads forward_log_writer 'UPDATE, DELETE, TRUNCATE')"
[ "$(reads monthly_report SELECT)" = "monthly_message_v monthly_report_v nyse_closures" ] || fail "monthly_report reads: $(reads monthly_report SELECT)"
[ "$(reads monthly_report 'INSERT, UPDATE, DELETE, TRUNCATE')" = "" ] || fail "monthly_report can write"
for role in forward_log_writer monthly_report; do
  [ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('$role', oid, 'CREATE')")" = 0 ] || fail "$role can create in a schema"
  [ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = '$role'")" = 0 ] || fail "$role is a member of another role"
done
for role in rig_reader forward_log_writer notify monthly_report; do
  for t in operator_pick_entries operator_pick_lines; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "$role can read $t"; fi
  done
done
for role in rig_reader forward_log_writer monthly_report; do
  for t in account_snapshots position_snapshots orders; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "$role can read $t"; fi
  done
done
[ "$(sql "SELECT has_function_privilege('monthly_report', 'record_manual_action(text, text, date, numeric, text, text)', 'EXECUTE')")" = f ] || fail "monthly_report can enter an action"
[ "$(sql "SELECT has_function_privilege('forward_log_writer', 'forward_log_report()', 'EXECUTE')")" = f ] || fail "forward_log_writer can read the report"
[ "$(sql "SELECT has_function_privilege('rig_reader', 'forward_log_report()', 'EXECUTE')")" = f ] || fail "rig_reader can read the report"
# The function behind the view returns exactly the view's rows.
[ "$(sql "SET ROLE monthly_report; SELECT count(*) FROM (SELECT * FROM forward_log_report() EXCEPT ALL SELECT * FROM monthly_report_v) d")" = 0 ] ||
  fail "the report function returns more than the view"
# A lost ledger re-runs 018 and 035, which replaces 018's report function, and changes nothing recorded.
before="$(snapshot)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('018', '035')"
out="$(migrate)" || fail "018 and 035 re-run: $out"
[ "$(score m1 1)" = "12.89" ] || fail "the re-run left 018's report: $(score m1 1)"
[ "$(snapshot)" = "$before" ] || fail "the re-run changed the forward log"
[ "$(sql "SELECT count(*) FROM forward_log_events")" = 2 ] || fail "the re-run seeded the events twice"
