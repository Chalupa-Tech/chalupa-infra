# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 074
# Rights: marketstore loses ALL on monthly_message_v
# Rights: grafana loses SELECT on monthly_message_v
echo "== the monthly message (074): the month's picks for new money, a row a stock, and only names the gate let through"
is74() { [ "$2" = "$3" ] || fail "074: $1: $2"; }
said74="SELECT coalesce(string_agg(concat_ws('|', models, models_withheld, models_explained, coalesce(symbol, '-'), coalesce(company, '-'), coalesce(picked_by::text, '-'), coalesce(rank::text, '-'), coalesce(main_for, '-'), coalesce(main_against, '-'), coalesce(risk, '-'), coalesce(explained_later::text, '-'), coalesce(is_new::text, '-')), ',' ORDER BY symbol), 'no row') FROM monthly_message_v WHERE period ="
is74 "a month of one model" "$(sql "SET ROLE monthly_report; $said74 '2099-01'")" "1|0|1|AAA|-|1|1|a phrase|another|bumpiest|-|-"
is74 "a month that was not recorded" "$(sql "SET ROLE monthly_report; $said74 '2098-12'")" "no row"
is74 "whether the final test was opened" "$(sql "SET ROLE monthly_report; SELECT opened FROM forward_log_final_test_v")" f
for c in state looks opened_on last_look_on; do
  if out="$(sql "SET ROLE monthly_report; SELECT $c FROM forward_log_final_test_v" 2>&1)"; then fail "074: the message can read $c of the final test"; fi
  grep -q "permission denied" <<<"$out" || fail "074: reading $c of the final test failed otherwise: $out"
done
# September: a model with reasons; one without, which places CCC higher; one whose names were withheld; and the equal mix, which is no model.
# October: AAA again and DDD, with a set that says why there are none, which is no explanation, and a pick with no message line, which is told nowhere; what is new is not known, since
# September has a model withheld. November: AAA again, FFF, which October picked and did not tell, and GGG, which is new. December: nothing may be named.
e74() { echo "20000000-0000-0000-0000-00000000074$1"; }
mix74="'equal_weight_mix', false, ARRAY['split_special'], 4"
months74="ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(line "$E66" 2 CCC 10 "$r0"); $(msg "$E66" ranked 1 AAA); $(msg "$E66" ranked 2 CCC);
  $(entry "$(e74 1)" 2099-09 contribution "'m74a'" 1 NULL "$(hx c6)" "$(hx d1)"); $(line "$(e74 1)" 1 CCC 10 "$r0"); $(ranking "$(e74 1)" CCC 1); $(msg "$(e74 1)" ranked 1 CCC);
  $(entry "$(e74 2)" 2099-09 contribution "'m74b'" 1 NULL "$(hx d1)" "$(hx d2)"); $(line "$(e74 2)" 1 BBB 10 "$r0"); $(ranking "$(e74 2)" BBB 1);
  $(panels="$mixdef" entry "$(e74 3)" 2099-09 contribution "$mix" NULL NULL "$(hx d2)" "$(hx d3)" "" "$mix74"); $(line "$(e74 3)" 1 EEE 10 "$r0"); $(ranking "$(e74 3)" EEE 1); $(msg "$(e74 3)" ranked 1 EEE);
  $(entry "$(e74 4)" 2099-10 contribution "'m66'" 12 NULL "$(hx d3)" "$(hx d4)"); $(line "$(e74 4)" 1 AAA 10 "$r0"); $(line "$(e74 4)" 2 DDD 10 "$r0"); $(line "$(e74 4)" 3 FFF 10 "$r0");
  $(ranking "$(e74 4)" AAA 1); $(ranking "$(e74 4)" DDD 2); $(ranking "$(e74 4)" FFF 3); $(msg "$(e74 4)" ranked 1 AAA); $(msg "$(e74 4)" ranked 2 DDD);
  $(entry "$(e74 5)" 2099-11 contribution "'m66'" 12 NULL "$(hx d4)" "$(hx d5)"); $(line "$(e74 5)" 1 AAA 10 "$r0"); $(line "$(e74 5)" 2 GGG 10 "$r0"); $(line "$(e74 5)" 3 FFF 10 "$r0"); $(ranking "$(e74 5)" FFF 3); $(msg "$(e74 5)" ranked 3 FFF);
  $(ranking "$(e74 5)" AAA 1); $(ranking "$(e74 5)" GGG 2); $(msg "$(e74 5)" ranked 1 AAA); $(msg "$(e74 5)" ranked 2 GGG);
  $(entry "$(e74 6)" 2099-12 contribution "'m66'" 12 NULL "$(hx d5)" "$(hx d6)"); $(line "$(e74 6)" 1 AAA 10 "$r0"); $(ranking "$(e74 6)" AAA 1);
  INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-09-01 12:00:00-04');
  $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one', 'two'], 'three'"); $(name66 "$E66" CCC "1, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL");
  $(of66 "$(e74 4)" "'{}'" NULL "'why'"); $(name66 "$(e74 4)" AAA "4, NULL, NULL, NULL, NULL");"
for want74 in "2099-09 3|1|1|AAA|-|1|1|one|three|bumpiest|2099-09-01|-,3|1|1|CCC|-|2|3|nothing stands out|-|calmest|2099-09-01|-" "2099-10 1|0|0|AAA|-|1|1|-|-|bumpy|-|-,1|0|0|DDD|-|1|2|-|-|-|-|-" \
  "2099-11 1|0|0|AAA|-|1|1|-|-|-|-|false,1|0|0|FFF|-|1|3|-|-|-|-|false,1|0|0|GGG|-|1|2|-|-|-|-|true" "2099-12 1|1|0|-|-|-|-|-|-|-|-|-"; do
  is74 "${want74%% *}" "$(sql "BEGIN; $months74 SET LOCAL ROLE monthly_report; $said74 '${want74%% *}'; ROLLBACK")" "${want74#* }"
done
# A list made of licensed data, in October and November, is no model: the months read as before, and it has no line beside the whole list.
# Its kind is kept for such entries from 075 on, so that check, where it is there, is off for these transactions alone.
apart74="ALTER TABLE forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_derived; $months74"
for at74 in "7 2099-10 d6 d7" "8 2099-11 d7 d8"; do
  read -r n74 of74 before74 hash74 <<<"$at74"
  apart74+=" $(entry "$(e74 "$n74")" "$of74" contribution "'sharadar-ideas'" 12 NULL "$(hx "$before74")" "$(hx "$hash74")" "" "'sharadar_ideas', false, ARRAY['split_special'], 101"); $(line "$(e74 "$n74")" 1 GGG 10 "$r0"); $(ranking "$(e74 "$n74")" GGG 1);"
done
is74 "a month with a list made of licensed data" "$(sql "BEGIN; $apart74 SET LOCAL ROLE monthly_report; $said74 '2099-11'; ROLLBACK")" "1|0|0|AAA|-|1|1|-|-|-|-|false,1|0|0|FFF|-|1|3|-|-|-|-|false,1|0|0|GGG|-|1|2|-|-|-|-|true"
is74 "the kinds beside the whole list" "$(sql "BEGIN; $apart74 SELECT count(*) || ' of ' || (SELECT count(*) FROM forward_log_entries WHERE starts_with(model, 'sharadar_')) FROM forward_log_against_list_v WHERE starts_with(model, 'sharadar_'); ROLLBACK")" "0 of 2"
# A second model in November and one in October: that second one may have picked a stock the month before, had it been there, so nothing is said to be new, however many stocks that month has.
more74="$(entry "$(e74 7)" 2099-11 contribution "'m74a'" 1 NULL "$(hx d6)" "$(hx d7)"); $(line "$(e74 7)" 1 BBB 10 "$r0"); $(ranking "$(e74 7)" BBB 1); $(msg "$(e74 7)" ranked 1 BBB);
  $(line "$(e74 7)" 2 GGG 10 "$r0"); $(ranking "$(e74 7)" GGG 3); $(msg "$(e74 7)" ranked 2 GGG);
  $(line "$(e74 4)" 4 MMM 10 "$r0"); $(ranking "$(e74 4)" MMM 4); $(line "$(e74 4)" 5 NNN 10 "$r0"); $(ranking "$(e74 4)" NNN 5); $(msg "$(e74 4)" ranked 3 MMM); $(msg "$(e74 4)" ranked 4 NNN);"
is74 "a month after one of fewer models" "$(sql "BEGIN; $months74 $more74 SET LOCAL ROLE monthly_report;
  SELECT string_agg(concat_ws('|', models, symbol, picked_by, coalesce(is_new::text, '-')), ',' ORDER BY symbol) FROM monthly_message_v WHERE period = '2099-11'; ROLLBACK")" "2|AAA|1|-,2|BBB|1|-,2|FFF|1|-,2|GGG|2|-"
# And a month of more models before it, none withheld, does say what is new, with fewer stocks too: HHH and JJJ, and not GGG, which the second model alone had picked.
prior74="$(entry "$(e74 8)" 2099-10 contribution "'m74a'" 1 NULL "$(hx d6)" "$(hx d7)"); $(line "$(e74 8)" 1 GGG 10 "$r0"); $(ranking "$(e74 8)" GGG 1); $(msg "$(e74 8)" ranked 1 GGG);
  $(line "$(e74 5)" 4 HHH 10 "$r0"); $(ranking "$(e74 5)" HHH 4); $(msg "$(e74 5)" ranked 4 HHH);
  $(line "$(e74 5)" 5 JJJ 10 "$r0"); $(ranking "$(e74 5)" JJJ 5); $(msg "$(e74 5)" ranked 5 JJJ);"
is74 "a month after one of more models" "$(sql "BEGIN; $months74 $prior74 SET LOCAL ROLE monthly_report;
  SELECT string_agg(concat_ws('|', models, symbol, coalesce(is_new::text, '-')), ',' ORDER BY symbol) FROM monthly_message_v WHERE period = '2099-11'; ROLLBACK")" "1|AAA|false,1|FFF|false,1|GGG|false,1|HHH|true,1|JJJ|true"
# Two models in both months: GGG is new and both pick it, one of them on two lines of its message, which is one model still. Only the second model's reasons came later,
# and the message shows the first's for GGG. A Roth model of the same number picks AAA too, and is no second model for it.
late74() { echo "INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$(e74 "$1")', $two, 0.1, 'c0de', TIMESTAMPTZ '$2 12:00:00-05')"; } # entry day
why74() { name66 "$(e74 "$1")" "$2" "4, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], NULL"; }                                                                            # entry symbol
two74="$more74 $(msg "$(e74 7)" ranked 3 GGG); $(entry "$(e74 9)" 2099-10 contribution "'m74a'" 1 NULL "$(hx d7)" "$(hx d8)"); $(line "$(e74 9)" 1 BBB 10 "$r0"); $(ranking "$(e74 9)" BBB 1); $(msg "$(e74 9)" ranked 1 BBB);
  $(entry "$(e74 a)" 2099-11 roth_monthly "'m2'" 1 NULL "$(hx d8)" "$(hx d9)"); $(line "$(e74 a)" 1 AAA 10 "$r0"); $(ranking "$(e74 a)" AAA 1);"
first74="$(of66 "$(e74 5)" "$two" 0.1 NULL); $(why74 5 AAA); $(why74 5 GGG); $(late74 7 2099-11-03); $(why74 7 BBB); $(why74 7 GGG);"
both74="$(late74 5 2099-11-04); $(why74 5 AAA); $(why74 5 GGG); $(late74 7 2099-11-03); $(why74 7 GGG);"
for case74 in "$first74 - 2099-11-03 -" "$both74 2099-11-04 - 2099-11-04"; do # the days for AAA, BBB and GGG, whose reasons shown are the first model's
  late="${case74##*; }"
  read -r aaa74 bbb74 ggg74 <<<"$late"
  is74 "a new stock both models pick, its reasons later: $late" "$(sql "BEGIN; $months74 $two74 ${case74%; *}; SET LOCAL ROLE monthly_report;
    SELECT string_agg(concat_ws('|', models, symbol, picked_by, coalesce(is_new::text, '-'), coalesce(explained_later::text, '-')), ',' ORDER BY symbol) FROM monthly_message_v WHERE period = '2099-11'; ROLLBACK")" \
    "2|AAA|1|false|$aaa74,2|BBB|1|false|$bbb74,2|FFF|1|false|-,2|GGG|2|true|$ggg74"
done
page74() { # month, more statements, each stock with what the page says of new: the table of shared picks first, then the one behind the click
  {
    echo "BEGIN; $months74 $2 SET LOCAL ROLE grafana_schwab_ddowell;"
    page_sql "$1"
    echo "ROLLBACK;"
  } | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page074" || fail "074: a query of the page fails"
  [ "$(awk -F'|' 'NF == 8 && $3 ~ /^[0-9]+ of [0-9]+$/ { print $1 ":" $7 }' "$work/page074" | paste -sd, -)" = "$3" ] || fail "074: what the page calls new: $(cat "$work/page074")"
}
page74 2099-11 "" "AAA:,GGG:new,FFF:" # the page's tables say the same
page74 2099-11 "$prior74" "AAA:,GGG:,FFF:,HHH:new,JJJ:new"
page74 2099-11 "$more74" "GGG:,AAA:,BBB:,FFF:"
grep -q '^GGG||2 of 2|' "$work/page074" || fail "074: a stock both models pick: $(cat "$work/page074")"
page74 2099-11 "$two74 $both74" "GGG:new,AAA:,BBB:,FFF:"
grep -q "^\*\*This month's reasons were added later,\*\* the last of them on November 4, 2099, " "$work/page074" || fail "074: reasons that all came later, on two days: $(cat "$work/page074")"
page74 2099-11 "$two74 $first74" "GGG:new,AAA:,BBB:,FFF:"
grep -q "^\*\*Some of this month's reasons were added later,\*\* on November 3, 2099, " "$work/page074" || fail "074: reasons of which some came later: $(cat "$work/page074")"
page74 2099-09 "" "CCC:,AAA:,BBB:"
grep -qxF 'CCC||2 of 3|nothing stands out||calmest||No check on record' "$work/page074" || fail "074: the reasons of the model that has them: $(cat "$work/page074")" # not the one that places it higher
for role in marketstore grafana grafana_schwab_ddowell forward_log_writer rig_reader; do
  is74 "$role on the message" "$(sql "SELECT has_table_privilege('$role', 'monthly_message_v', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
done
if out="$( (
  echo "BEGIN; ALTER VIEW monthly_message_v OWNER TO marketstore;"
  cat "$chart/migrations/074_monthly_message.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "074: adopts the store's view"; fi
grep -q '074: refusing to adopt objects not owned by .*: monthly_message_v owned by marketstore' <<<"$out" || fail "074: $out"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '074'"
out="$(migrate 2>&1)" || fail "074 re-run: $out"
