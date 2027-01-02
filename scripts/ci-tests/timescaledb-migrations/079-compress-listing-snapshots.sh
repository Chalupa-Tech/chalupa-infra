# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 079
echo "== listing_snapshots becomes a compressed hypertable: rows, rights, triggers and view as before, and a batch of the store that holds the runs does not stop it (079)"
t=listing_snapshots
shape079() {
  [ "$(hyper071 $t)" = 1 ] && [ "$(policy $t)" = "7 days" ] && [ "$(segmentby $t)" = "run_id,source" ] && [ "$(orderby $t)" = "symbol:true,snapshot_date:true" ] ||
    fail "079, $1: hypertable $(hyper071 $t), policy $(policy $t), segmentby $(segmentby $t), orderby $(orderby $t)"
  [ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'p'")" = "PRIMARY KEY (run_id, source, symbol, snapshot_date)" ] || fail "079, $1: the key"
  [ "$(sql "SELECT count(*) FROM pg_index WHERE indrelid = 'public.$t'::regclass")" = 1 ] || fail "079, $1: an index beside the key"
  [ "$(sql "SELECT string_agg(column_name || ' ' || time_interval, ',') FROM timescaledb_information.dimensions WHERE hypertable_name = '$t'")" = "snapshot_date 7 days" ] || fail "079, $1: the chunks"
  [ "$(rights071 $t)" = "$rights079" ] || fail "079, $1: rights $(rights071 $t)"
  [ "$(sql "SELECT string_agg(conname, ' ' ORDER BY conname) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'c' AND convalidated")" \
    = "listing_snapshots_k1_status_check listing_snapshots_security_class_check listing_snapshots_source_check" ] || fail "079, $1: the checks"
}
again079() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '079'"
  migrate 2>&1
}
rights079="grafana:SELECT:false marketstore:INSERT:false marketstore:SELECT:false picks_check:SELECT:false pricereader:SELECT:false rig_reader:SELECT:false"
shape079 "on a new database"
[ "$(sql "SELECT to_regclass('migrations.${t}_before_079') IS NULL")" = t ] || fail "079: an empty old table was kept"
comments079="$(comments071 $t)" view079="$(rights071 ${t}_latest)" viewcomments079="$(comments071 ${t}_latest)"
# The views that read the table itself: its own, and 078's two.
readers079() { sql "SELECT string_agg(DISTINCT r.ev_class::regclass::text, ' ' ORDER BY r.ev_class::regclass::text) FROM pg_depend d
  JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid WHERE d.refobjid = '$1'::regclass AND d.deptype = 'n'"; }
views079="${t}_latest price_gaps_open price_series_stopped"
gaps079() { for v in price_gaps_open price_series_stopped; do echo "$(rights071 $v) $(comments071 $v) $(sql "SELECT md5(pg_get_viewdef('public.$v'::regclass))")"; done; }
gapviews079="$(gaps079)"
[ "$(readers079 "public.$t")" = "$views079" ] || fail "079, on a new database: read by $(readers079 "public.$t")"
checks079="$(sql "SELECT md5(string_agg(conname || pg_get_constraintdef(oid), ' ' ORDER BY conname)) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'c'")"
# The live shape before the file: a plain table under the old key, with its index, triggers, rights, comments and the view.
sql "SET session_replication_role = replica; DELETE FROM listing_snapshot_runs; DELETE FROM $t"
sql "SELECT remove_compression_policy('public.$t')" >/dev/null
sql "BEGIN; CREATE TABLE public.plain079 (LIKE public.$t INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING COMMENTS);
  DO \$\$ DECLARE g record; BEGIN
    EXECUTE format('COMMENT ON TABLE public.plain079 IS %L', obj_description('public.$t'::regclass, 'pg_class'));
    FOR g IN SELECT DISTINCT a.grantee::regrole AS r FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.plain079'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('REVOKE ALL ON public.plain079 FROM %s', g.r); END LOOP;
    FOR g IN SELECT a.grantee::regrole AS r, a.privilege_type AS p FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.$t'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('GRANT %s ON public.plain079 TO %s', g.p, g.r); END LOOP;
  END \$\$;
  ALTER TABLE public.$t RENAME TO gone079; ALTER TABLE public.gone079 RENAME CONSTRAINT ${t}_pkey TO gone079_pkey;
  ALTER TABLE public.plain079 RENAME TO $t; ALTER TABLE public.$t ADD CONSTRAINT ${t}_pkey PRIMARY KEY (run_id, source, symbol);
  CREATE INDEX ${t}_by_date ON public.$t (snapshot_date, source, symbol);
  CREATE TRIGGER ${t}_guard BEFORE INSERT ON public.$t FOR EACH ROW EXECUTE FUNCTION public.${t}_guard();
  CREATE TRIGGER ${t}_no_update BEFORE UPDATE ON public.$t FOR EACH ROW EXECUTE FUNCTION public.${t}_no_update();
  CREATE OR REPLACE VIEW public.${t}_latest AS $(sed -n "/CREATE OR REPLACE VIEW public.${t}_latest AS/,/;/p" "$chart"/migrations/045_*.sql | sed 1d)
  $(for v in price_gaps_open price_series_stopped; do sed -n "/^CREATE OR REPLACE VIEW public.$v AS/,/;/p" "$chart"/migrations/078_*.sql; done)
  DROP TABLE public.gone079; COMMIT"
[ "$(hyper071 $t)" = 0 ] && [ "$(rights071 $t)" = "$rights079" ] && [ "$(comments071 $t)" = "$comments079" ] && [ "$(readers079 "public.$t")" = "$views079" ] && [ "$(gaps079)" = "$gapviews079" ] || fail "079 fixture: not the plain table with its rights and comments"
run079() { echo "00000000-0000-0000-0079-$(printf '%012d' "$1")"; }
rows079() { # run number, date, rows: both sources, a whole run
  echo "INSERT INTO $t (run_id, snapshot_date, source, symbol, name, is_etf, cik, security_class, raw, received_at)
          SELECT '$(run079 "$1")', '$2', s, 'S' || n, 'Name ' || n, n % 2 = 0, n, 'common', jsonb_build_object('n', n, 's', s), '$2 21:01:00.123456-05'
            FROM unnest(ARRAY['nasdaqlisted', 'sec_company_tickers']) s, generate_series(1, $3) n"
}
done079() { echo "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
          VALUES ('$(run079 "$1")', '$2', '{\"nasdaqlisted\": $3, \"sec_company_tickers\": $3}', 'complete', now())"; }
for i in $(seq 1 12); do
  day="$(sql "SELECT date '2095-01-01' + 5 * $i")"
  sql "$(rows079 "$i" "$day" 30); $(done079 "$i" "$day" 30)"
done
sql "$(rows079 13 2095-01-06 7)" # an attempt that never completed is kept too, here with the only row of the third source
sql "INSERT INTO $t (run_id, snapshot_date, source, symbol, security_class, raw, received_at) VALUES ('$(run079 13)', '2095-01-06', 'otherlisted', 'OTHER', 'common', '{}', now())"
day="$(sql "SELECT date '2095-01-01' + 60")" # a second whole run on the last date: the view takes the later one
sql "$(rows079 15 "$day" 20); $(done079 15 "$day" 20)"
newest079() { sql "SELECT string_agg(DISTINCT run_id::text, ',') FROM ${t}_latest WHERE snapshot_date = '$day'"; }
before="$(sum071 $t)" latest="$(sum071 ${t}_latest)"
[ "${before% *}" = 775 ] && [ "${latest% *}" = 700 ] && [ "$(newest079)" = "$(run079 15)" ] || fail "079 fixture: $before rows, $latest in the view"
# Refused, and the table left as it was: a trigger of another name, one of its own that is off, a view it does not know.
refused079() { # what, the words of the refusal
  if out="$(again079)"; then fail "079: took $1"; fi
  grep -q "$2" <<<"$out" || fail "079: refused $1 for another reason: $out"
  [ "$(hyper071 $t)" = 0 ] && [ "$(sum071 $t)" = "$before" ] || fail "079: a refused run changed the table"
}
sql "CREATE TRIGGER t079 BEFORE INSERT ON $t FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()"
refused079 "a trigger of another name" "it has the trigger t079"
sql "DROP TRIGGER t079 ON $t; ALTER TABLE $t DISABLE TRIGGER ${t}_guard"
refused079 "a guard that is off" "it has the trigger ${t}_guard"
sql "ALTER TABLE $t ENABLE TRIGGER ${t}_guard; CREATE VIEW public.other079 AS SELECT symbol FROM $t"
refused079 "a view it does not know" "more than its views hangs on it: .*other079"
sql "DROP VIEW public.other079; ALTER VIEW price_gaps_open SET (security_invoker = true)"
refused079 "a view with an option, which making it again would clear" "the options of price_gaps_open"
sql "ALTER VIEW price_gaps_open RESET (security_invoker); CREATE RULE rule079 AS ON INSERT TO price_gaps_open DO INSTEAD SELECT 1 FROM $t"
refused079 "another rule of a view it knows" "more than its views hangs on it: rule rule079"
sql "DROP RULE rule079 ON price_gaps_open"
# What the file waits for, asked of its own function: of two transactions under 5 seconds old and idle, the one that keeps its snapshot.
sql "$(sed -n '/^CREATE FUNCTION migrations.waits_for_079/,/^\$f\$;/p' "$chart"/migrations/079_*.sql)"
young079() { # isolation level: what the file says of such a transaction, and whether it was still young
  rm -f "$work/fifo079" "$work/young079"
  mkfifo "$work/fifo079"
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <"$work/fifo079" >"$work/young079" 2>&1 &
  local reader=$!
  exec 9>"$work/fifo079"
  echo "SET application_name = 'young079'; BEGIN ISOLATION LEVEL $1; SELECT count(*) FROM listing_snapshot_complete_runs;" >&9
  printf '%s\n' '\echo begun' >&9
  for _ in $(seq 50); do
    grep -q begun "$work/young079" && break
    sleep 0.1
  done
  sql "SELECT coalesce(migrations.waits_for_079(pg_current_wal_lsn()), 'nothing') || ', ' ||
         (SELECT state || ' ' || (clock_timestamp() - xact_start < interval '5 seconds') FROM pg_stat_activity WHERE application_name = 'young079')"
  echo "COMMIT;" >&9
  exec 9>&-
  wait "$reader"
}
said="$(young079 'REPEATABLE READ')"
[ "$said" = "a transaction that began before the change is still open, idle in transaction true" ] || fail "079: of a young reader that keeps its snapshot the file says: $said"
said="$(young079 'READ COMMITTED')"
[ "$said" = "nothing, idle in transaction true" ] || fail "079: of a young reader that keeps none the file says: $said"
sql "DROP FUNCTION migrations.waits_for_079(pg_lsn)"
# While the file waits for an older transaction, its copy made, a batch of the store comes: it reads the run's status,
# writes the run and then its rows, in one transaction, so it holds the runs while it queues for the table. The file must
# still get its change of names, and the batch must land in the new table.
rm -f "$work/fifo079"
mkfifo "$work/fifo079"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <"$work/fifo079" >"$work/old079" 2>&1 &
older=$!
exec 9>"$work/fifo079"
echo "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM listing_snapshot_complete_runs;" >&9
printf '%s\n' '\echo begun' >&9
for _ in $(seq 50); do
  grep -q begun "$work/old079" && break
  sleep 0.2
done
grep -q begun "$work/old079" || fail "079: the older transaction did not begin: $(cat "$work/old079")"
sleep 6 # the file waits for a transaction open for 5 seconds
# A writer that has the table when the file starts: the file tries again and again, and never queues for it.
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "BEGIN; INSERT INTO $t (run_id, snapshot_date, source, symbol, security_class, raw, received_at) VALUES ('$(run079 13)', '2095-01-06', 'nasdaqlisted', 'HELD', 'common', '{}', now()); SELECT pg_sleep(8); COMMIT" >"$work/first079" 2>&1 &
first=$!
for _ in $(seq 50); do
  [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND mode = 'RowExclusiveLock' AND granted")" = 1 ] && break
  sleep 0.1
done
again079 >"$work/mig079" 2>&1 &
moving=$!
tried=""
for _ in $(seq 60); do
  [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND NOT granted")" = 0 ] || fail "079: the file queued for the table behind a writer"
  [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event = 'PgSleep'")" = 2 ] && tried=1 && break
  sleep 0.1
done
[ -n "$tried" ] || fail "079: the file did not wait for the writer that had the table: $(cat "$work/mig079")"
wait "$first" || fail "079: the writer that had the table failed: $(cat "$work/first079")"
waiting=""
for _ in $(seq 150); do
  [ "$(sql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'public.$t'::regclass AND l.mode = 'ShareRowExclusiveLock' AND l.granted AND a.wait_event = 'PgSleep'")" = 1 ] && waiting=1 && break
  sleep 0.2
done
[ -n "$waiting" ] || fail "079: the file did not wait with its copy made: $(cat "$work/mig079")"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/store079" 2>&1 <<SQL &
SET ROLE marketstore;
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('$(run079 14)', 0));
SELECT status FROM listing_snapshot_runs WHERE run_id = '$(run079 14)';
INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$(run079 14)', '2095-03-10', 'loading');
$(rows079 14 2095-03-10 3);
COMMIT;
SQL
store=$!
queued=""
for _ in $(seq 50); do
  [ "$(sql "SELECT count(*) FROM pg_locks w JOIN pg_locks r USING (pid) WHERE w.relation = 'public.$t'::regclass AND NOT w.granted AND r.relation = 'public.listing_snapshot_runs'::regclass AND r.mode = 'RowExclusiveLock' AND r.granted")" = 1 ] && queued=1 && break
  sleep 0.1
done
[ -n "$queued" ] || fail "079: no batch that holds the runs was queued for the table, so the case was not tried: $(cat "$work/store079")"
# And a second batch of that run, which waits for the first one's advisory lock, not for the file, and is soon 5 seconds old.
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/second079" 2>&1 <<SQL &
SET ROLE marketstore;
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('$(run079 14)', 0));
$(rows079 14 2095-03-10 3) ON CONFLICT DO NOTHING;
COMMIT;
SQL
second=$!
sleep 6
[ "$(sql "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted")" = 1 ] || fail "079: no second batch waits for the first: $(cat "$work/second079")"
# Readers go on meanwhile, whatever else waits; a try for the change of names holds them up for half a second.
[ "$(sql "SET ROLE rig_reader; SET lock_timeout = '3s'; SELECT count(*) FROM $t WHERE run_id = '$(run079 1)'")" = 60 ] && [ "$(sql "SET ROLE pricereader; SET lock_timeout = '3s'; SELECT count(*) FROM ${t}_latest")" = "${latest% *}" ] &&
  [ "$(sql "SET ROLE pricereader; SET lock_timeout = '3s'; SELECT count(*) FROM price_gaps_open")" = 0 ] ||
  fail "079: a reader is held up while the file waits"
echo "SELECT 'rows ' || count(*) FROM ${t}_latest; COMMIT;" >&9
exec 9>&-
wait "$older" || fail "079: the older transaction failed: $(cat "$work/old079")"
grep -qx "rows ${latest% *}" "$work/old079" || fail "079: the older transaction read $(cat "$work/old079")"
wait "$moving" || fail "079 with a batch of the store queued: $(cat "$work/mig079")"
wait "$store" || fail "079: the queued batch failed: $(cat "$work/store079")"
wait "$second" || fail "079: the second batch failed: $(cat "$work/second079")"
[ "$(sql "SELECT count(*) FROM $t WHERE run_id = '$(run079 14)'")" = 6 ] || fail "079: the queued batch is not in the new table"
before="$(sum071 "migrations.${t}_before_079")"
[ "${before% *}" = 776 ] || fail "079: the old table holds $before, not the 775 rows and the first writer's"
[ "$(newest079)" = "$(run079 15)" ] || fail "079: the view takes another run of a date with two: $(newest079)"
grep -q "copied and compared, rows and hash $before" "$work/mig079" || fail "079: did not say what it copied: $(cat "$work/mig079")"
shape079 "over a table with rows"
[ "$(sum071 "(SELECT * FROM $t WHERE run_id <> '$(run079 14)')")" = "$before" ] && [ "$(sum071 ${t}_latest)" = "$latest" ] || fail "079: the rows differ after the change"
before="$(sum071 $t)" # with the queued batch, for what follows
[ "$(readers079 "public.$t")" = "$views079" ] && [ -z "$(readers079 "migrations.${t}_before_079")" ] || fail "079: the new table is read by $(readers079 "public.$t"), the old one by $(readers079 "migrations.${t}_before_079")"
[ "$(gaps079)" = "$gapviews079" ] || fail "079: 078's views differ after the change"
[ -z "$(rights071 "migrations.${t}_before_079")" ] || fail "079: the old copy can be read"
[ "$(rights071 ${t}_latest)" = "$view079" ] && [ "$(comments071 ${t}_latest)" = "$viewcomments079" ] && [ "$(comments071 $t)" = "$comments079" ] || fail "079: the view's rights, or a comment, differ"
[ "$(sql "SELECT md5(string_agg(conname || pg_get_constraintdef(oid), ' ' ORDER BY conname)) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'c'")" = "$checks079" ] || fail "079: a check differs"
[ "$(sql "SELECT count(*) FROM pg_proc WHERE pronamespace = 'migrations'::regnamespace AND proname LIKE '%\\_079'")" = 0 ] || fail "079: a wrapper was left behind"
# The same rules hold on it, on compressed chunks too.
sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
[ "$(sum071 $t)" = "$before" ] && [ "$(sum071 ${t}_latest)" = "$latest" ] || fail "079: compressing changed the rows"
ruled079() {
  if out="$(sql "$1" 2>&1)"; then fail "079: took $2"; fi
  grep -q "$3" <<<"$out" || fail "079: refused $2 for another reason: $out"
}
# A symbol the run does not hold: one it holds is refused by the key before the trigger is asked.
ruled079 "INSERT INTO $t (run_id, snapshot_date, source, symbol, security_class, raw, received_at) VALUES ('$(run079 1)', '2095-01-06', 'nasdaqlisted', 'NEW', 'common', '{}', now())" "a row of a complete run" "no row may join it"
ruled079 "$(rows079 14 2095-03-11 1)" "a row dated otherwise than its run" "a row is dated"
ruled079 "UPDATE $t SET name = 'x' WHERE run_id = '$(run079 2)'" "a change of a row" "append-only"
sql "SET ROLE marketstore; $(rows079 14 2095-03-10 3) ON CONFLICT DO NOTHING" || fail "079: a repeat into a compressed chunk is an error"
[ "$(sum071 $t)" = "$before" ] || fail "079: a repeat into a compressed chunk changed the rows"
sql "SET ROLE marketstore; $(rows079 14 2095-03-10 5) ON CONFLICT DO NOTHING; $(done079 14 2095-03-10 5)" || fail "079: a run does not complete over compressed rows"
[ "$(sql "SELECT count(*) FROM ${t}_latest WHERE snapshot_date = '2095-03-10'")" = 10 ] || fail "079: the view does not show the run completed after the change"
# The files before it run again on the compressed table, as after a lost ledger: 014 makes its index again, this one takes it away.
before="$(sum071 $t)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('014', '036', '041', '045', '077', '078')"
out="$(again079)" || fail "014, 036, 041, 045, 077, 078 and 079 on the compressed table: $out"
[ "$(sum071 $t)" = "$before" ] || fail "079 run again changed the rows"
shape079 "run again"
sql "SELECT remove_compression_policy('public.$t'); SELECT add_compression_policy('public.$t', INTERVAL '99 days')" >/dev/null
if out="$(again079)"; then fail "079: took a table with another policy for its own"; fi
grep -q "not the one this file makes: its policy" <<<"$out" || fail "079: refused another policy for another reason: $out"
sql "SELECT remove_compression_policy('public.$t')" >/dev/null
out="$(migrate 2>&1)" || fail "079: did not put its policy back: $out"
# A purge under Nasdaq's terms is one DELETE on each table.
sec079() { sum071 "(SELECT * FROM $1 WHERE source = 'sec_company_tickers')"; }
for of in "$t" "migrations.${t}_before_079"; do
  [ "$(sql "SELECT string_agg(DISTINCT source, ' ' ORDER BY source) FROM $of")" = "nasdaqlisted otherlisted sec_company_tickers" ] || fail "079: $of does not hold every source, so the purge proves nothing"
done
kept="$(sec079 "$t") and $(sec079 "migrations.${t}_before_079")"
sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
sql "DELETE FROM $t WHERE source IN ('nasdaqlisted', 'otherlisted'); DELETE FROM migrations.${t}_before_079 WHERE source IN ('nasdaqlisted', 'otherlisted')"
[ "$(sum071 "$t") and $(sum071 "migrations.${t}_before_079")" = "$kept" ] || fail "079: a purge left rows, or took others"
sql "SET session_replication_role = replica; DELETE FROM listing_snapshot_runs; DELETE FROM $t; DROP TABLE migrations.${t}_before_079"
[ "$(sql "SELECT _timescaledb_functions.start_background_workers()")" = t ] || fail "079: the job scheduler did not start again"
