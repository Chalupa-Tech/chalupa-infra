# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 028 032 052
# Rights: grafana_schwab_ddowell reads account_message_rejects account_snapshots order_status_history orders position_snapshots transactions candles movers
echo "== the private Grafana organization's login (028, 032, 052): the account's six tables, the bars, the movers and the monthly page's views, read only, and nothing else"
holds028() { sql "SELECT coalesce(string_agg(n.nspname || '.' || c.relname || ':' || p.priv, ' ' ORDER BY c.relname COLLATE \"C\", p.priv), '')
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) AS p(priv)
  WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE '\\_timescaledb%' AND n.nspname NOT LIKE 'timescaledb%'
    AND n.nspname NOT LIKE 'pg\\_%' AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
    AND has_table_privilege('grafana_schwab_ddowell', c.oid, p.priv)"; }
want028="$(gains grafana_schwab_ddowell reads | sed -E 's/[^ ]+/public.&:SELECT/g')"
[ "$(holds028)" = "$want028" ] || fail "028: the login holds: $(holds028)"
# The Job that writes the dashboards first asks whether the login reads what they read: all of the page's views, and nothing it has no right to.
boards028="$chart/../../../platform/observability"
asked028=" $(sed -n '/name: DB_TABLES$/{n;s/.*value: "\(.*\)"$/\1/p;}' "$boards028/templates/grafana-private-org.yaml") "
[ "$(wc -w <<<"$asked028")" -gt 10 ] || fail "028: the tables the dashboards' Job asks for: $asked028"
for t in $asked028; do [[ " $want028 " == *" public.$t:SELECT "* ]] || fail "028: the dashboards' Job asks for $t, which the login may not read"; done
for t in $(grep -oE '(forward_log|volatility_fifth|pick_checks|simple_list)_[a-z_]+' "$boards028/files/private-orgs/monthly-ranking.json" | sort -u); do
  [[ "$asked028" == *" $t "* ]] || fail "028: the monthly page reads $t, and the dashboards' Job does not ask for it"
done
[ "$(sql "SELECT concat_ws(' ', rolsuper, rolcreaterole, rolcreatedb, rolreplication, rolbypassrls, (SELECT string_agg(s, ',' ORDER BY s) FROM unnest(rolconfig) s),
     (SELECT count(*) FROM pg_auth_members m WHERE r.oid IN (m.member, m.roleid))) FROM pg_roles r WHERE rolname = 'grafana_schwab_ddowell'")" \
  = "f f f f f default_transaction_read_only=on,statement_timeout=30s 0" ] || fail "028: the login's attributes"
# It reads a row in a chunk made after the grant, and no other table.
sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES ('2101-01-05', 's28', 'stream', now(), 0, 'T28')"
[ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT count(*) FROM position_snapshots WHERE source = 's28'" | tail -n 1)" = 1 ] || fail "028: the login cannot read a new position row"
for t in quotes price_daily price_fetches events headline_tags quote_fundamentals; do
  if out="$(sql "SET ROLE grafana_schwab_ddowell; SELECT count(*) FROM $t" 2>&1)"; then fail "028: the login reads $t"; fi
  grep -q "permission denied" <<<"$out" || fail "028: reading $t failed otherwise: $out"
done
sql "DELETE FROM position_snapshots WHERE source = 's28'"
# A lost ledger row re-runs it to the same end.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('028', '032')"
out="$(migrate 2>&1)" || fail "028 re-run: $out"
[ "$(holds028)" = "$want028" ] || fail "028 re-run: the login holds: $(holds028)"

# Every query of the private dashboard runs as that login, with Grafana's macros filled in.
DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" python3 -I - >"$work/dash028.sql" <<'PY' || fail "028: reading the dashboard's queries"
import json, os, re
d = json.load(open(os.environ["DASH"]))
queries = [v["query"] for v in d["templating"]["list"]]
def walk(panels):
    for p in panels:
        queries.extend(t["rawSql"] for t in p.get("targets", []) if "rawSql" in t)
        walk(p.get("panels", []))
walk(d["panels"])
assert len(queries) == 14, len(queries)
for q in queries:
    q = re.sub(r"\$__timeFilter\((\w+)\)", r"\1 BETWEEN now() - INTERVAL '30 days' AND now()", q).replace("$account", "s28")
    q = q.replace("$__timeFrom()", "(now() - INTERVAL '30 days')").replace("$__timeTo()", "now()").replace("$__interval_ms", "2000000").replace("$symbol", "S28")
    assert "$" not in q, q
    print(q + ";")
PY
PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/dash028.sql" >/dev/null || fail "028: a dashboard query fails as the login"
# The Unrealized P&L tile: a long stock, a short one and an option; then one position that cannot be valued; then
# none held; then no snapshot at all.
tile028() { PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -P null=NULL -d "$db" -f "$work/tile028.sql"; }
DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" python3 -I - >"$work/tile028.sql" <<'PY' || fail "028: the Unrealized P&L query"
import json, os
d = json.load(open(os.environ["DASH"]))
[q] = [p["targets"][0]["rawSql"] for p in d["panels"] if p.get("title") == "Unrealized P&L"]
print(q.replace("$account", "s28") + ";")
PY
snap028() { # minutes ago, then each position as "item type long short average value"
  local ago="$1" p; shift
  sql "INSERT INTO account_snapshots (time, source, origin, received_at) VALUES (date_trunc('minute', now()) - INTERVAL '$ago minutes', 's28', 'stream', now())"
  for p in "$@"; do
    read -r item type long short average value <<<"$p"
    sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol, asset_type, long_quantity, short_quantity, average_price, market_value)
         SELECT max(time), 's28', 'stream', now(), $item, 'P$item', '$type', $long, $short, $average, $value FROM account_snapshots WHERE source = 's28'"
  done
}
[ "$(tile028)" = NULL ] || fail "028: unrealized P&L without a snapshot: $(tile028)"
snap028 45 "0 EQUITY 10 0 5 70" "1 EQUITY 0 4 10 -30" "2 OPTION 2 0 1.5 500"
[ "$(tile028)" = 230 ] || fail "028: unrealized P&L of three positions: $(tile028), not 20 + 10 + 200"
snap028 30 "0 EQUITY 10 0 5 70" "1 EQUITY 4 0 NULL 30"
[ "$(tile028)" = NULL ] || fail "028: unrealized P&L with a position of unknown cost: $(tile028)"
snap028 20 "0 EQUITY 10 0 5 70" "1 EQUITY 4 0 5 30"
sql "UPDATE position_snapshots SET asset_type = NULL WHERE source = 's28' AND item = 1"
[ "$(tile028)" = NULL ] || fail "028: unrealized P&L with a position of unknown type: $(tile028)"
snap028 15
[ "$(tile028)" = 0 ] || fail "028: unrealized P&L with nothing held: $(tile028)"
# A row dated in the future is not the latest snapshot.
snap028 -60 "0 EQUITY 10 0 5 70"
[ "$(tile028)" = 0 ] || fail "028: unrealized P&L read a future snapshot: $(tile028)"
sql "DELETE FROM position_snapshots WHERE source = 's28'; DELETE FROM account_snapshots WHERE source = 's28'"
# The panels that depend on the date, run as the login at a fixed time, against literal answers. 2101-01-06 is a Thursday.
at028() { # title, the time now is, days shown, milliseconds a point, the columns to keep, the answer, what it shows
  local got
  DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" TITLE="$1" NOW="'$2'::timestamptz" DAYS="$3" MS="$4" \
    python3 -I - >"$work/at028.sql" <<'PY' || fail "028: the query of $1"
import json, os, re
d = json.load(open(os.environ["DASH"]))
[q] = [p["targets"][0]["rawSql"] for p in d["panels"] if p.get("title") == os.environ["TITLE"] and p["type"] != "row"]
start = f"(now() - INTERVAL '{os.environ['DAYS']} days')"
q = re.sub(r"\$__timeFilter\((\w+)\)", rf"\1 BETWEEN {start} AND now()", q).replace("$__timeFrom()", start).replace("$__timeTo()", "now()")
q = q.replace("$account", "s28").replace("$symbol", "S28").replace("$__interval_ms", os.environ["MS"]).replace("now()", os.environ["NOW"])
assert "$" not in q, q
print(q + ";")
PY
  PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -P null=NULL -d "$db" -f "$work/at028.sql" >"$work/at028.out" ||
    fail "028: $7: the query fails"
  got="$(cut -d'|' -f"$5" "$work/at028.out" | paste -sd' ' -)"
  [ "$got" = "$6" ] || fail "028: $7: got '$got', not '$6'"
}
# The account's value: the liquidation value, the total for a cash account alone, and otherwise nothing.
sql "INSERT INTO account_snapshots (time, source, origin, received_at, account_type, total_value, current_liquidation_value) VALUES
  ('2103-01-05 15:00+00', 's28', 'stream', now(), 'MARGIN', 100, 130), ('2103-01-05 15:15+00', 's28', 'stream', now(), 'CASH', 200, NULL),
  ('2103-01-05 15:30+00', 's28', 'stream', now(), NULL, 300, NULL), ('2103-01-05 15:35+00', 's28', 'stream', now(), 'CASH', 500, 520),
  ('2103-01-05 15:45+00', 's28', 'stream', now(), 'MARGIN', 400, NULL), ('2103-01-05 15:55+00', 's28', 'stream', now(), 'CASH', 600, 540),
  ('2020-01-07 15:00+00', 's28', 'stream', now(), NULL, 250, NULL), ('2020-01-07 15:01+00', 's28', 'stream', now(), NULL, 260, 270),
  ('2020-01-07 15:02+00', 's28', 'stream', now(), 'MARGIN', 280, NULL), ('2026-12-18 23:59:59+00', 's28', 'stream', now(), NULL, 290, NULL),
  ('2026-12-19 00:00:00+00', 's28', 'stream', now(), NULL, 295, NULL)"
# A panel is named by its columns, which at028 does not read: the header of the query it ran last.
header028() { # the columns, what is being named
  PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Aq -d "$db" -f "$work/at028.sql" >"$work/at028.out" ||
    fail "028: $2: the query fails"
  [ "$(head -n 1 "$work/at028.out")" = "$1" ] || fail "028: $2: $(head -n 1 "$work/at028.out")"
}
at028 "Account Value" "2103-01-05 15:05+00" 1 1 1 "130" "a margin account's value"
at028 "Account Value" "2103-01-05 15:20+00" 1 1 1 "200" "a cash account's value without a liquidation value"
at028 "Account Value" "2103-01-05 15:40+00" 1 1 1 "520" "a cash account's value with a liquidation value"
at028 "Account Value" "2103-01-05 15:50+00" 1 1 1 "NULL" "a margin account's value without a liquidation value"
at028 "Account Value" "2103-01-05 15:57+00" 1 1 1 "540" "a cash account's liquidation value below its total"
header028 "Account Value" "the account value tile's column name"
# The chart draws equity as a second series, only for a snapshot without either column from before they were recorded.
at028 "Account Value Over Time" "2103-01-05 15:57+00" 1 1 2- "130|NULL 200|NULL NULL|NULL 520|NULL NULL|NULL 540|NULL" "the account's value over time"
at028 "Account Value Over Time" "2020-01-07 15:05+00" 1 1 2- "NULL|250 270|NULL NULL|NULL" "the equity of an older snapshot"
at028 "Account Value Over Time" "2026-12-19 00:05+00" 1 1 2- "NULL|290 NULL|NULL" "the older equity's cutoff"
header028 "time|Account Value|Equity (older snapshots)" "the account value chart's column names"
# A range with one point a series draws nothing without its point.
DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" python3 -I - <<'PY' || fail "028: the account value chart's points are not shown in auto mode"
import json, os, sys
d = json.load(open(os.environ["DASH"]))
[p] = [p for p in d["panels"] if p.get("title") == "Account Value Over Time"]
sys.exit(p["fieldConfig"]["defaults"]["custom"]["showPoints"] != "auto")
PY
sql "DELETE FROM account_snapshots WHERE source = 's28' AND (time >= '2103-01-01' OR time < '2101-01-01')"
chart028='$symbol Price, 20-bar Average and Bollinger Bands'
sat='2101-01-08 17:00+00'
at028 "Day P&L" "$sat" 1 1 1- "" "a day P&L without a snapshot"
# Thursday and Friday trade, Friday with volume before the open and one Schwab bar without its open; Saturday has a quote
# bar without volume and a stray Schwab one with some.
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES
  ('2101-01-06 20:55+00', 'S28', '5m', 1, 1, 1, 40, 5, 'quote'), ('2101-01-07 20:55+00', 'S28', '5m', 1, 1, 1, 50, 5, 'quote'),
  ('2101-01-07 14:00+00', 'S28', '5m', 1, 1, 1, 50, 5, 'quote'), ('2101-01-07 20:50+00', 'S28', '5m', 2, 3, 1, 45, 4, 'quote'),
  ('2101-01-07 20:50+00', 'S28', '5m', NULL, 3, 1, 46, 7, 's28'), ('2101-01-07 20:50+00', 'S28', '5m', 2, 3, 0, 46, 7, 's28b'),
  ('2101-01-07 20:55+00', 'S28', '5m', 2, 4, 1, 51, 6, 's28'), ('2101-01-08 15:00+00', 'S28', '5m', 1, 1, 1, 50, 0, 'quote'),
  ('2101-01-08 15:30+00', 'S28', '5m', 1, 1, 1, 50, 3, 's28')"
# Friday 2:50 AM in New York is still Thursday's, 3:10 AM may be either side of the reset, and Saturday 4 AM is after it.
sql "INSERT INTO account_snapshots (time, source, origin, received_at, day_gain_loss) VALUES ('2101-01-07 07:50+00', 's28', 'stream', now(), 40),
  ('2101-01-07 08:10+00', 's28', 'stream', now(), 99), ('2101-01-07 21:00+00', 's28', 'stream', now(), -12.5), ('2101-01-08 09:00+00', 's28', 'stream', now(), 0.0000001)"
at028 "Day P&L" "$sat" 1 1 1- "Fri Jan 07|-12.5" "day P&L on a Saturday"
at028 "Day P&L" "2101-01-07 14:20+00" 1 1 1- "Thu Jan 06|40" "day P&L before Friday's open"
# Saturday's table: an option, a long stock, one each whose quantity, cost or type changed, a short one, and a symbol Friday held twice.
sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol, asset_type, long_quantity, short_quantity, average_price,
    market_value, current_price, day_gain_loss, day_gain_loss_pct) SELECT t, 's28', 'stream', now(), i, s, a, l, h, c, v, v / (l + h), g, p FROM (VALUES
  ('2101-01-07 21:00+00'::timestamptz, 6, 'PRC', 'EQUITY', 1, 0, 10, 50, 9, 9), ('2101-01-07 21:00+00', 7, 'TYP', 'ETF', 1, 0, 10, 40, 9, 9),
  ('2101-01-08 09:00+00', 5, 'PRC', 'EQUITY', 1, 0, 11, 50, 0, 0), ('2101-01-08 09:00+00', 6, 'TYP', 'EQUITY', 1, 0, 10, 40, 0, 0),
  ('2101-01-07 21:00+00', 0, 'OPT', 'OPTION', 2, 0, 1.5, 500, 7, 8), ('2101-01-07 21:00+00', 1, 'LNG', 'EQUITY', 10, 0, 5, 70, 3, 4),
  ('2101-01-07 21:00+00', 2, 'CHG', 'EQUITY', 9, 0, 10, 180, 5, 6), ('2101-01-07 21:00+00', 3, 'SHT', 'EQUITY', 0, 4, 10, -40, 1, 2),
  ('2101-01-07 21:00+00', 4, 'TWO', 'EQUITY', 1, 0, 1, 1, 1, 1), ('2101-01-07 21:00+00', 5, 'TWO', 'EQUITY', 1, 0, 1, 1, 2, 2),
  ('2101-01-08 09:00+00', 0, 'SHT', 'EQUITY', 0, 4, 10, -40, 0, 0), ('2101-01-08 09:00+00', 1, 'OPT', 'OPTION', 2, 0, 1.5, 500, 0, 0),
  ('2101-01-08 09:00+00', 2, 'LNG', 'EQUITY', 10, 0, 5, 70, 0, 0), ('2101-01-08 09:00+00', 3, 'CHG', 'EQUITY', 3, 0, 10, 60, 0, 0),
  ('2101-01-08 09:00+00', 4, 'TWO', 'EQUITY', 1, 0, 1, 1, 0, 0)) v(t, i, s, a, l, h, c, v, g, p)"
at028 "Positions" "$sat" 1 1 1- "OPT|2|1.5|2.5|500|200|7|8 LNG|10|5|7|70|20|3|4 CHG|3|10|20|60|30|NULL|NULL PRC|1|11|50|50|39|NULL|NULL TYP|1|10|40|40|30|NULL|NULL TWO|1|1|1|1|0|NULL|NULL SHT|-4|10|10|-40|0|1|2" "the positions"
at028 "Day P&L by Position" "$sat" 1 1 2 "9 9 7 5 3 2 1 1" "Friday's day P&L by position on a Saturday"
# A day that ends flat shows its own zero, and a day without a snapshot shows nothing.
sql "UPDATE account_snapshots SET day_gain_loss = 0 WHERE source = 's28' AND time = '2101-01-07 21:00+00'"
at028 "Day P&L" "$sat" 1 1 1- "Fri Jan 07|0" "day P&L of a flat day"
sql "DELETE FROM account_snapshots WHERE source = 's28' AND time = '2101-01-07 21:00+00'"
at028 "Day P&L" "$sat" 1 1 1- "" "day P&L of a day without a snapshot"
# The chart. Five minutes: Schwab's bar over the quotes', unless it lacks a price.
at028 "$chart028" "2101-01-07 21:00+00" 0.1 300000 2-9 "2|3|1|45|4|NULL|NULL|NULL 2|4|1|51|6|NULL|NULL|NULL" "the 5-minute chart"
# Days: closes 1 to 29 from December 10. Thursday's Schwab bar has no high, so the day is built from its two quote bars in
# regular hours, not the one before the open or the stored daily one. Schwab has Friday twice; the 06:00 copy is the one to keep.
sql "DELETE FROM candles WHERE symbol = 'S28'"
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source)
  SELECT '2100-12-10 15:00+00'::timestamptz + i * INTERVAL '1 day', 'S28', '5m', 1, 1, 1, i + 1, CASE WHEN i < 29 THEN 5 ELSE 0 END, 'quote' FROM generate_series(0, 29) i WHERE i <> 27"
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES
  ('2101-01-06 14:00+00', 'S28', '5m', 99, 99, 0, 99, 5, 'quote'), ('2101-01-06 15:00+00', 'S28', '5m', 26, 30, 25, 27, 2, 'quote'),
  ('2101-01-06 20:00+00', 'S28', '5m', 27, 29, 20, 28, 3, 'quote'), ('2101-01-06 00:00+00', 'S28', '1d', 99, 99, 0, 98, 10, 'quote'),
  ('2101-01-06 06:00+00', 'S28', '1d', 26, NULL, 20, 77, 9, 's28'),
  ('2101-01-07 05:00+00', 'S28', '1d', 28, 31, 27, 29, 7, 's28'), ('2101-01-07 06:00+00', 'S28', '1d', 28, 31, 27, 29, 8, 's28')"
at028 "$chart028" "$sat" 3 2000000 2-7 "26|30|20|28|5|18.5 28|31|27|29|8|19.5" "the daily chart"
# 20 closes in a row have a sample deviation of the square root of 35: 18.5 + 2 x 5.916 and 18.5 - 2 x 5.916.
[ "$(head -n 1 "$work/at028.out" | awk -F'|' '{printf "%.3f %.3f", $8, $9}')" = "30.332 6.668" ] || fail "028: the bands: $(head -n 1 "$work/at028.out")"
sql "DELETE FROM position_snapshots WHERE source = 's28'; DELETE FROM account_snapshots WHERE source = 's28'; DELETE FROM candles WHERE symbol = 'S28'"
