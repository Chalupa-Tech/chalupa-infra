#!/usr/bin/env bash
# nyse-closures-match.sh against a stub gh and a stub psql: every way it must fail, and the one way it passes.
# What the migrations really build is checked by the workflow's own run against PostgreSQL. No cluster, no network.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
check="$root/scripts/ci-tests/nyse-closures-match.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/nyse-closures-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir "$work/bin" "$work/migrations" "$work/none"
cat >"$work/bin/psql" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    *"SELECT closed_on::text"*) cat "$STUB_TABLE"; exit "${STUB_SELECT:-0}" ;;
    -f) exit "${STUB_APPLY:-0}" ;;
    *"CREATE ROLE"*) exit "${STUB_ROLE:-0}" ;;
  esac
done
exit 9
STUB
cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
cat "$STUB_FETCHED"
exit "${STUB_GH:-0}"
STUB
chmod +x "$work/bin/psql" "$work/bin/gh"
export PATH="$work/bin:$PATH" STUB_TABLE="$work/table" STUB_FETCHED="$work/fetched" MIGRATIONS_DIR="$work/migrations"

echo "CREATE TABLE public.nyse_closures (closed_on date);" >"$work/migrations/040_nyse_closures.sql"
echo "SELECT 1 FROM public.nyse_closures;" >"$work/none/001_other.sql"   # one that only reads the table does not make it
printf '# a comment\n\n2030-01-01\r\n  2030-12-25  \n' >"$work/feed"
printf '2030-12-25\n2030-01-01\n' >"$work/same"
printf '2030-01-01\n2030-12-25\n' >"$work/fetched"

# run WANT TEXT CASE COMMAND...: WANT is pass or fail, TEXT must be in the output.
run() {
  local want="$1" text="$2" what="$3" out got=pass
  shift 3
  out="$("$@" 2>&1)" || got=fail
  [ "$got" = "$want" ] || fail "$what: it should $want: $out"
  grep -qF -- "$text" <<<"$out" || fail "$what: no \"$text\" in: $out"
  if grep -qF SECRET <<<"$out"; then fail "$what: printed a line of the list: $out"; fi
}
compare() { bash "$check" compare "${1:-$work/feed}"; }

cp "$work/same" "$work/table"
run pass "the same 2 closures" "equal lists" compare
echo 2030-07-04 >>"$work/table"
run fail "only in the table: 2030-07-04" "a date only in the table" compare
echo 2030-01-01 >"$work/table"
run fail "only in go-schwab-feed: 2030-12-25" "a date only in the feed" compare
: >"$work/table"
run fail "the table is empty" "an empty table" compare
cp "$work/same" "$work/table"
: >"$work/empty"
run fail "no dates" "an empty list" compare "$work/empty"
echo "# only a comment" >"$work/comments"
run fail "no dates" "a list of comments" compare "$work/comments"
run fail "cannot read" "no list file" compare "$work/absent"
printf '2030-01-01\n<html>SECRET</html>\n2030-12-25\n' >"$work/html"
run fail "1 lines that are not dates" "a list that is not dates" compare "$work/html"
STUB_ROLE=1 run fail "roles were not created" "a role that fails" compare
STUB_APPLY=3 run fail "040_nyse_closures.sql did not apply" "a migration that fails" compare
STUB_SELECT=1 run fail "was not read" "a read that fails" compare
MIGRATIONS_DIR="$work/none" run fail "no migration makes" "no migration that makes it" compare

export GH_TOKEN=stub
run pass "" "a fetch" bash "$check" fetch "$work/out"
cmp -s "$work/out" "$work/fetched" || fail "the fetch did not write what gh returned"
STUB_GH=1 run fail "was not fetched" "a fetch that fails" bash "$check" fetch "$work/out"
STUB_FETCHED="$work/empty" run fail "fetched list is empty" "an empty answer" bash "$check" fetch "$work/out"
GH_TOKEN='' run fail "GH_TOKEN is empty" "no token" bash "$check" fetch "$work/out"
run fail "usage" "no command" bash "$check"

echo "nyse closures match test: ok"
