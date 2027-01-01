# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 002 006
echo "== merge jobs write new and changed candles, and leave unchanged rows alone"
# Two quotes in one finished 5-minute bucket, two hours back, so all three functions see it.
# The bucket is fixed once: now() in each statement could cross a boundary between them.
bucket="TIMESTAMPTZ '$(sql "SELECT date_bin('5 minutes', now() - INTERVAL '2 hours', TIMESTAMPTZ '2000-01-01')")'"
sql "INSERT INTO quotes (time, symbol, price, volume, source) VALUES ($bucket + INTERVAL '10 seconds', 'TST', 10, 100, 't'), ($bucket + INTERVAL '20 seconds', 'TST', 11, 150, 't')"
merge() { for f in merge_quote_candles merge_quote_candles_1h merge_quote_candles_1d; do sql "SELECT public.$f(0, NULL)" >/dev/null; done; }
# A background refresh may already have materialised the bucket, so refresh after every insert.
refresh() { for v in candles_from_quotes candles_1h candles_1d; do sql "CALL refresh_continuous_aggregate('$v', now() - INTERVAL '10 days', now())" >/dev/null; done; }
versions() { sql "SELECT string_agg(frequency || ':' || xmin::text || ':' || xmax::text, ' ' ORDER BY frequency, time) FROM candles WHERE symbol = 'TST'"; }
refresh
merge
[ "$(sql "SELECT string_agg(frequency, ',' ORDER BY frequency) FROM candles WHERE symbol = 'TST' AND source = 'quote' AND high = 11 AND volume = 50")" = "1d,1h,5m" ] || fail "first merge: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"
before="$(versions)"
merge
[ "$(versions)" = "$before" ] || fail "an unchanged candle was rewritten or locked: $before -> $(versions)"
sql "INSERT INTO quotes (time, symbol, price, volume, source) VALUES ($bucket + INTERVAL '30 seconds', 'TST', 12, 175, 't')"
refresh
merge
matching() { sql "SELECT count(*) FROM candles WHERE symbol = 'TST' AND source = 'quote' AND open = 10 AND high = 12 AND low = 10 AND close = 12 AND volume = $1"; }
[ "$(matching 75)" = 3 ] || fail "a changed candle was not updated: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"
# Same prices, more volume: only the volume differs.
sql "INSERT INTO quotes (time, symbol, price, volume, source) VALUES ($bucket + INTERVAL '40 seconds', 'TST', 12, 200, 't')"
refresh
merge
[ "$(matching 100)" = 3 ] || fail "a volume-only change was not written: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"
sql "UPDATE candles SET volume = NULL WHERE symbol = 'TST'"
merge
[ "$(matching 100)" = 3 ] || fail "a NULL stored value was not replaced: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"
