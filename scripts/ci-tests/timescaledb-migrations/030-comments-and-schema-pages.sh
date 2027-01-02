# shellcheck shell=bash disable=SC2034,SC2154,SC2164
# Tests: 030
echo "== every table and column the model reads has a comment, and docs/schema/market is what the migrations give (030)"
# tbls reads this database (docs/schema/tbls.yml). SCHEMA_PAGES_OUT=<dir>: the pages as they should be are
# written there when they differ, which is how they are made (CI uploads that directory from a failed run).
# tbls also writes an index, README.md, and schema.json: every table is in both, so Git keeps neither.
command -v tbls >/dev/null || fail "tbls is not installed: the schema pages are not checked (CI installs it; brew install k1LoW/tap/tbls)"
root="$(cd "$(dirname "$0")/../.." && pwd)"
tbls_in() ( # tbls_in <docs dir> <tbls arguments>: the real configuration over this database and that directory
  cd "$root"
  docs="$1"; shift
  python3 -I -c 'import sys, urllib.parse as u; print("postgres://%s:%s@%s:%s/%s?sslmode=disable" % (*(u.quote(x, safe="") for x in sys.argv[1:5]), sys.argv[5]))' \
    "${PGUSER:-postgres}" "${PGPASSWORD:-}" "${PGHOST:-localhost}" "${PGPORT:-5432}" "$db" >"$work/dsn"
  TBLS_DSN="$(cat "$work/dsn")" TBLS_DOC_PATH="$docs" tbls "$@" -c "$work/tbls.yml"
)
# Everything rig_reader may read has a page: a relation it gains later is documented too.
# Read through any privilege on it, one column's included.
rig_reads() {
  sql "SELECT string_agg(n.nspname || '.' || c.relname, ' ' ORDER BY n.nspname, c.relname) FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind IN ('r', 'v', 'm', 'p', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE '\\_timescaledb%' AND n.nspname NOT LIKE 'timescaledb\\_%'
      AND has_any_column_privilege('rig_reader', c.oid, 'SELECT')"
}
undocumented() {
  python3 -I -c '
import pathlib, sys
have, read = {p.stem for p in pathlib.Path(sys.argv[1]).glob("*.md")} - {"README"}, set(sys.argv[2].split())
print(" ".join(sorted(read - have)) if read else "(no grants were read)")' "$root/docs/schema/market" "$(rig_reads)"
}
# The tables tbls is asked for: those its configuration names, and all that rig_reader reads. Not those with a
# page: a page that is gone, or left over, must differ from what this run writes.
# They are added to the file's own text, so tbls still judges every line of it: a key that is there twice, say.
awk -v read="$(rig_reads)" '{ print } $0 == "include:" { lists++; n = split(read, t, " "); for (i = 1; i <= n; i++) print "  - " t[i] }
  END { exit !(lists == 1 && n > 0) }' "$root/docs/schema/tbls.yml" >"$work/tbls.yml" ||
  fail "docs/schema/tbls.yml has no line 'include:', or more than one, or no grants were read"
tbls_in "$work/pages" doc >/dev/null || fail "tbls doc failed"
# The pages Git keeps, and what this run says they are.
kept_pages() { diff -rq -x README.md -x schema.json "$1" "$root/docs/schema/market"; }
stale_pages() { # what is wrong
  if [ -n "${SCHEMA_PAGES_OUT:-}" ]; then
    mkdir -p "$SCHEMA_PAGES_OUT" && cp "$work"/pages/*.md "$SCHEMA_PAGES_OUT/" && rm -f "$SCHEMA_PAGES_OUT/README.md"
  fi
  fail "$1: replace docs/schema/market with the pages of this run (artifact schema-pages): $(kept_pages "$work/pages" | head -c 2000)"
}
[ -z "$(undocumented)" ] || stale_pages "rig_reader reads relations without a page in docs/schema/market: $(undocumented)"
sql "GRANT SELECT (symbol) ON public.movers TO rig_reader"
[ "$(undocumented)" = public.movers ] || fail "a relation rig_reader reads without a page is not seen: '$(undocumented)'"
sql "REVOKE SELECT (symbol) ON public.movers FROM rig_reader"
out="$(tbls_in docs/schema/market lint 2>&1)" || fail "tbls lint: $out"
# schema.json names the server's exact build, which a rebuilt image changes: left out, so only a schema change is drift.
python3 -I -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d.pop("driver"); open(p, "w").write(json.dumps(d, indent=1) + "\n")' "$work/pages/schema.json"
# One page a relation: a hypertable gets one, its chunks and the extension's own tables none, a view gets one.
want_pages="$(python3 -I -c 'import sys, yaml; print("\n".join(sorted(t + ".md" for t in yaml.safe_load(open(sys.argv[1]))["include"])))' "$work/tbls.yml")"
have_pages="$(cd "$work/pages" && find . -name '*.md' ! -name README.md | sed 's|^\./||' | LC_ALL=C sort)"
[ "$have_pages" = "$want_pages" ] || fail "tbls wrote other pages than the configuration lists (a table is listed once, and one that rig_reader reads not at all): $(tr '\n' ' ' <<<"$have_pages")"
kept_pages "$work/pages" >/dev/null || stale_pages "docs/schema/market is stale"
# The register takes what a table is for from its page: the page must say it as the comment does.
said_as_written() { # <pages dir>
  python3 -I -c '
import json, pathlib, sys
pages = pathlib.Path(sys.argv[1])
tables = json.load(open(pages / "schema.json"))["tables"]
assert tables, "no tables"
for t in tables:
    page = (pages / (t["name"] + ".md")).read_bytes().decode()
    got = page.split("\n\n## Description\n\n", 1)[1].split("\n", 1)[0].strip()
    if got != t["comment"].split("\n", 1)[0].strip():
        sys.exit("the page of %s says %r, its comment %r" % (t["name"], got, t["comment"]))' "$1"
}
said_as_written "$work/pages" || fail "a page does not say what its table is for as the comment does"
held="$(sql "SELECT quote_literal(obj_description('public.price_daily'::regclass))")"
sql "COMMENT ON TABLE public.price_daily IS E'Used for: one\\rtwo.'"
tbls_in "$work/pages-cut" doc >/dev/null || fail "tbls doc failed on a comment with a carriage return"
if out="$(said_as_written "$work/pages-cut" 2>&1)"; then fail "a comment the page cuts short passes"; fi
grep -q 'the page of public.price_daily says' <<<"$out" || fail "a comment the page cuts short: refused for another reason: $out"
sql "COMMENT ON TABLE public.price_daily IS $held"
# Each check fires: a page edited by hand, a column and a table that lose their comment.
cp -R "$work/pages" "$work/pages-edited"
python3 -I -c 'import sys; p = sys.argv[1]; s = open(p).read(); assert "closing price" in s; open(p, "w").write(s.replace("closing price", "opening price", 1))' "$work/pages-edited/public.price_daily.md"
tbls_in "$work/pages" diff >/dev/null 2>&1 || fail "tbls diff fails on the pages it just wrote"
if tbls_in "$work/pages-edited" diff >/dev/null 2>&1; then fail "tbls diff passes on a page edited by hand"; fi
differs() {
  local rc=0
  kept_pages "$1" >/dev/null || rc=$?
  [ "$rc" = 1 ]
} # 2 is a diff that could not run
differs "$work/pages-edited" || fail "the comparison passes on a page edited by hand, or cannot run"
rm "$work/pages-edited/public.price_daily.md"
differs "$work/pages-edited" || fail "the comparison passes without a page, or cannot run"
for what in "COLUMN public.price_daily.close" "TABLE public.price_daily" "COLUMN public.listing_snapshots_latest.cik"; do
  case "$what" in
    TABLE*) held="$(sql "SELECT quote_literal(obj_description('public.price_daily'::regclass))")" ;;
    *)
      rel="${what#COLUMN }"
      held="$(sql "SELECT quote_literal(col_description(attrelid, attnum)) FROM pg_attribute WHERE attrelid = '${rel%.*}'::regclass AND attname = '${rel##*.}'")"
      ;;
  esac
  sql "COMMENT ON $what IS NULL"
  if tbls_in docs/schema/market lint >/dev/null 2>&1; then fail "tbls lint passes without the comment on $what"; fi
  sql "COMMENT ON $what IS $held"
done
tbls_in "$work/pages" diff >/dev/null 2>&1 || fail "the comments were not put back"
