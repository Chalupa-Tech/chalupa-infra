# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 026
# Rights: marketstore loses UPDATE,DELETE on quote_fundamentals
echo "== balances, quote blocks and fundamentals (026): columns added over a compressed quotes chunk, the store only appends fundamentals"
cols026="close_price ext_bid ext_bid_size ext_ask ext_ask_size ext_last_price ext_last_size ext_mark ext_total_volume ext_quote_time ext_trade_time reg_last_price reg_last_size reg_net_change reg_percent_change reg_trade_time"
# The live database: quotes with a compressed chunk and none of 026's columns, 026 unapplied.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '026'"
for c in $cols026; do sql "ALTER TABLE quotes DROP COLUMN $c"; done
q026="INSERT INTO quotes (time, symbol, price, source) VALUES (date_trunc('day', now()) - INTERVAL '40 days', 'Q26', 1.5, 'old')"
sql "SET ROLE marketstore; $q026"
sql "SELECT compress_chunk(c, if_not_compressed => true) FROM show_chunks('quotes', older_than => INTERVAL '30 days') c" >/dev/null
# The chunk that holds the row, compressed, and the table its rows are kept in.
chunk026="$(sql "SELECT tableoid::regclass FROM quotes WHERE symbol = 'Q26' AND source = 'old'")"
[ "$(sql "SELECT is_compressed FROM timescaledb_information.chunks WHERE format('%I.%I', chunk_schema, chunk_name)::regclass = '$chunk026'::regclass")" = t ] ||
  fail "026 fixture: the chunk holding the row ($chunk026) is not compressed"
# account_snapshots as the live table is before 026: none of its columns, and a row.
for c in $(sql "SELECT string_agg(column_name, ' ') FROM information_schema.columns WHERE table_name = 'account_snapshots' AND column_name NOT IN
    ('time', 'source', 'origin', 'received_at', 'account_number_last4', 'total_value', 'day_gain_loss', 'buying_power', 'available_funds', 'maintenance_req')"); do
  sql "ALTER TABLE account_snapshots DROP COLUMN $c"
done
sql "SET ROLE marketstore; INSERT INTO account_snapshots (time, source, origin, received_at, total_value) VALUES (now() - INTERVAL '1 day', 's26-old', 'stream', now(), 7)"
# A recent quote too, so an uncompressed chunk holds a row.
sql "SET ROLE marketstore; INSERT INTO quotes (time, symbol, price, source) VALUES (now(), 'Q26', 1.75, 'old-recent')"
# 026 adds columns without rewriting: quotes, every quotes chunk (compressed and not), every compressed
# chunk's table and account_snapshots keep their relations and files; so does every other table.
# Every table of the database's own and TimescaleDB's chunk schemas, by oid and
# file, read from pg_class only (TimescaleDB's catalog changes shape between
# releases). quote_fundamentals is there from the first apply, holding two observations, and is kept too.
fund026="INSERT INTO quote_fundamentals (source, symbol, observed_at, received_at, div_amount, div_ex_date)"
sql "SET ROLE marketstore; $fund026 VALUES ('s26-old', 'Q26', '2026-12-01 15:30:00.123456+00', now(), 0.25, '2026-12-20T00:00:00Z'),
  ('s26-old', 'Q26', '2026-12-02 15:30:00+00', now(), NULL, '2026-12-20T00:00:00Z')"
fundrows026() { sql "SELECT string_agg(observed_at || ':' || coalesce(div_amount::text, 'NULL') || ':' || div_ex_date, ',' ORDER BY observed_at)
    FROM quote_fundamentals WHERE source = 's26-old'"; }
fundbefore026="$(fundrows026)"
# Live, 020's default privileges give the store UPDATE and DELETE on a new table and 026 takes them away
# in the same run; the first apply already took them, so give them back for the replay's REVOKE to remove.
sql "GRANT UPDATE, DELETE ON quote_fundamentals TO marketstore"
files026() { sql "SELECT string_agg(c.oid::regclass::text || ':' || c.oid || ':' || pg_relation_filenode(c.oid), ' ' ORDER BY c.oid::regclass::text)
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE c.relkind IN ('r', 'p') AND n.nspname IN ('public', '_timescaledb_internal')"; }
before026="$(files026)"
grep -q "$chunk026:" <<<"$before026" || fail "026 fixture: the compressed chunk is not among the relations compared: $before026"
grep -q "quote_fundamentals:" <<<"$before026" || fail "026 fixture: quote_fundamentals is not among the relations compared: $before026"
# TimescaleDB 2.32 keeps a compressed chunk's rows in <chunk>_compressed.
grep -q "${chunk026}_compressed:" <<<"$before026" || fail "026 fixture: the compressed chunk's table is not among the relations compared: $before026"
[ "$(sql "SELECT count(*) FROM show_chunks('quotes') c JOIN timescaledb_information.chunks i ON format('%I.%I', i.chunk_schema, i.chunk_name)::regclass = c WHERE NOT i.is_compressed")" -ge 1 ] ||
  fail "026 fixture: no uncompressed quotes chunk"
# Every column of the three tables 026 touches, with its type, nullability, default and stored "missing"
# value (a default added and dropped leaves one, which old rows read): 026 may only add its own columns.
inv026() { sql "SELECT string_agg(c.relname || '.' || a.attname || ':' || format_type(a.atttypid, a.atttypmod) || ':' ||
      CASE WHEN a.attnotnull THEN 'not null' ELSE 'null' END || CASE WHEN a.atthasdef THEN ':default' ELSE '' END ||
      CASE WHEN a.atthasmissing THEN ':missing' ELSE '' END, E'\\n' ORDER BY (c.relname || '.' || a.attname) COLLATE \"C\")
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'public' AND c.relname IN ('quotes', 'account_snapshots', 'quote_fundamentals') AND a.attnum > 0 AND NOT a.attisdropped"; }
invbefore026="$(inv026)"
out="$(migrate 2>&1)" || fail "026 over a compressed quotes chunk: $out"
[ "$(files026)" = "$before026" ] || fail "026 rewrote a table: before $before026, after $(files026)"
[ "$(fundrows026)" = "$fundbefore026" ] && [ "$(sql "SELECT count(*) FROM quote_fundamentals WHERE source = 's26-old'")" = 2 ] ||
  fail "026: the stored observations changed: before $fundbefore026, after $(fundrows026)"
# The store's conflict target exists: a redelivered observation inserts nothing, a new one is a row.
appendfund026() { sql "SET ROLE marketstore; WITH i AS ($fund026 VALUES ('s26-old', 'Q26', '$1', now(), 9, NULL)
    ON CONFLICT (source, symbol, observed_at) DO NOTHING RETURNING 1) SELECT count(*) FROM i" 2>&1; }
out="$(appendfund026 '2026-12-01 15:30:00.123456+00')"
[ "$out" = 0 ] || fail "026: a redelivered observation inserted: $out"
out="$(appendfund026 '2026-12-01 15:30:00.123457+00')"
[ "$out" = 1 ] || fail "026: a new observation was not inserted: $out"
[ "$(sql "SELECT total_value || ':' || (account_type IS NULL AND current_balances IS NULL) FROM account_snapshots WHERE source = 's26-old'")" = "7:true" ] ||
  fail "026: the account row from before reads otherwise"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '026'")" = 1 ] || fail "026 not recorded: $out"
# 026's columns exactly: each table and column it adds or creates, its type, nullability and no default
# (a default would invent values for the rows already stored). Only these 57; quote_fundamentals has no other.
shape026="account_snapshots.account_type:text:null
account_snapshots.aggregated_balance:jsonb:null
account_snapshots.current_balances:jsonb:null
account_snapshots.current_cash_balance:double precision:null
account_snapshots.current_is_in_call:boolean:null
account_snapshots.current_liquidation_value:double precision:null
account_snapshots.current_maintenance_call:double precision:null
account_snapshots.current_pending_deposits:double precision:null
account_snapshots.current_reg_t_call:double precision:null
account_snapshots.initial_balances:jsonb:null
account_snapshots.initial_cash_available_for_trading:double precision:null
account_snapshots.initial_is_in_call:boolean:null
account_snapshots.is_closing_only_restricted:boolean:null
account_snapshots.is_day_trader:boolean:null
account_snapshots.is_intraday_margin:boolean:null
account_snapshots.is_portfolio_margin:boolean:null
account_snapshots.pfcb_flag:boolean:null
account_snapshots.projected_balances:jsonb:null
account_snapshots.projected_is_in_call:boolean:null
account_snapshots.round_trips:bigint:null
quote_fundamentals.avg_10_days_volume:double precision:null
quote_fundamentals.avg_1_year_volume:double precision:null
quote_fundamentals.declaration_date:timestamp with time zone:null
quote_fundamentals.div_amount:double precision:null
quote_fundamentals.div_ex_date:text:null
quote_fundamentals.div_freq:bigint:null
quote_fundamentals.div_pay_amount:double precision:null
quote_fundamentals.div_pay_date:timestamp with time zone:null
quote_fundamentals.div_yield:double precision:null
quote_fundamentals.eps:double precision:null
quote_fundamentals.fund_leverage_factor:double precision:null
quote_fundamentals.fund_strategy:text:null
quote_fundamentals.last_earnings_date:timestamp with time zone:null
quote_fundamentals.next_div_ex_date:timestamp with time zone:null
quote_fundamentals.next_div_pay_date:timestamp with time zone:null
quote_fundamentals.observed_at:timestamp with time zone:not null
quote_fundamentals.pe_ratio:double precision:null
quote_fundamentals.received_at:timestamp with time zone:not null
quote_fundamentals.shares_outstanding:double precision:null
quote_fundamentals.source:text:not null
quote_fundamentals.symbol:text:not null
quotes.close_price:double precision:null
quotes.ext_ask:double precision:null
quotes.ext_ask_size:bigint:null
quotes.ext_bid:double precision:null
quotes.ext_bid_size:bigint:null
quotes.ext_last_price:double precision:null
quotes.ext_last_size:bigint:null
quotes.ext_mark:double precision:null
quotes.ext_quote_time:timestamp with time zone:null
quotes.ext_total_volume:double precision:null
quotes.ext_trade_time:timestamp with time zone:null
quotes.reg_last_price:double precision:null
quotes.reg_last_size:bigint:null
quotes.reg_net_change:double precision:null
quotes.reg_percent_change:double precision:null
quotes.reg_trade_time:timestamp with time zone:null"
added026="account_snapshots.account_type account_snapshots.aggregated_balance account_snapshots.current_balances account_snapshots.current_cash_balance account_snapshots.current_is_in_call account_snapshots.current_liquidation_value account_snapshots.current_maintenance_call account_snapshots.current_pending_deposits account_snapshots.current_reg_t_call account_snapshots.initial_balances account_snapshots.initial_cash_available_for_trading account_snapshots.initial_is_in_call account_snapshots.is_closing_only_restricted account_snapshots.is_day_trader account_snapshots.is_intraday_margin account_snapshots.is_portfolio_margin account_snapshots.pfcb_flag account_snapshots.projected_balances account_snapshots.projected_is_in_call account_snapshots.round_trips quotes.close_price quotes.ext_ask quotes.ext_ask_size quotes.ext_bid quotes.ext_bid_size quotes.ext_last_price quotes.ext_last_size quotes.ext_mark quotes.ext_quote_time quotes.ext_total_volume quotes.ext_trade_time quotes.reg_last_price quotes.reg_last_size quotes.reg_net_change quotes.reg_percent_change quotes.reg_trade_time"
shapenow026() { sql "SELECT string_agg(c.relname || '.' || a.attname || ':' || format_type(a.atttypid, a.atttypmod) || ':' ||
      CASE WHEN a.attnotnull THEN 'not null' ELSE 'null' END || CASE WHEN a.atthasdef THEN ':default' ELSE '' END, E'\\n' ORDER BY (c.relname || '.' || a.attname) COLLATE \"C\")
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'public' AND a.attnum > 0 AND NOT a.attisdropped
     AND (c.relname = 'quote_fundamentals' OR (c.relname || '.' || a.attname) = ANY(string_to_array('$added026', ' ')))"; }
# Nothing that was there changed, and what is new is exactly 026's additions.
inv026 >"$work/inv026.after"
printf '%s\n' "$invbefore026" >"$work/inv026.before"
grep -v '^quote_fundamentals\.' <<<"$shape026" >"$work/inv026.want"
[ -z "$(LC_ALL=C comm -23 "$work/inv026.before" "$work/inv026.after")" ] || fail "026 changed or removed a column: $(LC_ALL=C comm -23 "$work/inv026.before" "$work/inv026.after")"
LC_ALL=C comm -13 "$work/inv026.before" "$work/inv026.after" | cmp -s - "$work/inv026.want" ||
  fail "026 added other than its columns: $(diff "$work/inv026.want" <(LC_ALL=C comm -13 "$work/inv026.before" "$work/inv026.after"))"
[ "$(shapenow026)" = "$shape026" ] || fail "026: the columns differ from 026's: $(diff <(echo "$shape026") <(shapenow026))"
# The PRIMARY KEY of quote_fundamentals is (source, symbol, observed_at), in that order.
[ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.quote_fundamentals'::regclass AND contype = 'p'")" = "PRIMARY KEY (source, symbol, observed_at)" ] ||
  fail "026: quote_fundamentals' key"
[ "$(sql "SELECT count(*) FROM information_schema.columns WHERE table_name = 'quotes' AND column_name = ANY(string_to_array('$cols026', ' '))")" = 16 ] ||
  fail "026: quotes lacks a column"
# The row in the compressed chunk reads NULL in every new column; the store writes all of them, into
# the compressed chunk's range and a recent one.
[ "$(sql "SELECT price || ':' || (close_price IS NULL AND ext_bid IS NULL AND reg_trade_time IS NULL) FROM quotes WHERE symbol = 'Q26' AND source = 'old'")" = "1.5:true" ] ||
  fail "026: the compressed row reads otherwise"
ins026() { sql "SET ROLE marketstore; INSERT INTO quotes (time, symbol, price, source, close_price, ext_bid, ext_bid_size, ext_ask, ext_ask_size,
  ext_last_price, ext_last_size, ext_mark, ext_total_volume, ext_quote_time, ext_trade_time, reg_last_price, reg_last_size,
  reg_net_change, reg_percent_change, reg_trade_time)
  VALUES ($1, 'Q26', 2, '$2', 1.25, 2.1, 3, 2.2, 4, 2.15, 5, 2.16, 1234.5, now(), now(), 2, 6, -0.5, -1.25, now())"; }
ins026 "date_trunc('day', now()) - INTERVAL '40 days' + INTERVAL '1 hour'" new-old
ins026 "now()" new-recent
[ "$(sql "SELECT string_agg(source || ':' || close_price || ':' || ext_bid_size || ':' || reg_percent_change, ',' ORDER BY source) FROM quotes WHERE symbol = 'Q26' AND source LIKE 'new-%'")" \
  = "new-old:1.25:3:-1.25,new-recent:1.25:3:-1.25" ] || fail "026: the new quote columns do not read back"
# account_snapshots takes the blocks as jsonb.
sql "SET ROLE marketstore; INSERT INTO account_snapshots (time, source, origin, received_at, account_type, current_reg_t_call, initial_is_in_call, current_balances)
  VALUES (now(), 's26', 'stream', now(), 'MARGIN', 0, false, '{\"regTCall\":0,\"cashBalance\":-1.5}')"
[ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT current_balances->>'cashBalance' FROM account_snapshots WHERE source = 's26'" | tail -n 1)" = "-1.5" ] ||
  fail "026: the balance block does not read back"
# quote_fundamentals: the store inserts and reads, never updates or deletes; grafana reads.
sql "SET ROLE marketstore; INSERT INTO quote_fundamentals (source, symbol, observed_at, received_at, div_amount, div_ex_date) VALUES ('s26', 'Q26', now(), now(), 0.25, '2026-12-20T00:00:00Z')"
[ "$(sql "SET ROLE grafana; SELECT div_amount FROM quote_fundamentals WHERE source = 's26'" | tail -n 1)" = "0.25" ] || fail "026: grafana cannot read quote_fundamentals"
for w in "UPDATE quote_fundamentals SET div_amount = 1" "DELETE FROM quote_fundamentals"; do
  if out="$(sql "SET ROLE marketstore; $w" 2>&1)"; then fail "026: the store may $w"; fi
  grep -q 'permission denied' <<<"$out" || fail "026: $w failed otherwise: $out"
done
