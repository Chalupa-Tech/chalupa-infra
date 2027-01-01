#!/usr/bin/env bash
# Checks the dataset register in data-contracts/: the tool's own tests, every
# contract valid, every stream and every relation the TimescaleDB chart
# creates (data-contracts/schema-catalog, kept current by the TimescaleDB
# migrations DB test) covered by a contract. Writes the two pages a person reads,
# REPORT.md and INVENTORY.md, which Git does not keep; PAGES_OUT=<dir> gets a copy. Then
# proves the gate fires: on a copy of the repo, each probe must fail the check
# for its own reason, and the copy must pass again once the probe is undone.
# Needs Go; no cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/data-register.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2; exit 1
}

cd "$root/scripts/data-register"
test -z "$(gofmt -l .)" || fail "gofmt: $(gofmt -l .)"
go vet ./...
go test ./...
go build -o "$work/data-register" ./cmd/data-register
"$work/data-register" -root "$root" check

copy="$work/repo"
mkdir -p "$copy"
cp -R "$root/data-contracts" "$copy/"
# the table pages INVENTORY.md takes each purpose from
mkdir -p "$copy/docs/schema" && cp -R "$root/docs/schema/market" "$copy/docs/schema/"
# every application Argo CD deploys: the VMRules they render name streams, and
# the cluster version they are rendered for (inventory.Rendered)
cp -R "$root/k8s" "$copy/"
vars="ansible/inventory/group_vars/all/vars.yml"
mkdir -p "$copy/$(dirname "$vars")" && cp "$root/$vars" "$copy/$vars"
reg() { "$work/data-register" -root "$copy" check; }
reg >/dev/null || fail "the unchanged copy does not pass"
# The pages every change would edit stay out of Git: a merge that brings one back is refused.
tracked="$(git -C "$root" ls-files -- data-contracts/REPORT.md data-contracts/INVENTORY.md docs/schema/market/README.md docs/schema/market/schema.json)" ||
  fail "git did not list the tracked files"
[ -z "$tracked" ] || fail "generated pages are in Git again, take them out with git rm --cached: $tracked"
report="$copy/data-contracts/REPORT.md" inventory="$copy/data-contracts/INVENTORY.md"
rm -f "$report" "$inventory"
reg >/dev/null || fail "check asks for the pages that are not kept"
"$work/data-register" -root "$copy" report >/dev/null 2>&1 || fail "report failed on the unchanged copy"
for page in "$report" "$inventory"; do
  [ -s "$page" ] || fail "report did not write $page"
  if [ -n "${PAGES_OUT:-}" ]; then mkdir -p "$PAGES_OUT" && cp "$page" "$PAGES_OUT/"; fi
done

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
keep() {
  cp "$1" "$work/kept"
  kept="$1"
}
restore() { cp "$work/kept" "$kept"; }
# written PAGE TEXT: whether the PAGE that report writes now has TEXT, yes or no; anything else is an error.
written() {
  local rc=0
  rm -f "$1"
  "$work/data-register" -root "$copy" report >/dev/null 2>&1 || {
    echo "report failed"; return
  }
  [ -s "$1" ] || {
    echo "report wrote no page"; return
  }
  grep -qF -- "$2" "$1" || rc=$?
  case "$rc" in 0) echo yes ;; 1) echo no ;; *) echo "the page cannot be read" ;; esac
}
# reaches NAME PAGE TEXT yes|no: after the change, report writes a PAGE that has TEXT, or has it no more.
reaches() {
  local before=yes got
  [ "$4" = no ] || before=no
  got="$(written "$2" "$3")"
  [ "$got" = "$4" ] || fail "$1: $(basename "$2") does not follow: $got"
  restore
  got="$(written "$2" "$3")"
  [ "$got" = "$before" ] || fail "$1: $(basename "$2") was the same before: $got"
}

cat_file="$copy/data-contracts/schema-catalog/public.quotes.json"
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
mv "$copy/data-contracts/schema-catalog" "$work/kept-catalog"
if out="$(reg 2>&1)"; then fail "a missing catalog: check passed"; fi
grep -qF "schema-catalog: open" <<<"$out" || fail "a missing catalog: failed for another reason: $out"
mv "$work/kept-catalog" "$copy/data-contracts/schema-catalog"

graf="$copy/data-contracts/platform/grafana.yaml"
keep "$graf"
sed -i.bak 's#target: observability/observability-grafana#target: observability/vmsingle-vmstack#' "$graf" && rm -f "$graf.bak"
probe "a measure target changed without a new collection" "contract now says"

(cd "$copy" && "$work/data-register" -root . check >/dev/null) || fail "check differs between a relative and an absolute root"
# pages: both pages as they are now, a sum for each.
pages() { cksum "$report" "$inventory"; }
before="$(pages)"
rm "$report" "$inventory"
(cd "$copy" && "$work/data-register" -root . report >/dev/null 2>&1) || fail "report failed on a relative root"
[ "$before" = "$(pages)" ] || fail "report writes other pages a second time, or on a relative root"

keep "$copy/data-contracts/measured.json"
echo '{}' >"$copy/data-contracts/measured.json"
probe "an empty measured.json" "has no streams or no relations"

keep "$copy/data-contracts/nats/events.yaml"
sed -i.bak 's/- property: replay$/- property: replayy/' "$copy/data-contracts/nats/events.yaml" && rm -f "$copy/data-contracts/nats/events.yaml.bak"
probe "a stream contract without a replay statement" "missing label replay"

keep "$copy/data-contracts/nats/events.yaml"
rm "$copy/data-contracts/nats/events.yaml"
probe "stream EVENTS uncovered" "no contract: stream EVENTS"

# Wanted entries (data-contracts/wanted/): datasets we intend to acquire.
# Each rule has a probe: the check must fail for that rule's reason.
wdir="$copy/data-contracts/wanted"
snap="$wdir/edgar-earnings-dates.yaml"
norg="$wdir/norgate-survivorship-free-prices.yaml"

# No wanted entry in the repo names a subject now (listing snapshots, the last
# one to, was promoted), so the probes that need one give this entry the two
# patterns that entry had, and the copy's report is regenerated to match.
sed -i.bak 's/subjectsLike: \[[^]]*\]/subjectsLike: ["events.nasdaq_trader.>", "events.edgar_ticker.>"]/' "$snap" && rm -f "$snap.bak"
"$work/data-register" -root "$copy" report >/dev/null 2>&1 || fail "report failed on the copy with subject patterns on a wanted entry"
reg >/dev/null 2>&1 || fail "the copy does not pass with subject patterns on a wanted entry"

keep "$snap"
sed -i.bak 's/- property: cost$/- property: costt/' "$snap" && rm -f "$snap.bak"
probe "a wanted entry without a cost label" "missing label cost"

keep "$snap"
printf '  - property: measure\n    value: { kind: table, target: public.x }\n' >>"$snap"
probe "a wanted entry carrying a measure" "label measure is not a wanted label"

keep "$snap"
printf 'servers:\n  - server: nats\n' >>"$snap"
probe "a wanted entry carrying a source declaration" "field servers not found"

keep "$snap"
sed -i.bak 's/^status: wanted/status: active/' "$snap" && rm -f "$snap.bak"
probe "a wanted entry with a collected status" 'status "active"'

keep "$norg"
sed -i.bak 's/^status: priced/status: wanted/' "$norg" && rm -f "$norg.bak"
probe "a priced cost on a wanted status" "status must be priced"

keep "$snap"
sed -i.bak 's/streams: \[\]/streams: ["EVENTS"]/' "$snap" && rm -f "$snap.bak"
probe "a wanted entry whose stream exists" "now exists as stream EVENTS"

keep "$snap"
sed -i.bak 's/tables: \[\]/tables: ["public.candles"]/' "$snap" && rm -f "$snap.bak"
probe "a wanted entry whose table exists" "now exists as table or view public.candles"

keep "$snap"
sed -i.bak 's/subjectsLike: \[[^]]*\]/subjectsLike: ["events.finnhub.*"]/' "$snap" && rm -f "$snap.bak"
probe "a wanted entry whose subject exists" "now exists as subject events.finnhub.headline"

keep "$snap"
sed -i.bak 's/^name: EDGAR_EARNINGS_DATES/name: EVENTS/' "$snap" && rm -f "$snap.bak"
probe "a wanted entry named like a collected contract" "now exists as contract EVENTS"

keep "$snap"
sed -i.bak 's/^  purpose: "Earnings release/  purpose: "Changed: earnings release/' "$snap" && rm -f "$snap.bak"
reaches "a wanted entry changed" "$report" "Changed: earnings release" yes

keep "$snap"
rm "$snap"
reaches "a wanted entry deleted" "$report" EDGAR_EARNINGS_DATES no

schema="$copy/docs/schema/market/public.price_daily.md"
keep "$schema"
sed -i.bak 's/Used for: the model.s labels/Used for: other things/' "$schema" && rm -f "$schema.bak"
reaches "a table comment changed" "$inventory" "other things" yes
keep "$schema"
sed -i.bak 's/Used for: the model.s labels/The labels/' "$schema" && rm -f "$schema.bak"
probe "a table whose comment does not say what it is for" 'does not start with "Used for: "'

# A second YAML document in a wanted file would be read by nothing.
keep "$snap"
printf -- '---\nservers:\n  - server: nats\n' >>"$snap"
probe "a second document in a wanted file" "more than one YAML document"

# renders NAME: after the change, report writes a new REPORT.md that says something else. Keeps the one before.
renders() {
  mv "$report" "$work/kept-report"
  "$work/data-register" -root "$copy" report >/dev/null 2>&1 || fail "$1: report failed"
  [ -s "$report" ] || fail "$1: report wrote no REPORT.md"
  ! cmp -s "$report" "$work/kept-report" || fail "$1: REPORT.md does not follow"
}
# stays NAME: the check must still pass (the entry is not held), then restore.
# The entry's words are in REPORT.md, so the report is regenerated for the
# probe and put back after it.
stays() {
  local out
  ! cmp -s "$kept" "$work/kept" || fail "$1: the probe changed nothing"
  renders "$1"
  out="$(reg 2>&1)" || fail "$1: check failed: $out"
  restore
  cp "$work/kept-report" "$report"
  reg >/dev/null 2>&1 || fail "$1: the copy does not pass after the probe was undone"
}
# A metric prefix is not a table, and a SQL table is not a subject.
keep "$snap"
sed -i.bak 's/tables: \[\]/tables: ["public.marketstore_"]/' "$snap" && rm -f "$snap.bak"
stays "a wanted table named like another contract's physical name"
keep "$snap"
sed -i.bak 's/subjectsLike: \[[^]]*\]/subjectsLike: ["public.events"]/' "$snap" && rm -f "$snap.bak"
stays "a wanted subject named like a SQL table"

nats="$copy/data-contracts/nats/events.yaml"
cp "$nats" "$work/kept-nats"
declare_subject() { # adds a subject object to the copy's EVENTS contract
  python3 -I - "$nats" "$1" <<'PY'
import sys
p, subj = sys.argv[1], sys.argv[2]
s = open(p).read()
assert "schema:\n" in s, "nothing to plant it in"
s = s.replace("schema:\n", "schema:\n  - name: " + subj + "\n    physicalName: " + subj + "\n    physicalType: subject\n    description: probe\n", 1)
open(p, "w").write(s)
PY
}

# refuses NAME REASON: report must say REASON and write neither page: it would omit a held dataset or list it as
# wanted, and the last pages stay.
refuses() {
  local before out
  before="$(pages)"
  if out="$("$work/data-register" -root "$copy" report 2>&1)"; then fail "$1: report wrote its pages"; fi
  grep -qF -- "$2" <<<"$out" || fail "$1: report failed without saying \"$2\": $out"
  [ "$before" = "$(pages)" ] || fail "$1: report changed a page"
}
# The wanted entry with the two listing patterns, unchanged, against a four-token subject and a
# three-token one declared by the collected EVENTS contract.
for subj in events.nasdaq_trader.snapshot.daily events.nasdaq_trader.listing events.edgar_ticker.latest.all events.nasdaq_trader.snapshot.\>; do
  declare_subject "$subj"
  if out="$(reg 2>&1)"; then fail "the wanted entry with listing patterns against $subj: check passed"; fi
  grep -qF -- "now exists as subject $subj" <<<"$out" || fail "the wanted entry with listing patterns against $subj: failed without saying so: $out"
  refuses "$subj promotes an entry" "now exists as subject $subj"
  cp "$work/kept-nats" "$nats"
done
reg >/dev/null 2>&1 || fail "the copy does not pass after the pattern probes"

# A routing wildcard that the stream accepts is no evidence that listing data
# arrived: declaring events.> in EVENTS leaves the entry wanted. The report
# changes with the contract, so it is regenerated for the probe and put back.
declare_subject 'events.>'
renders "a collected routing wildcard"
out="$(reg 2>&1)" || fail "a collected routing wildcard promoted a wanted entry: $out"
cp "$work/kept-nats" "$nats"
cp "$work/kept-report" "$copy/data-contracts/REPORT.md"
reg >/dev/null 2>&1 || fail "the copy does not pass after the routing-wildcard probe was undone"

keep "$copy/data-contracts/nats/events.yaml"
sed -i.bak 's/^status: active/statuz: active/' "$copy/data-contracts/nats/events.yaml" && rm -f "$copy/data-contracts/nats/events.yaml.bak"
refuses "a collected contract that does not load" "statuz"
probe "a collected contract with an unknown key" "statuz"
keep "$snap"
printf 'statuz: x\n' >>"$snap"
refuses "a wanted entry that does not load" "statuz"
probe "a wanted entry with an unknown key" "statuz"

# A malformed name in a wanted entry would match nothing, so it is refused.
keep "$snap"
sed -i.bak 's/streams: \[\]/streams: ["EVENTS "]/' "$snap" && rm -f "$snap.bak"
refuses "a wanted entry that does not validate" "appearsAs.streams"
probe "a wanted stream name with a trailing space" "appearsAs.streams"

# A second document or value in a repository file would be read by nothing.
keep "$copy/data-contracts/nats/events.yaml"
printf -- '---\nx: 1\n' >>"$copy/data-contracts/nats/events.yaml"
probe "a second document in a collected contract" "more than one YAML document"
keep "$cat_file"
printf '{}\n' >>"$cat_file"
probe "a second value in the chart catalog" "more than one JSON value"

# An index object in a database contract names no dataset: a wanted table
# called like it is still wanted. Two files change and the report with them.
candles="$copy/data-contracts/timescaledb/candles.yaml"
cp "$candles" "$work/kept-candles"
python3 -I - "$candles" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
assert "schema:\n" in s, "nothing to plant it in"
s = s.replace("schema:\n", "schema:\n  - name: zz_index\n    physicalName: public.zz_index\n    physicalType: index\n    description: probe\n", 1)
open(p, "w").write(s)
PY
keep "$snap"
sed -i.bak 's/tables: \[\]/tables: ["public.zz_index"]/' "$snap" && rm -f "$snap.bak"
! cmp -s "$kept" "$work/kept" || fail "a wanted table named like an index object: the probe changed nothing"
renders "a wanted table named like an index object"
out="$(reg 2>&1)" || fail "a wanted table named like an index object: check failed: $out"
restore
cp "$work/kept-candles" "$candles"
cp "$work/kept-report" "$copy/data-contracts/REPORT.md"
reg >/dev/null 2>&1 || fail "the copy does not pass after the index probe was undone"

echo "data-register test: ok"
