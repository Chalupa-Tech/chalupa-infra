# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 008
echo "== paper_equity, once the trader has created it, is compressed; a re-run over compressed chunks succeeds"
# As go-paper-trader's schema creates it, owned by the application role.
sql "SET ROLE papertrader;
     CREATE TABLE paper_equity (time timestamptz NOT NULL, book_id text NOT NULL, cash float8 NOT NULL, positions_value float8 NOT NULL, equity float8 NOT NULL);"
sql "SELECT create_hypertable('paper_equity', 'time')" >/dev/null
sql "ALTER TABLE paper_equity OWNER TO papertrader; CREATE UNIQUE INDEX idx_paper_equity_pk ON paper_equity (book_id, time)"
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "run with paper_equity present: $out"
[ "$(policy paper_equity)" = "7 days" ] || fail "paper_equity policy: $(policy paper_equity)"
[ "$(segmentby paper_equity)" = book_id ] || fail "paper_equity segmentby: $(segmentby paper_equity)"
old="now() - INTERVAL '20 days'" # inside the 30-day quote retention clusters bootstrapped before 017 had
sql "INSERT INTO paper_equity VALUES (date_trunc('minute', $old), 'b', 1, 2, 3)"
sql "INSERT INTO quotes (time, symbol, price, source) VALUES ($old, 'TST', 1, 't')"
for t in paper_equity quotes; do
  sql "SELECT compress_chunk(c) FROM show_chunks('$t', older_than => INTERVAL '7 days') c" >/dev/null
  [ "$(sql "SELECT count(*) > 0 FROM timescaledb_information.chunks WHERE hypertable_name = '$t' AND is_compressed")" = t ] || fail "no compressed chunk in $t"
done
# The trader's startup statement and the backfill tool's write, against a compressed chunk.
sql "SET ROLE papertrader; CREATE UNIQUE INDEX IF NOT EXISTS idx_paper_equity_pk ON paper_equity (book_id, time);"
sql "SET ROLE papertrader; INSERT INTO paper_equity SELECT * FROM paper_equity WHERE book_id = 'b' ON CONFLICT (book_id, time) DO NOTHING"
[ "$(sql "SELECT count(*) FROM paper_equity WHERE book_id = 'b'")" = 1 ] || fail "duplicate equity row in a compressed chunk"
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "re-run over compressed chunks: $out"
