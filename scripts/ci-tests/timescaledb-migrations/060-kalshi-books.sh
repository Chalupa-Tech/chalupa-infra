# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 060
# Rights: marketstore loses UPDATE,DELETE on kalshi_books kalshi_book_sweeps
# Rights: grafana loses SELECT on kalshi_books kalshi_book_sweeps
echo "== Kalshi order books: the store adds rows and changes none, a repeat adds nothing, also in a compressed chunk (060)"
st060() { sql "SET ROLE marketstore; $1"; }
book060() { st060 "INSERT INTO kalshi_books (market_ticker, observed_at, sweep_id, reason, yes_dollars, no_dollars, received_at)
  VALUES ('KXT-1', '2026-12-26 12:00+00', '00000000-0000-4000-8000-000000000601', '$1', '$2', '[]', now()) ON CONFLICT (market_ticker, observed_at) DO NOTHING"; }
sweep060() { st060 "INSERT INTO kalshi_book_sweeps (sweep_id, started_at, ended_at, asked, returned, saved, whole, received_at)
  VALUES (gen_random_uuid(), '2026-12-26 12:00+00', '2026-12-26 12:01+00', $1, now())"; }
book060 first '[["0.0100", "50.00"]]' >/dev/null || fail "060: the store cannot add a book"
sweep060 '3, 2, 1, false' >/dev/null || fail "060: the store cannot add a sweep"
[ "$(sql "SELECT yes_dollars #>> '{0,0}' FROM kalshi_books")" = 0.0100 ] || fail "060: a price lost its digits"
if out="$(book060 other '[]' 2>&1)"; then fail "060: took a reason it does not know"; fi
if out="$(sweep060 '3, 2, 1, true' 2>&1)"; then fail "060: a sweep with a market missing was taken as whole"; fi
if out="$(sweep060 '3, 4, 1, false' 2>&1)"; then fail "060: more books came back than were asked for"; fi
sql "SELECT compress_chunk(c) FROM show_chunks('public.kalshi_books') c" >/dev/null
book060 hourly '[]' >/dev/null || fail "060: a repeat into a compressed chunk is an error"
[ "$(sql "SELECT count(*) || ' ' || min(reason) FROM kalshi_books")" = "1 first" ] || fail "060: a repeat changed the rows"
for write in "UPDATE kalshi_books SET reason = 'hourly'" "DELETE FROM kalshi_books" "UPDATE kalshi_book_sweeps SET saved = 0" "DELETE FROM kalshi_book_sweeps"; do
  if out="$(st060 "$write" 2>&1)"; then fail "060: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "060: $write failed for another reason: $out"
done
for role in rig_reader pricereader grafana; do
  [ "$(sql "SELECT has_table_privilege('$role', 'kalshi_books', 'SELECT') OR has_table_privilege('$role', 'kalshi_book_sweeps', 'SELECT')")" = f ] || fail "060: $role reads Kalshi's books"
done
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid IN ('public.kalshi_books'::regclass, 'public.kalshi_book_sweeps'::regclass)
             AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "060: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '060_kalshi_books.sql'"
out="$(migrate 2>&1)" || fail "060 re-run over a compressed chunk: $out"
[ "$(sql "SELECT count(*) FROM kalshi_books")" = 1 ] || fail "060 re-run changed the rows"
sql "DELETE FROM migrations.schema_migrations WHERE name = '060_kalshi_books.sql'; ALTER TABLE kalshi_book_sweeps DROP CONSTRAINT kalshi_book_sweeps_pkey"
if out="$(migrate 2>&1)"; then fail "060: adopted a sweeps table without its key"; fi
grep -q 'kalshi_book_sweeps without PRIMARY KEY' <<<"$out" || fail "060: refused a sweeps table without its key for another reason: $out"
sql "ALTER TABLE kalshi_book_sweeps ADD PRIMARY KEY (sweep_id)"
out="$(migrate 2>&1)" || fail "060 run again with the key back: $out"
