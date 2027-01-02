# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 045
echo "== which companies issue Schedule K-1s: three columns on the listing rows and their view (045)"
run045="$(sql "SELECT gen_random_uuid()")"
sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$run045', '2091-04-14', 'loading')"
row045() { # row045 SOURCE SYMBOL STATUS BASIS ACCESSION, each of the last three as SQL
  sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, security_class, k1_status, k1_basis, k1_accession, raw, received_at)
       VALUES ('$run045', '2091-04-14', '$1', '$2', 'other', $3, $4, $5, '{}', now())"
}
# Each fact go-event-feed sends. go-market-store holds a copy of the check and compares that with its own list.
while read -r source symbol status basis accession; do
  row045 "$source" "$symbol" "$status" "$basis" "$accession" || fail "045: $source $status/$basis was refused"
done <<'EOS'
sec_company_tickers Sissuer 'issuer' 'report' '0-1'
sec_company_tickers Scorporation 'corporation' 'report' '0-1'
sec_company_tickers Sreviewed 'corporation' 'reviewed' '0-1'
sec_company_tickers Sreviewed2 'corporation' 'reviewed' NULL
sec_company_tickers Ssilent 'undecided' 'silent' '0-1'
sec_company_tickers Sunclear 'undecided' 'unclear' '0-1'
sec_company_tickers Snoreport 'undecided' 'no_report' NULL
sec_company_tickers Snotread 'undecided' 'not_read' NULL
sec_company_tickers Snone 'none' 'no_sign' NULL
sec_company_tickers SNULL NULL NULL NULL
otherlisted Xcandidate 'candidate' 'name' NULL
otherlisted Xnone 'none' 'no_sign' NULL
EOS
while read -r source status basis accession; do
  if out="$(row045 "$source" BAD "$status" "$basis" "$accession" 2>&1)"; then fail "045: $source $status/$basis/$accession was stored"; fi
  grep -q listing_snapshots_k1_status_check <<<"$out" || fail "045: wrong refusal of $source $status/$basis: $out"
done <<'EOS'
sec_company_tickers 'candidate' 'name' NULL
sec_company_tickers 'maybe' 'report' '0-1'
sec_company_tickers 'corporation' 'not_read' NULL
sec_company_tickers 'corporation' 'report' NULL
sec_company_tickers 'corporation' 'report' ''
sec_company_tickers 'undecided' 'unclear' NULL
sec_company_tickers 'issuer' NULL NULL
sec_company_tickers NULL 'report' '0-1'
otherlisted 'issuer' 'report' '0-1'
nasdaqlisted 'corporation' 'report' '0-1'
EOS
have045() { sql "SELECT string_agg(symbol || ' ' || coalesce(k1_status, '-'), ', ' ORDER BY symbol) FROM ${1:-listing_snapshots} WHERE snapshot_date = '2091-04-14'"; }
want045="SNULL -, Scorporation corporation, Sissuer issuer, Snone none, Snoreport undecided, Snotread undecided, Sreviewed corporation, Sreviewed2 corporation, Ssilent undecided, Sunclear undecided, Xcandidate candidate, Xnone none"
[ "$(sql "SELECT count(*) FROM listing_snapshots WHERE run_id = '$run045'")" = 12 ] || fail "045: rows stored"
sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
     VALUES ('$run045', '2091-04-14', '{\"sec_company_tickers\": 10, \"otherlisted\": 2}', 'complete', now())"
[ "$(sql "SELECT string_agg(symbol || ' ' || coalesce(k1_status, '-'), ', ' ORDER BY symbol COLLATE \"C\") FROM listing_snapshots_latest WHERE snapshot_date = '2091-04-14'")" = "$want045" ] || fail "045: the view gives $(have045 listing_snapshots_latest)"
sql "DELETE FROM migrations.schema_migrations WHERE name = '045_k1_issuers.sql'"
before045="$(have045)"
out="$(migrate 2>&1)" || fail "045 re-run: $out"
[ "$(have045)" = "$before045" ] || fail "045 re-run changed the rows"
[ "$(sql "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.listing_snapshots'::regclass AND conname = 'listing_snapshots_k1_status_check'")" = 1 ] || fail "045: the check is not there once"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs WHERE run_id = '$run045'; DELETE FROM listing_snapshots WHERE run_id = '$run045'"
