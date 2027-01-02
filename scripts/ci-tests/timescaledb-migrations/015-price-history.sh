# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 015 016 050 058
# Rights: rig_reader reads corporate_actions finra_short_interest listing_snapshot_complete_runs listing_snapshots price_daily price_fetches price_fetches_complete
echo "== price history (015): only complete fetches are read (T11), nothing is updated, roles"
[ "$(policy price_daily)" = "180 days" ] || fail "price_daily policy: $(policy price_daily)"
[ "$(segmentby price_daily)" = "source,symbol" ] || fail "price_daily segmentby: $(segmentby price_daily)"
[ "$(sql "SELECT pg_has_role('marketstore', 'price_writer', 'MEMBER')")" = t ] || fail "marketstore is not a member of price_writer"
# The writer writes as price_writer: INSERT and SELECT only.
pw() { sql "SET ROLE price_writer; $1"; }
refused() { # statement, what, expected error text
  if out="$(pw "$1" 2>&1)"; then fail "$2 was accepted"; fi
  grep -q "$3" <<<"$out" || fail "$2: wrong failure: $out"
}
started="TIMESTAMPTZ '2026-01-01 00:00:00+00'"
st() { # fetch_id kind status row_count first_date last_date [base]
  local base="NULL"
  [ -n "${7:-}" ] && base="'$7'"
  echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at)
        VALUES ('$1', 'schwab', 'TST', '$2', $base, $5, $6, $4, '$3', $started)"
}
row() { # fetch_id date close
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('schwab', 'TST', $2, $3, $3, $3, $3, 100, 'split', '$1', now(), ($2 + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex'))"
}
series() { sql "SELECT coalesce(string_agg(close::text, ',' ORDER BY trade_date), '') FROM price_series('TST', ${1:-now()})"; }
A=00000000-0000-0000-0000-00000000000a B=00000000-0000-0000-0000-00000000000b C=00000000-0000-0000-0000-00000000000c
D=00000000-0000-0000-0000-00000000000d E=00000000-0000-0000-0000-00000000000e F=00000000-0000-0000-0000-00000000000f
d1="(CURRENT_DATE - 30)" d2="(CURRENT_DATE - 29)" d3="(CURRENT_DATE - 28)" d4="(CURRENT_DATE - 27)" d5="(CURRENT_DATE - 26)"
refused "$(row "$A" "$d1" 10)" "a row before its fetch is recorded" "has no status"
pw "$(st "$A" full loading NULL NULL NULL); $(row "$A" "$d1" 10); $(row "$A" "$d2" 11)"
[ "$(series)" = "" ] || fail "a read between chunks saw a loading fetch: $(series)"
refused "$(st "$A" full complete 3 "$d1" "$d3")" "completion with fewer rows than declared" "is not complete"
pw "$(row "$A" "$d3" 12)"
refused "$(st "$A" full complete 3 "$d1" "$d2")" "completion with the wrong last date" "is not complete"
refused "$(st "$A" append complete 3 "$d1" "$d3" "$C")" "a status row that changes the fetch's kind" "is (schwab, TST, full"
pw "$(st "$A" full complete 3 "$d1" "$d3")"
[ "$(series)" = "10,11,12" ] || fail "after A: $(series)"
refused "$(row "$A" "$d4" 13)" "a row joining a complete fetch" "is complete: no row may join it"
refused "$(st "$A" full failed 3 "$d1" "$d3")" "a status row after complete" "is closed: no status row may follow"
a_done="$(sql "SELECT completed_at FROM price_fetches_complete WHERE fetch_id = '$A'")"
# A failed load and a retry: invisible until the retry completes, then the retry is the series.
pw "$(st "$B" full loading NULL NULL NULL); $(row "$B" "$d1" 20)"
refused "$(st "$B" full loading NULL NULL NULL)" "a second loading row" "loading can only be its first"
pw "$(st "$B" full failed NULL NULL NULL)"
refused "$(row "$B" "$d2" 21)" "a row joining a failed fetch" "is failed: no row may join it"
[ "$(series)" = "10,11,12" ] || fail "after a failed fetch: $(series)"
# failed is final too: B's one row matches a declaration of one row, and still B does not complete.
refused "$(st "$B" full complete 1 "$d1" "$d1")" "completing a failed fetch whose rows are whole" "is closed: no status row may follow"
# One adjustment basis per fetch.
M=00000000-0000-0000-0000-0000000000a1
pw "$(st "$M" full loading NULL NULL NULL); $(row "$M" "$d1" 10); $(row "$M" "$d2" 11 | sed "s/'split'/'split_dividend'/")"
refused "$(st "$M" full complete 2 "$d1" "$d2")" "a fetch on two adjustment bases" "more than one adjustment"
# A full refresh whose rows are unchanged: the same values, a new version.
pw "$(st "$C" full loading NULL NULL NULL); $(row "$C" "$d1" 10); $(row "$C" "$d2" 11); $(row "$C" "$d3" 12)"
[ "$(series)" = "10,11,12" ] || fail "between the refresh's rows: $(series)"
[ "$(sql "SELECT DISTINCT series_fetch_id FROM price_series('TST', now())")" = "$A" ] || fail "a loading refresh was read"
pw "$(st "$C" full complete 3 "$d1" "$d3")"
[ "$(sql "SELECT DISTINCT series_fetch_id FROM price_series('TST', now())")" = "$C" ] || fail "the refresh is not the series"
[ "$(sql "SELECT DISTINCT series_fetch_id FROM price_series('TST', TIMESTAMPTZ '$a_done')")" = "$A" ] || fail "as of A's completion"
# Before the first complete fetch: that fetch's rows by their trade date's close.
[ "$(series "($d2 + TIME '20:00') AT TIME ZONE 'America/New_York'")" = "10,11" ] || fail "backdated read: $(series "($d2 + TIME '20:00') AT TIME ZONE 'America/New_York'")"
[ "$(series "TIMESTAMPTZ '2000-01-01 00:00:00+00'")" = "" ] || fail "a read before any trade date saw rows"
# Appends extend the latest full fetch, only after its end, on its adjustment basis.
refused "$(st "$D" append loading NULL NULL NULL "$C"); $(row "$D" "$d4" 13); $(st "$D" append complete 1 "$d4" "$d4" "$B")" \
  "a status row naming another base" "is (schwab, TST, append, $C"
pw "$(st "$D" append loading NULL NULL NULL "$C"); $(row "$D" "$d4" 13)"
pw "$(st "$D" append complete 1 "$d4" "$d4" "$C")"
[ "$(series)" = "10,11,12,13" ] || fail "after the append: $(series)"
pw "$(st "$E" append loading NULL NULL NULL "$C"); $(row "$E" "$d4" 13); $(row "$E" "$d5" 14)"
refused "$(st "$E" append complete 2 "$d4" "$d5" "$C")" "an append overlapping its series" "not after its series' last date"
pw "$(st "$F" append loading NULL NULL NULL "$B"); $(row "$F" "$d5" 14)"
refused "$(st "$F" append complete 1 "$d5" "$d5" "$B")" "an append on a failed base" "which is not a complete full fetch"
# An append on a full fetch a later one has replaced: N replaces C, then an append on C is refused.
N=00000000-0000-0000-0000-0000000000a2 P=00000000-0000-0000-0000-0000000000a3
pw "$(st "$P" append loading NULL NULL NULL "$C"); $(row "$P" "$d5" 14)"
pw "$(st "$N" full loading NULL NULL NULL); $(row "$N" "$d1" 10); $(row "$N" "$d2" 11); $(row "$N" "$d3" 12); $(row "$N" "$d4" 13)"
pw "$(st "$N" full complete 4 "$d1" "$d4")"
refused "$(st "$P" append complete 1 "$d5" "$d5" "$C")" "an append on a replaced base" "which a later full fetch has replaced"
[ "$(series)" = "10,11,12,13" ] || fail "after the replacing full fetch: $(series)"
# An empty full fetch (Schwab answered nothing) completes, as a record, but is no version of the series.
Z=00000000-0000-0000-0000-0000000000a4
pw "$(st "$Z" full loading NULL NULL NULL)"
pw "$(st "$Z" full complete 0 NULL NULL)"
[ "$(series)" = "10,11,12,13" ] || fail "an empty full fetch hid the series: $(series)"
# Nothing is updated or deleted on the writer's path; status rows are not deleted by anyone without the setting.
refused "UPDATE price_daily SET close = 0" "an update by the writer" "permission denied"
refused "DELETE FROM price_daily" "a delete by the writer" "permission denied"
if out="$(sql "UPDATE price_daily SET close = 0 WHERE fetch_id = '$A'" 2>&1)"; then fail "an update by the owner was accepted"; fi
grep -q "append-only" <<<"$out" || fail "update by the owner: wrong failure: $out"
if out="$(sql "DELETE FROM price_fetches WHERE fetch_id = '$A'" 2>&1)"; then fail "a status row was deleted"; fi
grep -q "are not deleted" <<<"$out" || fail "status delete: wrong failure: $out"
# marketstore holds DELETE through pg_write_all_data and can set the setting; the owner check still refuses it.
for tbl in price_fetches price_daily corporate_actions; do
  if out="$(sql "SET ROLE marketstore; SET price.allow_delete = on; DELETE FROM $tbl" 2>&1)"; then fail "marketstore deleted from $tbl"; fi
  grep -q "are not deleted" <<<"$out" || fail "marketstore delete from $tbl: wrong failure: $out"
done
# The owner check reads the catalog, not a pg_class the caller makes in its temporary schema.
if out="$(sql "SET ROLE marketstore; CREATE TEMP TABLE pg_class (oid oid, relowner oid); INSERT INTO pg_class SELECT oid, (SELECT oid FROM pg_roles WHERE rolname = 'marketstore') FROM pg_catalog.pg_class WHERE relname = 'corporate_actions'; SET search_path = pg_temp, public; SET price.allow_delete = on; DELETE FROM public.corporate_actions" 2>&1)"; then fail "a temporary pg_class authorised a delete"; fi
grep -q "are not deleted" <<<"$out" || fail "temporary pg_class delete: wrong failure: $out"
# raw_daily: one fetch for the day, unadjusted rows of any symbol within its dates.
R=00000000-0000-0000-0000-0000000000aa
refused "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, status, started_at) VALUES ('00000000-0000-0000-0000-0000000000ab', 'schwab', NULL, 'raw_daily', $d5, NULL, 'loading', $started)" \
  "a raw_daily fetch without a last date" "price_fetches_raw_daily_dates"
pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, status, started_at) VALUES ('$R', 'schwab', NULL, 'raw_daily', $d5, $d5, 'loading', $started)"
refused "$(row "$R" "$d5" 14)" "an adjusted row in a raw_daily fetch" "takes unadjusted rows"
pw "INSERT INTO price_daily (source, symbol, trade_date, close, adjustment, fetch_id, received_at, assumed_known_at, row_hash) VALUES ('schwab', 'TST', $d5, 28, 'none', '$R', now(), now(), decode(repeat('00', 32), 'hex')), ('schwab', 'OTH', $d5, 5, 'none', '$R', now(), now(), decode(repeat('00', 32), 'hex'))"
pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at) VALUES ('$R', 'schwab', NULL, 'raw_daily', $d5, $d5, 2, 'complete', $started)"
[ "$(series)" = "10,11,12,13" ] || fail "raw rows entered the adjusted series: $(series)"
# A new full fetch whose old rows land in compressed chunks: inserted, counted and read.
old1="(CURRENT_DATE - 1200)" old2="(CURRENT_DATE - 800)"
G=00000000-0000-0000-0000-000000000011 H=00000000-0000-0000-0000-000000000012
pw "$(st "$G" full loading NULL NULL NULL); $(row "$G" "$old1" 1); $(row "$G" "$old2" 2); $(row "$G" "$d1" 10)"
pw "$(st "$G" full complete 3 "$old1" "$d1")"
sql "SELECT compress_chunk(c) FROM show_chunks('price_daily', older_than => INTERVAL '180 days') c" >/dev/null
[ "$(sql "SELECT count(*) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND is_compressed")" -ge 2 ] || fail "fixture: old chunks not compressed"
pw "$(st "$H" full loading NULL NULL NULL); $(row "$H" "$old1" 0.5); $(row "$H" "$old2" 1); $(row "$H" "$d1" 5)"
pw "$(row "$H" "$old1" 0.5) ON CONFLICT DO NOTHING"
pw "$(st "$H" full complete 3 "$old1" "$d1")"
[ "$(series)" = "0.5,1,5" ] || fail "a full fetch into compressed chunks: $(series)"
# Corporate actions: the writer inserts, nobody updates.
pw "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash) VALUES ('inferred', 'TST', 'split', $d2, 2, now(), decode(repeat('00', 32), 'hex'))"
if out="$(sql "UPDATE corporate_actions SET ratio = 3" 2>&1)"; then fail "a corporate action was updated"; fi
# The loader's role reads and cannot write.
[ "$(sql "SET ROLE pricereader; SELECT count(*) FROM price_series('TST', now())")" = 3 ] || fail "pricereader cannot read the series"
if out="$(sql "SET ROLE pricereader; $(row "$H" "$d2" 1)" 2>&1)"; then fail "pricereader inserted a row"; fi
if out="$(sql "SET ROLE pricereader; SELECT count(*) FROM orders" 2>&1)"; then fail "pricereader can read orders"; fi
# The rig's role reads exactly the relations the files' Rights lines give it: every relation in the database,
# account and order tables included, is checked, so a later grant that widens it fails here.
[ "$(rig_reads)" = "$(gains rig_reader reads | sed -E 's/[^ ]+/public.&/g')" ] ||
  fail "rig_reader reads other relations than the files' Rights lines give it: $(rig_reads)"
[ "$(sql "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND has_table_privilege('rig_reader', c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE')")" = 0 ] ||
  fail "rig_reader can write a relation"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('rig_reader', oid, 'CREATE')")" = 0 ] || fail "rig_reader can create in a schema"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'rig_reader'")" = 0 ] ||
  fail "rig_reader is a member of another role"
[ "$(sql "SELECT string_agg(s, ',' ORDER BY s) FROM pg_roles, unnest(rolconfig) s WHERE rolname = 'rig_reader'")" \
  = "default_transaction_read_only=on,idle_in_transaction_session_timeout=60s,statement_timeout=300s,temp_file_limit=2GB" ] ||
  fail "rig_reader's settings are not the ones 016 and 050 give it"
# A setting for the role in one database would win at login over the ones above, so there is none.
[ "$(sql "SELECT count(*) FROM pg_db_role_setting WHERE setrole = 'rig_reader'::regrole AND setdatabase <> 0")" = 0 ] ||
  fail "rig_reader has settings for a database that override its own"
[ "$(sql "SET ROLE rig_reader; SELECT count(*) FROM price_series('TST', now())")" = 3 ] || fail "rig_reader cannot read the series"
if out="$(sql "SET ROLE rig_reader; SELECT count(*) FROM orders" 2>&1)"; then fail "rig_reader can read orders"; fi
if out="$(sql "SET ROLE rig_reader; SELECT count(*) FROM listing_snapshots_latest" 2>&1)"; then fail "rig_reader can read a _latest view"; fi
if out="$(sql "SET ROLE rig_reader; SELECT count(*) FROM finra_short_interest_latest" 2>&1)"; then fail "rig_reader can read FINRA's _latest view (058)"; fi
# 058 itself: the whole table, by its own grant and not PUBLIC's, that the rig cannot pass on. The list above is satisfied by one column.
finra_acl() { sql "SELECT coalesce(string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END || ' ' || a.privilege_type || ' ' || a.is_grantable, ',' ORDER BY 1), 'none')
  FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.finra_short_interest'::regclass AND a.grantee IN (0, 'rig_reader'::regrole)"; }
[ "$(finra_acl)" = "rig_reader SELECT false" ] || fail "058: the grants on finra_short_interest: $(finra_acl)"
[ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.finra_short_interest'::regclass AND attacl IS NOT NULL")" = 0 ] ||
  fail "058: a column of finra_short_interest has a grant of its own"
# A lost ledger re-runs 015 over compressed chunks.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '015'"
out="$(migrate)" || fail "015 re-run over compressed chunks: $out"
[ "$(series)" = "0.5,1,5" ] || fail "the series changed after the re-run: $(series)"
