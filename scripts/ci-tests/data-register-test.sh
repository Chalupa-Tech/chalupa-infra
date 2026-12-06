#!/usr/bin/env bash
# Checks the dataset register in data-contracts/: the tool's own tests, every
# contract valid, every stream and every relation the TimescaleDB chart
# creates (data-contracts/schema-catalog.json, kept current by the TimescaleDB
# migrations DB test) covered by a contract, and REPORT.md current. Then
# proves the gate fires: on a copy of the repo, each probe must fail the check
# for its own reason, and the copy must pass again once the probe is undone.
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
mkdir -p "$copy/k8s/platform/observability/templates"
cp -R "$root/data-contracts" "$copy/"
cp "$root/k8s/platform/observability/templates/alert-rules.yaml" "$copy/k8s/platform/observability/templates/"
reg() { "$work/data-register" -root "$copy" check; }
reg >/dev/null || fail "the unchanged copy does not pass"

# probe NAME EXPECTED: the check must fail and print EXPECTED; then restore() runs
# and the copy must pass again, so a probe cannot pass on a leftover failure.
probe() {
  local out
  if out="$(reg 2>&1)"; then
    fail "$1: check passed"
  fi
  grep -qF -- "$2" <<<"$out" || fail "$1: check failed without saying \"$2\": $out"
  restore
  reg >/dev/null 2>&1 || fail "$1: the copy does not pass after the probe was undone"
}
keep() { cp "$1" "$work/kept"; kept="$1"; }
restore() { cp "$work/kept" "$kept"; }

cat_file="$copy/data-contracts/schema-catalog.json"
keep "$cat_file"
python3 -I - "$cat_file" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["relations"].append({"name": "public.uncovered_probe", "kind": "table"})
json.dump(c, open(sys.argv[1], "w"))
PY
probe "a chart relation with no contract" "no contract: table or view public.uncovered_probe"

keep "$cat_file"
python3 -I - "$cat_file" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["relations"].append({"name": "public.marketstore_", "kind": "table"})
json.dump(c, open(sys.argv[1], "w"))
PY
probe "a relation named like another contract's physical name" "no contract: table or view public.marketstore_"

keep "$cat_file"
rm "$cat_file"
probe "a missing catalog" "schema-catalog.json"

graf="$copy/data-contracts/platform/grafana.yaml"
keep "$graf"
sed -i.bak 's#target: observability/observability-grafana#target: observability/vmsingle-vmstack#' "$graf" && rm -f "$graf.bak"
probe "a measure target changed without a new collection" "contract now says"

(cd "$copy" && "$work/data-register" -root . check >/dev/null) || fail "check differs between a relative and an absolute root"

keep "$copy/data-contracts/measured.json"
echo '{}' >"$copy/data-contracts/measured.json"
probe "an empty measured.json" "has no streams or no relations"

keep "$copy/data-contracts/nats/events.yaml"
rm "$copy/data-contracts/nats/events.yaml"
probe "stream EVENTS uncovered" "no contract: stream EVENTS"

echo "data-register test: ok"
