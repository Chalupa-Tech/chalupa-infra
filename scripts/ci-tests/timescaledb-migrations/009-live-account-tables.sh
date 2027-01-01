# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 009
echo "== the live-account tables: key, compression, grants, and a redelivered row inserts nothing"
[ "$(policy position_snapshots)" = "7 days" ] || fail "position_snapshots policy: $(policy position_snapshots)"
[ "$(segmentby position_snapshots)" = "source,symbol" ] || fail "position_snapshots segmentby: $(segmentby position_snapshots)"
[ "$(sql "SELECT count(*) FROM timescaledb_information.hypertables WHERE hypertable_name IN ('account_snapshots', 'order_status_history', 'account_message_rejects')")" = 0 ] || fail "plain tables became hypertables"
pos="INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES (date_trunc('day', now()) - INTERVAL '40 days', 's', 'stream', now(), 0, 'TST') ON CONFLICT (source, time, item) DO NOTHING"
sql "SET ROLE marketstore; $pos"
sql "SELECT compress_chunk(c) FROM show_chunks('position_snapshots') c" >/dev/null
sql "SET ROLE marketstore; $pos"
[ "$(sql "SELECT count(*) FROM position_snapshots")" = 1 ] || fail "a redelivered position row was duplicated in a compressed chunk"
sql "SET ROLE marketstore; INSERT INTO account_snapshots (time, source, origin, received_at) VALUES (now(), 's', 'stream', now()); INSERT INTO order_status_history (source, order_id, observed_at, origin, received_at) VALUES ('s', 1, now(), 'stream', now())"
sql "SET ROLE marketstore; INSERT INTO account_message_rejects (stream_time, stream_seq, subject, reason, body, received_at) VALUES (now(), 1, 'market.account', 'decode', '\\x00ff', now())"
for t in account_snapshots position_snapshots order_status_history account_message_rejects; do
  [ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT count(*) FROM $t" | tail -n 1)" = 1 ] || fail "grafana_schwab_ddowell cannot read $t"
done

echo "== a lost ledger re-runs 009 beside a writer holding an open insert"
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" -c "BEGIN; SET ROLE marketstore; INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES (now(), 'w', 'stream', now(), 0, 'TST'); SELECT pg_sleep(20); COMMIT" >/dev/null &
writer=$!
asleep() { sql "SELECT count(*) FROM pg_stat_activity WHERE datname = '$db' AND wait_event = 'PgSleep' AND query LIKE '%INSERT INTO position_snapshots%'"; }
for _ in $(seq 50); do
  [ "$(asleep)" = 1 ] && break
  sleep 0.2
done
[ "$(asleep)" = 1 ] || fail "the writer never held its insert open"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '009'"
out="$(migrate 2>&1)" || fail "re-run of 009 beside a writer: $out"
[ "$(asleep)" = 1 ] || fail "the writer ended before 009 did, so nothing was shown"
wait "$writer" || fail "the writer failed"
