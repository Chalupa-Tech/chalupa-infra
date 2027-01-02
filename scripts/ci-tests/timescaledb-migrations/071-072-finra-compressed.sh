# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 013 024 071 072
# Rights: marketstore loses UPDATE,DELETE on finra_short_volume
# Rights: marketstore loses INSERT,UPDATE,DELETE on finra_short_volume_latest
echo "== the FINRA tables become compressed hypertables with every row, right and comment; the old copy stays locked away (071, 072)"
# A new policy's first job starts at once and locks chunks while these sections write, count locks and compress: the two
# can deadlock. This database runs no job by itself until the last of them (079) is done.
[ "$(sql "SELECT _timescaledb_functions.stop_background_workers()")" = t ] || fail "071: the job scheduler did not stop"
hyper071() { sql "SELECT count(*) FROM timescaledb_information.hypertables WHERE hypertable_schema = 'public' AND hypertable_name = '$1'"; }
rights071() { sql "SELECT string_agg(a.grantee::regrole || ':' || a.privilege_type || ':' || a.is_grantable, ' ' ORDER BY a.grantee::regrole::text COLLATE \"C\", a.privilege_type)
  FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = '$1'::regclass AND a.grantee <> c.relowner"; }
comments071() { sql "SELECT md5(coalesce(obj_description('$1'::regclass, 'pg_class'), '-') || string_agg(attname || coalesce(col_description(attrelid, attnum), '-') || format_type(atttypid, atttypmod) || attnotnull, '|' ORDER BY attnum))
  FROM pg_attribute WHERE attrelid = '$1'::regclass AND attnum > 0 AND NOT attisdropped"; }
sum071() { sql "SELECT count(*) || ' ' || sum(hashtextextended(x::text, 0)::numeric) FROM $1 x"; }
hash071() { case "$1" in finra_short_interest) echo "md5($2) || md5($2)" ;; *) echo "sha256(($2)::bytea)" ;; esac; }
for spec in "071 finra_short_interest settlement_date 30 current_short_position" "072 finra_short_volume trade_report_date 7 short_volume"; do
  read -r n t d after amount <<<"$spec"
  [ "$(hyper071 "$t")" = 1 ] || fail "$n: $t is no hypertable on a new database"
  [ "$(sql "SELECT to_regclass('migrations.${t}_before_$n') IS NULL")" = t ] || fail "$n: an empty old table was kept"
  [ "$(policy "$t")" = "$after days" ] || fail "$n: the policy is $(policy "$t")"
  [ "$(segmentby "$t")" = "" ] && [ "$(orderby "$t")" = "$d:true,symbol:true" ] || fail "$n: segmentby $(segmentby "$t"), orderby $(orderby "$t")"
  # Written out, not read from the table this file made: what 013, 020, 024, 030 and 058 give it and 077 leaves.
  case "$t" in
    finra_short_interest)
      want_rights="grafana:SELECT:false marketstore:INSERT:false marketstore:SELECT:false rig_reader:SELECT:false"
      about="Used for: short-interest inputs"
      ;;
    *)
      want_rights="grafana:SELECT:false marketstore:INSERT:false marketstore:SELECT:false"
      about="FINRA Reg SHO daily short-sale volume"
      ;;
  esac
  [ "$(rights071 "$t")" = "$want_rights" ] || fail "$n: rights on a new database: $(rights071 "$t")"
  [[ "$(sql "SELECT obj_description('public.$t'::regclass, 'pg_class')")" == "$about"* ]] || fail "$n: the table's comment was lost"
  [ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.$t'::regclass AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" = 0 ] ||
    fail "$n: a column's comment was lost"
  want_view="$(rights071 "${t}_latest")" want_comments="$(comments071 "$t")"
  # The live shape before the file: a plain table with rows of many dates, revisions among them, its rights and comments.
  row071() { echo "INSERT INTO public.$t ($d, symbol, $amount, row_hash, received_at, source) VALUES ('$1', '$2', $3, $(hash071 "$t" "'$1$2$3'"), '$4', 's') ON CONFLICT ($d, symbol, row_hash) DO NOTHING"; }
  plain071() {
    sql "SELECT remove_compression_policy('public.$t')" >/dev/null
    sql "BEGIN; CREATE TABLE public.plain071 (LIKE public.$t INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING COMMENTS);
      DO \$\$ DECLARE g record; BEGIN
        EXECUTE format('COMMENT ON TABLE public.plain071 IS %L', obj_description('public.$t'::regclass, 'pg_class'));
        FOR g IN SELECT DISTINCT a.grantee::regrole AS r FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.plain071'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('REVOKE ALL ON public.plain071 FROM %s', g.r); END LOOP;
        FOR g IN SELECT a.grantee::regrole AS r, a.privilege_type AS p FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.$t'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('GRANT %s ON public.plain071 TO %s', g.p, g.r); END LOOP;
      END \$\$;
      ALTER TABLE public.$t RENAME TO gone071; ALTER TABLE public.gone071 RENAME CONSTRAINT ${t}_pkey TO gone071_pkey;
      ALTER TABLE public.plain071 RENAME TO $t; ALTER TABLE public.$t ADD CONSTRAINT ${t}_pkey PRIMARY KEY ($d, symbol, row_hash);
      CREATE OR REPLACE VIEW public.${t}_latest AS $(sed -n "/CREATE OR REPLACE VIEW public.${t}_latest AS/,/;/p" "$chart"/migrations/"$n"_*.sql | sed 1d)
      DROP TABLE public.gone071; COMMIT"
    [ "$(hyper071 "$t")" = 0 ] || fail "$n fixture: still a hypertable"
    sql "INSERT INTO public.$t ($d, symbol, $amount, row_hash, received_at, source)
      SELECT day, 'S' || s, s * v, $(hash071 "$t" "day || ' ' || s || ' ' || v"), day + v * interval '1 day 1 microsecond', 's'
        FROM generate_series(date '2025-01-15', date '2026-12-15', interval '15 days') g(x) CROSS JOIN LATERAL (SELECT x::date AS day) y, generate_series(1, 40) s, generate_series(1, 2) v
      UNION ALL SELECT current_date, 'NEW', NULL, $(hash071 "$t" "'new'"), now(), 's'"
    sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'"
  }
  plain071
  [ "$(rights071 "$t")" = "$want_rights" ] && [ "$(comments071 "$t")" = "$want_comments" ] || fail "$n fixture: rights or comments differ"
  before="$(sum071 "$t")" latest="$(sum071 "${t}_latest")"
  # A trigger or a second view is not carried over, so the file refuses it and leaves the table as it was.
  sql "CREATE VIEW public.other071 AS SELECT symbol FROM public.$t"
  if out="$(migrate 2>&1)"; then fail "$n: left a second view on the old table"; fi
  grep -q "more than its view hangs on it: .*other071" <<<"$out" || fail "$n: refused a second view for another reason: $out"
  [ "$(hyper071 "$t")" = 0 ] && [ "$(sum071 "$t")" = "$before" ] || fail "$n: a refused run changed the table"
  sql "DROP VIEW public.other071; CREATE TRIGGER t071 BEFORE INSERT ON public.$t FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()"
  if out="$(migrate 2>&1)"; then fail "$n: lost a trigger"; fi
  grep -q "it has the trigger t071" <<<"$out" || fail "$n: refused a trigger for another reason: $out"
  sql "DROP TRIGGER t071 ON public.$t"
  sql "CREATE INDEX i071 ON public.$t (symbol); ALTER TABLE public.$t ENABLE ROW LEVEL SECURITY"
  if out="$(migrate 2>&1)"; then fail "$n: lost an index and row security"; fi
  grep -q "row security" <<<"$out" && grep -q "the index i071" <<<"$out" || fail "$n: refused an index and row security for another reason: $out"
  sql "DROP INDEX i071; ALTER TABLE public.$t DISABLE ROW LEVEL SECURITY"
  sql "GRANT SELECT ON public.$t TO rig_reader WITH GRANT OPTION; SET ROLE rig_reader; GRANT SELECT ON public.$t TO papertrader"
  if out="$(migrate 2>&1)"; then fail "$n: took a right one login gave another"; fi
  grep -q "a right given by rig_reader" <<<"$out" || fail "$n: refused a passed-on right for another reason: $out"
  sql "REVOKE GRANT OPTION FOR SELECT ON public.$t FROM rig_reader CASCADE"
  [ "$n" = 071 ] || sql "REVOKE SELECT ON public.$t FROM rig_reader"
  [ "$(rights071 "$t")" = "$want_rights" ] || fail "$n fixture: rights $(rights071 "$t")"
  # While it runs: a transaction with an older snapshot (072: one begun that has read nothing yet) reads the table only later, and a writer queues behind the copy.
  # The first must still find the rows, and the second's row must land in the new table.
  rm -f "$work/fifo071"
  mkfifo "$work/fifo071"
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <"$work/fifo071" >"$work/old071" 2>&1 &
  older=$!
  exec 9>"$work/fifo071"
  echo "BEGIN ISOLATION LEVEL REPEATABLE READ;" >&9
  [ "$n" = 072 ] || echo "SELECT count(*) FROM pg_class;" >&9
  printf '%s\n' '\echo begun' >&9
  for _ in $(seq 50); do
    grep -q begun "$work/old071" && break
    sleep 0.2
  done
  grep -q begun "$work/old071" || fail "$n: the older transaction did not begin: $(cat "$work/old071")"
  sleep 6 # the file waits for a transaction open for 5 seconds
  migrate >"$work/mig071" 2>&1 &
  moving=$!
  for _ in $(seq 100); do
    [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND mode = 'ShareRowExclusiveLock' AND granted")" = 1 ] && break
    sleep 0.1
  done
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "SET ROLE marketstore; $(row071 2026-01-10 QUEUED 5 '2026-01-11')" >"$work/writer071" 2>&1 &
  writer=$!
  queued=""
  for _ in $(seq 50); do
    [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND NOT granted")" = 1 ] && queued=1 && break
    sleep 0.1
  done
  [ -n "$queued" ] || fail "$n: no writer was queued behind the copy, so the case was not tried"
  # The copy is done and the file waits for the older transaction, which only then reads the table and ends.
  waiting=""
  for _ in $(seq 150); do
    [ "$(sql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'public.$t'::regclass AND l.mode = 'ShareRowExclusiveLock' AND l.granted AND a.wait_event = 'PgSleep'")" = 1 ] && waiting=1 && break
    sleep 0.2
  done
  [ -n "$waiting" ] || fail "$n: the file did not wait for the older transaction: $(cat "$work/mig071")"
  sleep 2
  kill -0 "$moving" 2>/dev/null || fail "$n: the file ended with the older transaction still open: $(cat "$work/mig071")"
  echo "SELECT 'rows ' || count(*) FROM public.$t; COMMIT;" >&9
  exec 9>&-
  wait "$moving" || fail "$n over a table with rows: $(cat "$work/mig071")"
  wait "$writer" || fail "$n: the queued writer failed: $(cat "$work/writer071")"
  wait "$older" || fail "$n: the older transaction failed: $(cat "$work/old071")"
  grep -qx "rows ${before% *}" "$work/old071" || fail "$n: an older transaction read $(cat "$work/old071"), not ${before% *} rows"
  [ "$(sql "SELECT count(*) FROM $t WHERE symbol = 'QUEUED'")" = 1 ] || fail "$n: the queued writer's row is not in the new table"
  sql "DELETE FROM $t WHERE symbol = 'QUEUED'"
  out="$(cat "$work/mig071")"
  grep -q "copied and compared, rows and hash $before" <<<"$out" || fail "$n: did not say what it copied: $out"
  [ "$(hyper071 "$t")" = 1 ] && [ "$(sum071 "$t")" = "$before" ] && [ "$(sum071 "${t}_latest")" = "$latest" ] || fail "$n: the rows differ after the change"
  [ "$(sum071 "migrations.${t}_before_$n")" = "$before" ] || fail "$n: the old copy differs"
  [ -z "$(rights071 "migrations.${t}_before_$n")" ] || fail "$n: the old copy can be read: $(rights071 "migrations.${t}_before_$n")"
  [ "$(rights071 "$t")" = "$want_rights" ] || fail "$n: rights $(rights071 "$t"), not $want_rights"
  [ "$(rights071 "${t}_latest")" = "$want_view" ] || fail "$n: the view's rights $(rights071 "${t}_latest"), not $want_view"
  [ "$(comments071 "$t")" = "$want_comments" ] || fail "$n: comments, types or NOT NULLs differ"
  [ "$(sql "SELECT count(*) FROM pg_proc WHERE pronamespace = 'migrations'::regnamespace AND proname LIKE '%\\_$n'")" = 0 ] || fail "$n: a wrapper was left behind"
  # Compressed: the same rows; as the store, a repeat adds nothing, a late revision of an old date and a new date are kept.
  sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
  [ "$(sum071 "$t")" = "$before" ] || fail "$n: compressing changed the rows"
  sql "SET ROLE marketstore; INSERT INTO public.$t SELECT * FROM public.$t WHERE $d = '2025-01-15' ON CONFLICT ($d, symbol, row_hash) DO NOTHING" || fail "$n: a repeat into a compressed chunk is an error"
  [ "$(sum071 "$t")" = "$before" ] || fail "$n: a repeat into a compressed chunk changed the rows"
  sql "SET ROLE marketstore; $(row071 2025-01-15 S1 777 '2027-01-01'); $(row071 2027-06-01 S1 5 '2027-06-02')" || fail "$n: a revision or a new date is refused"
  [ "$(sql "SELECT count(*) FROM $t")" = "$((${before% *} + 2))" ] || fail "$n: a revision or a new date is not stored"
  [ "$(sql "SELECT $amount FROM ${t}_latest WHERE $d = '2025-01-15' AND symbol = 'S1'")" = 777 ] || fail "$n: the view does not show a late revision"
  # Run again: nothing is copied, the policy is there once.
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'"
  out="$(migrate 2>&1)" || fail "$n run again: $out"
  [ "$(sql "SELECT count(*) FROM $t")" = "$((${before% *} + 2))" ] && [ "$(policy "$t")" = "$after days" ] || fail "$n run again changed something"
  # Another policy under the same name is not taken for this file's.
  sql "SELECT remove_compression_policy('public.$t'); SELECT add_compression_policy('public.$t', INTERVAL '99 days'); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'" >/dev/null
  if out="$(migrate 2>&1)"; then fail "$n: took a table with another policy for its own"; fi
  grep -q "not the one this file makes: its policy" <<<"$out" || fail "$n: refused another policy for another reason: $out"
  sql "SELECT remove_compression_policy('public.$t')" >/dev/null
  out="$(migrate 2>&1)" || fail "$n: did not put its policy back: $out"
  # Nor is another way of compressing.
  sql "ALTER TABLE public.$t SET (timescaledb.compress_segmentby = 'symbol', timescaledb.compress_orderby = '$d'); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'"
  if out="$(migrate 2>&1)"; then fail "$n: took a table compressed by symbol for its own"; fi
  grep -q "not the one this file makes: its compression" <<<"$out" || fail "$n: refused another compression for another reason: $out"
  sql "ALTER TABLE public.$t SET (timescaledb.compress_segmentby = '', timescaledb.compress_orderby = '$d, symbol')"
  out="$(migrate 2>&1)" || fail "$n: refused its own table: $out"
  # A purge under FINRA's terms is still one DELETE, here on compressed chunks too.
  sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
  sql "DELETE FROM public.$t; DROP TABLE migrations.${t}_before_$n"
  [ "$(sql "SELECT count(*) FROM $t")" = 0 ] || fail "$n: a purge left rows"
done
