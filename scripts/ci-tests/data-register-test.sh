#!/usr/bin/env bash
# Checks the dataset register in data-contracts/: the tool's own tests, every
# contract valid, every stream and every table the TimescaleDB chart creates
# covered by a contract, and REPORT.md current. Then proves the gate fires:
# on a copy of the repo, a migration that creates a table with no contract,
# and a stream whose contract is removed, must each fail the check by name.
# Needs Go; no cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/data-register.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cd "$root/scripts/data-register"
test -z "$(gofmt -l .)" || fail "gofmt: $(gofmt -l .)"
go vet ./...
go test ./...
go build -o "$work/data-register" ./cmd/data-register
"$work/data-register" -root "$root" check

copy="$work/repo"
mkdir -p "$copy/k8s/apps/schwab" "$copy/k8s/platform/observability/templates"
cp -R "$root/data-contracts" "$copy/"
cp -R "$root/k8s/apps/schwab/timescaledb" "$copy/k8s/apps/schwab/"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$copy/k8s/platform/observability/templates/"
"$work/data-register" -root "$copy" check >/dev/null || fail "the unchanged copy does not pass"

probe="$copy/k8s/apps/schwab/timescaledb/migrations/999_probe.sql"
echo "CREATE TABLE IF NOT EXISTS public.uncovered_probe (time timestamptz NOT NULL);" >"$probe"
if out="$("$work/data-register" -root "$copy" check 2>&1)"; then
  fail "check passed with a migration-created table that has no contract"
fi
grep -q "no contract: table or view public.uncovered_probe" <<<"$out" || fail "check did not name the table: $out"
rm "$probe"

for ddl in 'CREATE UNLOGGED TABLE public.unlogged_probe (x int);' 'CREATE TABLE public."Quotes" (x int);' 'SELECT 1 AS x INTO public.select_into_probe;' 'ALTER TABLE public.movers RENAME TO mover_snapshots;' 'SET LOCAL search_path = review_archive; CREATE TABLE events (x int);' 'CREATE SCHEMA archive CREATE TABLE orders (x int);' 'SELECT 1 AS last_insert INTO public.alias_probe;' "SELECT add_retention_policy(relation => 'events', drop_after => INTERVAL '7 days');"; do
  echo "$ddl" >"$probe"
  if out="$("$work/data-register" -root "$copy" check 2>&1)"; then
    fail "check passed with an uncontracted table from: $ddl"
  fi
done
rm "$probe"

boot="$copy/k8s/apps/schwab/timescaledb/templates/external-secret.yaml"
cp "$boot" "$work/boot.yaml"
printf '\n# probe\n#   CREATE TABLE public.bootstrap_probe (x int);\n' >>"$boot"
if "$work/data-register" -root "$copy" check >/dev/null 2>&1; then
  fail "check passed with an uncontracted table in the bootstrap SQL"
fi
cp "$work/boot.yaml" "$boot"

graf="$copy/data-contracts/platform/grafana.yaml"
cp "$graf" "$work/grafana.yaml"
sed -i.bak 's#target: observability/observability-grafana#target: observability/vmsingle-vmstack#' "$graf" && rm -f "$graf.bak"
if "$work/data-register" -root "$copy" check >/dev/null 2>&1; then
  fail "check passed after a contract's measure target changed without a new collection"
fi
cp "$work/grafana.yaml" "$graf"

(cd "$copy" && "$work/data-register" -root . check >/dev/null) || fail "check differs between a relative and an absolute root"

cp "$copy/data-contracts/measured.json" "$work/measured.json"
echo '{}' >"$copy/data-contracts/measured.json"
if "$work/data-register" -root "$copy" check >/dev/null 2>&1; then
  fail "check passed with an empty measured.json"
fi
cp "$work/measured.json" "$copy/data-contracts/measured.json"

rm "$copy/data-contracts/nats/events.yaml"
if out="$("$work/data-register" -root "$copy" check 2>&1)"; then
  fail "check passed with stream EVENTS uncovered"
fi
grep -q "no contract: stream EVENTS" <<<"$out" || fail "check did not name the stream: $out"

echo "data-register test: ok"
