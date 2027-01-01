# shellcheck shell=bash disable=SC2034,SC2154,SC2164
# Tests: 030
echo "== every table and column the model reads has a comment, and docs/schema/market is what the migrations give (030)"
# tbls reads this database (docs/schema/tbls.yml). SCHEMA_PAGES_OUT=<dir>: the pages as they should be are
# written there when they differ, which is how they are made (CI uploads that directory from a failed run).
command -v tbls >/dev/null || fail "tbls is not installed: the schema pages are not checked (CI installs it; brew install k1LoW/tap/tbls)"
root="$(cd "$(dirname "$0")/../.." && pwd)"
tbls_in() ( # tbls_in <docs dir> <tbls arguments>: the real configuration over this database and that directory
  cd "$root"
  docs="$1"; shift
  python3 -I -c 'import sys, urllib.parse as u; print("postgres://%s:%s@%s:%s/%s?sslmode=disable" % (*(u.quote(x, safe="") for x in sys.argv[1:5]), sys.argv[5]))' \
    "${PGUSER:-postgres}" "${PGPASSWORD:-}" "${PGHOST:-localhost}" "${PGPORT:-5432}" "$db" >"$work/dsn"
  TBLS_DSN="$(cat "$work/dsn")" TBLS_DOC_PATH="$docs" tbls "$@" -c docs/schema/tbls.yml
)
# Everything rig_reader may read is in the configuration: a relation it gains later is documented too.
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
import sys, yaml
have, read = set(yaml.safe_load(open(sys.argv[1]))["include"]), set(sys.argv[2].split())
print(" ".join(sorted(read - have)) if read else "(no grants were read)")' "$root/docs/schema/tbls.yml" "$(rig_reads)"
}
[ -z "$(undocumented)" ] || fail "rig_reader reads relations docs/schema/tbls.yml does not list: $(undocumented)"
sql "GRANT SELECT (symbol) ON public.movers TO rig_reader"
[ "$(undocumented)" = public.movers ] || fail "a relation rig_reader reads without a page is not seen: '$(undocumented)'"
sql "REVOKE SELECT (symbol) ON public.movers FROM rig_reader"
out="$(tbls_in docs/schema/market lint 2>&1)" || fail "tbls lint: $out"
tbls_in "$work/pages" doc >/dev/null || fail "tbls doc failed"
# schema.json names the server's exact build, which a rebuilt image changes: left out, so only a schema change is drift.
python3 -I -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d.pop("driver"); open(p, "w").write(json.dumps(d, indent=1) + "\n")' "$work/pages/schema.json"
# One page a relation: a hypertable gets one, its chunks and the extension's own tables none, a view gets one.
want_pages="$(python3 -I -c 'import sys, yaml; print("\n".join(sorted(t + ".md" for t in yaml.safe_load(open(sys.argv[1]))["include"])))' "$root/docs/schema/tbls.yml")"
have_pages="$(cd "$work/pages" && find . -name '*.md' ! -name README.md | sed 's|^\./||' | LC_ALL=C sort)"
[ "$have_pages" = "$want_pages" ] || fail "tbls wrote other pages than the configuration lists: $(tr '\n' ' ' <<<"$have_pages")"
if ! out="$(tbls_in docs/schema/market diff 2>&1)" || ! diff -rq "$work/pages" "$root/docs/schema/market" >/dev/null 2>&1; then
  if [ -n "${SCHEMA_PAGES_OUT:-}" ]; then mkdir -p "$SCHEMA_PAGES_OUT" && cp -R "$work/pages/." "$SCHEMA_PAGES_OUT/"; fi
  fail "docs/schema/market is stale: replace it with the pages of this run (artifact schema-pages): $(head -c 2000 <<<"$out")"
fi
# Each check fires: a page edited by hand, a column and a table that lose their comment.
cp -R "$work/pages" "$work/pages-edited"
python3 -I -c 'import sys; p = sys.argv[1]; s = open(p).read(); assert "closing price" in s; open(p, "w").write(s.replace("closing price", "opening price", 1))' "$work/pages-edited/public.price_daily.md"
tbls_in "$work/pages" diff >/dev/null 2>&1 || fail "tbls diff fails on the pages it just wrote"
if tbls_in "$work/pages-edited" diff >/dev/null 2>&1; then fail "tbls diff passes on a page edited by hand"; fi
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
tbls_in docs/schema/market diff >/dev/null 2>&1 || fail "the comments were not put back"
