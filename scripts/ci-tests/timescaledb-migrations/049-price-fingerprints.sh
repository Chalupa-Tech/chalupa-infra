# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 049
# Rights: marketstore loses ALL on price_fetch_fingerprints price_superseded_days
# Rights: rig_reader reads price_fetch_fingerprints price_superseded_days
echo "== price fingerprints (049): equal to the rig's formula, one bad fetch holds up no other, price_series unchanged"
job049() { sql "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name = 'price_fingerprints_fill'"; }
# 015 ran again just above and put its own price_series back: 049 runs again too, over its paused job.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '049'"
out="$(migrate 2>&1)" || fail "049 re-run: $out"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name = 'price_fingerprints_fill' AND NOT scheduled AND config = '{\"fetches\": 2000}'")" = 1 ] ||
  fail "049: the re-run changed or doubled the paused job"
[ "$(sql "SELECT count(*) FROM price_fetch_fingerprints")" = 0 ] || fail "049 fixture: fingerprints before the first fill"
# The fixture is 015's: A the first full fetch, C and N refreshes, D an append on C, G and H refreshes in compressed
# chunks, G without three days that N held, Z empty, R raw_daily, and fetches that never completed.
missing049() { sql "SELECT count(*) FROM price_fetches f WHERE status = 'complete' AND kind IN ('full', 'append') AND row_count > 0
  AND NOT EXISTS (SELECT 1 FROM price_fetch_fingerprints p WHERE p.fetch_id = f.fetch_id)"; }
[ "$(missing049)" = 6 ] || fail "049 fixture: $(missing049) finished fetches, not 6"
# The rig's SQL (py-ranking-rig rig/dbbackend.py: SESSION, _FETCH_META, _PRICE_ROW, _PRICE_KNOWN, _digest).
rig049() { # symbol
  sql "SET TIME ZONE 'UTC'; SET DateStyle = 'ISO, YMD'; SET IntervalStyle = 'postgres'; SET search_path = pg_catalog, pg_temp;
    WITH m AS MATERIALIZED (SELECT f.fetch_id, f.kind, f.symbol, f.completed_at, f.row_count, coalesce(f.base_fetch_id, f.fetch_id)
      AS series_id, (SELECT b.completed_at FROM public.price_fetches_complete b
      WHERE b.fetch_id = coalesce(f.base_fetch_id, f.fetch_id)) AS series_at, (f.kind = 'full' AND NOT EXISTS (SELECT 1 FROM public.price_fetches_complete e
      WHERE e.source = f.source AND e.symbol = f.symbol AND e.kind = 'full' AND e.row_count > 0
      AND (e.completed_at, e.fetch_id) < (f.completed_at, f.fetch_id))) AS backdated
      FROM public.price_fetches_complete f WHERE f.symbol = '$1' AND f.kind IN ('full', 'append'))
    SELECT d.fetch_id::text, count(*), min(d.trade_date), max(d.trade_date),
      array_agg(DISTINCT ARRAY[d.vendor, coalesce(d.subscription_id, '')]),
      max(CASE WHEN m.backdated THEN d.assumed_known_at ELSE greatest(d.assumed_known_at, m.completed_at) END),
      encode(sha256(string_agg(sha256(convert_to(ROW(d.symbol, d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id,
        m.series_id, m.series_at, CASE WHEN m.backdated THEN d.assumed_known_at ELSE greatest(d.assumed_known_at, m.completed_at) END,
        d.vendor, d.subscription_id)::text, 'UTF8')), ''::bytea ORDER BY d.symbol, d.trade_date)), 'hex')
    FROM public.price_daily d JOIN m ON m.fetch_id = d.fetch_id WHERE d.source = 'schwab' AND d.symbol = '$1' GROUP BY d.fetch_id ORDER BY 1"
}
stored049() { sql "SET TIME ZONE 'UTC'; SELECT fetch_id::text, row_count, first_date, last_date, vendors, latest_known_at, digest
  FROM price_fetch_fingerprints WHERE symbol = '$1' AND rule = 'price-row/1' ORDER BY 1"; }
# A caller whose settings would change the rows' text; the job's own call, with its stored config.
odd049="-c TimeZone=Asia/Tokyo -c DateStyle=SQL,DMY -c IntervalStyle=iso_8601"
[ "$(PGOPTIONS="$odd049" sql "SELECT DATE '2026-01-31'")" = 31/01/2026 ] || fail "049 fixture: the session's DateStyle did not change"
PGOPTIONS="$odd049" sql "CALL run_job($(job049))" || fail "049: the job failed"
[ "$(missing049)" = 0 ] || fail "049: $(missing049) fetches without a fingerprint after the job"
[ "$(stored049 TST | wc -l | tr -d ' ')" = 6 ] || fail "049: not six fingerprints: $(stored049 TST)"
[ "$(stored049 TST)" = "$(rig049 TST)" ] || fail "049: stored: $(stored049 TST); the rig's: $(rig049 TST)"
[ "$(sql "SELECT string_agg(right(older_fetch_id::text, 2) || '>' || right(newer_fetch_id::text, 2), ' ' ORDER BY older_fetch_id) FROM price_superseded_days")" = "0a>0c 0c>a2 0d>a2 11>12 a2>11" ] ||
  fail "049: superseded pairs: $(sql "SELECT * FROM price_superseded_days")"
[ "$(sql "SELECT string_agg(right(older_fetch_id::text, 2) || ':' || (days = ARRAY[$d2, $d3, $d4])::text, ' ') FROM price_superseded_days WHERE cardinality(days) > 0")" = "a2:true" ] ||
  fail "049: the days only the older fetch holds: $(sql "SELECT * FROM price_superseded_days")"
# A second run stores nothing again.
before049="$(sql "SELECT md5(string_agg(p::text, '' ORDER BY p::text)) FROM price_fetch_fingerprints p")"
sql "CALL run_job($(job049))"
[ "$(sql "SELECT md5(string_agg(p::text, '' ORDER BY p::text)) FROM price_fetch_fingerprints p")" = "$before049" ] || fail "049: a second run changed the rows"
# A symbol where each part of the formula shows: an empty first fetch, four different prices, rows stored out of date
# order, a row known only after its fetch completed, a subscription, and an append with a day the next full fetch lacks.
K0=49000000-0000-0000-0000-000000000020 K1=49000000-0000-0000-0000-000000000021 K2=49000000-0000-0000-0000-000000000022 K3=49000000-0000-0000-0000-000000000023
rich049() { # fetch_id date open assumed_known_at [subscription]
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash, subscription_id)
        VALUES ('schwab', 'RICH', $2, $3, $3 + 3, $3 - 1, $3 + 0.50, 100, 'split', '$1', now(), $4, decode(repeat('00', 32), 'hex'), ${5:-NULL});"
}
strich049() {
  st "$@" | sed "s/'TST'/'RICH'/"
  echo ";"
}
late049="now() + INTERVAL '1 year'"
pw "$(
  strich049 "$K0" full loading NULL NULL NULL
  strich049 "$K0" full complete 0 NULL NULL
)"
pw "$(
  strich049 "$K1" full loading NULL NULL NULL
  rich049 "$K1" "$d3" 12 "$d3"
  rich049 "$K1" "$d1" 10 "$d1" "'sub-1'"
  rich049 "$K1" "$d2" 11 "$d2"
  strich049 "$K1" full complete 3 "$d1" "$d3"
)"
pw "$(
  strich049 "$K2" append loading NULL NULL NULL "$K1"
  rich049 "$K2" "$d4" 13 "$late049"
  strich049 "$K2" append complete 1 "$d4" "$d4" "$K1"
)"
pw "$(
  strich049 "$K3" full loading NULL NULL NULL
  rich049 "$K3" "$d2" 21 "$late049"
  rich049 "$K3" "$d1" 20 "$d1"
  strich049 "$K3" full complete 2 "$d1" "$d2"
)"
sql "CALL price_fingerprints_fill(0, NULL)"
[ "$(stored049 RICH | wc -l | tr -d ' ')" = 3 ] || fail "049: RICH has not three fingerprints: $(stored049 RICH)"
[ "$(stored049 RICH)" = "$(rig049 RICH)" ] || fail "049: RICH stored: $(stored049 RICH); the rig's: $(rig049 RICH)"
[ "$(sql "SELECT string_agg(right(older_fetch_id::text, 2) || ':' || (days = CASE older_fetch_id WHEN '$K1' THEN ARRAY[$d3] ELSE ARRAY[$d4] END)::text, ' ' ORDER BY older_fetch_id) FROM price_superseded_days WHERE symbol = 'RICH'")" = "21:true 22:true" ] ||
  fail "049: RICH's days only the older fetches hold: $(sql "SELECT * FROM price_superseded_days WHERE symbol = 'RICH'")"
# A fetch that lost a row after it completed has no fingerprint, and one fetch at a time the others still get theirs.
B1=49000000-0000-0000-0000-000000000001 B2=49000000-0000-0000-0000-000000000002 B3=49000000-0000-0000-0000-000000000003
for pair in "$B1 BADA" "$B2 GOOD" "$B3 FINE"; do
  read -r id sym <<<"$pair"
  pw "$({
    st "$id" full loading NULL NULL NULL
    echo ";"
    row "$id" "$d1" 10
    echo ";"
    row "$id" "$d2" 11
  } | sed "s/'TST'/'$sym'/")"
  pw "$(st "$id" full complete 2 "$d1" "$d2" | sed "s/'TST'/'$sym'/")"
done
sql "SET price.allow_delete = on; DELETE FROM price_daily WHERE source = 'schwab' AND symbol = 'BADA' AND fetch_id = '$B1' AND trade_date = $d2"
warned049="$(sql "CALL price_fingerprints_fill(0, '{\"fetches\": 1}')" 2>&1)" || fail "049: a run of one fetch failed: $warned049"
left049="$(missing049)"
[ "$left049" -ge 2 ] || fail "049: a run of one fetch took more: $left049 of 3 left"
for _ in $(seq 200); do
  warned049+="$(sql "CALL price_fingerprints_fill(0, '{\"fetches\": 1}')" 2>&1)" || fail "049: a run with a bad fetch failed: $warned049"
  left049="$(missing049)"
  [ "$left049" -gt 1 ] || break
done
[ "$left049" = 1 ] || fail "049: a fetch that cannot be fingerprinted held up the others: $left049 left"
[ -z "$(stored049 BADA)" ] || fail "049: a fetch with a row missing has a fingerprint: $(stored049 BADA)"
# In one run: BADA has too few rows, GOOD is behind another session's uncommitted row, FINE is healthy. A run that ended at
# the first of the two could not name both.
sql "SET price.allow_delete = on; DELETE FROM price_fetch_fingerprints WHERE symbol IN ('GOOD', 'FINE')"
sql "BEGIN; INSERT INTO price_fetch_fingerprints VALUES ('$B2', 'price-row/1', 'schwab', 'GOOD', repeat('0', 64), 1, $d1, $d1, '{}', now()); SELECT pg_advisory_xact_lock(49049); SELECT pg_sleep(12); ROLLBACK" >/dev/null &
holder049=$!
held049() {
  for _ in $(seq 100); do
    [ "$(sql "SELECT count(*) FROM pg_locks WHERE $1 AND granted")" = 0 ] || return 0
    sleep 0.1
  done; return 1
}
held049 "locktype = 'advisory' AND objid = 49049" || fail "049 fixture: no other session holds GOOD"
out="$(sql "CALL price_fingerprints_fill(0, NULL)" 2>&1)" || fail "049: a run with a bad and a blocked fetch failed: $out"
grep -q "$B1 has no fingerprint: .*holds 1 rows of the 2" <<<"$out" || fail "049: the run did not reach the bad fetch: $out"
grep -q "$B2 has no fingerprint: canceling statement due to lock timeout" <<<"$out" || fail "049: the run did not give up the blocked fetch: $out"
[ "$(stored049 FINE)" = "$(rig049 FINE)" ] || fail "049: the healthy fetch was not stored in that run: $(stored049 FINE)"
wait "$holder049"
sql "CALL price_fingerprints_fill(0, NULL)" 2>/dev/null
[ "$(missing049)" = 1 ] || fail "049: a later run did not take the fetch that was blocked: $(missing049) left"
# One fetch a run, and the bad one is the only one it may take: a run that looked at stored ones too would rarely name it.
warned049="$(sql "CALL price_fingerprints_fill(0, '{\"fetches\": 1}')" 2>&1)" || fail "049: a run with only a bad fetch failed: $warned049"
grep -q "$B1 holds 1 rows of the 2 it declared" <<<"$warned049" || fail "049: no warning names the bad fetch: $warned049"
[ "$(stored049 GOOD)" = "$(rig049 GOOD)" ] || fail "049: GOOD stored: $(stored049 GOOD); the rig's: $(rig049 GOOD)"
if out="$(sql "SELECT price_fingerprint_store('$R')" 2>&1)"; then fail "049: a raw_daily fetch was fingerprinted"; fi
grep -q "is not a complete full or append fetch" <<<"$out" || fail "049: a raw_daily fetch: wrong failure: $out"
B4=49000000-0000-0000-0000-000000000004
pw "$({
  st "$B4" full loading NULL NULL NULL
  echo ";"
  row "$B4" "$d1" 10
  echo ";"
  st "$B4" full failed 1 "$d1" "$d1"
} | sed "s/'TST'/'GOOD'/")"
if out="$(sql "SELECT price_fingerprint_store('$B4')" 2>&1)"; then fail "049: a failed fetch with its declared rows was fingerprinted"; fi
grep -q "is not a complete full or append fetch" <<<"$out" || fail "049: a failed fetch: wrong failure: $out"
if out="$(sql "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT price_fingerprint_store('$A')" 2>&1)"; then fail "049: a fingerprint under an older snapshot"; fi
grep -q "need READ COMMITTED" <<<"$out" || fail "049: REPEATABLE READ: wrong failure: $out"
# A refresh of the fetch that lost a row: its pair would lack that day, so nothing is stored for it either.
B5=49000000-0000-0000-0000-000000000005
pw "$({
  st "$B5" full loading NULL NULL NULL
  echo ";"
  row "$B5" "$d1" 10
  echo ";"
  st "$B5" full complete 1 "$d1" "$d1"
} | sed "s/'TST'/'BADA'/")"
if out="$(sql "SELECT price_fingerprint_store('$B5')" 2>&1)"; then fail "049: a pair with a fetch that lost rows was stored"; fi
grep -q "replaced one that lost rows" <<<"$out" || fail "049: a pair with a fetch that lost rows: wrong failure: $out"
[ -z "$(stored049 BADA)" ] || fail "049: BADA has a fingerprint: $(stored049 BADA)"
# price_series gives what 015's own text gives, row for row and in its order, at and around every time that matters.
[ "$(sql "SELECT prosrc LIKE '%price_series_fetches%' FROM pg_proc WHERE oid = 'public.price_series(text, timestamptz, text)'::regprocedure")" = t ] || fail "049: price_series does not ask price_series_fetches"
awk '/^CREATE OR REPLACE FUNCTION public.price_series\(/ {on = 1} on {print} on && /^\$\$;$/ {exit}' "$chart/migrations/015_price_history.sql" |
  sed 's/public\.price_series(/public.price_series_015(/' >"$work/price_series_015.sql"
grep -q 'price_series_015' "$work/price_series_015.sql" || fail "049 fixture: 015's price_series was not found"
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" -f "$work/price_series_015.sql"
compared049="$(sql "WITH t AS (
    SELECT DISTINCT x.at + e.d AS at FROM (SELECT completed_at AS at FROM price_fetches_complete WHERE symbol IN ('TST', 'GOOD', 'RICH')
        UNION SELECT assumed_known_at FROM price_daily WHERE symbol IN ('TST', 'GOOD', 'RICH') UNION SELECT TIMESTAMPTZ '2000-01-01 00:00+00' UNION SELECT now()) x,
      unnest(ARRAY[INTERVAL '-1 microsecond', INTERVAL '0', INTERVAL '1 microsecond']) AS e(d)
  ), r AS (
    SELECT (SELECT array_agg(p::text) FROM price_series(s, t.at, src) p) AS new, (SELECT array_agg(p::text) FROM price_series_015(s, t.at, src) p) AS old,
           (SELECT bool_or(c.by_row) FROM price_series_fetches(s, t.at, src) c) AS by_row
      FROM t, unnest(ARRAY['TST', 'GOOD', 'RICH', 'NONE']) AS s, unnest(ARRAY['schwab', 'other']) AS src)
  SELECT concat_ws(' ', count(*) FILTER (WHERE new IS DISTINCT FROM old), count(*) FILTER (WHERE by_row AND new IS NOT NULL) > 0,
                   count(*) FILTER (WHERE by_row AND new IS NULL) > 0, count(*) FILTER (WHERE NOT by_row) > 0, count(*) FILTER (WHERE by_row IS NULL) > 0) FROM r")"
[ "$compared049" = "0 t t t t" ] || fail "049: price_series against 015's (differences, then each kind of time seen): $compared049"
sql "DROP FUNCTION price_series_015(text, timestamptz, text)"
# Read by the rig, written by nobody but the owner, never updated, deleted only as 015's tables are.
for tbl in price_fetch_fingerprints price_superseded_days; do
  [ "$(sql "SET ROLE rig_reader; SELECT count(*) > 0 FROM $tbl")" = t ] || fail "049: rig_reader cannot read $tbl"
  if out="$(sql "UPDATE $tbl SET symbol = 'X'" 2>&1)"; then fail "049: the owner updated $tbl"; fi
  grep -q "append-only" <<<"$out" || fail "049: update of $tbl: wrong failure: $out"
  for stmt in "DELETE FROM $tbl" "TRUNCATE $tbl"; do
    if out="$(sql "$stmt" 2>&1)"; then fail "049: the owner ran without the setting: $stmt"; fi
    grep -q "are not deleted" <<<"$out" || fail "049: $stmt: wrong failure: $out"
  done
done
# Asked of the catalog, for every role but the superusers and the server's own: a refused statement can be refused for another reason.
[ "$(sql "SELECT count(*) FROM pg_roles WHERE rolname IN ('marketstore', 'price_writer', 'rig_reader', 'pricereader', 'grafana')")" = 5 ] || fail "049 fixture: a role is missing"
granted049="$(sql "SELECT string_agg(r.rolname || ' ' || o.name || ' ' || p, ', ') FROM pg_roles r
  CROSS JOIN (VALUES ('price_fetch_fingerprints'), ('price_superseded_days')) o(name)
  CROSS JOIN unnest(ARRAY['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'TRIGGER']) p
  WHERE NOT r.rolsuper AND r.rolname NOT LIKE 'pg\\_%' 
    AND (has_table_privilege(r.oid, 'public.' || o.name, p)
         OR (p IN ('INSERT', 'UPDATE') AND has_any_column_privilege(r.oid, 'public.' || o.name, p)))")"
[ -z "$granted049" ] || fail "049: a role that is not the owner may write: $granted049"
granted049="$(sql "SELECT string_agg(r.rolname || ' ' || f, ', ') FROM pg_roles r
  CROSS JOIN unnest(ARRAY['public.price_fingerprint_store(uuid)', 'public.price_fingerprints_fill(integer, jsonb)']) f
  WHERE NOT r.rolsuper AND has_function_privilege(r.oid, f, 'EXECUTE')")"
[ -z "$granted049" ] || fail "049: a role that is not the owner may run: $granted049"
[ "$(sql "SET ROLE rig_reader; SELECT count(*) FROM price_series_fetches('TST', now())")" = 1 ] || fail "049: rig_reader cannot ask which fetches a series has"
# The documented purge, run as it is written on another source, while a fingerprint of that source is asked for.
G1=49000000-0000-0000-0000-000000000011 G2=49000000-0000-0000-0000-000000000012 G3=49000000-0000-0000-0000-000000000013
for id in "$G1" "$G2" "$G3"; do
  pw "$({
    st "$id" full loading NULL NULL NULL
    echo ";"
    row "$id" "$d1" 10
    echo ";"
    row "$id" "$d2" 11
    echo ";"
    st "$id" full complete 2 "$d1" "$d2"
  } | sed "s/'TST'/'GONE'/; s/'schwab'/'gone049'/")"
  [ "$id" = "$G3" ] || sql "SELECT price_fingerprint_store('$id')" >/dev/null
done
for src in gone049 gone049i; do
  pw "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash) VALUES ('$src', 'GONE', 'split', $d2, 2, now(), decode(repeat('00', 32), 'hex'))"
done
gone049() { sql "SELECT concat_ws(' ', (SELECT count(*) FROM price_superseded_days WHERE source = 'gone049'), (SELECT count(*) FROM price_fetch_fingerprints WHERE source = 'gone049'),
  (SELECT count(*) FROM price_daily WHERE source = 'gone049'), (SELECT count(*) FROM price_fetches WHERE source = 'gone049'),
  (SELECT count(*) FROM corporate_actions WHERE source IN ('gone049', 'gone049i')), (SELECT count(*) FROM price_gaps WHERE source = 'gone049'))"; }
pw "INSERT INTO price_gaps (run_id, source, symbol, outcome, recorded_at) VALUES (gen_random_uuid(), 'gone049', 'GONE', 'no_history', now())"
[ "$(gone049)" = "1 2 6 6 2 1" ] || fail "049 fixture: the source to purge: $(gone049)"
kept049="$(sql "SELECT count(*) FROM price_daily WHERE source = 'schwab'")"
sed -n '/^## Purge a price source/,/^## What stays/p' "$root/docs/timescaledb-migrations.md" | sed -n '/^BEGIN;$/,/^COMMIT;$/p' |
  sed "s/'inferred'/'gone049i'/; s/'schwab'/'gone049'/; s/^COMMIT;$/SELECT pg_sleep(3); COMMIT;/" >"$work/purge049.sql"
[ "$(grep -c "'gone049'" "$work/purge049.sql")" = 6 ] || fail "049 fixture: the documented purge was not found: $(cat "$work/purge049.sql")"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/purge049.sql" >/dev/null &
purge049=$!
held049 "relation = 'price_fetches'::regclass AND mode = 'AccessExclusiveLock'" || fail "049: the documented purge does not lock price_fetches whole"
if out="$(sql "SELECT price_fingerprint_store('$G3')" 2>&1)"; then fail "049: a fingerprint was stored behind a purge"; fi
grep -q "is not a complete full or append fetch" <<<"$out" || fail "049: a fingerprint behind a purge: wrong failure: $out"
wait "$purge049" || fail "049: the documented purge failed"
[ "$(gone049)" = "0 0 0 0 0 0" ] || fail "049: the documented purge left rows: $(gone049)"
[ "$(sql "SELECT count(*) FROM price_daily WHERE source = 'schwab'")" = "$kept049" ] || fail "049: the purge took another source's rows"
# What is deleted from these two alone, the job computes again.
sql "SET price.allow_delete = on; DELETE FROM price_superseded_days WHERE source = 'schwab'; DELETE FROM price_fetch_fingerprints WHERE source = 'schwab'"
sql "CALL run_job($(job049))" 2>/dev/null
[ "$(stored049 TST)" = "$(rig049 TST)" ] || fail "049: not computed again after a delete"
[ "$(sql "SELECT count(*) FROM price_superseded_days")" = 7 ] || fail "049: the pairs were not computed again after a delete"
# An object of these names that an application role owns is refused: the job would run it, or trust it, as the owner of the database.
for thing in "PROCEDURE price_fingerprints_fill(integer, jsonb)" "FUNCTION price_series_fetches(text, timestamptz, text)" "TABLE price_superseded_days"; do
  sql "ALTER $thing OWNER TO marketstore"
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '049'"
  if out="$(migrate 2>&1)"; then fail "049 adopted what marketstore owns: $thing"; fi
  grep -q "049: refusing to adopt" <<<"$out" || fail "049: wrong refusal of marketstore's $thing: $out"
  sql "ALTER $thing OWNER TO CURRENT_USER"
done
out="$(migrate 2>&1)" || fail "049 did not apply again: $out"
