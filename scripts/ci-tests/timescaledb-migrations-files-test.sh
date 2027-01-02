#!/usr/bin/env bash
# Checks the files of timescaledb-migrations/ without a database: every migration
# has one, every line the runner reads is one it understands, and all of them
# together are one clean script. Then plants each fault in a copy, and each must
# be refused for its own reason. Needs shellcheck.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/tsdb-files.XXXXXX")"
# Passes only from its last line: bash 3.2, the Mac's, ends with 0 on an unset variable once a trap is set.
passed=""
trap 'rm -rf "$work"; [ -n "$passed" ] || exit 1' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}
tests=scripts/ci-tests
migrations=k8s/apps/schwab/timescaledb/migrations
runner="$tests/timescaledb-migrations-db-test.sh"

# Each file leaves out two of ShellCheck's rules, since it uses what other files set: here they apply to all of it.
"$root/$runner" --script | sed '/^# shellcheck shell=bash disable=/d' >"$work/joined.sh"
# It is the slowest part, so it runs beside the rest and is waited for at the end.
shellcheck --severity=warning --exclude=SC2164 "$work/joined.sh" >"$work/lint" 2>&1 &
lint=$!

copy="$work/repo"
fresh() {
  rm -rf "$copy"
  mkdir -p "$copy/$tests" "$copy/$migrations"
  cp "$root/$runner" "$copy/$tests/"
  cp -R "$root/$tests/timescaledb-migrations" "$copy/$tests/"
  cp "$root/$migrations"/*.sql "$copy/$migrations/"
}
dir="$copy/$tests/timescaledb-migrations"
refused() { # what, expected words
  local out
  if out="$("$copy/$runner" --list 2>&1)"; then fail "$1: passed"; fi
  grep -qF -- "$2" <<<"$out" || fail "$1: refused for another reason: $out"
  fresh
}
section() { printf '# Tests: %s\n%secho "== a probe (%s)"\n' "$1" "${2:-}" "$1"; }

fresh
count="$("$copy/$runner" --list | wc -l | tr -d ' ')"
[ "$count" = "$(find "$dir" -name '*.sh' | wc -l | tr -d ' ')" ] || fail "--list leaves out a file, or names one twice"

touch "$copy/$migrations/901_probe.sql"
refused "a migration without a file" "901_probe.sql has no test"
touch "$copy/$migrations/901_probe.sql" "$copy/$migrations/902_other.sql"
section "901 902" >"$dir/901-probe.sh"
refused "a migration named only in another's file" "no file is named after 902"
touch "$copy/$migrations/901_probe.sql" "$copy/$migrations/902_other.sql"
section "901 902" >"$dir/901-probe.sh"
section none >"$dir/902-other.sh"
refused "a migration whose own file does not test it" "no file is named after 902"
# With its file it is taken, and runs after the others and before the two that come last.
touch "$copy/$migrations/901_probe.sql" "$copy/$migrations/902_other.sql"
section 902 $'# Rights: marketstore loses UPDATE,DELETE on probe\n' >"$dir/902-other.sh"
section 901 >"$dir/901-probe.sh"
[ "$("$copy/$runner" --list | tail -n 4 | paste -sd ' ' -)" = "901-probe.sh 902-other.sh 047-contracts-say-what-the-database-says.sh register-catalog-queries.sh" ] ||
  fail "two new files do not run in the order of their numbers: $("$copy/$runner" --list | tail -n 4)"
fresh
rm "$dir/060-kalshi-books.sh"
refused "a file that is gone" "060-kalshi-books.sh is gone"
for name in 060-kalshi-books register-catalog-queries; do
  : >"$dir/$name.sh"
  refused "an empty $name.sh" "$name.sh is gone or empty"
done
section 901 >"$dir/901-probe.sh"
refused "a file about no migration" "a file says it tests 901"
section 077 >"$dir/077-more.sh"
refused "a second file for an old migration" "a new one is numbered higher"
section 901 >"$dir/probe.sh"
refused "a file without a number" "is not named <number>-<name>.sh"
for name in 078-more.bash 078-more.SH .078-more.sh ..078-more.sh 078-more; do
  section 078 >"$dir/$name"
  case "$name" in
    .*.sh) refused "the hidden file $name" "$name is not named <number>-<name>.sh" ;;
    *) refused "the file $name" "$name is no test file and would not run" ;;
  esac
done
ln -s nowhere.sh "$dir/901-probe.sh"
refused "a link to no file" "901-probe.sh is gone or empty"
printf '%s' "echo last" >>"$dir/078-price-gaps.sh"
refused "a file without a last newline" "078-price-gaps.sh does not end with a newline"
sed -i.bak 's/^echo "== /echo "/' "$dir/078-price-gaps.sh" && rm "$dir/078-price-gaps.sh.bak"
refused "a file without a section" "has no section"
sed -i.bak '/^# Tests: /d' "$dir/078-price-gaps.sh" && rm "$dir/078-price-gaps.sh.bak"
refused "a file without its migrations" "has no line \"# Tests:"
for line in "# Rights: marketstore loses UPDATE on" "# Rights: marketstore looses UPDATE on probe" "# rights: grafana loses SELECT on probe" \
  "# Right: rig_reader reads probe" "#Rights: rig_reader reads probe" "# Rights: notify reads probe" "# Rights: grafana loses UPDATES on probe" \
  "  # Rights: rig_reader reads probe" $'\t# Rights: rig_reader reads probe' "true # Rights: rig_reader reads probe" $'# Rights: rig_reader reads probe\r'; do
  printf '%s\n' "$line" >>"$dir/078-price-gaps.sh"
  refused "the line \"$line\"" "a line this script does not read"
done
for line in "# Tests: 555 " $'# Tests: 555\r' " # Tests: 555" "# tests: 555" "#Tests: 555" "# Test: 555" "# Tests: 55"; do
  printf '%s\n' "$line" >>"$dir/078-price-gaps.sh"
  refused "the line \"$line\"" "a line this script does not read"
done

# A file that ends the run itself: the runner's own trap and loop, with a psql that answers nothing.
mkdir "$work/bin"
printf '#!/bin/sh\necho 0\n' >"$work/bin/psql" && chmod +x "$work/bin/psql"
for path in "$dir"/*.sh; do printf '%s\n' "$(grep -m 1 '^# Tests: ' "$path")" 'echo "== a probe"' >"$path"; done
PATH="$work/bin:$PATH" "$copy/$runner" >"$work/whole" 2>&1 || fail "files that only say their names do not run: $(tail -n 5 "$work/whole")"
[ "$(grep -c '^== a probe$' "$work/whole")" = "$count" ] && [ "$(tail -n 1 "$work/whole")" = ok ] || fail "not every file ran: $(tail -n 5 "$work/whole")"
cp "$dir/060-kalshi-books.sh" "$work/whole.sh"
# Each line would pass over the rest of its file, or of all files, and say nothing.
for line in 'return 0' 'break' 'continue' ': <<EOF' 'exit 0'; do
  { cat "$work/whole.sh" && printf '%s\n' "$line" "echo rest"; } >"$dir/060-kalshi-books.sh"
  if out="$(PATH="$work/bin:$PATH" "$copy/$runner" 2>&1)"; then fail "a file with the line \"$line\" passed"; fi
  case "$line" in "exit 0") said="ended the run" ;; *) said="did not run to its last line" ;; esac
  grep -qF "060-kalshi-books.sh $said" <<<"$out" || fail "a file with the line \"$line\" was refused for another reason: $(tail -n 5 <<<"$out")"
done

wait "$lint" || fail "the files, joined, are not clean: $(cat "$work/lint")"
echo "timescaledb-migrations files: $count files, every migration has one"
passed=1
