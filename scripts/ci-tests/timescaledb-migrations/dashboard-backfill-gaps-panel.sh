# shellcheck shell=bash disable=SC2034,SC2154
# Tests: none
echo "== the Backfill Gaps panel finds what the views define as a gap, with dates on every read"
# G1 misses bars on days that G2 has; nobody has a Schwab bar on the 9th, a closed day, so that is no gap.
bars() { # symbol frequency source time...
  local s="$1" f="$2" src="$3" t; shift 3
  for t in "$@"; do sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES ('$t', '$s', '$f', 1, 1, 1, 1, 5, '$src')"; done
}
bars G1 5m quote '2024-03-07 15:00+00' '2024-03-07 15:05+00' '2024-03-08 03:00+00' '2024-03-09 15:00+00'
bars G1 5m ddowell-individual '2024-03-07 15:00+00'
bars G2 5m ddowell-individual '2024-03-07 15:00+00' '2024-03-07 15:05+00'
bars G2 5m quote '2024-03-07 15:10+00'                                                                                                                                                                                      # another symbol's gap
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES ('2024-03-07 15:15+00', 'G1', '5m', 1, 1, 1, 1, 0, 'quote'), ('2024-03-07 16:30+00', 'G1', '1h', 1, 1, 1, 1, 0, 'quote')" # no trades
bars G1 1h quote '2024-03-07 15:00+00' '2024-03-07 16:00+00' '2024-03-07 17:00+00'
bars G1 30m ddowell-individual '2024-03-07 15:30+00'
bars G2 30m ddowell-individual '2024-03-07 15:30+00' '2024-03-07 16:30+00'
bars G1 1d quote '2024-03-07 00:00+00' '2024-03-08 00:00+00' '2024-03-09 00:00+00' '2024-03-20 00:00+00'
bars G1 1d ddowell-individual '2024-03-07 06:00+00' '2024-03-20 05:00+00' # the 20th: after the clocks change, and past the range's end
bars G2 1d ddowell-individual '2024-03-07 06:00+00' '2024-03-08 06:00+00'
for want in "5m 2 candle_backfill_gaps" "1h 1 candle_backfill_gaps_1h" "1d 1 candle_backfill_gaps_1d"; do
  read -r freq n view <<<"$want"
  for from in 2024-03-01 2024-03-08; do # the second starts inside the gaps
    query="$(python3 "$(dirname "$0")/gaps-panel-sql.py" G1 "$freq" "${from}T00:00:00Z" 2024-03-20T00:00:00Z)"
    panel="$(sql "SELECT coalesce(string_agg(\"Time\"::text, ' ' ORDER BY \"Time\"), '') FROM ($query) p")"
    views="$(sql "SELECT coalesce(string_agg(time::text, ' ' ORDER BY time), '') FROM $view WHERE symbol = 'G1' AND time BETWEEN '${from}T00:00:00Z' AND '2024-03-20T00:00:00Z'")"
    [ "$panel" = "$views" ] || fail "gaps panel $freq from $from: '$panel', the view has '$views'"
    [ "$from" != 2024-03-01 ] || [ "$(sql "SELECT count(*) FROM ($query) p")" = "$n" ] || fail "gaps panel $freq: '$panel', not $n gaps"
  done
done
sql "DELETE FROM candles WHERE symbol IN ('G1', 'G2')"
