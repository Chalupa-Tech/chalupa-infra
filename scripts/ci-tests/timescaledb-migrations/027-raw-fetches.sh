# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 027
echo "== raw fetches (027): one complete fetch a session and source, and unadjusted rows join only raw fetches"
raw_st() { # fetch_id status row_count date [source]
  echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at)
        VALUES ('$1', '${5:-schwab}', NULL, 'raw_daily', $4, $4, $3, '$2', $started)"
}
raw_row() { # fetch_id date [source] [adjustment]
  echo "INSERT INTO price_daily (source, symbol, trade_date, close, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('${3:-schwab}', 'RAW', $2, 5, '${4:-none}', '$1', now(), now(), decode(repeat('00', 32), 'hex'))"
}
raw_whole() {
  pw "$(raw_st "$1" loading NULL "$2" "${3:-schwab}"); $(raw_row "$1" "$2" "${3:-schwab}")"
  pw "$(raw_st "$1" complete 1 "$2" "${3:-schwab}")"
}
guard027() { # the function, and its trigger on the hypertable and on every chunk
  sql "SELECT coalesce((SELECT md5(prosrc) || ' ' || pg_get_userbyid(proowner) FROM pg_proc WHERE oid = to_regprocedure('public.price_daily_unadjusted_guard()')), 'none')
       || ' ' || (SELECT count(*) FROM pg_trigger WHERE tgname = 'price_daily_unadjusted_guard' AND tgenabled = 'O' AND tgqual IS NOT NULL
                   AND (tgrelid = 'public.price_daily'::regclass OR tgrelid IN (SELECT inhrelid FROM pg_inherits WHERE inhparent = 'public.price_daily'::regclass)))"
}
index027() { sql "SELECT coalesce((SELECT pg_get_indexdef(indexrelid) || ' ' || indisvalid FROM pg_index WHERE indexrelid = to_regclass('public.price_fetches_one_raw_daily')), 'none')"; }
ledger027() { sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '027'"; }
rows027() { sql "SELECT (SELECT count(*) FROM price_daily) || ' ' || (SELECT count(*) FROM price_fetches)"; }
w1="(CURRENT_DATE - 10)" w2="(CURRENT_DATE - 9)"
RA=00000000-0000-0000-0000-000000000301 RB=00000000-0000-0000-0000-000000000302 RC=00000000-0000-0000-0000-000000000303
RD=00000000-0000-0000-0000-000000000304 RE=00000000-0000-0000-0000-000000000305 RF=00000000-0000-0000-0000-000000000306
RG=00000000-0000-0000-0000-000000000307
new027="$(guard027)"
[ "${new027##* }" = "$(sql "SELECT count(*) + 1 FROM pg_inherits WHERE inhparent = 'public.price_daily'::regclass")" ] || fail "027: the trigger is not on price_daily and every chunk: $new027"
# An unadjusted row in a full fetch is refused. 015's section replayed 015 with 027 recorded, so this also
# shows that a replay of 015 does not undo it.
refused_in_full027() {
  spc_refused "$(st "$RC" full loading NULL NULL NULL); $(row "$RC" "$1" 10 | sed "s/'split'/'none'/")" "an unadjusted row in a full fetch$2" "is of kind full: only a raw_daily fetch takes unadjusted rows"
}
refused_in_full027 "$d1" " after a replay of 015"
# A chunk made after the trigger has it too.
refused_in_full027 "DATE '2101-06-01'" " in a new chunk"
want027="CREATE UNIQUE INDEX price_fetches_one_raw_daily ON public.price_fetches USING btree (source, first_date) WHERE ((kind = 'raw_daily'::text) AND (status = 'complete'::text)) true"
# The live database before 027: no trigger of its own, no index.
sql "DROP TRIGGER price_daily_unadjusted_guard ON price_daily; DROP FUNCTION public.price_daily_unadjusted_guard();
     DROP INDEX price_fetches_one_raw_daily; DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '027'"
old027="$(guard027)"
[ "$old027" = "none 0" ] || fail "027 fixture: not as before 027: $old027"
# Before it, an unadjusted row joins a full fetch (rolled back) and a session completes twice.
sql "BEGIN; SET LOCAL ROLE price_writer; $(st "$RC" full loading NULL NULL NULL); $(row "$RC" "$d1" 10 | sed "s/'split'/'none'/"); ROLLBACK"
raw_whole "$RA" "$w1"
raw_whole "$RB" "$w1"
# Two complete fetches of one session: 027 fails and leaves the trigger, the index and the ledger as they were.
if out="$(migrate 2>&1)"; then fail "027 ran over a session with two complete fetches"; fi
grep -q 'could not create unique index "price_fetches_one_raw_daily"' <<<"$out" || fail "027 over two complete fetches: wrong failure: $out"
[ "$(guard027) $(index027) $(ledger027)" = "$old027 none 0" ] || fail "027 refused and changed something: $(guard027) $(index027) $(ledger027)"
sql "SET price.allow_delete = on; DELETE FROM price_daily WHERE fetch_id = '$RB'; DELETE FROM price_fetches WHERE fetch_id = '$RB'"
# A function of its name that another role owns is not adopted.
sql "CREATE FUNCTION public.price_daily_unadjusted_guard() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'; ALTER FUNCTION public.price_daily_unadjusted_guard() OWNER TO marketstore"
if out="$(migrate 2>&1)"; then fail "027 adopted a function owned by marketstore"; fi
grep -q "027: refusing to replace public.price_daily_unadjusted_guard" <<<"$out" || fail "027 over a foreign function: wrong failure: $out"
sql "DROP FUNCTION public.price_daily_unadjusted_guard()"
# The first run, over stored rows: nothing stored changes.
before027="$(rows027)"
out="$(migrate 2>&1)" || fail "027: $out"
[ "$(guard027)" = "$new027" ] && [ "$(index027)" = "$want027" ] && [ "$(ledger027)" = 1 ] || fail "027: $(guard027) / $(index027) / $(ledger027)"
[ "$(rows027)" = "$before027" ] || fail "027 changed the rows: $(rows027), was $before027"
# A second fetch of the session loads, is refused its completion, and can then be failed.
pw "$(raw_st "$RB" loading NULL "$w1"); $(raw_row "$RB" "$w1")"
spc_refused "$(raw_st "$RB" complete 1 "$w1")" "a second complete fetch of a session" 'duplicate key value violates unique constraint "price_fetches_one_raw_daily"'
pw "$(raw_st "$RB" failed 1 "$w1")"
[ "$(sql "SELECT string_agg(fetch_id::text, ',') FROM price_fetches_complete WHERE kind = 'raw_daily' AND first_date = $w1")" = "$RA" ] || fail "027: the session's complete fetches"
# A failed and a still-loading fetch do not hold a session; another source's fetch of it is its own.
pw "$(raw_st "$RC" loading NULL "$w2"); $(raw_row "$RC" "$w2")"
pw "$(raw_st "$RC" failed 1 "$w2")"
pw "$(raw_st "$RD" loading NULL "$w2"); $(raw_row "$RD" "$w2")"
raw_whole "$RE" "$w2"
raw_whole "$RF" "$w2" other
# The index is only of raw fetches: many full fetches of a symbol complete on the same dates (A and N in 015's section).
# An unadjusted row joins no full or append fetch; a raw fetch still takes nothing else.
pw "$(st "$RG" full loading NULL NULL NULL)"
spc_refused "$(row "$RG" "$d1" 10 | sed "s/'split'/'none'/")" "an unadjusted row in a full fetch" "is of kind full: only a raw_daily fetch takes unadjusted rows"
pw "$(row "$RG" "$d1" 10); $(row "$RG" "$d2" 11)"
pw "$(st "$RG" full complete 2 "$d1" "$d2")"
RH=00000000-0000-0000-0000-000000000308
pw "$(st "$RH" append loading NULL NULL NULL "$RG")"
spc_refused "$(row "$RH" "$d3" 12 | sed "s/'split'/'none'/")" "an unadjusted row in an append" "is of kind append: only a raw_daily fetch takes unadjusted rows"
spc_refused "$(raw_row "$RD" "$w2" schwab split)" "an adjusted row in a raw fetch" "takes unadjusted rows"
spc_refused "$(raw_row "$RD" "$w1")" "a raw row of another session" "takes unadjusted rows"
# 015's refusals come first, and stand.
spc_refused "$(raw_row 00000000-0000-0000-0000-0000000003ff "$w1")" "a row before its fetch is recorded" "has no status"
spc_refused "$(raw_row "$RE" "$w2")" "a row joining a complete raw fetch" "is complete: no row may join it"
spc_refused "$(raw_row "$RD" "$w2" other)" "a row of another source" "a row from other"
spc_refused "$(row "$RH" "$d3" 12 | sed "s/'TST'/'OTH'/")" "a row of another symbol" "a row for OTH"
# A lost ledger row re-runs it to the same end.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '027'"
out="$(migrate 2>&1)" || fail "027 re-run: $out"
[ "$(guard027)" = "$new027" ] && [ "$(index027)" = "$want027" ] && [ "$(ledger027)" = 1 ] || fail "027 re-run: $(guard027) / $(index027) / $(ledger027)"
