# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 044
echo "== a class that changes under one symbol and name is the same security (044)"
# Names as the exchanges list them, with the class by name (LISTING_TYPES_FROM_SOURCES off) and by Schwab and the SEC (on).
# CONV's kind changes with its name, NUMB's with its company number. LATE4's facts come a day after the others'. AWAY4 is gone the day the switch goes on.
off044=("BP|BP p.l.c. Common Stock|common|313807" "AMX|America Movil, S.A.B. de C.V. American Depositary Shares (each representing the right to receive twenty)|right|1129137" "BNS|Bank Nova Scotia Halifax Pfd 3 Ordinary Shares|preferred|9631" "FFC|Flaherty Preferred and Income Securities Fund|preferred|1201935" "TVC|Tennessee Valley Authority Common Stock|common|1376986" "LATE4|Late Facts plc Common Stock|common|170")
on044=("BP|BP p.l.c. Common Stock|adr|313807" "AMX|America Movil, S.A.B. de C.V. American Depositary Shares (each representing the right to receive twenty)|adr|1129137" "BNS|Bank Nova Scotia Halifax Pfd 3 Ordinary Shares|common|9631" "FFC|Flaherty Preferred and Income Securities Fund|fund|1201935" "TVC|Tennessee Valley Authority Common Stock|other|1376986")
listing031 2090-04-20 "${keep[@]:1}" "${off044[@]}" "CONV|Convert Co 5% Preferred Stock|preferred|171" "NUMB|Number Co|preferred|173" "AWAY4|Away plc Common Stock|common|172"
listing031 2090-04-21 "${keep[@]:1}" "${on044[@]}" "LATE4|Late Facts plc Common Stock|common|170" "CONV|Convert Co Common Stock|common|171" "NUMB|Number Co|common|174"
listing031 2090-04-22 "${keep[@]:1}" "${on044[@]}" "LATE4|Late Facts plc Common Stock|adr|170" "CONV|Convert Co Common Stock|common|171" "NUMB|Number Co|common|174" "AWAY4|Away plc Common Stock|adr|172"
# Without this migration the same listings mint new ids: the unread ones read under 041's function, and rolled back.
file041="$(ls "$chart"/migrations/041_*.sql)"
under041() { # under041 WHAT EXPECTED: symbols handed over in each unread listing after 2090-04-20
  local out
  out="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <<SQL
BEGIN;
CREATE TEMP TABLE read044 ON COMMIT DROP AS SELECT snapshot_date FROM public.security_id_runs;
\\i $file041
SET LOCAL search_path = public, pg_temp;
SELECT assign_security_ids(NULL, NULL);
SELECT string_agg(handed_over::text, ' ' ORDER BY snapshot_date) FROM security_id_runs WHERE snapshot_date > '2090-04-20' AND snapshot_date NOT IN (SELECT snapshot_date FROM read044);
ROLLBACK;
SQL
  )" || fail "044: 041's function on $1: $out"
  [ "$(tail -1 <<<"$out")" = "$2" ] || fail "044: under 041 $1 hands over $(tail -1 <<<"$out") symbols, not $2"
}
classes044() { # classes044 WHAT EXPECTED: the stored class of each symbol, which follows the list while the id stays
  local got
  got="$(sql "SELECT string_agg(y.symbol || ' ' || s.security_class, ', ' ORDER BY y.symbol COLLATE \"C\") FROM securities s JOIN security_symbols y USING (security_id) WHERE y.source = 'listing' AND y.valid_to IS NULL AND y.symbol IN ('BP', 'AMX', 'BNS', 'FFC', 'LATE4', 'AWAY4')")"
  [ "$got" = "$2" ] || fail "044: classes after $1: $got"
}
under041 "the switch on" "6 1"
assign031
classes044 "the switch on" "AMX adr, AWAY4 adr, BNS common, BP adr, FFC fund, LATE4 adr"
listing031 2090-04-23 "${keep[@]:1}" "${off044[@]}" "CONV|Convert Co Common Stock|common|171" "NUMB|Number Co|common|174" "AWAY4|Away plc Common Stock|common|172"
under041 "the switch off" "6"
assign031
classes044 "the switch off" "AMX right, AWAY4 common, BNS preferred, BP common, FFC preferred, LATE4 common"
for s044 in BP AMX BNS FFC TVC LATE4 AWAY4; do
  for day in 21 22 23; do
    [ "$s044 $day" = "AWAY4 21" ] || same031 "$s044" 2090-04-20 "$s044" "2090-04-$day" "another class under one name"
  done
done
other031 CONV 2090-04-20 CONV 2090-04-21 "another kind under another name"
other031 NUMB 2090-04-20 NUMB 2090-04-21 "another kind with another company number"
[ "$(sql "SELECT string_agg(minted || ' ' || handed_over, ', ' ORDER BY snapshot_date) FROM security_id_runs WHERE snapshot_date > '2090-04-20'")" = "2 2, 0 0, 0 0" ] || fail "044: ids minted and handed over"
before044="$(state031)"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO marketstore; DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '044'"
if out="$(migrate 2>&1)"; then fail "044 adopted a function marketstore owns"; fi
grep -q "044: refusing to replace functions" <<<"$out" || fail "044: wrong refusal of marketstore's function: $out"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO CURRENT_USER"
out="$(migrate 2>&1)" || fail "044 re-run: $out"
[ "$(state031)" = "$before044" ] || fail "044 changed rows"
# A licensed row is tagged; a free one is not; nobody but the owner writes, or runs the job's function.
tagged="INSERT INTO security_symbols (security_id, source, symbol, valid_from, vendor, subscription_id) SELECT min(security_id), 'acme', 'Q', DATE '2090-01-02'"
sql "BEGIN; $tagged, 'acme', 'sub-1' FROM securities; ROLLBACK" || fail "031: a licensed row with its subscription was refused"
for tag in "'acme', NULL" "'free', 'sub-1'" "'free', NULL"; do
  rejected031 "a row tagged ($tag)" "$tagged, $tag FROM securities" "security_symbols_[tf]"
done
for role in marketstore rig_reader grafana; do
  if sql "SET ROLE $role; DELETE FROM security_symbols" >/dev/null 2>&1; then fail "031: $role deletes symbols"; fi
  if sql "SET ROLE $role; SELECT assign_security_ids(NULL, NULL)" >/dev/null 2>&1; then fail "031: $role runs the function"; fi
done
