# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 036 041
# Rights: marketstore loses UPDATE,DELETE on schwab_asset_types
echo "== a company, a closed-end fund and a business development company are one kind of security (041)"
# ELLI becomes a fund and AFCG a business development company; ARCC's name told no type before; MEDL gives the status up.
# OLDF is renamed on the day it is retyped. HNDF's symbol goes to another company. PREF was typed preferred, another kind,
# and keeps its id by its name (044). GONE is back a day later, retyped; TWIN's number names two of the kind that day.
class041() { sql "SELECT security_class FROM securities WHERE security_id = $(id031 "$1" "$2")"; }
listing031 2090-04-11 "${keep[@]:1}" "ELLI|Ellington Credit|common|150" "AFCG|Advanced Flower|common|151" "ARCC|Ares Capital|other|153" "MEDL|Medallion|bdc|155" "OLDF|Old Fund|common|157" "HNDF|Handed Fund|fund|158" "PREF|Preferred Income Fund|preferred|154" "GONE|Gone Fund|fund|156" "TWIN|Twin Fund|fund|159"
listing031 2090-04-12 "${keep[@]:1}" "ELLI|Ellington Credit|fund|150" "AFCG|Advanced Flower|bdc|151" "ARCC|Ares Capital|bdc|153" "MEDL|Medallion|common|155" "NEWF|Old Fund|fund|157" "HNDF|Other Works|common|160" "PREF|Preferred Income Fund|fund|154"
listing031 2090-04-13 "${keep[@]:1}" "ELLI|Ellington Credit|other|150" "AFCG|Advanced Flower|bdc|151" "ARCC|Ares Capital|bdc|153" "MEDL|Medallion|common|155" "GONE|Gone Renamed|common|156" "TWIN|Twin Renamed|common|159" "TWIO|Twin Other|bdc|159" "MINT|New Fund|fund|161"
assign031
[ "$(class041 MINT 2090-04-13) $(class041 TWIO 2090-04-13)" = "fund bdc" ] || fail "041: a new fund and a new bdc are stored as $(class041 MINT 2090-04-13) and $(class041 TWIO 2090-04-13)"
for want in "ELLI fund" "AFCG bdc" "ARCC bdc" "MEDL common"; do
  read -r s041 c041 <<<"$want"
  same031 "$s041" 2090-04-11 "$s041" 2090-04-13 "retyped among common, fund and bdc"
  [ "$(class041 "$s041" 2090-04-13)" = "$c041" ] || fail "041: $s041 is typed $(class041 "$s041" 2090-04-13), not $c041"
done
same031 OLDF 2090-04-11 NEWF 2090-04-12 "renamed and retyped on one day"
same031 GONE 2090-04-11 GONE 2090-04-13 "back under another type, by its number"
other031 HNDF 2090-04-11 HNDF 2090-04-12 "a fund's symbol given to a company"
same031 PREF 2090-04-11 PREF 2090-04-12 "preferred to fund under one name"
other031 TWIN 2090-04-11 TWIN 2090-04-13 "a number that two of one kind have, of two types"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO marketstore; DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('041', '044')"
if out="$(migrate 2>&1)"; then fail "041 adopted a function marketstore owns"; fi
grep -q "041: refusing to replace functions" <<<"$out" || fail "041: wrong refusal of marketstore's function: $out"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO CURRENT_USER"
out="$(migrate 2>&1)" || fail "041 re-run: $out"
run041="$(sql "SELECT gen_random_uuid()")"
sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$run041', '2090-04-14', 'loading')"
row041() { sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, security_class, is_registered_fund, is_bdc, raw, received_at)
                VALUES ('$run041', '2090-04-14', 'sec_company_tickers', '$1', '$2', false, true, '{}', now())"; }
row041 GOOD bdc || fail "041: a bdc row was refused"
if out="$(row041 BAD etf 2>&1)"; then fail "041: an unknown type was stored"; fi
grep -q listing_snapshots_security_class_check <<<"$out" || fail "041: wrong refusal of an unknown type: $out"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs WHERE run_id = '$run041'; DELETE FROM listing_snapshots WHERE run_id = '$run041'"
[ "$(sql "SELECT count(*) FROM information_schema.columns WHERE table_name IN ('listing_snapshots', 'listing_snapshots_latest') AND column_name IN ('is_registered_fund', 'is_bdc')")" = 4 ] || fail "041: the SEC's facts are not on the table and its view"
