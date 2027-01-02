# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 061
# Rights: grafana loses SELECT on events events_current
echo "== the main grafana counts events and reads no payload, in compressed chunks too (061)"
sql "INSERT INTO events (source, source_event_id, event_type, received_at, known_at, payload, content_hash)
     SELECT 'kalshi', 'KXT-061', 'market_price', t, t, '{\"yes_bid_dollars\": \"0.0100\"}', '\\x00'::bytea
       FROM unnest(ARRAY['2101-02-05', '2101-05-05']::timestamptz[]) t" >/dev/null || fail "061: the fixture rows"
sql "SELECT compress_chunk(c) FROM show_chunks('events', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
# Where the rows lie: the chunks, and the separate table a compressed chunk keeps its rows in.
store061="SELECT c FROM show_chunks('events') c
  UNION ALL SELECT s.compress_relid FROM show_chunks('events') c JOIN _timescaledb_catalog.compression_settings s ON s.relid = c WHERE s.compress_relid IS NOT NULL"
# What grafana reads whole, or the payload of.
reach061() { sql "SELECT count(*) FROM (SELECT 'events'::regclass AS r UNION ALL SELECT 'events_current'::regclass UNION ALL ($store061)) x
                  WHERE has_table_privilege('grafana', x.r, 'SELECT') OR EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = x.r
                    AND a.attname = 'payload' AND NOT a.attisdropped AND has_column_privilege('grafana', x.r, a.attnum, 'SELECT'))"; }
chunks061="$(sql "SELECT count(*) FROM show_chunks('events')")" all061="$(sql "SELECT count(*) + 2 FROM ($store061) x")"
[ "$chunks061" -ge 2 ] && [ "$all061" -gt "$((chunks061 + 2))" ] || fail "061: not two chunks and a compressed one to check: $chunks061, $all061"
# As the live database had it: 020's grant, on chunks that exist.
sql "GRANT SELECT ON events, events_current TO grafana"
[ "$(reach061)" = "$all061" ] || fail "061: the grants to take away: $(reach061), not $all061"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '061'"
out="$(migrate 2>&1)" || fail "061 over existing chunks: $out"
[ "$(reach061)" = 0 ] || fail "061: grafana reads the payload of $(reach061) relations"
for t in events events_current; do
  [ "$(sql "SET ROLE grafana; SELECT source || ' ' || count(*) FROM $t WHERE source_event_id = 'KXT-061' AND received_at > '2101-01-01' GROUP BY source" | tail -n 1)" = "kalshi 2" ] ||
    fail "061: grafana cannot count the rows of $t"
  for read in "payload" "*" "e"; do
    if out="$(sql "SET ROLE grafana; SELECT $read FROM $t e" 2>&1)"; then fail "061: grafana reads $read of $t"; fi
    grep -q 'permission denied' <<<"$out" || fail "061: $read of $t failed for another reason: $out"
  done
done
sql "SELECT decompress_chunk(c) FROM show_chunks('events', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
sql "DELETE FROM events WHERE source_event_id = 'KXT-061'"
