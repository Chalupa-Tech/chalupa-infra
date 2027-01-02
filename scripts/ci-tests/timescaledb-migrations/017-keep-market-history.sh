# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 017
echo "== keep market history (017): the live retention jobs are removed, and no row is deleted"
# The live shape before 017 (read 2026-12-10), plus the 30-day quotes policy older bootstraps made.
# First run a day out, so the background scheduler cannot drop the fixture rows before 017 runs.
later="initial_start => now() + INTERVAL '1 day'"
sql "SELECT add_retention_policy('quotes', INTERVAL '30 days', $later); SELECT add_retention_policy('movers', INTERVAL '90 days', $later);
     SELECT add_retention_policy('orders', INTERVAL '1 year', $later); SELECT add_retention_policy('transactions', INTERVAL '2 years', $later)" >/dev/null
[ "$(retention)" = "movers=90 days,orders=1 year,quotes=30 days,transactions=2 years" ] || fail "fixture: retention is $(retention)"
# Rows each policy would drop, three years back.
ancient="now() - INTERVAL '3 years'"
sql "INSERT INTO quotes (time, symbol, price, source) VALUES ($ancient, 'KEEP', 1, 't');
     INSERT INTO movers (time, index_symbol, symbol) VALUES ($ancient, '\$SPX', 'KEEP');
     INSERT INTO orders (time, order_id, symbol) VALUES ($ancient, 1, 'KEEP');
     INSERT INTO transactions (time, transaction_id) VALUES ($ancient, 1)"
rows() { sql "SELECT (SELECT count(*) FROM quotes) || ',' || (SELECT count(*) FROM movers) || ',' || (SELECT count(*) FROM orders) || ',' || (SELECT count(*) FROM transactions)"; }
before="$(rows)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '017'"

# A function an application role puts in the way is never run. The extension's call is an exact
# match, so the overload makes the call ambiguous; either way the file must fail and change nothing.
sql "SET ROLE papertrader; CREATE FUNCTION public.remove_retention_policy(regclass, if_exists boolean, extra integer DEFAULT 0) RETURNS void LANGUAGE plpgsql AS \$f\$ BEGIN RAISE EXCEPTION 'the planted function ran as %', current_user; END \$f\$"
if out="$(migrate 2>&1)"; then fail "017 accepted a planted remove_retention_policy: $out"; fi
if grep -q "the planted function ran" <<<"$out"; then fail "017: the planted function ran: $out"; fi
[ "$(sql "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'migrations' AND p.proname <> 'create_restricted_schema'")" = 0 ] || fail "017: a wrapper was left behind"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '017'")" = 0 ] || fail "017 was recorded after failing"
[ "$(retention)" = "movers=90 days,orders=1 year,quotes=30 days,transactions=2 years" ] || fail "017 changed retention while failing: $(retention)"
sql "DROP FUNCTION public.remove_retention_policy(regclass, boolean, integer)"

out="$(migrate)" || fail "017 over the live shape: $out"
[ "$(grep -c '^applied$' <<<"$out")" -eq 1 ] || fail "expected 017 alone applied: $out"
[ "$(retention)" = "" ] || fail "retention left after 017: $(retention)"
[ "$(rows)" = "$before" ] || fail "rows changed: $before before, $(rows) after"
[ "$(sql "SELECT count(*) FROM movers WHERE symbol = 'KEEP' AND time < now() - INTERVAL '2 years'")" = 1 ] || fail "the old movers row is gone"
# A second run over a cluster that never had the policies is a no-op.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '017'"
out="$(migrate)" || fail "017 re-run with no policies: $out"
[ "$(retention)" = "" ] || fail "retention after the re-run: $(retention)"
