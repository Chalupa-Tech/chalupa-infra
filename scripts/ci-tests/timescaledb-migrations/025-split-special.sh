# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 025
echo "== split_special (025): from 015's checks over compressed chunks; refused unless the old or the new checks are in place and every row is in the new list"
# The headline-tag section redefined refused; this section's own helper runs a statement as price_writer.
spc_refused() { # statement, what, expected error text
  if out="$(pw "$1" 2>&1)"; then fail "$2 was accepted"; fi
  grep -q "$3" <<<"$out" || fail "$2: wrong failure: $out"
}
# Per relation (the hypertable and every chunk), every check on the adjustment column; adjchecks counts
# the relations whose only such check is exactly the given definition, and all relations.
new_adj="CHECK ((adjustment = ANY (ARRAY['none'::text, 'split'::text, 'split_dividend'::text, 'split_special'::text])))"
old_adj="CHECK ((adjustment = ANY (ARRAY['none'::text, 'split'::text, 'split_dividend'::text])))"
adjchecks() { # definition, as pg_get_constraintdef writes it (NOT VALID included)
  sql "WITH rels AS (SELECT 'price_daily'::regclass AS rel UNION ALL SELECT inhrelid::regclass FROM pg_inherits WHERE inhparent = 'price_daily'::regclass),
            c AS (SELECT r.rel, array_agg(k.conname || ' ' || pg_get_constraintdef(k.oid)) FILTER (WHERE k.oid IS NOT NULL) AS defs FROM rels r
                    JOIN pg_attribute a ON a.attrelid = r.rel AND a.attname = 'adjustment'
                    LEFT JOIN pg_constraint k ON k.conrelid = r.rel AND k.contype = 'c' AND a.attnum = ANY (k.conkey) GROUP BY r.rel)
       SELECT count(*) FILTER (WHERE defs = ARRAY['price_daily_adjustment_check ' || \$d\$$1\$d\$]) || '|' || count(*) FROM c"
}
# What a refused run must leave as it found: every check on both tables and every chunk, and 025's ledger row.
state025() {
  sql "SELECT coalesce(string_agg(k.conrelid::regclass::text || ' ' || k.conname || ' ' || pg_get_constraintdef(k.oid), E'\n'
                                             ORDER BY k.conrelid::regclass::text, k.conname), '') FROM pg_constraint k
                  WHERE k.contype = 'c' AND (k.conrelid IN ('price_daily'::regclass, 'corporate_actions'::regclass)
                        OR k.conrelid IN (SELECT inhrelid FROM pg_inherits WHERE inhparent = 'price_daily'::regclass))"
  sql "SELECT 'ledger ' || coalesce(string_agg(name, ','), 'none') FROM migrations.schema_migrations WHERE left(name, 3) = '025'"
}
# Each chunk, whether it is compressed and its relfilenode, and the rows: a refusal or a run that
# decompressed or rewrote a chunk would change it.
storage025() { sql "SELECT string_agg(format('%I.%I', ch.chunk_schema, ch.chunk_name) || ':' || ch.is_compressed || ':' || c.relfilenode, ' ' ORDER BY ch.chunk_name)
                           || ' rows ' || (SELECT count(*) FROM price_daily)
                    FROM timescaledb_information.chunks ch
                    JOIN pg_class c ON c.oid = format('%I.%I', ch.chunk_schema, ch.chunk_name)::regclass
                    WHERE ch.hypertable_name = 'price_daily'"; }
rels025="$(sql "SELECT count(*) + 1 FROM pg_inherits WHERE inhparent = 'price_daily'::regclass")"
[ "$(adjchecks "$new_adj")" = "$rels025|$rels025" ] || fail "025: adjustment checks (exactly new, validated|all) $(adjchecks "$new_adj"), want $rels025 of each"
[ "$(sql "SELECT count(*) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND is_compressed")" -ge 2 ] || fail "025 fixture: fewer than 2 compressed chunks"
o1="DATE '1992-11-27'"
[ "$(sql "SELECT bool_and(is_compressed) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND $o1 >= range_start AND $o1 < range_end")" = t ] ||
  fail "025 fixture: the chunk holding 1992-11-27 is not compressed"
SA=00000000-0000-0000-0000-000000000201 SB=00000000-0000-0000-0000-000000000202
SC=00000000-0000-0000-0000-000000000203 SD=00000000-0000-0000-0000-000000000204
spc_st() { # fetch_id kind status row_count first_date last_date [base]
  local base="NULL"
  [ -n "${7:-}" ] && base="'$7'"
  echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at)
        VALUES ('$1', 'schwab', 'SPC', '$2', $base, $5, $6, $4, '$3', $started)"
}
spc_row() { # fetch_id date close adjustment
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('schwab', 'SPC', $2, $3, $3, $3, $3, 100, '$4', '$1', now(), ($2 + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex'))"
}
ca() { # action ratio amount
  echo "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, amount, known_at, row_hash)
        VALUES ('inferred', 'SPC', '$1', $d1, $2, $3, now(), decode(repeat('01', 32), 'hex'))"
}
# The live database before 025: 015's checks, validated, on the hypertable, every chunk (compressed ones
# too) and corporate_actions, and 025 unapplied.
old015="ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
        ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend'));
        ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
        ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger'));
        DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '025'"
sql "$old015"
[ "$(adjchecks "$old_adj")" = "$rels025|$rels025" ] || fail "025 fixture: 015's checks are not back, validated, on every relation: $(adjchecks "$old_adj")"
# Before 025 the old checks refuse the new values, in a compressed chunk, a recent one and corporate_actions.
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$o1" 1 split_special)" "split_special before 025, in a compressed chunk" "price_daily_adjustment_check"
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$d1" 1 split_special)" "split_special before 025, in a recent chunk" "price_daily_adjustment_check"
spc_refused "$(ca special_dividend NULL 0.1)" "special_dividend before 025" "corporate_actions_action_check"
# 025 refuses to start from anything but the old or the new checks, and leaves everything as it found it.
# An event trigger reports every completed ALTER TABLE outside schema migrations (migrate.sh alters its
# ledger on every run) as a notice: a refusal must come before any of 025's drops.
sql "CREATE FUNCTION public.rt_ddl025() RETURNS event_trigger LANGUAGE plpgsql AS \$f\$
       DECLARE c record;
       BEGIN
         FOR c IN SELECT * FROM pg_event_trigger_ddl_commands() WHERE schema_name IS DISTINCT FROM 'migrations' LOOP
           RAISE NOTICE 'rt_ddl025: % %', c.command_tag, c.object_identity;
         END LOOP;
       END \$f\$;
     CREATE EVENT TRIGGER rt_ddl025 ON ddl_command_end WHEN TAG IN ('ALTER TABLE') EXECUTE FUNCTION public.rt_ddl025()"
breach025() { # description, setup sql, expected error text, undo sql, [rows: whether 025's ALTERs may run first]
  local out before storage
  sql "$2"
  before="$(state025)" storage="$(storage025)"
  [ "$(wc -l <<<"$before")" -ge 2 ] && grep -q '^ledger ' <<<"$before" || fail "025 fixture over $1: no checks read: $before"
  if out="$(migrate 2>&1)"; then fail "025 ran over $1"; fi
  grep -q "$3" <<<"$out" || fail "025 over $1: wrong failure: $out"
  if [ -z "${5:-}" ]; then
    if grep -q "rt_ddl025: ALTER TABLE" <<<"$out"; then fail "025 over $1 altered a table before refusing: $out"; fi
  else # the trap's control: here 025's ALTERs ran before the validation refused
    grep -q "rt_ddl025: ALTER TABLE public.price_daily" <<<"$out" || fail "025 over $1: the ALTER TABLE trap saw nothing: $out"
  fi
  [ "$(state025)" = "$before" ] || fail "025 over $1 changed the checks or the ledger: $(diff <(echo "$before") <(state025))"
  [ "$(storage025)" = "$storage" ] || fail "025 over $1 changed the chunks: $(storage025), was $storage"
  sql "$4"
}
breach025 "a second adjustment check" \
  "ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_extra CHECK (adjustment <> 'x') NOT VALID" \
  "before the change, these relations do not carry exactly the old or the new adjustment check" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_extra"
breach025 "a wider adjustment check under the same name" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
   ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend', 'raw')) NOT VALID" \
  "before the change, these relations do not carry exactly the old or the new adjustment check" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
   ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend'))"
breach025 "no adjustment check" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check" \
  "before the change, these relations do not carry exactly the old or the new adjustment check" \
  "ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend'))"
breach025 "no action check" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check" \
  "before the change, corporate_actions does not carry exactly the old or the new action check" \
  "ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger'))"
breach025 "a wider action check under the same name" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
   ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger', 'other'))" \
  "before the change, corporate_actions does not carry exactly the old or the new action check" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
   ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger'))"
breach025 "a second action check" \
  "ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_extra CHECK (action <> 'x')" \
  "before the change, corporate_actions does not carry exactly the old or the new action check" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_extra"
# A second check on one chunk only (the uncompressed one), the hypertable as it should be.
chunk025="$(sql "SELECT format('%I.%I', chunk_schema, chunk_name) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND NOT is_compressed ORDER BY range_end DESC LIMIT 1")"
[ -n "$chunk025" ] || fail "025 fixture: no uncompressed price_daily chunk"
breach025 "a second adjustment check on one chunk" \
  "ALTER TABLE $chunk025 ADD CONSTRAINT rt_chunk_adjustment CHECK (adjustment <> 'x') NOT VALID" \
  "before the change, these relations do not carry exactly the old or the new adjustment check: $chunk025" \
  "ALTER TABLE $chunk025 DROP CONSTRAINT rt_chunk_adjustment"
# Rows outside the new list behind NOT VALID old checks (written while a check was missing): the
# validation refuses 025, after its preflight passed, and nothing changes.
BAD=00000000-0000-0000-0000-000000000299
breach025 "rows outside the lists behind NOT VALID old checks" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
   ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
   SET session_replication_role = replica;
   INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
     VALUES ('schwab', 'BAD', $d1, 1, 1, 1, 1, 1, 'bogus', '$BAD', now(), now(), decode(repeat('00', 32), 'hex'));
   SET session_replication_role = origin;
   ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend')) NOT VALID;
   ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger')) NOT VALID" \
  "is violated by some row" \
  "SET session_replication_role = replica; DELETE FROM price_daily WHERE fetch_id = '$BAD'; SET session_replication_role = origin;
   $old015" rows
[ "$(sql "SELECT count(*) FROM price_daily WHERE fetch_id = '$BAD'")" = 0 ] || fail "025 fixture: the bad row is still there"
sql "DROP EVENT TRIGGER rt_ddl025; DROP FUNCTION public.rt_ddl025()"
[ "$(adjchecks "$old_adj")" = "$rels025|$rels025" ] || fail "025 fixture: 015's checks did not come back: $(adjchecks "$old_adj")"
# The first run, from 015's checks over compressed chunks: the new check on every relation, the chunks as they were.
storage_before="$(storage025)"
out="$(migrate 2>&1)" || fail "025 from 015's checks over compressed chunks: $out"
[ "$(adjchecks "$new_adj")" = "$rels025|$rels025" ] || fail "025: adjustment checks after the first run $(adjchecks "$new_adj")"
[ "$(storage025)" = "$storage_before" ] || fail "025 changed the chunks: $(storage025), was $storage_before"
[ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'corporate_actions'::regclass AND conname = 'corporate_actions_action_check' AND convalidated")" \
  = "CHECK ((action = ANY (ARRAY['split'::text, 'dividend'::text, 'delisting'::text, 'symbol_change'::text, 'merger'::text, 'special_dividend'::text, 'spinoff'::text])))" ] ||
  fail "025: the action check after the first run"
# A lost ledger re-runs 025 from its own checks.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '025'"
out="$(migrate 2>&1)" || fail "025 re-run over compressed chunks: $out"
[ "$(adjchecks "$new_adj")" = "$rels025|$rels025" ] || fail "025 re-run: adjustment checks $(adjchecks "$new_adj")"
[ "$(storage025)" = "$storage_before" ] || fail "025 re-run changed the chunks: $(storage025), was $storage_before"
# Rows: a split series, then its relabel. o1 is in a compressed chunk (019 compressed it).
spc_series() { sql "SELECT coalesce(string_agg(close::text || ':' || adjustment, ',' ORDER BY trade_date), '') FROM price_series('SPC', ${1:-now()})"; }
pw "$(spc_st "$SA" full loading NULL NULL NULL); $(spc_row "$SA" "$o1" 5 split); $(spc_row "$SA" "$d1" 10 split)"
pw "$(spc_st "$SA" full complete 2 "$o1" "$d1")"
sa_done="$(sql "SELECT completed_at FROM price_fetches_complete WHERE fetch_id = '$SA'")"
before025="$(spc_series "TIMESTAMPTZ '$sa_done'")"
[ "$before025" = "5:split,10:split" ] || fail "025: the split series: $before025"
# An append under the new label on a split base is refused: a relabel must be a full fetch.
pw "$(spc_st "$SB" append loading NULL NULL NULL "$SA"); $(spc_row "$SB" "$d3" 11 split_special)"
spc_refused "$(spc_st "$SB" append complete 1 "$d3" "$d3" "$SA")" "a split_special append on a split base" "adjustment basis"
# The relabelled full fetch: rows in a compressed chunk and a recent one.
pw "$(spc_st "$SC" full loading NULL NULL NULL); $(spc_row "$SC" "$o1" 4.9 split_special); $(spc_row "$SC" "$d1" 10 split_special); $(spc_row "$SC" "$d3" 11 split_special)"
pw "$(spc_st "$SC" full complete 3 "$o1" "$d3")"
[ "$(spc_series)" = "4.9:split_special,10:split_special,11:split_special" ] || fail "025: the relabelled series: $(spc_series)"
# As of the split fetch's completion the answer is the one read before the relabel.
[ "$(spc_series "TIMESTAMPTZ '$sa_done'")" = "$before025" ] || fail "025: the as-of read changed: $(spc_series "TIMESTAMPTZ '$sa_done'")"
# One way: a loader older than 28g appending split rows onto the relabelled base is refused too.
SE=00000000-0000-0000-0000-000000000205
pw "$(spc_st "$SE" append loading NULL NULL NULL "$SC"); $(spc_row "$SE" "$d4" 12 split)"
spc_refused "$(spc_st "$SE" append complete 1 "$d4" "$d4" "$SC")" "a split append on a split_special base" "adjustment basis"
# Labels and actions not in the lists are still refused, in a compressed chunk and a recent one.
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$o1" 1 special)" "an unknown adjustment in a compressed chunk" "price_daily_adjustment_check"
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$d1" 1 special)" "an unknown adjustment in a recent chunk" "price_daily_adjustment_check"
pw "$(ca special_dividend NULL 0.1); $(ca spinoff 0.7980845 NULL)"
[ "$(sql "SELECT string_agg(action, ',' ORDER BY action) FROM corporate_actions WHERE symbol = 'SPC'")" = "special_dividend,spinoff" ] || fail "025: the new actions were not stored"
spc_refused "$(ca special 1 NULL)" "an unknown action" "corporate_actions_action_check"
