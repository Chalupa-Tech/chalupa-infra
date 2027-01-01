# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 063
# Rights: marketstore loses UPDATE,DELETE on universe_quotes universe_quote_passes
echo "== quotes of every listed stock: the store adds rows and changes none, a repeat adds nothing, also in a compressed chunk (063)"
st063() { sql "SET ROLE marketstore; $1"; }
quote063() { st063 "INSERT INTO universe_quotes (symbol, pass_at, started_at, bid, received_at, source)
  VALUES ('TST', '2026-12-28 14:31+00', '2026-12-28 14:31+00', $1, now(), 'r') ON CONFLICT (symbol, pass_at, started_at) DO NOTHING"; }
pass063() { st063 "INSERT INTO universe_quote_passes (pass_at, source, started_at, ended_at, asked, answered, published, requests, failed_requests, whole, stored_at)
  VALUES ('2026-12-28 14:31+00', 'r', '2026-12-28 14:31+00', '2026-12-28 14:32+00', $1, now()) ON CONFLICT (pass_at, started_at) DO NOTHING"; }
quote063 1.5 >/dev/null || fail "063: the store cannot add a quote"
for bad in '3, 4, 1, 2, 0, false' '3, 2, 3, 2, 0, false' '3, 2, 2, 2, 1, true' '3, 2, 1, 2, 0, true' '3, 2, 2, 1, 2, false'; do
  if out="$(pass063 "$bad" 2>&1)"; then fail "063: took a pass of $bad"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "063: a pass of $bad failed for another reason: $out"
done
pass063 '3, 2, 2, 2, 0, true' >/dev/null || fail "063: the store cannot add a pass"
sql "SELECT compress_chunk(c) FROM show_chunks('public.universe_quotes') c" >/dev/null
quote063 9 >/dev/null || fail "063: a repeat into a compressed chunk is an error"
[ "$(sql "SELECT count(*) || ' ' || min(bid) FROM universe_quotes")" = "1 1.5" ] || fail "063: a repeat changed the rows"
for write in "UPDATE universe_quotes SET bid = 2" "DELETE FROM universe_quotes" "UPDATE universe_quote_passes SET asked = 9" "DELETE FROM universe_quote_passes"; do
  if out="$(st063 "$write" 2>&1)"; then fail "063: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "063: $write failed for another reason: $out"
done
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid IN ('public.universe_quotes'::regclass, 'public.universe_quote_passes'::regclass)
             AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "063: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '063_universe_quotes.sql'"
out="$(migrate 2>&1)" || fail "063 re-run over a compressed chunk: $out"
[ "$(sql "SELECT count(*) FROM universe_quotes")" = 1 ] || fail "063 re-run changed the rows"
