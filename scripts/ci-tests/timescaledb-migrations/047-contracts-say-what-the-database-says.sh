# shellcheck shell=bash disable=SC2034,SC2154
# Tests: 047
echo "== the statement contracts say of each column what the database says (047)"
for f in "$root"/data-contracts/timescaledb/statement_*.yaml; do
  table="$(basename "$f" .yaml)"
  while IFS=$'\t' read -r column want; do
    got="$(sql "SELECT col_description('public.$table'::regclass, attnum) FROM pg_attribute WHERE attrelid = 'public.$table'::regclass AND attname = '$column'")"
    [ "$got" = "$want" ] || fail "$f: $column is described as \"$want\", the database says \"$got\""
  done < <(sed -nE 's/^ +- \{ name: ([a-z_]+), .*description: "(.*)" \}$/\1'$'\t''\2/p' "$f")
done
