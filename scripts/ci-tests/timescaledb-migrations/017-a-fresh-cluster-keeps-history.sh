# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 017
echo "== fresh cluster: no retention job on quotes, movers, orders or transactions (017)"
kept="'quotes', 'movers', 'orders', 'transactions'"
retention() { sql "SELECT coalesce(string_agg(hypertable_name || '=' || (config->>'drop_after'), ',' ORDER BY hypertable_name), '') FROM timescaledb_information.jobs WHERE proc_name = 'policy_retention' AND hypertable_name IN ($kept)"; }
[ "$(retention)" = "" ] || fail "fresh cluster has retention jobs: $(retention)"
python3 -I -c 'import json, sys; sys.exit(any(p["policy"] == "retention" and p["table"] in ("public.quotes", "public.movers", "public.orders", "public.transactions") for p in json.load(open(sys.argv[1]))["policies"]))' "$work/catalog.norm.json" ||
  fail "the schema catalog shows a retention policy on a kept table"
