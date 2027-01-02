# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 007 012
echo "== quotes compresses after 7 days; candles after 30"
policy() { sql "SELECT coalesce(string_agg(config->>'compress_after', ','), '') FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' AND hypertable_name = '$1'"; }
segmentby() { sql "SELECT coalesce(string_agg(attname, ',' ORDER BY segmentby_column_index), '') FROM timescaledb_information.compression_settings WHERE hypertable_name = '$1' AND segmentby_column_index IS NOT NULL"; }
[ "$(policy quotes)" = "7 days" ] || fail "quotes policy: $(policy quotes)"
[ "$(segmentby quotes)" = symbol ] || fail "quotes segmentby: $(segmentby quotes)"
orderby() { sql "SELECT string_agg(attname || ':' || orderby_asc, ',' ORDER BY orderby_column_index) FROM timescaledb_information.compression_settings WHERE hypertable_name = '$1' AND orderby_column_index IS NOT NULL"; }
[ "$(policy candles)" = "30 days" ] || fail "candles policy: $(policy candles)"
[ "$(segmentby candles)" = "symbol,frequency" ] || fail "candles segmentby: $(segmentby candles)"
[ "$(orderby candles)" = "time:false" ] || fail "candles orderby: $(orderby candles)"

echo "== upgrading the live shape: quotes and candles compression on with no segmentby and no policy"
sql "SELECT remove_compression_policy('quotes')" >/dev/null
sql "ALTER TABLE quotes SET (timescaledb.compress = false)"
# Left unnamed, 2.19.3 picks a segmentby itself; live quotes has none.
sql "ALTER TABLE quotes SET (timescaledb.compress, timescaledb.compress_segmentby = '')"
[ "$(policy quotes)$(segmentby quotes)" = "" ] || fail "fixture: quotes still has $(policy quotes) $(segmentby quotes)"
sql "SELECT remove_compression_policy('candles')" >/dev/null
sql "ALTER TABLE candles SET (timescaledb.compress = false)"
sql "ALTER TABLE candles SET (timescaledb.compress, timescaledb.compress_segmentby = '')"
[ "$(policy candles)$(segmentby candles)" = "" ] || fail "fixture: candles still has $(policy candles) $(segmentby candles)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) >= '006'"
out="$(migrate)" || fail "upgrade run: $out"
[ "$(grep -c '^applied$' <<<"$out")" -eq "$((all - 5))" ] || fail "expected 006 onwards to apply: $out"
[ "$(policy quotes)" = "7 days" ] || fail "upgraded quotes policy: $(policy quotes)"
[ "$(segmentby quotes)" = symbol ] || fail "upgraded quotes segmentby: $(segmentby quotes)"
[ "$(policy candles)" = "30 days" ] || fail "upgraded candles policy: $(policy candles)"
[ "$(segmentby candles)" = "symbol,frequency" ] || fail "upgraded candles segmentby: $(segmentby candles)"
[ "$(orderby candles)" = "time:false" ] || fail "upgraded candles orderby: $(orderby candles)"
[ "$(sql "SELECT attname || ':' || orderby_asc FROM timescaledb_information.compression_settings WHERE hypertable_name = 'quotes' AND orderby_column_index IS NOT NULL")" = "time:false" ] || fail "upgraded quotes orderby"
