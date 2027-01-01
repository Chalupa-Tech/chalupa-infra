# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 033
# Rights: grafana loses SELECT on account_snapshots position_snapshots order_status_history account_message_rejects orders transactions
echo "== the main Grafana login (033): none of the account's six tables, chunks included, and the private login keeps them"
account033="account_message_rejects account_snapshots order_status_history orders position_snapshots transactions"
hyper033="VALUES ('position_snapshots'::regclass), ('orders'), ('transactions')" # the three that have chunks
# Where their rows lie: the chunks, and the separate table a compressed chunk keeps its rows in.
store033="SELECT c FROM ($hyper033) h(t), show_chunks(h.t) c
  UNION ALL SELECT s.compress_relid FROM ($hyper033) h(t), show_chunks(h.t) c JOIN _timescaledb_catalog.compression_settings s ON s.relid = c WHERE s.compress_relid IS NOT NULL"
reach033() { # login: how many of the tables and of their chunks, compressed ones too, it can reach
  sql "SELECT (SELECT count(*) FROM unnest(string_to_array('$account033', ' ')) t WHERE has_table_privilege('$1', 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE'))
    || ' ' || (SELECT count(*) FROM ($store033) c(r) WHERE has_table_privilege('$1', r, 'SELECT'))"
}
sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES ('2101-02-05', 's33', 'stream', now(), 0, 'T33'), ('2101-05-05', 's33', 'stream', now(), 0, 'T33')"
sql "SELECT compress_chunk(c) FROM show_chunks('position_snapshots', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
sql "INSERT INTO orders (time, order_id, symbol) VALUES ('2101-02-05', 33, 'T33'); INSERT INTO transactions (time, transaction_id) VALUES ('2101-02-05', 33)"
[ "$(sql "SELECT bool_and((SELECT count(*) FROM show_chunks(h.t)) >= 1) FROM ($hyper033) h(t)")" = t ] || fail "033: a table without a chunk to check"
[ "$(sql "SELECT count(*) > (SELECT count(*) FROM ($hyper033) h(t), show_chunks(h.t)) FROM ($store033) c(r)")" = t ] || fail "033: no compressed chunk to check"
chunks="$(sql "SELECT count(*) FROM ($store033) c(r)")"
[ "$(reach033 grafana)" = "0 0" ] || fail "033: grafana reaches $(reach033 grafana)"
# As the live database had it: the grants of 020, on chunks that exist.
for t in $account033; do sql "GRANT SELECT ON public.$t TO grafana"; done
[ "$(reach033 grafana)" = "6 $chunks" ] || fail "033: the grants to take away: $(reach033 grafana), not 6 $chunks"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '033'"
out="$(migrate 2>&1)" || fail "033 re-run: $out"
[ "$(reach033 grafana)" = "0 0" ] || fail "033 re-run: grafana reaches $(reach033 grafana)"
[ "$(reach033 grafana_schwab_ddowell)" = "6 $chunks" ] || fail "033: the private login reaches $(reach033 grafana_schwab_ddowell)"
[ "$(sql "SELECT has_table_privilege('marketstore', 'position_snapshots', 'INSERT') AND has_table_privilege('notify', 'position_snapshots', 'SELECT') AND has_table_privilege('grafana', 'candles', 'SELECT')")" = t ] ||
  fail "033: another login or table lost something"
for t in $account033; do
  if out="$(sql "SET ROLE grafana; SELECT count(*) FROM $t" 2>&1)"; then fail "033: grafana reads $t"; fi
  grep -q "permission denied" <<<"$out" || fail "033: reading $t failed otherwise: $out"
done
sql "SELECT decompress_chunk(c) FROM show_chunks('position_snapshots', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
sql "DELETE FROM position_snapshots WHERE source = 's33'; DELETE FROM orders WHERE order_id = 33; DELETE FROM transactions WHERE transaction_id = 33"
# 020's default privileges give grafana every later table in public. One that sounds like an account's fails here: revoke
# it in its migration, or add it below if it is simulated or public data.
named="$(sql "SELECT coalesce(string_agg(c.relname, ' ' ORDER BY c.relname), '') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND c.relname ~ '(account|position|order|transaction|balance|portfolio|holding)'
    AND c.relname !~ '^paper_' AND has_table_privilege('grafana', c.oid, 'SELECT')")"
[ -z "$named" ] || fail "033: the main Grafana login reads $named: is that the live account?"
