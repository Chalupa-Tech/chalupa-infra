# shellcheck shell=bash disable=SC2034,SC2154
# Tests: none
echo "== second run skips"
out="$(migrate)" || fail "second run: $out"
[ "$(grep -c 'already applied' <<<"$out")" -eq "$all" ] || fail "expected $all skips: $out"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name LIKE 'merge\_quote\_candles%'")" = 3 ] || fail "jobs duplicated"
