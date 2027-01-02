#!/usr/bin/env bash
# Runs the migration Job's script against a real TimescaleDB, the way a fresh
# cluster sees it: the chart's bootstrap SQL first, then the migrations.
# Needs psql, helm, tbls, python3 with PyYAML, and a superuser connection to an empty
# server in PGHOST/PGUSER/PGPASSWORD (CI runs base-images/cnpg-timescaledb).
# TSDB_UPDATE=1: after the first run of every migration, update the extension
# to the server's default version (the order the live database takes), and run
# the rest of the script on it. TSDB_BOOTSTRAP_AT_DEFAULT=1: bootstrap at the
# server's default version instead of the chart's (an image that cannot start
# the chart's version), then run the whole script.
#
# The tests are in timescaledb-migrations/, sourced one after the other into this
# shell: a file uses functions, roles and rows of the files before it. A new
# migration brings a file of its own, <number>-<name>.sh, and changes nothing here;
# timescaledb-migrations/README.md has the two lines it starts with.
# --list prints the files in the order they run, and --script all of it as one
# script; both first make the checks that need no database.
set -euo pipefail

plan_here="$(cd "$(dirname "$0")" && pwd)"
# The order the files up to 078 have always run in, which is not that of their numbers.
plan_first=(
  setup-fresh-database
  setup-schema-catalog
  030-comments-and-schema-pages
  017-a-fresh-cluster-keeps-history
  ledger-a-second-run-skips
  007-012-compression-policies
  002-006-merge-jobs
  009-live-account-tables
  ledger-made-first-edited-or-lost
  008-paper-equity
  012-candles-over-old-chunks
  001-002-drifted-views-and-changed-jobs
  ledger-renamed-paused-and-locked
  015-price-history
  049-price-fingerprints
  023-headline-tags
  017-keep-market-history
  018-forward-log
  066-forward-log-reasons
  052-monthly-page
  067-volatility-fifths
  068-picks-and-why
  069-picks-against-the-list
  073-past-and-final-test
  074-monthly-message
  019-early-close-stamps
  020-restricted-schemas-and-rights
  025-split-special
  026-balances-and-quote-blocks
  027-raw-fetches
  028-032-private-grafana-login
  029-price-levels
  031-security-ids
  041-fund-and-bdc-types
  044-security-ids-kept-by-name
  033-main-grafana-login
  038-sharadar-checks
  039-sharadar-price-checks
  055-sharadar-pull-checks
  056-sharadar-identifier-checks
  057-sharadar-closeadj-check
  059-sharadar-daily-check
  dashboard-backfill-gaps-panel
  040-nyse-closures
  042-read-applied-migrations
  043-instrument-snapshots
  045-k1-issuers
  046-practice-rankings
  047-statement-values
  051-entergy-arkansas-reports
  053-blackstone-report
  054-statement-holders
  060-kalshi-books
  063-universe-quotes
  061-events-without-contents
  064-security-id-pointers
  065-annual-report-wording
  070-annual-report-industry
  071-072-finra-compressed
  077-store-only-adds
  078-price-gaps
)
# Files with a higher number run here, in the order of their names.
plan_last=(047-contracts-say-what-the-database-says register-catalog-queries)
# Migrations up to 078 that no file is about. A later one cannot be added here.
plan_no_file="003 010 011 014"

plan_fail() {
  echo "FAIL: $*" >&2; exit 1
}
plan_parts=()
plan() {
  local dir="$plan_here/timescaledb-migrations" name path said
  local numbered='^([0-9]{3})(-[0-9]{3})*-[a-z][a-z0-9-]*$'
  for name in "${plan_first[@]}"; do plan_parts+=("$dir/$name.sh"); done
  # Nothing in the folder is passed over: a file that is not run must be seen.
  for path in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
    { [ -e "$path" ] || [ -L "$path" ]; } && [ "${path##*/}" != README.md ] || continue
    [[ "$path" == *.sh ]] || plan_fail "timescaledb-migrations/${path##*/} is no test file and would not run: name it <number>-<name>.sh"
    name="${path##*/}" name="${name%.sh}"
    [[ " ${plan_first[*]} ${plan_last[*]} " != *" $name "* ]] || continue
    [[ "$name" =~ $numbered ]] || plan_fail "$name.sh is not named <number>-<name>.sh, after its migration"
    [ "$((10#${BASH_REMATCH[1]}))" -gt 78 ] || plan_fail "$name.sh: migrations up to 078 have their files, and a new one is numbered higher"
    plan_parts+=("$path")
  done
  for name in "${plan_last[@]}"; do plan_parts+=("$dir/$name.sh"); done
  for path in "${plan_parts[@]}"; do
    [ -s "$path" ] || plan_fail "timescaledb-migrations/${path##*/} is gone or empty: its checks no longer run"
    [ -z "$(tail -c 1 "$path")" ] || plan_fail "timescaledb-migrations/${path##*/} does not end with a newline: --script would join its last line to the next file's first"
  done
  # One pass over the files and the migrations' names.
  said="$(printf '%s\n' "$plan_here"/../../k8s/apps/schwab/timescaledb/migrations/*.sql |
    awk -v no_file=" $plan_no_file " '
      function base(p) { sub(/.*\//, "", p); return p }
      function bad(what) { print what; failed = 1; exit }
      function ended() {
        if (!sections) bad(file " has no section (a line that starts with: echo \"== )")
        if (tests != 1) bad(file " has no line \"# Tests: <migration numbers>\", or two")
      }
      FILENAME == "-" { m = base($0); migration[substr(m, 1, 3)] = m; next }
      FNR == 1 { if (file) ended(); file = base(FILENAME); sections = tests = 0; named[file] = 1 }
      /^echo "== / { sections++ }
      tolower($0) ~ /^[[:blank:]]*#+[[:blank:]]*tests?[[:blank:]]*:/ && !/^# Tests: (none|[0-9][0-9][0-9]( [0-9][0-9][0-9])*)$/ {
        bad(file ": a line this script does not read (timescaledb-migrations/README.md): " $0)
      }
      /^# Tests: / && /^# Tests: (none|[0-9][0-9][0-9]( [0-9][0-9][0-9])*)$/ { tests++; for (i = 3; i <= NF; i++) if ($i != "none") { about[$i] = file; says[file, $i] = 1 } }
      # Whatever looks like one must be one, wherever it stands: loses() and gains() read the exact form alone.
      tolower($0) ~ /^[[:blank:]]*#+[[:blank:]]*rights?([^a-z]|$)|#[[:blank:]]*rights?[[:blank:]]*:/ {
        p = "(SELECT|INSERT|UPDATE|DELETE)"
        if ($0 !~ "^# Rights: ((marketstore|grafana) loses (ALL|" p "(," p ")*) on|(rig_reader|grafana_schwab_ddowell) reads|forward_log_writer (reads|adds to|inserts into))( [a-z0-9_]+)+$")
          bad(file ": a line this script does not read (timescaledb-migrations/README.md): " $0)
      }
      END {
        if (failed) exit
        ended()
        for (k in migration) {
          if (!(k in about) && !(k + 0 <= 78 && index(no_file, " " k " "))) {
            name = migration[k]; sub(/\.sql$/, "", name); gsub(/_/, "-", name)
            print migration[k] " has no test: add timescaledb-migrations/" name ".sh"; exit
          }
          if (k + 0 > 78) {
            found = 0
            for (f in named) if (match(f, /^[0-9][0-9][0-9](-[0-9][0-9][0-9])*-/) && index("-" substr(f, 1, RLENGTH), "-" k "-") && (f, k) in says) found = 1
            if (!found) { print migration[k] ": no file is named after " k " and says that it tests it"; exit }
          }
        }
        for (k in about) if (!(k in migration)) { print about[k] ": a file says it tests " k ", and there is no such migration"; exit }
      }' - "${plan_parts[@]}")"
  [ -z "$said" ] || plan_fail "$said"
}
plan
case "${1:-}" in
  --list)
    for plan_part in "${plan_parts[@]}"; do basename "$plan_part"; done
    exit 0
    ;;
  --script)
    sed -n '1,/^# The files, one after the other/p' "$0" | sed '$d'
    cat "${plan_parts[@]}"
    exit 0
    ;;
  "") ;;
  *) plan_fail "usage: $(basename "$0") [--list|--script]" ;;
esac
# What the files' "# Rights:" lines say, for the checks that compare a login's rights with all of them.
loses() { # login: each right its lines take away, as relation:PRIVILEGE
  sed -nE "s/^# Rights: $1 loses ([A-Z,]+) on (.*)$/\1 \2/p" "${plan_parts[@]}" |
    awk '{ n = split($1 == "ALL" ? "SELECT,INSERT,UPDATE,DELETE" : $1, p, ","); for (i = 2; i <= NF; i++) for (j = 1; j <= n; j++) print $i ":" p[j] }' | LC_ALL=C sort -u
}
gains() { # login, "reads" or "adds to" or both with a | between: the relations
  sed -nE "s/^# Rights: $1 ($2) (.*)$/\2/p" "${plan_parts[@]}" | tr ' ' '\n' | LC_ALL=C sort -u | paste -sd ' ' -
}
without() { # rights, login: the rights less what the files take from the login; a line that takes nothing away fails
  local gone stale
  gone="$(loses "$2")"
  stale="$(grep -v -x -F -f <(tr ' ' '\n' <<<"$1") <<<"$gone" || true)"
  [ -z "$stale" ] || fail "a \"# Rights: $2 loses\" line names what there is not: $(paste -sd ' ' - <<<"$stale")"
  tr ' ' '\n' <<<"$1" | grep -v -x -F -f <(echo "$gone") | paste -sd ' ' -
}

chart="$(cd "$(dirname "$0")/../.." && pwd)/k8s/apps/schwab/timescaledb"
work="$(mktemp -d "${TMPDIR:-/tmp}/tsdb-db-test.XXXXXX")"
fail() {
  echo "FAIL: $*" >&2; exit 1
}
# A uniquely named scratch database: this script never touches `market` or any
# other existing database, even when pointed at a real server by mistake.
# 001 and 002 are baselinable; every later migration simply applies. Counts below follow the file set.
# shellcheck disable=SC2034 # the files read it
all="$(ls "$chart"/migrations/*.sql | wc -l | tr -d " ")"
db="migtest_$$_$(date +%s)"
sql() { psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "$1"; }
migrate() { MIGRATIONS_DIR="${1:-$chart/migrations}" PGDATABASE="$db" CONNECT_WAIT=30 bash "$chart/files/migrate.sh"; }
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d postgres -c "CREATE DATABASE $db TEMPLATE template0" # template1 may already carry the extension
roles_made=0
# The restricted-schema section's own roles (migration 021's fixture).
rt_roles="rt_reader, rt_writer, rt_outsider, rtest_owner, rtest2_owner, rt_ref_ra, rt_ref_rw, rt_grp, rtest3_owner, rtest4_owner, rt_outw"
# A file that calls `exit 0` would end the run with the later files never run, and pass.
plan_ended=""
cleanup() {
  local status=$?
  psql --no-psqlrc -q -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null 2>&1 || true
  if [ "$roles_made" = 1 ]; then
    psql --no-psqlrc -q -d postgres -c "DROP ROLE IF EXISTS marketstore, grafana, papertrader" >/dev/null 2>&1 || true
    psql --no-psqlrc -q -d postgres -c "DROP ROLE IF EXISTS $rt_roles" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
  [ "$status" != 0 ] || [ -n "$plan_ended" ] || plan_fail "${plan_part##*/} ended the run: the files after it did not run"
}
trap cleanup EXIT

# Roles are cluster-wide: refuse a server that already has them, and drop only the ones this run made.
# The list is the one cleanup drops, so a role checked here is the only kind cleanup can remove.
[ "$(psql --no-psqlrc -Atq -d postgres -c "SELECT count(*) FROM pg_roles WHERE rolname = ANY (string_to_array('marketstore, grafana, papertrader, $rt_roles', ', '))")" = 0 ] ||
  fail "this server already has marketstore/grafana/papertrader or restricted-test roles; use a disposable instance"
roles_made=1

# The files, one after the other, in this shell. Not with `|| fail`: that would turn `set -e` off inside them.
# Each gets a last line that says it came so far: a `return`, a `break` or an unclosed here-document in a file
# passes over the rest of it, or of all of them, and says nothing.
plan_ran=()
for plan_part in "${plan_parts[@]}"; do
  { cat "$plan_part" && echo "plan_ran+=(\"${plan_part##*/}\")"; } >"$work/part-${plan_part##*/}"
  # shellcheck source=/dev/null
  source "$work/part-${plan_part##*/}"
done
for plan_part in "${plan_parts[@]}"; do
  [[ " ${plan_ran[*]-} " == *" ${plan_part##*/} "* ]] || plan_fail "${plan_part##*/} did not run to its last line"
done
plan_ended=yes

echo "ok"
