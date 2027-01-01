#!/usr/bin/env bash
# Fails when public.nyse_closures, as the TimescaleDB migrations build it, differs from go-schwab-feed's
# internal/feed/nyse_closures.txt. Until go-schwab-feed reads the table both hold the list, and a closure added to one
# alone would have go-notify and the feed disagree about whether the market traded.
# DELETE with .github/workflows/nyse-closures.yml and nyse-closures-match-test.sh in the follow-up that points
# go-schwab-feed at the table (written up at the close of notifications phase 3).
#
# Usage: nyse-closures-match.sh fetch <out>    GH_TOKEN in the environment, a token that reads go-schwab-feed
#        nyse-closures-match.sh compare <file> PG* naming an empty, disposable PostgreSQL (it creates roles)
# The list is from a private repository and this log is public: it prints differing dates and counts only.
set -euo pipefail

fail() {
  echo "FAIL: $*" >&2; exit 1
}
usage="usage: nyse-closures-match.sh fetch <out> | compare <file>"

fetch() {
  [ -n "${GH_TOKEN:-}" ] || fail "GH_TOKEN is empty: go-schwab-feed's list cannot be read"
  gh api -H "Accept: application/vnd.github.raw+json" \
    "repos/Chalupa-Tech/go-schwab-feed/contents/internal/feed/nyse_closures.txt?ref=main" >"$1" ||
    fail "go-schwab-feed's list was not fetched"
  [ -s "$1" ] || fail "the fetched list is empty"
}

sql() { psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq "$@" </dev/null; }

compare() {
  local feed="$1" migrations bad files f
  migrations="${MIGRATIONS_DIR:-$(cd "$(dirname "$0")/../.." && pwd)/k8s/apps/schwab/timescaledb/migrations}"
  work="$(mktemp -d "${TMPDIR:-/tmp}/nyse-closures.XXXXXX")"
  trap 'rm -rf "$work"' EXIT

  # Read as go-schwab-feed's closures.go reads it: trimmed, blank lines and # comments skipped.
  [ -r "$feed" ] || fail "cannot read go-schwab-feed's list"
  awk '{ gsub(/^[ \t\r]+|[ \t\r]+$/, "") } $0 == "" || /^#/ { next } { print }' "$feed" >"$work/lines"
  bad="$(grep -cvE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' "$work/lines" || true)"
  [ "$bad" = 0 ] || fail "go-schwab-feed's list has $bad lines that are not dates"
  sort -u "$work/lines" >"$work/feed"
  [ -s "$work/feed" ] || fail "go-schwab-feed's list has no dates"

  # The table is what the migrations that make or change it build, in order; others only read it. They grant to and revoke from these roles.
  files="$(grep -ilE '(TABLE( IF (NOT )?EXISTS)?|INSERT INTO|DELETE FROM|MERGE INTO|UPDATE|TRUNCATE|COPY)[[:space:]]+(ONLY[[:space:]]+)?(public\.)?nyse_closures' "$migrations"/*.sql || true)"
  [ -n "$files" ] || fail "no migration makes nyse_closures"
  sql -c "CREATE ROLE notify NOLOGIN" -c "CREATE ROLE monthly_report NOLOGIN" -c "CREATE ROLE marketstore NOLOGIN" ||
    fail "the roles were not created"
  while IFS= read -r f; do
    sql --single-transaction -f "$f" >/dev/null || fail "$(basename "$f") did not apply (a grant to another role needs that role created above)"
  done <<<"$files"
  sql -c "SELECT closed_on::text FROM public.nyse_closures" >"$work/rows" || fail "the table was not read"
  sort -u "$work/rows" >"$work/table"
  [ -s "$work/table" ] || fail "the table is empty"

  comm -23 "$work/feed" "$work/table" >"$work/only_feed"
  comm -13 "$work/feed" "$work/table" >"$work/only_table"
  if [ -s "$work/only_feed" ] || [ -s "$work/only_table" ]; then
    sed 's/^/only in go-schwab-feed: /' "$work/only_feed"
    sed 's/^/only in the table: /' "$work/only_table"
    fail "nyse_closures and go-schwab-feed's list differ: a closure goes in both (a new migration here, the file there)"
  fi
  echo "ok: the same $(wc -l <"$work/table" | tr -d ' ') closures in both"
}

[ $# -eq 2 ] || fail "$usage"
case "$1" in
  fetch) fetch "$2" ;;
  compare) compare "$2" ;;
  *) fail "$usage" ;;
esac
