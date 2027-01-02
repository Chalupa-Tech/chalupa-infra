# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 068
# Rights: marketstore loses ALL on forward_log_picks_v
# Rights: grafana loses SELECT on forward_log_picks_v
# Rights: grafana_schwab_ddowell reads forward_log_picks_v
echo "== the picks and why (068): in words, with the history of their fifth beside them"
picks68="SELECT string_agg(concat_ws('|', name, rank, symbol, counted_for, coalesce(counted_against, '-'), coalesce(fifth::text, '-'), coalesce(note, '-')), ',' ORDER BY book, number, rank) FROM forward_log_picks_v WHERE period ="
is68() { [ "$2" = "$3" ] || fail "068: $1: $2"; }
# E1 has a split, E3 a reason why there is none, and the entries of April were recorded without either.
is68 "a split, and none" "$(page "$picks68 '2099-01'")" "1: 12m elastic net|1|AAA|a phrase|another|5|-,1: 1m elastic net|1|BBB|no reasons: why|-|-|no fifths recorded for this model"
is68 "entries without reasons" "$(page "SELECT string_agg(DISTINCT concat_ws('|', counted_for, coalesce(counted_against, '-'), coalesce(fifth::text, '-'), coalesce(note, '-')), ',') FROM forward_log_picks_v WHERE period = '2099-04'")" "no reasons recorded|-|-|-"
[ "$(page "SELECT count(*) FROM forward_log_picks_v")" = "$(sql "SELECT count(*) FROM forward_log_lines JOIN forward_log_entries USING (entry_id) WHERE book <> 'comparator'")" ] || fail "068: the view lost or doubled a pick"
# Four names ranked and three held, so a pick's place is not its position among the picks and BBB is no pick. The set is of a
# later day: small parts, two reasons for with none against, and a name without a fifth.
is68 "held and ranked, small parts, no fifth, recorded later" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(ranking "$E66" DDD 4); $(line "$E66" 2 CCC 10 "$r0"); $(line "$E66" 3 DDD 10 "$r0");
  INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-08-31 23:00:00-04');
  $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL"); $(name66 "$E66" BBB "2, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['not held'], NULL");
  $(name66 "$E66" CCC "1, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one', 'two'], NULL"); $(name66 "$E66" DDD "NULL, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], 'two'");
  SET LOCAL ROLE grafana_schwab_ddowell; $picks68 '2099-09'; ROLLBACK")" \
  "1: 12m elastic net|1|AAA|nothing stands out|-|5|reasons recorded later, on 2099-08-31,1: 12m elastic net|3|CCC|one; two|-|1|reasons recorded later, on 2099-08-31,1: 12m elastic net|4|DDD|one|two|-|reasons recorded later, on 2099-08-31; no fifth recorded for this stock"
# A held name that its ranking lacks (018 does not ask for it) is shown, without a place, reasons or
# a fifth, never as neutral, and without the day the others' reasons were recorded.
is68 "a pick its ranking lacks" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(line "$E66" 2 ZZZ 10 "$r0"); 
  INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-08-31 23:00:00-04');
  $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], 'two'");
  SELECT string_agg(concat_ws('|', coalesce(rank::text, '-'), symbol, counted_for, coalesce(counted_against, '-'), coalesce(fifth::text, '-'), coalesce(note, '-')), ',' ORDER BY symbol) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" \
  "1|AAA|one|two|5|reasons recorded later, on 2099-08-31,-|ZZZ|no reasons recorded|-|-|not in the recorded ranking"
# Later is more than a day after the entry, or from the month's first open on: here an hour before it and at it, of an entry of that morning.
# The first open is worked out in the view, so it is compared with 018's own for three years of months.
[ "$(sql "SELECT count(*) FROM generate_series(DATE '2027-01-01', DATE '2029-12-01', INTERVAL '1 month') m, LATERAL (SELECT m::date AS first) f
  WHERE (f.first + CASE extract(isodow FROM f.first) WHEN 6 THEN 2 WHEN 7 THEN 1 ELSE 0 END + TIME '09:30') AT TIME ZONE 'America/New_York' = forward_log_first_open(to_char(m, 'YYYY-MM'))")" = 36 ] || fail "068: the first open is not 018's"
for h68 in "08:30 -" "09:30 2099-09-01"; do
  is68 "recorded at ${h68% *} on the first weekday" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; SET LOCAL session_replication_role = replica;
    UPDATE forward_log_entries SET recorded_at = TIMESTAMPTZ '2099-09-01 07:00:00-04' WHERE entry_id = '$E66'; SET LOCAL session_replication_role = origin;
    INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-09-01 ${h68% *}:00-04');
    $(name66 "$E66" AAA "$good"); SELECT coalesce(max(reasons_later)::text, '-') FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "${h68#* }"
done
for h68 in "23 0" "25 1"; do
  is68 "recorded ${h68% *} hours after its entry" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66;
    INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', now() + INTERVAL '${h68% *} hours');
    $(name66 "$E66" AAA "$good"); SELECT count(note) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "${h68#* }"
done
# A late set that says why there are no reasons added none: neither the note nor the day says so.
is68 "no reasons, said late" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66;
  INSERT INTO forward_log_reasons (entry_id, inputs, base, why_none, code_sha, recorded_at) VALUES ('$E66', '{}', NULL, 'why', 'c0de', TIMESTAMPTZ '2099-09-01 12:00:00-04');
  $(name66 "$E66" AAA "4, NULL, NULL, NULL, NULL"); SELECT concat_ws('|', count(*), max(counted_for), count(note), count(reasons_later)) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "1|no reasons: why|0|0"
# An entry with a tag that is not free gives no name here either.
is68 "a licensed entry's names" "$(sql "BEGIN; ALTER TABLE forward_log_entries DROP CONSTRAINT forward_log_entries_free;
  $(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)" "ARRAY['sharadar:x']"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1);
  SET LOCAL ROLE grafana_schwab_ddowell; SELECT count(*) FROM forward_log_picks_v WHERE period = '2099-05'; ROLLBACK")" 0
# The page's own query puts each holding period's history beside its fifth, and leaves the columns empty without one.
{
  echo "BEGIN; $(out67 5 12 "0.12, 0.13, -0.01, 0.14"); $(out67 5 36 "0.36, 0.37, -0.02, 0.38"); $(out67 1 12 "0.9, 0.05, 0.6, 0.7"); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} >"$work/page068.sql"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page068.sql" >"$work/page068" || fail "068: a query of the page fails"
grep -qxF '1: 12m elastic net|1|AAA||a phrase|another||5, most volatile|0.12|0.13|-0.01|0.14|0.36|0.37|-0.02|0.38|' "$work/page068" || fail "068: the page's picks: $(cat "$work/page068")"
grep -qxF '1: 1m elastic net|1|BBB||no reasons: why||||||||||||no fifths recorded for this model' "$work/page068" || fail "068: the page's picks without a fifth: $(cat "$work/page068")"
# Of two results the page shows the one made last, whichever its name and whichever was copied last; of two made at once always the same.
for made68 in "1 2 b 0.2|0.2" "2 1 a 0.1|0.1" "1 1 b 0.2|0.2"; do
  read -r a68 b68 which68 want68 <<<"$made68"
  # The older result is copied a day after the newer one, so an order by the time of the copy would show it.
  {
    echo "BEGIN; ALTER TABLE volatility_fifth_outcomes DISABLE TRIGGER USER;"
    for m68 in 12 36; do
      out67 5 "$m68" "0.1, 0.1, 0.1, 0.1" a "$a68"
      echo ";"
      out67 5 "$m68" "0.2, 0.2, 0.2, 0.2" b "$b68"
      echo ";"
    done
    echo "UPDATE volatility_fifth_outcomes SET recorded_at = recorded_at + INTERVAL '1 day' WHERE source <> '$which68';"
    echo "SET LOCAL ROLE grafana_schwab_ddowell;"
    page_sql 2099-01
    echo "ROLLBACK;"
  } >"$work/page068.sql"
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page068.sql" >"$work/page068" || fail "068: a query of the page fails with two results"
  [ "$(grep -F '|AAA||a phrase|' "$work/page068")" = "1: 12m elastic net|1|AAA||a phrase|another||5, most volatile|$want68|$want68|$want68|$want68|" ] || fail "068: not result $which68, made last: $(cat "$work/page068")"
done
# A mix has no split and still has its fifths, with their history beside them. The page puts them in order, whichever was stored first.
{
  echo "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $(out67 5 12 "0.12, 0.13, -0.01, 0.14"); $(out67 3 36 "0.36, 0.37, -0.02, 0.38"); $(out67 1 36 "0.46, 0.47, -0.03, 0.48"); $three66; $(ranking "$E66" DDD 4); $(line "$E66" 3 DDD 10 "$r0"); $(line "$E66" 2 CCC 10 "$r0"); $(of66 "$E66" "'{}'" NULL "'why'");
  $(name66 "$E66" AAA "5, NULL, NULL, NULL, NULL"); $(name66 "$E66" BBB "2, NULL, NULL, NULL, NULL"); $(name66 "$E66" CCC "3, NULL, NULL, NULL, NULL"); $(name66 "$E66" DDD "1, NULL, NULL, NULL, NULL"); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-09
  echo "ROLLBACK;"
} >"$work/page068.sql"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page068.sql" >"$work/page068" || fail "068: a query of the page fails for a mix"
[ "$(grep '^1: .*|no reasons: why|' "$work/page068")" = '1: 12m elastic net|1|AAA||no reasons: why|||5, most volatile|0.12|0.13|-0.01|0.14|||||
1: 12m elastic net|3|CCC||no reasons: why|||3|||||0.36|0.37|-0.02|0.38|
1: 12m elastic net|4|DDD||no reasons: why|||1, calmest|||||0.46|0.47|-0.03|0.48|' ] || fail "068: the page's picks of a mix: $(cat "$work/page068")"
# The company beside the symbol: the listing's name without the kind of share. A pick without a security id has none.
while IFS='|' read -r listed68 want68; do
  is68 "the company of '$listed68'" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; ALTER TABLE forward_log_lines DISABLE TRIGGER USER; $three66; $(line "$E66" 2 CCC 10 "$r0");
    INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for) VALUES ($listed68, 'common', '2099-08-01', gen_random_uuid(), 'new_symbol');
    UPDATE forward_log_lines SET security_id = (SELECT max(security_id) FROM securities) WHERE entry_id = '$E66' AND symbol = 'AAA'; SET CONSTRAINTS ALL DEFERRED;
    INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha) VALUES ('$E66', $two, 0.1, 'c0de');
    INSERT INTO forward_log_reason_names (entry_id, symbol, fifth, parts, standings, in_favour, against, apart) VALUES ('$E66', 'AAA', $good, 'one; two');
    SET LOCAL ROLE grafana_schwab_ddowell; SELECT string_agg(concat_ws('|', symbol, coalesce(company, '-'), coalesce(apart, '-')), ',' ORDER BY symbol) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "AAA|$want68|one; two,CCC|-|-"
done <<'NAMES'
'Apple Inc. - Common Stock'|Apple Inc.
'Agilent Technologies, Inc. Common Stock'|Agilent Technologies, Inc.
'Alphabet Inc. - Class A Common Stock'|Alphabet Inc.
'Berkshire Hathaway Inc. Class B Common Stock, $5 par'|Berkshire Hathaway Inc.
'Baidu, Inc. - American Depositary Shares, each representing 8 ordinary shares'|Baidu, Inc.
'Accenture plc Class A Ordinary Shares (Ireland)'|Accenture plc
'Common Stock'|-
'Classic Cars Series 7 Co.'|Classic Cars Series 7 Co.
NULL|-
NAMES
for view68 in forward_log_picks_v volatility_fifth_history_v; do
  for role in marketstore grafana forward_log_writer; do
    [ "$(sql "SELECT has_table_privilege('$role', '$view68', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "068: $role has a right on $view68"
  done
  if out="$( (
    echo "BEGIN; ALTER VIEW $view68 OWNER TO marketstore;"
    cat "$chart/migrations/068_monthly_page_picks.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "068: adopts the store's $view68"; fi
  grep -q "068: refusing to adopt objects not owned by .*: $view68 owned by marketstore" <<<"$out" || fail "068: $view68: $out"
done
# Another session could make a view between a check and the CREATE, which cannot be tried here: the order is read.
is68 "the order of the ownership check" "$(grep -oE "^(CREATE OR REPLACE VIEW|REVOKE ALL|GRANT SELECT)|refusing to adopt" "$chart/migrations/068_monthly_page_picks.sql" | uniq | paste -sd ',' -)" \
  "CREATE OR REPLACE VIEW,refusing to adopt,REVOKE ALL,GRANT SELECT"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '068'"
out="$(migrate 2>&1)" || fail "068 re-run: $out"
