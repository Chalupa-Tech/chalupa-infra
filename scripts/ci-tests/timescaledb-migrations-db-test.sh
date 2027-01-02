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
set -euo pipefail

chart="$(cd "$(dirname "$0")/../.." && pwd)/k8s/apps/schwab/timescaledb"
work="$(mktemp -d "${TMPDIR:-/tmp}/tsdb-db-test.XXXXXX")"
fail() {
  echo "FAIL: $*" >&2; exit 1
}
# A uniquely named scratch database: this script never touches `market` or any
# other existing database, even when pointed at a real server by mistake.
# 001 and 002 are baselinable; every later migration simply applies. Counts below follow the file set.
all="$(ls "$chart"/migrations/*.sql | wc -l | tr -d " ")"
db="migtest_$$_$(date +%s)"
sql() { psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "$1"; }
migrate() { MIGRATIONS_DIR="${1:-$chart/migrations}" PGDATABASE="$db" CONNECT_WAIT=30 bash "$chart/files/migrate.sh"; }
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d postgres -c "CREATE DATABASE $db TEMPLATE template0" # template1 may already carry the extension
roles_made=0
# The restricted-schema section's own roles (migration 021's fixture).
rt_roles="rt_reader, rt_writer, rt_outsider, rtest_owner, rtest2_owner, rt_ref_ra, rt_ref_rw, rt_grp, rtest3_owner, rtest4_owner, rt_outw"
cleanup() {
  psql --no-psqlrc -q -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null 2>&1 || true
  if [ "$roles_made" = 1 ]; then
    psql --no-psqlrc -q -d postgres -c "DROP ROLE IF EXISTS marketstore, grafana, papertrader" >/dev/null 2>&1 || true
    psql --no-psqlrc -q -d postgres -c "DROP ROLE IF EXISTS $rt_roles" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# Roles are cluster-wide: refuse a server that already has them, and drop only the ones this run made.
# The list is the one cleanup drops, so a role checked here is the only kind cleanup can remove.
[ "$(psql --no-psqlrc -Atq -d postgres -c "SELECT count(*) FROM pg_roles WHERE rolname = ANY (string_to_array('marketstore, grafana, papertrader, $rt_roles', ', '))")" = 0 ] ||
  fail "this server already has marketstore/grafana/papertrader or restricted-test roles; use a disposable instance"
roles_made=1

# Bootstrap exactly as CloudNativePG runs it at initdb: the rendered Cluster's
# postInitTemplateSQL, then postInitApplicationSQL, then its secretRefs and
# configMapRefs, each resolved to the chart object that defines it. The roles
# Secret comes from an ExternalSecret template: its passwords become test values.
# A bootstrap form this script does not apply fails, so nothing is skipped silently.
helm template t "$chart" >"$work/render.yaml"

# The chart's image must be the one this repo builds and this test runs: the
# Gitea cnpg-timescaledb repo, tagged <PostgreSQL minor>-ts<TSDB_VERSION>-<distro>
# from the Dockerfile as build-cnpg-timescaledb.yml tags it, pinned by digest.
dockerfile="$chart/../../../../base-images/cnpg-timescaledb/Dockerfile"
image="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
print([d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "Cluster"][0]["spec"]["imageName"])')"
[[ "$image" =~ @sha256:[0-9a-f]{64}$ ]] || fail "the chart's imageName $image is not pinned by digest"
image_distro="${image%@*}"
image_distro="${image_distro##*-}"
case "$image_distro" in bookworm | trixie) ;; *) fail "the chart's imageName $image names no bookworm or trixie build" ;; esac
image_pg="$(sed -nE "s/^ARG BASE_${image_distro}=[^:]+:([0-9]+\.[0-9]+)-.*/\1/p" "$dockerfile")"
image_ts="$(sed -nE 's/^ARG TSDB_VERSION=([0-9.]+)$/\1/p' "$dockerfile")"
want="gitea.tailbecff0.ts.net/chalupa-tech/cnpg-timescaledb:${image_pg}-ts${image_ts}-${image_distro}"
[ "${image%@*}" = "$want" ] || fail "the chart's imageName is ${image%@*}; this repo builds $want"
# The leg that runs the chart's version runs the chart's distro.
if [ -z "${TSDB_UPDATE:-}${TSDB_BOOTSTRAP_AT_DEFAULT:-}" ] && [ -n "${DISTRO:-}" ]; then
  [ "$DISTRO" = "$image_distro" ] || fail "this leg built $DISTRO; the chart runs $image_distro"
fi
echo "== the chart runs $image"
RENDER="$work/render.yaml" OUT="$work/boot" python3 -I - <<'PY'
import os, re, sys, yaml
docs = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d]
def one(kind, name):
    m = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    if len(m) != 1:
        sys.exit(f"{len(m)} {kind} named {name} in the render")
    return m[0]
clusters = [d for d in docs if d["kind"] == "Cluster"]
if len(clusters) != 1:
    sys.exit(f"{len(clusters)} Cluster objects in the render")
initdb = clusters[0]["spec"]["bootstrap"]["initdb"]
# CloudNativePG grants inRoles after initdb and after every migration, so a predefined read-all role
# there would undo 022 whatever the database tests show.
for role in (clusters[0]["spec"].get("managed") or {}).get("roles") or []:
    bad = {"pg_read_all_data", "pg_write_all_data"} & set(role.get("inRoles") or [])
    if bad:
        sys.exit(f"managed role {role['name']} has inRoles {sorted(bad)}")
# An owner of postgres must take the superuser's Secret: CloudNativePG sets the owner's password from
# the initdb Secret after the superuser's on every start, so two Secrets for one role leave postgres
# on the wrong one after a restart.
if initdb.get("owner") == "postgres" and (initdb.get("secret") or {}).get("name") != "timescaledb-superuser":
    sys.exit("initdb owner is postgres but initdb.secret is not timescaledb-superuser")
handled = {"database", "owner", "secret", "postInitTemplateSQL", "postInitApplicationSQL", "postInitApplicationSQLRefs"}
if set(initdb) - handled:
    sys.exit(f"initdb keys this script does not apply: {sorted(set(initdb) - handled)}")
refs = initdb.get("postInitApplicationSQLRefs") or {}
if set(refs) - {"secretRefs", "configMapRefs"}:
    sys.exit(f"postInitApplicationSQLRefs keys this script does not apply: {sorted(refs)}")
steps = list(initdb.get("postInitTemplateSQL") or []) + list(initdb.get("postInitApplicationSQL") or [])
for r in refs.get("secretRefs") or []:
    es = one("ExternalSecret", r["name"])
    tmpl = es["spec"]["target"]["template"]["data"][r["key"]]
    # Only the two forms the chart uses are rendered, strictly: an assignment
    # from a key the ExternalSecret declares, and a use of an assigned name.
    # Any other template expression fails (External Secrets would render it).
    declared = {d["secretKey"] for d in es["spec"].get("data") or []}
    assign = re.compile(r"""\{\{- \$(\w+) := \.(\w+) \| replace "'" "''" -\}\}\n?""")
    assigned = {}
    for m in assign.finditer(tmpl):
        if m.group(2) not in declared:
            sys.exit(f"secret {r['name']}/{r['key']}: template reads .{m.group(2)}, which spec.data does not declare")
        assigned[m.group(1)] = m.group(2)
    sql = assign.sub("", tmpl)
    def use(m):
        if m.group(1) not in assigned:
            sys.exit(f"secret {r['name']}/{r['key']}: template uses ${m.group(1)}, never assigned")
        return "ci-test"
    sql = re.sub(r"\{\{ \$(\w+) \}\}", use, sql)
    if "{{" in sql or "}}" in sql:
        sys.exit(f"secret {r['name']}/{r['key']}: a template expression this script does not render")
    steps.append(sql)
for r in refs.get("configMapRefs") or []:
    steps.append(one("ConfigMap", r["name"])["data"][r["key"]])
os.makedirs(os.environ["OUT"])
for i, sql in enumerate(steps):
    open(os.path.join(os.environ["OUT"], f"{i:02d}.sql"), "w").write(sql + "\n")
# The server must preload what the Cluster preloads (checked below).
preload = (clusters[0]["spec"].get("postgresql") or {}).get("shared_preload_libraries") or []
open(os.path.join(os.environ["OUT"], "preload"), "w").write(",".join(preload))
PY
# The server runs what the live cluster runs: the Cluster's preload list, and
# the C collation and character classification every live database has.
[ "$(sql "SELECT replace(current_setting('shared_preload_libraries'), ' ', '')")" = "$(cat "$work/boot/preload")" ] ||
  fail "the server preloads '$(sql "SHOW shared_preload_libraries")', the Cluster '$(cat "$work/boot/preload")'"
[ "$(sql "SELECT datcollate || '/' || datctype FROM pg_database WHERE datname = current_database()")" = "C/C" ] ||
  fail "the test database is not C/C, as every live database is"
# TSDB_BOOTSTRAP_AT_DEFAULT=1: a fresh cluster on an image that no longer has
# the chart's version (trixie starts at 2.21.4) bootstraps at the image's own
# default version; the bootstrap's one CREATE EXTENSION names that instead.
if [ -n "${TSDB_BOOTSTRAP_AT_DEFAULT:-}" ]; then
  [ -z "${TSDB_UPDATE:-}" ] || fail "TSDB_BOOTSTRAP_AT_DEFAULT and TSDB_UPDATE are two different legs"
  default="$(sql "SELECT default_version FROM pg_available_extensions WHERE name = 'timescaledb'")"
  [ "$(grep -l "CREATE EXTENSION IF NOT EXISTS timescaledb VERSION '" "$work"/boot/*.sql | wc -l | tr -d ' ')" = 1 ] ||
    fail "the bootstrap does not create timescaledb at a named version in exactly one step"
  sed -i.bak -E "s/(CREATE EXTENSION IF NOT EXISTS timescaledb VERSION ')[^']+'/\1$default'/" "$work"/boot/*.sql
  rm -f "$work"/boot/*.bak
fi
# The test runs files/migrate.sh over migrations/*.sql from the checkout; that is
# only the deployed path if the rendered PostSync Job runs exactly that: one hook
# Job, one container, command bash /scripts/migrate.sh, no args or init containers,
# and its two ConfigMaps hold the same files byte for byte. Anything else fails here.
RENDER="$work/render.yaml" CHART="$chart" python3 -I - <<'PY'
import glob, os, sys, yaml
docs = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d]
hooks = [d for d in docs if (d.get("metadata", {}).get("annotations") or {}).get("argocd.argoproj.io/hook")
         or (d.get("metadata", {}).get("annotations") or {}).get("helm.sh/hook")]
jobs = [d for d in docs if d["kind"] in ("Job", "CronJob")]
if len(hooks) != 1 or hooks != jobs or hooks[0]["kind"] != "Job" or hooks[0]["spec"].get("suspend"):
    sys.exit(f"expected exactly one hook, the migration Job; found hooks {[d['kind'] + '/' + d['metadata']['name'] for d in hooks]} and jobs {[d['metadata']['name'] for d in jobs]}")
spec = hooks[0]["spec"]["template"]["spec"]
cs = spec.get("containers") or []
if spec.get("initContainers") or len(cs) != 1 or cs[0].get("command") != ["bash", "/scripts/migrate.sh"] or cs[0].get("args"):
    sys.exit("the migration Job does not run exactly: bash /scripts/migrate.sh")
env = {e["name"]: e.get("value") for e in cs[0].get("env") or []}
mounts = {m["mountPath"]: m["name"] for m in cs[0].get("volumeMounts") or []}
vols = {v["name"]: (v.get("configMap") or {}).get("name") for v in spec.get("volumes") or []}
if env.get("MIGRATIONS_DIR") != "/migrations" or set(mounts) != {"/scripts", "/migrations"}:
    sys.exit("the migration Job's mounts or MIGRATIONS_DIR differ from what this test runs")
cms = {d["metadata"]["name"]: d.get("data") or {} for d in docs if d["kind"] == "ConfigMap"}
chart = os.environ["CHART"]
want_mig = {os.path.basename(f): open(f).read() for f in glob.glob(os.path.join(chart, "migrations", "*.sql"))}
if cms.get(vols.get(mounts["/migrations"])) != want_mig:
    sys.exit("the Job's migrations ConfigMap differs from migrations/*.sql")
if cms.get(vols.get(mounts["/scripts"])) != {"migrate.sh": open(os.path.join(chart, "files", "migrate.sh")).read()}:
    sys.exit("the Job's script ConfigMap differs from files/migrate.sh")
PY

for f in "$work"/boot/*.sql; do
  psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" -f "$f" >/dev/null || fail "bootstrap step $(basename "$f")"
done
[ "$(sql "SELECT count(*) FROM pg_extension WHERE extname = 'timescaledb'")" = 1 ] || fail "bootstrap did not install timescaledb"
# Before any migration: no login holds read-all from the bootstrap, and both services can already work on
# what the bootstrap created (a rebuilt cluster serves them before the migration Job runs).
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid WHERE g.rolname IN ('pg_read_all_data', 'pg_write_all_data')")" = 0 ] ||
  fail "the bootstrap grants a predefined read-all or write-all role"
# One privilege per call: has_table_privilege reads 'SELECT, INSERT' as either, not both.
[ "$(sql "SELECT has_table_privilege('grafana', 'public.quotes', 'SELECT') AND has_schema_privilege('grafana', 'public', 'USAGE')
            AND has_table_privilege('marketstore', 'public.quotes', 'SELECT') AND has_table_privilege('marketstore', 'public.quotes', 'INSERT')
            AND has_table_privilege('marketstore', 'public.quotes', 'UPDATE') AND has_table_privilege('marketstore', 'public.quotes', 'DELETE')
            AND has_schema_privilege('marketstore', 'public', 'USAGE')")" = t ] ||
  fail "after the bootstrap alone, grafana cannot read quotes or marketstore cannot write them"
# A table papertrader makes before the migration Job (EnsureSchema at startup) is read by grafana too.
sql "SET ROLE papertrader; CREATE TABLE public.rt_pt_boot (id bigserial PRIMARY KEY)"
[ "$(sql "SELECT has_table_privilege('grafana', 'public.rt_pt_boot', 'SELECT') AND has_sequence_privilege('grafana', 'public.rt_pt_boot_id_seq', 'SELECT')
            AND has_table_privilege('marketstore', 'public.rt_pt_boot', 'INSERT') AND has_sequence_privilege('marketstore', 'public.rt_pt_boot_id_seq', 'UPDATE')")" = t ] ||
  fail "after the bootstrap alone, a table papertrader makes is not reached by grafana and marketstore"
sql "DROP TABLE public.rt_pt_boot"

echo "== fresh cluster: both migrations run"
out="$(migrate)" || fail "first run: $out"
# 049's job starts by itself within seconds: paused, so that only its own section runs it.
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'price_fingerprints_fill'" >/dev/null
[ "$(grep -c '^applied$' <<<"$out")" -eq "$all" ] || fail "expected $all applied: $out"
[ "$(sql "SELECT count(*) FROM pg_views WHERE schemaname='public' AND viewname LIKE 'candle\_%'")" = 6 ] || fail "six views"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name LIKE 'merge\_quote\_candles%' AND scheduled")" = 3 ] || fail "three scheduled jobs"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE NOT baseline")" = "$all" ] || fail "ledger rows"

installed="$(sql "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")"
target="$(sql "SELECT default_version FROM pg_available_extensions WHERE name = 'timescaledb'")"
# The image's default is the version its Dockerfile installs, read from there,
# not from the image under test.
built="$(sed -nE "s/^ARG TSDB_VERSION=([0-9]+\.[0-9]+\.[0-9]+)$/\1/p" "$chart/../../../../base-images/cnpg-timescaledb/Dockerfile")"
if [ -n "${TSDB_UPDATE:-}${TSDB_BOOTSTRAP_AT_DEFAULT:-}" ]; then
  [ "$target" = "$built" ] || fail "the server's default TimescaleDB is $target; base-images/cnpg-timescaledb/Dockerfile installs '$built'"
fi
# The version the committed catalog names: the chart's bootstrap version.
chart_version="$(sed -nE "s/.*CREATE EXTENSION IF NOT EXISTS timescaledb VERSION '([^']+)'.*/\1/p" "$work/render.yaml")"
[ -n "$chart_version" ] || fail "no CREATE EXTENSION ... VERSION in the rendered chart"
if [ -n "${TSDB_BOOTSTRAP_AT_DEFAULT:-}" ]; then
  [ "$installed" = "$target" ] || fail "bootstrapped at $installed, not the image default $target"
  [ "$chart_version" != "$target" ] || fail "the chart already bootstraps at $target; this leg tests nothing the installed-version leg does not"
elif [ "$installed" != "$chart_version" ]; then
  fail "bootstrapped at $installed, not the chart's $chart_version"
fi
if [ -n "${TSDB_UPDATE:-}" ]; then
  [ -z "${OUT:-}" ] || fail "OUT writes the catalog at the installed version; run it without TSDB_UPDATE"
  # Nothing to update would pass every check below and test no update.
  [ "$installed" != "$target" ] || fail "the server's default version is the installed $installed: nothing to update"
  echo "== the extension updates from $installed to $target, after every migration ran at $installed"
  # The update's own session, the statement its first (the loader refuses an
  # update in a session that has already loaded the old library).
  psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" -c "ALTER EXTENSION timescaledb UPDATE TO '$target'" || fail "ALTER EXTENSION UPDATE TO $target"
  [ "$(sql "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'")" = "$target" ] || fail "the extension is not at $target after the update"
fi

# The catalog the chart produces, compared with the committed copy that the
# dataset register's check reads (data-contracts/schema-catalog.json). Same
# relation filter as the register's collector. Taken here, before this script
# starts changing the database. OUT=<path> writes it instead of comparing.
echo "== schema catalog matches data-contracts/schema-catalog.json"
catalog="$(cd "$(dirname "$0")/../.." && pwd)/data-contracts/schema-catalog.json"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/catalog.json" <<'SQL'
SET search_path = pg_catalog;
SET intervalstyle = 'postgres';
SELECT jsonb_pretty(jsonb_build_object(
  'source', 'k8s/apps/schwab/timescaledb bootstrap SQL and migrations on a fresh database: scripts/ci-tests/timescaledb-migrations-db-test.sh',
  'timescaledb', (SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'),
  'relations', (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'name', n.nspname || '.' || c.relname,
             'kind', CASE WHEN h.hypertable_name IS NOT NULL THEN 'hypertable'
                          WHEN a.view_name IS NOT NULL THEN 'cagg'
                          WHEN c.relkind = 'v' THEN 'view'
                          WHEN c.relkind = 'm' THEN 'matview'
                          WHEN c.relkind = 'f' THEN 'foreign'
                          ELSE 'table' END)
           ORDER BY n.nspname, c.relname), '[]'::jsonb)
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN timescaledb_information.hypertables h ON h.hypertable_schema = n.nspname AND h.hypertable_name = c.relname
    LEFT JOIN timescaledb_information.continuous_aggregates a ON a.view_schema = n.nspname AND a.view_name = c.relname
    -- TimescaleDB's own schemas by name; a user schema with a similar name is included.
    WHERE c.relkind IN ('r', 'v', 'm', 'p', 'f')
      AND n.nspname NOT IN ('information_schema', 'timescaledb_information', 'timescaledb_experimental')
      AND n.nspname !~ '^(pg_|_timescaledb_)'),
  'policies', (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             -- a refresh job's table is its continuous aggregate, by whichever
             -- of its two names this version's view gives
             'table', t.name,
             'policy', CASE j.proc_name WHEN 'policy_retention' THEN 'retention' WHEN 'policy_compression' THEN 'compression' ELSE 'refresh' END,
             -- the config key that defines the policy: data age or creation
             -- age; a refresh policy has a row for each end of its window
             'setting', k.setting,
             -- PostgreSQL's canonical text of the interval, by the same rule
             -- as the register's live read: a string that is an interval, or
             -- null for a setting that is null (an open end of a refresh
             -- window). A setting that is missing, a number or no interval is
             -- said in words, which the register refuses as an interval
             'interval', CASE WHEN jsonb_typeof(j.config -> k.setting) = 'null' THEN NULL
                              WHEN jsonb_typeof(j.config -> k.setting) = 'string' AND pg_input_is_valid(j.config ->> k.setting, 'interval')
                              THEN ((j.config ->> k.setting)::interval)::text
                              ELSE 'not an interval: ' || coalesce(jsonb_typeof(j.config -> k.setting), 'missing') END,
             -- paused by either of the two ways the live read knows
             'scheduled', j.scheduled AND coalesce(j.next_start <> 'infinity'::timestamptz, true))
           ORDER BY t.name, j.proc_name, k.setting), '[]'::jsonb)
    FROM timescaledb_information.jobs j
    LEFT JOIN timescaledb_information.continuous_aggregates a
           ON a.materialization_hypertable_schema = j.hypertable_schema AND a.materialization_hypertable_name = j.hypertable_name
    CROSS JOIN LATERAL (SELECT coalesce(a.view_schema || '.' || a.view_name, j.hypertable_schema || '.' || j.hypertable_name) AS name) t
    -- the one defining key; null when there is none or more than one, and
    -- the register refuses a catalog with a null setting
    CROSS JOIN LATERAL (
             SELECT CASE WHEN count(*) = 1 THEN min(key) END AS setting
             FROM unnest(array['drop_after', 'drop_created_before', 'compress_after', 'compress_created_before']) AS key
             WHERE j.config ? key AND j.proc_name <> 'policy_refresh_continuous_aggregate'
             HAVING j.proc_name <> 'policy_refresh_continuous_aggregate'
             UNION ALL
             SELECT key FROM unnest(array['start_offset', 'end_offset']) AS key
             WHERE j.proc_name = 'policy_refresh_continuous_aggregate') k
    WHERE j.proc_schema = '_timescaledb_functions'
      AND j.proc_name IN ('policy_retention', 'policy_compression', 'policy_refresh_continuous_aggregate'))));
SQL
norm() { python3 -I -c 'import json, sys; json.dump(json.load(open(sys.argv[1])), sys.stdout, indent=2, sort_keys=True); print()' "$1"; }
norm "$work/catalog.json" >"$work/catalog.norm.json"
if [ -n "${TSDB_UPDATE:-}${TSDB_BOOTSTRAP_AT_DEFAULT:-}" ]; then
  [ -z "${OUT:-}" ] || fail "OUT writes the catalog at the chart's version; run it without TSDB_UPDATE or TSDB_BOOTSTRAP_AT_DEFAULT"
  # The committed catalog is the chart version's: on the other version every
  # relation and policy must be the same, and only the version differs.
  python3 -I -c 'import json, sys; c = json.load(open(sys.argv[1])); assert c["timescaledb"] == sys.argv[2], "the committed catalog names " + c["timescaledb"] + ", the chart bootstraps " + sys.argv[2]; c["timescaledb"] = sys.argv[3]; json.dump(c, open(sys.argv[4], "w"))' \
    "$catalog" "$chart_version" "$target" "$work/catalog.committed.json" || fail "the committed catalog is not the chart version's"
  catalog="$work/catalog.committed.json"
  norm "$catalog" >"$work/catalog.committed.norm.json"
  catalog="$work/catalog.committed.norm.json"
fi
if [ -n "${OUT:-}" ]; then
  cp "$work/catalog.norm.json" "$OUT"
  echo "wrote $OUT"
elif ! diff -u "$catalog" "$work/catalog.norm.json"; then
  echo "--- the catalog this chart produces:"
  cat "$work/catalog.norm.json"
  fail "data-contracts/schema-catalog.json is stale: replace it with the catalog above (or run this script with OUT=data-contracts/schema-catalog.json)"
fi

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

echo "== fresh cluster: no retention job on quotes, movers, orders or transactions (017)"
kept="'quotes', 'movers', 'orders', 'transactions'"
retention() { sql "SELECT coalesce(string_agg(hypertable_name || '=' || (config->>'drop_after'), ',' ORDER BY hypertable_name), '') FROM timescaledb_information.jobs WHERE proc_name = 'policy_retention' AND hypertable_name IN ($kept)"; }
[ "$(retention)" = "" ] || fail "fresh cluster has retention jobs: $(retention)"
python3 -I -c 'import json, sys; sys.exit(any(p["policy"] == "retention" and p["table"] in ("public.quotes", "public.movers", "public.orders", "public.transactions") for p in json.load(open(sys.argv[1]))["policies"]))' "$work/catalog.norm.json" ||
  fail "the schema catalog shows a retention policy on a kept table"

echo "== second run skips"
out="$(migrate)" || fail "second run: $out"
[ "$(grep -c 'already applied' <<<"$out")" -eq "$all" ] || fail "expected $all skips: $out"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name LIKE 'merge\_quote\_candles%'")" = 3 ] || fail "jobs duplicated"

echo "== quotes compresses after 7 days; candles after 30"
policy() { sql "SELECT coalesce(string_agg(config->>'compress_after', ','), '') FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' AND hypertable_name = '$1'"; }
segmentby() { sql "SELECT coalesce(string_agg(attname, ',' ORDER BY segmentby_column_index), '') FROM timescaledb_information.compression_settings WHERE hypertable_name = '$1' AND segmentby_column_index IS NOT NULL"; }
[ "$(policy quotes)" = "7 days" ] || fail "quotes policy: $(policy quotes)"
[ "$(segmentby quotes)" = symbol ] || fail "quotes segmentby: $(segmentby quotes)"
orderby() { sql "SELECT string_agg(attname || ':' || orderby_asc, ',' ORDER BY orderby_column_index) FROM timescaledb_information.compression_settings WHERE hypertable_name = '$1' AND orderby_column_index IS NOT NULL"; }
[ "$(policy candles)" = "30 days" ] || fail "candles policy: $(policy candles)"
[ "$(segmentby candles)" = "symbol,frequency" ] || fail "candles segmentby: $(segmentby candles)"
[ "$(orderby candles)" = "time:false" ] || fail "candles orderby: $(orderby candles)"

echo "== upgrading the live shape: quotes and candles compression on with no segmentby and no policy"
sql "SELECT remove_compression_policy('quotes')" >/dev/null
sql "ALTER TABLE quotes SET (timescaledb.compress = false)"
# Left unnamed, 2.19.3 picks a segmentby itself; live quotes has none.
sql "ALTER TABLE quotes SET (timescaledb.compress, timescaledb.compress_segmentby = '')"
[ "$(policy quotes)$(segmentby quotes)" = "" ] || fail "fixture: quotes still has $(policy quotes) $(segmentby quotes)"
sql "SELECT remove_compression_policy('candles')" >/dev/null
sql "ALTER TABLE candles SET (timescaledb.compress = false)"
sql "ALTER TABLE candles SET (timescaledb.compress, timescaledb.compress_segmentby = '')"
[ "$(policy candles)$(segmentby candles)" = "" ] || fail "fixture: candles still has $(policy candles) $(segmentby candles)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) >= '006'"
out="$(migrate)" || fail "upgrade run: $out"
[ "$(grep -c '^applied$' <<<"$out")" -eq "$((all - 5))" ] || fail "expected 006 onwards to apply: $out"
[ "$(policy quotes)" = "7 days" ] || fail "upgraded quotes policy: $(policy quotes)"
[ "$(segmentby quotes)" = symbol ] || fail "upgraded quotes segmentby: $(segmentby quotes)"
[ "$(policy candles)" = "30 days" ] || fail "upgraded candles policy: $(policy candles)"
[ "$(segmentby candles)" = "symbol,frequency" ] || fail "upgraded candles segmentby: $(segmentby candles)"
[ "$(orderby candles)" = "time:false" ] || fail "upgraded candles orderby: $(orderby candles)"
[ "$(sql "SELECT attname || ':' || orderby_asc FROM timescaledb_information.compression_settings WHERE hypertable_name = 'quotes' AND orderby_column_index IS NOT NULL")" = "time:false" ] || fail "upgraded quotes orderby"

echo "== merge jobs write new and changed candles, and leave unchanged rows alone"
# Two quotes in one finished 5-minute bucket, two hours back, so all three functions see it.
# The bucket is fixed once: now() in each statement could cross a boundary between them.
bucket="TIMESTAMPTZ '$(sql "SELECT date_bin('5 minutes', now() - INTERVAL '2 hours', TIMESTAMPTZ '2000-01-01')")'"
sql "INSERT INTO quotes (time, symbol, price, volume, source) VALUES ($bucket + INTERVAL '10 seconds', 'TST', 10, 100, 't'), ($bucket + INTERVAL '20 seconds', 'TST', 11, 150, 't')"
merge() { for f in merge_quote_candles merge_quote_candles_1h merge_quote_candles_1d; do sql "SELECT public.$f(0, NULL)" >/dev/null; done; }
# A background refresh may already have materialised the bucket, so refresh after every insert.
refresh() { for v in candles_from_quotes candles_1h candles_1d; do sql "CALL refresh_continuous_aggregate('$v', now() - INTERVAL '10 days', now())" >/dev/null; done; }
versions() { sql "SELECT string_agg(frequency || ':' || xmin::text || ':' || xmax::text, ' ' ORDER BY frequency, time) FROM candles WHERE symbol = 'TST'"; }
refresh
merge
[ "$(sql "SELECT string_agg(frequency, ',' ORDER BY frequency) FROM candles WHERE symbol = 'TST' AND source = 'quote' AND high = 11 AND volume = 50")" = "1d,1h,5m" ] || fail "first merge: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"
before="$(versions)"
merge
[ "$(versions)" = "$before" ] || fail "an unchanged candle was rewritten or locked: $before -> $(versions)"
sql "INSERT INTO quotes (time, symbol, price, volume, source) VALUES ($bucket + INTERVAL '30 seconds', 'TST', 12, 175, 't')"
refresh
merge
matching() { sql "SELECT count(*) FROM candles WHERE symbol = 'TST' AND source = 'quote' AND open = 10 AND high = 12 AND low = 10 AND close = 12 AND volume = $1"; }
[ "$(matching 75)" = 3 ] || fail "a changed candle was not updated: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"
# Same prices, more volume: only the volume differs.
sql "INSERT INTO quotes (time, symbol, price, volume, source) VALUES ($bucket + INTERVAL '40 seconds', 'TST', 12, 200, 't')"
refresh
merge
[ "$(matching 100)" = 3 ] || fail "a volume-only change was not written: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"
sql "UPDATE candles SET volume = NULL WHERE symbol = 'TST'"
merge
[ "$(matching 100)" = 3 ] || fail "a NULL stored value was not replaced: $(sql "SELECT * FROM candles WHERE symbol = 'TST'")"

echo "== the live-account tables: key, compression, grants, and a redelivered row inserts nothing"
[ "$(policy position_snapshots)" = "7 days" ] || fail "position_snapshots policy: $(policy position_snapshots)"
[ "$(segmentby position_snapshots)" = "source,symbol" ] || fail "position_snapshots segmentby: $(segmentby position_snapshots)"
[ "$(sql "SELECT count(*) FROM timescaledb_information.hypertables WHERE hypertable_name IN ('account_snapshots', 'order_status_history', 'account_message_rejects')")" = 0 ] || fail "plain tables became hypertables"
pos="INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES (date_trunc('day', now()) - INTERVAL '40 days', 's', 'stream', now(), 0, 'TST') ON CONFLICT (source, time, item) DO NOTHING"
sql "SET ROLE marketstore; $pos"
sql "SELECT compress_chunk(c) FROM show_chunks('position_snapshots') c" >/dev/null
sql "SET ROLE marketstore; $pos"
[ "$(sql "SELECT count(*) FROM position_snapshots")" = 1 ] || fail "a redelivered position row was duplicated in a compressed chunk"
sql "SET ROLE marketstore; INSERT INTO account_snapshots (time, source, origin, received_at) VALUES (now(), 's', 'stream', now()); INSERT INTO order_status_history (source, order_id, observed_at, origin, received_at) VALUES ('s', 1, now(), 'stream', now())"
sql "SET ROLE marketstore; INSERT INTO account_message_rejects (stream_time, stream_seq, subject, reason, body, received_at) VALUES (now(), 1, 'market.account', 'decode', '\\x00ff', now())"
for t in account_snapshots position_snapshots order_status_history account_message_rejects; do
  [ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT count(*) FROM $t" | tail -n 1)" = 1 ] || fail "grafana_schwab_ddowell cannot read $t"
done

echo "== a lost ledger re-runs 009 beside a writer holding an open insert"
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" -c "BEGIN; SET ROLE marketstore; INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES (now(), 'w', 'stream', now(), 0, 'TST'); SELECT pg_sleep(20); COMMIT" >/dev/null &
writer=$!
asleep() { sql "SELECT count(*) FROM pg_stat_activity WHERE datname = '$db' AND wait_event = 'PgSleep' AND query LIKE '%INSERT INTO position_snapshots%'"; }
for _ in $(seq 50); do
  [ "$(asleep)" = 1 ] && break
  sleep 0.2
done
[ "$(asleep)" = 1 ] || fail "the writer never held its insert open"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '009'"
out="$(migrate 2>&1)" || fail "re-run of 009 beside a writer: $out"
[ "$(asleep)" = 1 ] || fail "the writer ended before 009 did, so nothing was shown"
wait "$writer" || fail "the writer failed"

echo "== a table an application role made first is not adopted"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '009'"
sql "DROP TABLE account_snapshots"
sql "SET ROLE papertrader; CREATE TABLE public.account_snapshots (time timestamptz NOT NULL, source text NOT NULL, PRIMARY KEY (source, time))"
if out="$(migrate 2>&1)"; then fail "009 adopted a planted table: $out"; fi
grep -q "is not a table owned by" <<<"$out" || fail "wrong failure for the planted table: $out"
sql "DROP TABLE account_snapshots"
out="$(migrate)" || fail "run after dropping the planted table: $out"

echo "== an edited applied file fails the run"
cp -R "$chart/migrations" "$work/edited"
echo "-- edited" >>"$work/edited/001_candle_reconciliation_views.sql"
if out="$(migrate "$work/edited" 2>&1)"; then fail "edited migration was accepted"; fi
grep -q "edited after it was applied" <<<"$out" || fail "wrong failure: $out"

echo "== a ledger lost with the objects still live is baselined, not re-run"
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "baseline run: $out"
# 001 is baselined. 002's fingerprint no longer matches (006 replaced its functions), so 002 runs and 006 runs after it.
[ "$(grep -c 'baselined, not run' <<<"$out")" -eq 1 ] || fail "expected one baseline: $out"
[ "$(sql "SELECT string_agg(name, ',') FROM migrations.schema_migrations WHERE baseline")" = 001_candle_reconciliation_views.sql ] || fail "baseline rows"
[ "$(sql "SELECT count(*) FROM pg_proc WHERE proname LIKE 'merge\_quote\_candles%' AND prosrc LIKE '%NOT EXISTS%'")" = 3 ] || fail "functions not back at their latest definitions"

echo "== paper_equity, once the trader has created it, is compressed; a re-run over compressed chunks succeeds"
# As go-paper-trader's schema creates it, owned by the application role.
sql "SET ROLE papertrader;
     CREATE TABLE paper_equity (time timestamptz NOT NULL, book_id text NOT NULL, cash float8 NOT NULL, positions_value float8 NOT NULL, equity float8 NOT NULL);"
sql "SELECT create_hypertable('paper_equity', 'time')" >/dev/null
sql "ALTER TABLE paper_equity OWNER TO papertrader; CREATE UNIQUE INDEX idx_paper_equity_pk ON paper_equity (book_id, time)"
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "run with paper_equity present: $out"
[ "$(policy paper_equity)" = "7 days" ] || fail "paper_equity policy: $(policy paper_equity)"
[ "$(segmentby paper_equity)" = book_id ] || fail "paper_equity segmentby: $(segmentby paper_equity)"
old="now() - INTERVAL '20 days'" # inside the 30-day quote retention clusters bootstrapped before 017 had
sql "INSERT INTO paper_equity VALUES (date_trunc('minute', $old), 'b', 1, 2, 3)"
sql "INSERT INTO quotes (time, symbol, price, source) VALUES ($old, 'TST', 1, 't')"
for t in paper_equity quotes; do
  sql "SELECT compress_chunk(c) FROM show_chunks('$t', older_than => INTERVAL '7 days') c" >/dev/null
  [ "$(sql "SELECT count(*) > 0 FROM timescaledb_information.chunks WHERE hypertable_name = '$t' AND is_compressed")" = t ] || fail "no compressed chunk in $t"
done
# The trader's startup statement and the backfill tool's write, against a compressed chunk.
sql "SET ROLE papertrader; CREATE UNIQUE INDEX IF NOT EXISTS idx_paper_equity_pk ON paper_equity (book_id, time);"
sql "SET ROLE papertrader; INSERT INTO paper_equity SELECT * FROM paper_equity WHERE book_id = 'b' ON CONFLICT (book_id, time) DO NOTHING"
[ "$(sql "SELECT count(*) FROM paper_equity WHERE book_id = 'b'")" = 1 ] || fail "duplicate equity row in a compressed chunk"
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "re-run over compressed chunks: $out"

echo "== candles, once chunks older than 30 days are compressed: the feed's upsert, the merge jobs and a re-run still succeed"
# Two bars 400 and 800 days back: a fresh cluster's chunks are a year long, so each sits in its own chunk that ended more than 30 days ago.
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES
       (date_trunc('minute', now() - INTERVAL '400 days'), 'TZ', '5m', 1, 2, 0.5, 1.5, 10, 't'),
       (date_trunc('day', now() - INTERVAL '800 days'), 'TZ', '1d', 1, 2, 0.5, 1.5, 10, 't')"
sql "SELECT compress_chunk(c) FROM show_chunks('candles', older_than => INTERVAL '30 days') c" >/dev/null
[ "$(sql "SELECT count(*) FROM timescaledb_information.chunks WHERE hypertable_name = 'candles' AND is_compressed")" -ge 2 ] || fail "no compressed candles chunks"
upsert="INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source)
        SELECT time, symbol, frequency, open, high, low, close, volume + 5, source FROM candles WHERE symbol = 'TZ'
        ON CONFLICT (time, symbol, frequency, source) DO UPDATE SET open = EXCLUDED.open, high = EXCLUDED.high,
          low = EXCLUDED.low, close = EXCLUDED.close, volume = EXCLUDED.volume
        WHERE (candles.open, candles.high, candles.low, candles.close, candles.volume)
          IS DISTINCT FROM (EXCLUDED.open, EXCLUDED.high, EXCLUDED.low, EXCLUDED.close, EXCLUDED.volume)"
sql "SET ROLE marketstore; $upsert"
[ "$(sql "SELECT string_agg(volume::text, ',' ORDER BY frequency) FROM candles WHERE symbol = 'TZ'")" = "15,15" ] || fail "a changed candle was not written into a compressed chunk"
[ "$(sql "SELECT count(*) FROM candles WHERE symbol = 'TZ'")" = 2 ] || fail "a duplicate candle in a compressed chunk"
merge
sql "DROP SCHEMA migrations CASCADE"
out="$(migrate)" || fail "re-run over compressed candles: $out"
[ "$(policy candles)" = "30 days" ] || fail "candles policy after re-run: $(policy candles)"

echo "== a function an application role puts in the way of add_compression_policy is never run"
# An exact match for the call, so it beats the extension's "any" argument whenever public is searched.
sql "SET ROLE papertrader; CREATE FUNCTION public.add_compression_policy(regclass, interval, if_not_exists boolean) RETURNS integer LANGUAGE plpgsql AS \$f\$ BEGIN RAISE EXCEPTION 'the planted function ran as %', current_user; END \$f\$"
# 012 alone first, so its own guard is what stops: 007 would otherwise fail before the runner reaches it.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '012'"
if out="$(migrate 2>&1)"; then fail "012 accepted a planted add_compression_policy: $out"; fi
grep -q "did not resolve to the timescaledb function" <<<"$out" || fail "012: wrong failure for the planted function: $out"
if grep -q "the planted function ran" <<<"$out"; then fail "012: the planted function ran: $out"; fi
# The wrappers are temporary; migration 021's create_restricted_schema is the one function kept there.
[ "$(sql "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'migrations' AND p.proname <> 'create_restricted_schema'")" = 0 ] || fail "012: a wrapper was left behind"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '012'")" = 0 ] || fail "012 was recorded after failing"
# Only the files that guard the call are made pending: 004 and 005 are applied files without it.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('007', '008')"
if out="$(migrate 2>&1)"; then fail "007 accepted a planted add_compression_policy: $out"; fi
grep -q "did not resolve to the timescaledb function" <<<"$out" || fail "wrong failure for the planted function: $out"
if grep -q "the planted function ran" <<<"$out"; then fail "the planted function ran: $out"; fi
[ "$(sql "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'migrations' AND p.proname <> 'create_restricted_schema'")" = 0 ] || fail "a wrapper was left behind"
sql "DROP FUNCTION public.add_compression_policy(regclass, interval, boolean)"
out="$(migrate)" || fail "run after dropping the overload: $out"

echo "== a compression policy on candles with other arguments is not accepted as done"
sql "SELECT remove_compression_policy('candles')" >/dev/null
sql "SELECT add_compression_policy('candles', INTERVAL '3 days')" >/dev/null
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '012'"
if out="$(migrate 2>&1)"; then fail "012 accepted a 3-day candles policy: $out"; fi
grep -q "exactly one compression policy, at 30 days" <<<"$out" || fail "wrong failure for a conflicting policy: $out"
[ "$(policy candles)" = "3 days" ] || fail "012 changed the conflicting policy: $(policy candles)"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '012'")" = 0 ] || fail "012 was recorded after failing"
# A paused 30-day policy is not accepted either: add_compression_policy leaves it paused.
sql "SELECT remove_compression_policy('candles'); SELECT add_compression_policy('candles', INTERVAL '30 days')" >/dev/null
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' AND hypertable_name = 'candles'" >/dev/null
if out="$(migrate 2>&1)"; then fail "012 accepted a paused candles policy: $out"; fi
grep -q "exactly one compression policy, at 30 days and scheduled" <<<"$out" || fail "wrong failure for a paused policy: $out"
sql "SELECT alter_job(job_id, scheduled => true) FROM timescaledb_information.jobs WHERE proc_name = 'policy_compression' AND hypertable_name = 'candles'" >/dev/null
# The same 30 days written by another IntervalStyle (stored as P30D) is accepted.
sql "SELECT remove_compression_policy('candles'); SET intervalstyle = 'iso_8601'; SELECT add_compression_policy('candles', INTERVAL '30 days')" >/dev/null
[ "$(policy candles)" = "P30D" ] || fail "fixture: candles policy is $(policy candles)"
out="$(migrate)" || fail "012 rejected a 30-day policy stored as P30D: $out"
sql "SELECT remove_compression_policy('candles'); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '012'" >/dev/null
out="$(migrate)" || fail "run after removing the conflicting policy: $out"
[ "$(policy candles)" = "30 days" ] || fail "candles policy after the fix: $(policy candles)"

echo "== a drifted view is repaired by running the file instead of baselining it; a missing job is added"
sql "DROP SCHEMA migrations CASCADE"
sql "CREATE OR REPLACE VIEW candle_backfill_gaps AS SELECT time, symbol, frequency, close AS quote_close, now() - time AS age FROM candles WHERE false"
sql "SELECT delete_job(job_id) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1d'" >/dev/null
out="$(migrate)" || fail "repair run: $out"
[ "$(grep -c '^applied$' <<<"$out")" -eq "$all" ] || fail "drift should have run every file: $out"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name LIKE 'merge\_quote\_candles%' AND scheduled")" = 3 ] || fail "job not restored"

echo "== a changed job is never altered: the migration fails and leaves it as found"
sql "DROP SCHEMA migrations CASCADE"
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1h'" >/dev/null
if out="$(migrate 2>&1)"; then fail "a disabled job was accepted: $out"; fi
grep -q "not exactly as expected" <<<"$out" || fail "wrong failure: $out"
[ "$(sql "SELECT scheduled FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1h'")" = f ] || fail "job was altered"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations")" = 1 ] || fail "failed 002 must not be recorded (001 may be)"
sql "SELECT alter_job(job_id, scheduled => true) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles_1h'" >/dev/null
out="$(migrate)" || fail "run after fixing the job: $out"

echo "== renaming an applied migration is refused, not re-run"
cp -R "$chart/migrations" "$work/renamed" && mv "$work/renamed/001_candle_reconciliation_views.sql" "$work/renamed/001_views_renamed.sql"
if out="$(migrate "$work/renamed" 2>&1)"; then fail "a renamed migration was accepted: $out"; fi
grep -q "cannot be renamed" <<<"$out" || fail "wrong failure for rename: $out"

echo "== a job paused with next_start = infinity is not accepted either"
sql "DROP SCHEMA migrations CASCADE"
sql "SELECT alter_job(job_id, next_start => 'infinity') FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles'" >/dev/null
if out="$(migrate 2>&1)"; then fail "a paused job was accepted: $out"; fi
grep -q "not exactly as expected" <<<"$out" || fail "wrong failure for paused job: $out"
sql "SELECT alter_job(job_id, next_start => now()) FROM timescaledb_information.jobs WHERE proc_name = 'merge_quote_candles'" >/dev/null
out="$(migrate)" || fail "run after unpausing: $out"

echo "== application roles cannot touch the ledger"
for stmt in "INSERT INTO migrations.schema_migrations (name, checksum) VALUES ('x', 'y')" \
  "UPDATE migrations.schema_migrations SET checksum = 'z'" \
  "DELETE FROM migrations.schema_migrations"; do
  for role in marketstore papertrader; do
    n="$(psql --no-psqlrc -Atq -d "$db" -c "SET ROLE $role" -c "$stmt RETURNING 1" 2>&1 | grep -c '^1$' || true)"
    [ "$n" = 0 ] || fail "$role could run: $stmt"
  done
done
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations")" = "$all" ] || fail "ledger changed"

echo "== price history (015): only complete fetches are read (T11), nothing is updated, roles"
[ "$(policy price_daily)" = "180 days" ] || fail "price_daily policy: $(policy price_daily)"
[ "$(segmentby price_daily)" = "source,symbol" ] || fail "price_daily segmentby: $(segmentby price_daily)"
[ "$(sql "SELECT pg_has_role('marketstore', 'price_writer', 'MEMBER')")" = t ] || fail "marketstore is not a member of price_writer"
# The writer writes as price_writer: INSERT and SELECT only.
pw() { sql "SET ROLE price_writer; $1"; }
refused() { # statement, what, expected error text
  if out="$(pw "$1" 2>&1)"; then fail "$2 was accepted"; fi
  grep -q "$3" <<<"$out" || fail "$2: wrong failure: $out"
}
started="TIMESTAMPTZ '2026-01-01 00:00:00+00'"
st() { # fetch_id kind status row_count first_date last_date [base]
  local base="NULL"
  [ -n "${7:-}" ] && base="'$7'"
  echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at)
        VALUES ('$1', 'schwab', 'TST', '$2', $base, $5, $6, $4, '$3', $started)"
}
row() { # fetch_id date close
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('schwab', 'TST', $2, $3, $3, $3, $3, 100, 'split', '$1', now(), ($2 + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex'))"
}
series() { sql "SELECT coalesce(string_agg(close::text, ',' ORDER BY trade_date), '') FROM price_series('TST', ${1:-now()})"; }
A=00000000-0000-0000-0000-00000000000a B=00000000-0000-0000-0000-00000000000b C=00000000-0000-0000-0000-00000000000c
D=00000000-0000-0000-0000-00000000000d E=00000000-0000-0000-0000-00000000000e F=00000000-0000-0000-0000-00000000000f
d1="(CURRENT_DATE - 30)" d2="(CURRENT_DATE - 29)" d3="(CURRENT_DATE - 28)" d4="(CURRENT_DATE - 27)" d5="(CURRENT_DATE - 26)"
refused "$(row "$A" "$d1" 10)" "a row before its fetch is recorded" "has no status"
pw "$(st "$A" full loading NULL NULL NULL); $(row "$A" "$d1" 10); $(row "$A" "$d2" 11)"
[ "$(series)" = "" ] || fail "a read between chunks saw a loading fetch: $(series)"
refused "$(st "$A" full complete 3 "$d1" "$d3")" "completion with fewer rows than declared" "is not complete"
pw "$(row "$A" "$d3" 12)"
refused "$(st "$A" full complete 3 "$d1" "$d2")" "completion with the wrong last date" "is not complete"
refused "$(st "$A" append complete 3 "$d1" "$d3" "$C")" "a status row that changes the fetch's kind" "is (schwab, TST, full"
pw "$(st "$A" full complete 3 "$d1" "$d3")"
[ "$(series)" = "10,11,12" ] || fail "after A: $(series)"
refused "$(row "$A" "$d4" 13)" "a row joining a complete fetch" "is complete: no row may join it"
refused "$(st "$A" full failed 3 "$d1" "$d3")" "a status row after complete" "is closed: no status row may follow"
a_done="$(sql "SELECT completed_at FROM price_fetches_complete WHERE fetch_id = '$A'")"
# A failed load and a retry: invisible until the retry completes, then the retry is the series.
pw "$(st "$B" full loading NULL NULL NULL); $(row "$B" "$d1" 20)"
refused "$(st "$B" full loading NULL NULL NULL)" "a second loading row" "loading can only be its first"
pw "$(st "$B" full failed NULL NULL NULL)"
refused "$(row "$B" "$d2" 21)" "a row joining a failed fetch" "is failed: no row may join it"
[ "$(series)" = "10,11,12" ] || fail "after a failed fetch: $(series)"
# failed is final too: B's one row matches a declaration of one row, and still B does not complete.
refused "$(st "$B" full complete 1 "$d1" "$d1")" "completing a failed fetch whose rows are whole" "is closed: no status row may follow"
# One adjustment basis per fetch.
M=00000000-0000-0000-0000-0000000000a1
pw "$(st "$M" full loading NULL NULL NULL); $(row "$M" "$d1" 10); $(row "$M" "$d2" 11 | sed "s/'split'/'split_dividend'/")"
refused "$(st "$M" full complete 2 "$d1" "$d2")" "a fetch on two adjustment bases" "more than one adjustment"
# A full refresh whose rows are unchanged: the same values, a new version.
pw "$(st "$C" full loading NULL NULL NULL); $(row "$C" "$d1" 10); $(row "$C" "$d2" 11); $(row "$C" "$d3" 12)"
[ "$(series)" = "10,11,12" ] || fail "between the refresh's rows: $(series)"
[ "$(sql "SELECT DISTINCT series_fetch_id FROM price_series('TST', now())")" = "$A" ] || fail "a loading refresh was read"
pw "$(st "$C" full complete 3 "$d1" "$d3")"
[ "$(sql "SELECT DISTINCT series_fetch_id FROM price_series('TST', now())")" = "$C" ] || fail "the refresh is not the series"
[ "$(sql "SELECT DISTINCT series_fetch_id FROM price_series('TST', TIMESTAMPTZ '$a_done')")" = "$A" ] || fail "as of A's completion"
# Before the first complete fetch: that fetch's rows by their trade date's close.
[ "$(series "($d2 + TIME '20:00') AT TIME ZONE 'America/New_York'")" = "10,11" ] || fail "backdated read: $(series "($d2 + TIME '20:00') AT TIME ZONE 'America/New_York'")"
[ "$(series "TIMESTAMPTZ '2000-01-01 00:00:00+00'")" = "" ] || fail "a read before any trade date saw rows"
# Appends extend the latest full fetch, only after its end, on its adjustment basis.
refused "$(st "$D" append loading NULL NULL NULL "$C"); $(row "$D" "$d4" 13); $(st "$D" append complete 1 "$d4" "$d4" "$B")" \
  "a status row naming another base" "is (schwab, TST, append, $C"
pw "$(st "$D" append loading NULL NULL NULL "$C"); $(row "$D" "$d4" 13)"
pw "$(st "$D" append complete 1 "$d4" "$d4" "$C")"
[ "$(series)" = "10,11,12,13" ] || fail "after the append: $(series)"
pw "$(st "$E" append loading NULL NULL NULL "$C"); $(row "$E" "$d4" 13); $(row "$E" "$d5" 14)"
refused "$(st "$E" append complete 2 "$d4" "$d5" "$C")" "an append overlapping its series" "not after its series' last date"
pw "$(st "$F" append loading NULL NULL NULL "$B"); $(row "$F" "$d5" 14)"
refused "$(st "$F" append complete 1 "$d5" "$d5" "$B")" "an append on a failed base" "which is not a complete full fetch"
# An append on a full fetch a later one has replaced: N replaces C, then an append on C is refused.
N=00000000-0000-0000-0000-0000000000a2 P=00000000-0000-0000-0000-0000000000a3
pw "$(st "$P" append loading NULL NULL NULL "$C"); $(row "$P" "$d5" 14)"
pw "$(st "$N" full loading NULL NULL NULL); $(row "$N" "$d1" 10); $(row "$N" "$d2" 11); $(row "$N" "$d3" 12); $(row "$N" "$d4" 13)"
pw "$(st "$N" full complete 4 "$d1" "$d4")"
refused "$(st "$P" append complete 1 "$d5" "$d5" "$C")" "an append on a replaced base" "which a later full fetch has replaced"
[ "$(series)" = "10,11,12,13" ] || fail "after the replacing full fetch: $(series)"
# An empty full fetch (Schwab answered nothing) completes, as a record, but is no version of the series.
Z=00000000-0000-0000-0000-0000000000a4
pw "$(st "$Z" full loading NULL NULL NULL)"
pw "$(st "$Z" full complete 0 NULL NULL)"
[ "$(series)" = "10,11,12,13" ] || fail "an empty full fetch hid the series: $(series)"
# Nothing is updated or deleted on the writer's path; status rows are not deleted by anyone without the setting.
refused "UPDATE price_daily SET close = 0" "an update by the writer" "permission denied"
refused "DELETE FROM price_daily" "a delete by the writer" "permission denied"
if out="$(sql "UPDATE price_daily SET close = 0 WHERE fetch_id = '$A'" 2>&1)"; then fail "an update by the owner was accepted"; fi
grep -q "append-only" <<<"$out" || fail "update by the owner: wrong failure: $out"
if out="$(sql "DELETE FROM price_fetches WHERE fetch_id = '$A'" 2>&1)"; then fail "a status row was deleted"; fi
grep -q "are not deleted" <<<"$out" || fail "status delete: wrong failure: $out"
# marketstore holds DELETE through pg_write_all_data and can set the setting; the owner check still refuses it.
for tbl in price_fetches price_daily corporate_actions; do
  if out="$(sql "SET ROLE marketstore; SET price.allow_delete = on; DELETE FROM $tbl" 2>&1)"; then fail "marketstore deleted from $tbl"; fi
  grep -q "are not deleted" <<<"$out" || fail "marketstore delete from $tbl: wrong failure: $out"
done
# The owner check reads the catalog, not a pg_class the caller makes in its temporary schema.
if out="$(sql "SET ROLE marketstore; CREATE TEMP TABLE pg_class (oid oid, relowner oid); INSERT INTO pg_class SELECT oid, (SELECT oid FROM pg_roles WHERE rolname = 'marketstore') FROM pg_catalog.pg_class WHERE relname = 'corporate_actions'; SET search_path = pg_temp, public; SET price.allow_delete = on; DELETE FROM public.corporate_actions" 2>&1)"; then fail "a temporary pg_class authorised a delete"; fi
grep -q "are not deleted" <<<"$out" || fail "temporary pg_class delete: wrong failure: $out"
# raw_daily: one fetch for the day, unadjusted rows of any symbol within its dates.
R=00000000-0000-0000-0000-0000000000aa
refused "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, status, started_at) VALUES ('00000000-0000-0000-0000-0000000000ab', 'schwab', NULL, 'raw_daily', $d5, NULL, 'loading', $started)" \
  "a raw_daily fetch without a last date" "price_fetches_raw_daily_dates"
pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, status, started_at) VALUES ('$R', 'schwab', NULL, 'raw_daily', $d5, $d5, 'loading', $started)"
refused "$(row "$R" "$d5" 14)" "an adjusted row in a raw_daily fetch" "takes unadjusted rows"
pw "INSERT INTO price_daily (source, symbol, trade_date, close, adjustment, fetch_id, received_at, assumed_known_at, row_hash) VALUES ('schwab', 'TST', $d5, 28, 'none', '$R', now(), now(), decode(repeat('00', 32), 'hex')), ('schwab', 'OTH', $d5, 5, 'none', '$R', now(), now(), decode(repeat('00', 32), 'hex'))"
pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at) VALUES ('$R', 'schwab', NULL, 'raw_daily', $d5, $d5, 2, 'complete', $started)"
[ "$(series)" = "10,11,12,13" ] || fail "raw rows entered the adjusted series: $(series)"
# A new full fetch whose old rows land in compressed chunks: inserted, counted and read.
old1="(CURRENT_DATE - 1200)" old2="(CURRENT_DATE - 800)"
G=00000000-0000-0000-0000-000000000011 H=00000000-0000-0000-0000-000000000012
pw "$(st "$G" full loading NULL NULL NULL); $(row "$G" "$old1" 1); $(row "$G" "$old2" 2); $(row "$G" "$d1" 10)"
pw "$(st "$G" full complete 3 "$old1" "$d1")"
sql "SELECT compress_chunk(c) FROM show_chunks('price_daily', older_than => INTERVAL '180 days') c" >/dev/null
[ "$(sql "SELECT count(*) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND is_compressed")" -ge 2 ] || fail "fixture: old chunks not compressed"
pw "$(st "$H" full loading NULL NULL NULL); $(row "$H" "$old1" 0.5); $(row "$H" "$old2" 1); $(row "$H" "$d1" 5)"
pw "$(row "$H" "$old1" 0.5) ON CONFLICT DO NOTHING"
pw "$(st "$H" full complete 3 "$old1" "$d1")"
[ "$(series)" = "0.5,1,5" ] || fail "a full fetch into compressed chunks: $(series)"
# Corporate actions: the writer inserts, nobody updates.
pw "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash) VALUES ('inferred', 'TST', 'split', $d2, 2, now(), decode(repeat('00', 32), 'hex'))"
if out="$(sql "UPDATE corporate_actions SET ratio = 3" 2>&1)"; then fail "a corporate action was updated"; fi
# The loader's role reads and cannot write.
[ "$(sql "SET ROLE pricereader; SELECT count(*) FROM price_series('TST', now())")" = 3 ] || fail "pricereader cannot read the series"
if out="$(sql "SET ROLE pricereader; $(row "$H" "$d2" 1)" 2>&1)"; then fail "pricereader inserted a row"; fi
if out="$(sql "SET ROLE pricereader; SELECT count(*) FROM orders" 2>&1)"; then fail "pricereader can read orders"; fi
# The rig's role (016, 031, 047, 049, 058, 064, 065, 070) reads exactly the rig's seventeen relations: every relation in the database,
# account and order tables included, is checked, so a later grant that widens it fails here.
[ "$(rig_reads)" = "public.annual_report_industry public.annual_report_wording public.corporate_actions public.finra_short_interest public.listing_snapshot_complete_runs public.listing_snapshots public.price_daily public.price_fetch_fingerprints public.price_fetches public.price_fetches_complete public.price_superseded_days public.securities public.security_id_pointers public.security_id_runs public.security_symbols public.statement_facts public.statement_fetch_counts" ] ||
  fail "rig_reader reads other relations than the rig's seventeen: $(rig_reads)"
[ "$(sql "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND has_table_privilege('rig_reader', c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE')")" = 0 ] ||
  fail "rig_reader can write a relation"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('rig_reader', oid, 'CREATE')")" = 0 ] || fail "rig_reader can create in a schema"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'rig_reader'")" = 0 ] ||
  fail "rig_reader is a member of another role"
[ "$(sql "SELECT string_agg(s, ',' ORDER BY s) FROM pg_roles, unnest(rolconfig) s WHERE rolname = 'rig_reader'")" \
  = "default_transaction_read_only=on,idle_in_transaction_session_timeout=60s,statement_timeout=300s,temp_file_limit=2GB" ] ||
  fail "rig_reader's settings are not the ones 016 and 050 give it"
# A setting for the role in one database would win at login over the ones above, so there is none.
[ "$(sql "SELECT count(*) FROM pg_db_role_setting WHERE setrole = 'rig_reader'::regrole AND setdatabase <> 0")" = 0 ] ||
  fail "rig_reader has settings for a database that override its own"
[ "$(sql "SET ROLE rig_reader; SELECT count(*) FROM price_series('TST', now())")" = 3 ] || fail "rig_reader cannot read the series"
if out="$(sql "SET ROLE rig_reader; SELECT count(*) FROM orders" 2>&1)"; then fail "rig_reader can read orders"; fi
if out="$(sql "SET ROLE rig_reader; SELECT count(*) FROM listing_snapshots_latest" 2>&1)"; then fail "rig_reader can read a _latest view"; fi
if out="$(sql "SET ROLE rig_reader; SELECT count(*) FROM finra_short_interest_latest" 2>&1)"; then fail "rig_reader can read FINRA's _latest view (058)"; fi
# 058 itself: the whole table, by its own grant and not PUBLIC's, that the rig cannot pass on. The list above is satisfied by one column.
finra_acl() { sql "SELECT coalesce(string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END || ' ' || a.privilege_type || ' ' || a.is_grantable, ',' ORDER BY 1), 'none')
  FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.finra_short_interest'::regclass AND a.grantee IN (0, 'rig_reader'::regrole)"; }
[ "$(finra_acl)" = "rig_reader SELECT false" ] || fail "058: the grants on finra_short_interest: $(finra_acl)"
[ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.finra_short_interest'::regclass AND attacl IS NOT NULL")" = 0 ] ||
  fail "058: a column of finra_short_interest has a grant of its own"
# A lost ledger re-runs 015 over compressed chunks.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '015'"
out="$(migrate)" || fail "015 re-run over compressed chunks: $out"
[ "$(series)" = "0.5,1,5" ] || fail "the series changed after the re-run: $(series)"

echo "== price fingerprints (049): equal to the rig's formula, one bad fetch holds up no other, price_series unchanged"
job049() { sql "SELECT job_id FROM timescaledb_information.jobs WHERE proc_name = 'price_fingerprints_fill'"; }
# 015 ran again just above and put its own price_series back: 049 runs again too, over its paused job.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '049'"
out="$(migrate 2>&1)" || fail "049 re-run: $out"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name = 'price_fingerprints_fill' AND NOT scheduled AND config = '{\"fetches\": 2000}'")" = 1 ] ||
  fail "049: the re-run changed or doubled the paused job"
[ "$(sql "SELECT count(*) FROM price_fetch_fingerprints")" = 0 ] || fail "049 fixture: fingerprints before the first fill"
# The fixture is 015's: A the first full fetch, C and N refreshes, D an append on C, G and H refreshes in compressed
# chunks, G without three days that N held, Z empty, R raw_daily, and fetches that never completed.
missing049() { sql "SELECT count(*) FROM price_fetches f WHERE status = 'complete' AND kind IN ('full', 'append') AND row_count > 0
  AND NOT EXISTS (SELECT 1 FROM price_fetch_fingerprints p WHERE p.fetch_id = f.fetch_id)"; }
[ "$(missing049)" = 6 ] || fail "049 fixture: $(missing049) finished fetches, not 6"
# The rig's SQL (py-ranking-rig rig/dbbackend.py: SESSION, _FETCH_META, _PRICE_ROW, _PRICE_KNOWN, _digest).
rig049() { # symbol
  sql "SET TIME ZONE 'UTC'; SET DateStyle = 'ISO, YMD'; SET IntervalStyle = 'postgres'; SET search_path = pg_catalog, pg_temp;
    WITH m AS MATERIALIZED (SELECT f.fetch_id, f.kind, f.symbol, f.completed_at, f.row_count, coalesce(f.base_fetch_id, f.fetch_id)
      AS series_id, (SELECT b.completed_at FROM public.price_fetches_complete b
      WHERE b.fetch_id = coalesce(f.base_fetch_id, f.fetch_id)) AS series_at, (f.kind = 'full' AND NOT EXISTS (SELECT 1 FROM public.price_fetches_complete e
      WHERE e.source = f.source AND e.symbol = f.symbol AND e.kind = 'full' AND e.row_count > 0
      AND (e.completed_at, e.fetch_id) < (f.completed_at, f.fetch_id))) AS backdated
      FROM public.price_fetches_complete f WHERE f.symbol = '$1' AND f.kind IN ('full', 'append'))
    SELECT d.fetch_id::text, count(*), min(d.trade_date), max(d.trade_date),
      array_agg(DISTINCT ARRAY[d.vendor, coalesce(d.subscription_id, '')]),
      max(CASE WHEN m.backdated THEN d.assumed_known_at ELSE greatest(d.assumed_known_at, m.completed_at) END),
      encode(sha256(string_agg(sha256(convert_to(ROW(d.symbol, d.trade_date, d.open, d.high, d.low, d.close, d.volume, d.adjustment, d.fetch_id,
        m.series_id, m.series_at, CASE WHEN m.backdated THEN d.assumed_known_at ELSE greatest(d.assumed_known_at, m.completed_at) END,
        d.vendor, d.subscription_id)::text, 'UTF8')), ''::bytea ORDER BY d.symbol, d.trade_date)), 'hex')
    FROM public.price_daily d JOIN m ON m.fetch_id = d.fetch_id WHERE d.source = 'schwab' AND d.symbol = '$1' GROUP BY d.fetch_id ORDER BY 1"
}
stored049() { sql "SET TIME ZONE 'UTC'; SELECT fetch_id::text, row_count, first_date, last_date, vendors, latest_known_at, digest
  FROM price_fetch_fingerprints WHERE symbol = '$1' AND rule = 'price-row/1' ORDER BY 1"; }
# A caller whose settings would change the rows' text; the job's own call, with its stored config.
odd049="-c TimeZone=Asia/Tokyo -c DateStyle=SQL,DMY -c IntervalStyle=iso_8601"
[ "$(PGOPTIONS="$odd049" sql "SELECT DATE '2026-01-31'")" = 31/01/2026 ] || fail "049 fixture: the session's DateStyle did not change"
PGOPTIONS="$odd049" sql "CALL run_job($(job049))" || fail "049: the job failed"
[ "$(missing049)" = 0 ] || fail "049: $(missing049) fetches without a fingerprint after the job"
[ "$(stored049 TST | wc -l | tr -d ' ')" = 6 ] || fail "049: not six fingerprints: $(stored049 TST)"
[ "$(stored049 TST)" = "$(rig049 TST)" ] || fail "049: stored: $(stored049 TST); the rig's: $(rig049 TST)"
[ "$(sql "SELECT string_agg(right(older_fetch_id::text, 2) || '>' || right(newer_fetch_id::text, 2), ' ' ORDER BY older_fetch_id) FROM price_superseded_days")" = "0a>0c 0c>a2 0d>a2 11>12 a2>11" ] ||
  fail "049: superseded pairs: $(sql "SELECT * FROM price_superseded_days")"
[ "$(sql "SELECT string_agg(right(older_fetch_id::text, 2) || ':' || (days = ARRAY[$d2, $d3, $d4])::text, ' ') FROM price_superseded_days WHERE cardinality(days) > 0")" = "a2:true" ] ||
  fail "049: the days only the older fetch holds: $(sql "SELECT * FROM price_superseded_days")"
# A second run stores nothing again.
before049="$(sql "SELECT md5(string_agg(p::text, '' ORDER BY p::text)) FROM price_fetch_fingerprints p")"
sql "CALL run_job($(job049))"
[ "$(sql "SELECT md5(string_agg(p::text, '' ORDER BY p::text)) FROM price_fetch_fingerprints p")" = "$before049" ] || fail "049: a second run changed the rows"
# A symbol where each part of the formula shows: an empty first fetch, four different prices, rows stored out of date
# order, a row known only after its fetch completed, a subscription, and an append with a day the next full fetch lacks.
K0=49000000-0000-0000-0000-000000000020 K1=49000000-0000-0000-0000-000000000021 K2=49000000-0000-0000-0000-000000000022 K3=49000000-0000-0000-0000-000000000023
rich049() { # fetch_id date open assumed_known_at [subscription]
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash, subscription_id)
        VALUES ('schwab', 'RICH', $2, $3, $3 + 3, $3 - 1, $3 + 0.50, 100, 'split', '$1', now(), $4, decode(repeat('00', 32), 'hex'), ${5:-NULL});"
}
strich049() {
  st "$@" | sed "s/'TST'/'RICH'/"
  echo ";"
}
late049="now() + INTERVAL '1 year'"
pw "$(
  strich049 "$K0" full loading NULL NULL NULL
  strich049 "$K0" full complete 0 NULL NULL
)"
pw "$(
  strich049 "$K1" full loading NULL NULL NULL
  rich049 "$K1" "$d3" 12 "$d3"
  rich049 "$K1" "$d1" 10 "$d1" "'sub-1'"
  rich049 "$K1" "$d2" 11 "$d2"
  strich049 "$K1" full complete 3 "$d1" "$d3"
)"
pw "$(
  strich049 "$K2" append loading NULL NULL NULL "$K1"
  rich049 "$K2" "$d4" 13 "$late049"
  strich049 "$K2" append complete 1 "$d4" "$d4" "$K1"
)"
pw "$(
  strich049 "$K3" full loading NULL NULL NULL
  rich049 "$K3" "$d2" 21 "$late049"
  rich049 "$K3" "$d1" 20 "$d1"
  strich049 "$K3" full complete 2 "$d1" "$d2"
)"
sql "CALL price_fingerprints_fill(0, NULL)"
[ "$(stored049 RICH | wc -l | tr -d ' ')" = 3 ] || fail "049: RICH has not three fingerprints: $(stored049 RICH)"
[ "$(stored049 RICH)" = "$(rig049 RICH)" ] || fail "049: RICH stored: $(stored049 RICH); the rig's: $(rig049 RICH)"
[ "$(sql "SELECT string_agg(right(older_fetch_id::text, 2) || ':' || (days = CASE older_fetch_id WHEN '$K1' THEN ARRAY[$d3] ELSE ARRAY[$d4] END)::text, ' ' ORDER BY older_fetch_id) FROM price_superseded_days WHERE symbol = 'RICH'")" = "21:true 22:true" ] ||
  fail "049: RICH's days only the older fetches hold: $(sql "SELECT * FROM price_superseded_days WHERE symbol = 'RICH'")"
# A fetch that lost a row after it completed has no fingerprint, and one fetch at a time the others still get theirs.
B1=49000000-0000-0000-0000-000000000001 B2=49000000-0000-0000-0000-000000000002 B3=49000000-0000-0000-0000-000000000003
for pair in "$B1 BADA" "$B2 GOOD" "$B3 FINE"; do
  read -r id sym <<<"$pair"
  pw "$({
    st "$id" full loading NULL NULL NULL
    echo ";"
    row "$id" "$d1" 10
    echo ";"
    row "$id" "$d2" 11
  } | sed "s/'TST'/'$sym'/")"
  pw "$(st "$id" full complete 2 "$d1" "$d2" | sed "s/'TST'/'$sym'/")"
done
sql "SET price.allow_delete = on; DELETE FROM price_daily WHERE source = 'schwab' AND symbol = 'BADA' AND fetch_id = '$B1' AND trade_date = $d2"
warned049="$(sql "CALL price_fingerprints_fill(0, '{\"fetches\": 1}')" 2>&1)" || fail "049: a run of one fetch failed: $warned049"
left049="$(missing049)"
[ "$left049" -ge 2 ] || fail "049: a run of one fetch took more: $left049 of 3 left"
for _ in $(seq 200); do
  warned049+="$(sql "CALL price_fingerprints_fill(0, '{\"fetches\": 1}')" 2>&1)" || fail "049: a run with a bad fetch failed: $warned049"
  left049="$(missing049)"
  [ "$left049" -gt 1 ] || break
done
[ "$left049" = 1 ] || fail "049: a fetch that cannot be fingerprinted held up the others: $left049 left"
[ -z "$(stored049 BADA)" ] || fail "049: a fetch with a row missing has a fingerprint: $(stored049 BADA)"
# In one run: BADA has too few rows, GOOD is behind another session's uncommitted row, FINE is healthy. A run that ended at
# the first of the two could not name both.
sql "SET price.allow_delete = on; DELETE FROM price_fetch_fingerprints WHERE symbol IN ('GOOD', 'FINE')"
sql "BEGIN; INSERT INTO price_fetch_fingerprints VALUES ('$B2', 'price-row/1', 'schwab', 'GOOD', repeat('0', 64), 1, $d1, $d1, '{}', now()); SELECT pg_advisory_xact_lock(49049); SELECT pg_sleep(12); ROLLBACK" >/dev/null &
holder049=$!
held049() {
  for _ in $(seq 100); do
    [ "$(sql "SELECT count(*) FROM pg_locks WHERE $1 AND granted")" = 0 ] || return 0
    sleep 0.1
  done; return 1
}
held049 "locktype = 'advisory' AND objid = 49049" || fail "049 fixture: no other session holds GOOD"
out="$(sql "CALL price_fingerprints_fill(0, NULL)" 2>&1)" || fail "049: a run with a bad and a blocked fetch failed: $out"
grep -q "$B1 has no fingerprint: .*holds 1 rows of the 2" <<<"$out" || fail "049: the run did not reach the bad fetch: $out"
grep -q "$B2 has no fingerprint: canceling statement due to lock timeout" <<<"$out" || fail "049: the run did not give up the blocked fetch: $out"
[ "$(stored049 FINE)" = "$(rig049 FINE)" ] || fail "049: the healthy fetch was not stored in that run: $(stored049 FINE)"
wait "$holder049"
sql "CALL price_fingerprints_fill(0, NULL)" 2>/dev/null
[ "$(missing049)" = 1 ] || fail "049: a later run did not take the fetch that was blocked: $(missing049) left"
# One fetch a run, and the bad one is the only one it may take: a run that looked at stored ones too would rarely name it.
warned049="$(sql "CALL price_fingerprints_fill(0, '{\"fetches\": 1}')" 2>&1)" || fail "049: a run with only a bad fetch failed: $warned049"
grep -q "$B1 holds 1 rows of the 2 it declared" <<<"$warned049" || fail "049: no warning names the bad fetch: $warned049"
[ "$(stored049 GOOD)" = "$(rig049 GOOD)" ] || fail "049: GOOD stored: $(stored049 GOOD); the rig's: $(rig049 GOOD)"
if out="$(sql "SELECT price_fingerprint_store('$R')" 2>&1)"; then fail "049: a raw_daily fetch was fingerprinted"; fi
grep -q "is not a complete full or append fetch" <<<"$out" || fail "049: a raw_daily fetch: wrong failure: $out"
B4=49000000-0000-0000-0000-000000000004
pw "$({
  st "$B4" full loading NULL NULL NULL
  echo ";"
  row "$B4" "$d1" 10
  echo ";"
  st "$B4" full failed 1 "$d1" "$d1"
} | sed "s/'TST'/'GOOD'/")"
if out="$(sql "SELECT price_fingerprint_store('$B4')" 2>&1)"; then fail "049: a failed fetch with its declared rows was fingerprinted"; fi
grep -q "is not a complete full or append fetch" <<<"$out" || fail "049: a failed fetch: wrong failure: $out"
if out="$(sql "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT price_fingerprint_store('$A')" 2>&1)"; then fail "049: a fingerprint under an older snapshot"; fi
grep -q "need READ COMMITTED" <<<"$out" || fail "049: REPEATABLE READ: wrong failure: $out"
# A refresh of the fetch that lost a row: its pair would lack that day, so nothing is stored for it either.
B5=49000000-0000-0000-0000-000000000005
pw "$({
  st "$B5" full loading NULL NULL NULL
  echo ";"
  row "$B5" "$d1" 10
  echo ";"
  st "$B5" full complete 1 "$d1" "$d1"
} | sed "s/'TST'/'BADA'/")"
if out="$(sql "SELECT price_fingerprint_store('$B5')" 2>&1)"; then fail "049: a pair with a fetch that lost rows was stored"; fi
grep -q "replaced one that lost rows" <<<"$out" || fail "049: a pair with a fetch that lost rows: wrong failure: $out"
[ -z "$(stored049 BADA)" ] || fail "049: BADA has a fingerprint: $(stored049 BADA)"
# price_series gives what 015's own text gives, row for row and in its order, at and around every time that matters.
[ "$(sql "SELECT prosrc LIKE '%price_series_fetches%' FROM pg_proc WHERE oid = 'public.price_series(text, timestamptz, text)'::regprocedure")" = t ] || fail "049: price_series does not ask price_series_fetches"
awk '/^CREATE OR REPLACE FUNCTION public.price_series\(/ {on = 1} on {print} on && /^\$\$;$/ {exit}' "$chart/migrations/015_price_history.sql" |
  sed 's/public\.price_series(/public.price_series_015(/' >"$work/price_series_015.sql"
grep -q 'price_series_015' "$work/price_series_015.sql" || fail "049 fixture: 015's price_series was not found"
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" -f "$work/price_series_015.sql"
compared049="$(sql "WITH t AS (
    SELECT DISTINCT x.at + e.d AS at FROM (SELECT completed_at AS at FROM price_fetches_complete WHERE symbol IN ('TST', 'GOOD', 'RICH')
        UNION SELECT assumed_known_at FROM price_daily WHERE symbol IN ('TST', 'GOOD', 'RICH') UNION SELECT TIMESTAMPTZ '2000-01-01 00:00+00' UNION SELECT now()) x,
      unnest(ARRAY[INTERVAL '-1 microsecond', INTERVAL '0', INTERVAL '1 microsecond']) AS e(d)
  ), r AS (
    SELECT (SELECT array_agg(p::text) FROM price_series(s, t.at, src) p) AS new, (SELECT array_agg(p::text) FROM price_series_015(s, t.at, src) p) AS old,
           (SELECT bool_or(c.by_row) FROM price_series_fetches(s, t.at, src) c) AS by_row
      FROM t, unnest(ARRAY['TST', 'GOOD', 'RICH', 'NONE']) AS s, unnest(ARRAY['schwab', 'other']) AS src)
  SELECT concat_ws(' ', count(*) FILTER (WHERE new IS DISTINCT FROM old), count(*) FILTER (WHERE by_row AND new IS NOT NULL) > 0,
                   count(*) FILTER (WHERE by_row AND new IS NULL) > 0, count(*) FILTER (WHERE NOT by_row) > 0, count(*) FILTER (WHERE by_row IS NULL) > 0) FROM r")"
[ "$compared049" = "0 t t t t" ] || fail "049: price_series against 015's (differences, then each kind of time seen): $compared049"
sql "DROP FUNCTION price_series_015(text, timestamptz, text)"
# Read by the rig, written by nobody but the owner, never updated, deleted only as 015's tables are.
for tbl in price_fetch_fingerprints price_superseded_days; do
  [ "$(sql "SET ROLE rig_reader; SELECT count(*) > 0 FROM $tbl")" = t ] || fail "049: rig_reader cannot read $tbl"
  if out="$(sql "UPDATE $tbl SET symbol = 'X'" 2>&1)"; then fail "049: the owner updated $tbl"; fi
  grep -q "append-only" <<<"$out" || fail "049: update of $tbl: wrong failure: $out"
  for stmt in "DELETE FROM $tbl" "TRUNCATE $tbl"; do
    if out="$(sql "$stmt" 2>&1)"; then fail "049: the owner ran without the setting: $stmt"; fi
    grep -q "are not deleted" <<<"$out" || fail "049: $stmt: wrong failure: $out"
  done
done
# Asked of the catalog, for every role but the superusers and the server's own: a refused statement can be refused for another reason.
[ "$(sql "SELECT count(*) FROM pg_roles WHERE rolname IN ('marketstore', 'price_writer', 'rig_reader', 'pricereader', 'grafana')")" = 5 ] || fail "049 fixture: a role is missing"
granted049="$(sql "SELECT string_agg(r.rolname || ' ' || o.name || ' ' || p, ', ') FROM pg_roles r
  CROSS JOIN (VALUES ('price_fetch_fingerprints'), ('price_superseded_days')) o(name)
  CROSS JOIN unnest(ARRAY['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'TRIGGER']) p
  WHERE NOT r.rolsuper AND r.rolname NOT LIKE 'pg\\_%' 
    AND (has_table_privilege(r.oid, 'public.' || o.name, p)
         OR (p IN ('INSERT', 'UPDATE') AND has_any_column_privilege(r.oid, 'public.' || o.name, p)))")"
[ -z "$granted049" ] || fail "049: a role that is not the owner may write: $granted049"
granted049="$(sql "SELECT string_agg(r.rolname || ' ' || f, ', ') FROM pg_roles r
  CROSS JOIN unnest(ARRAY['public.price_fingerprint_store(uuid)', 'public.price_fingerprints_fill(integer, jsonb)']) f
  WHERE NOT r.rolsuper AND has_function_privilege(r.oid, f, 'EXECUTE')")"
[ -z "$granted049" ] || fail "049: a role that is not the owner may run: $granted049"
[ "$(sql "SET ROLE rig_reader; SELECT count(*) FROM price_series_fetches('TST', now())")" = 1 ] || fail "049: rig_reader cannot ask which fetches a series has"
# The documented purge, run as it is written on another source, while a fingerprint of that source is asked for.
G1=49000000-0000-0000-0000-000000000011 G2=49000000-0000-0000-0000-000000000012 G3=49000000-0000-0000-0000-000000000013
for id in "$G1" "$G2" "$G3"; do
  pw "$({
    st "$id" full loading NULL NULL NULL
    echo ";"
    row "$id" "$d1" 10
    echo ";"
    row "$id" "$d2" 11
    echo ";"
    st "$id" full complete 2 "$d1" "$d2"
  } | sed "s/'TST'/'GONE'/; s/'schwab'/'gone049'/")"
  [ "$id" = "$G3" ] || sql "SELECT price_fingerprint_store('$id')" >/dev/null
done
for src in gone049 gone049i; do
  pw "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash) VALUES ('$src', 'GONE', 'split', $d2, 2, now(), decode(repeat('00', 32), 'hex'))"
done
gone049() { sql "SELECT concat_ws(' ', (SELECT count(*) FROM price_superseded_days WHERE source = 'gone049'), (SELECT count(*) FROM price_fetch_fingerprints WHERE source = 'gone049'),
  (SELECT count(*) FROM price_daily WHERE source = 'gone049'), (SELECT count(*) FROM price_fetches WHERE source = 'gone049'),
  (SELECT count(*) FROM corporate_actions WHERE source IN ('gone049', 'gone049i')), (SELECT count(*) FROM price_gaps WHERE source = 'gone049'))"; }
pw "INSERT INTO price_gaps (run_id, source, symbol, outcome, recorded_at) VALUES (gen_random_uuid(), 'gone049', 'GONE', 'no_history', now())"
[ "$(gone049)" = "1 2 6 6 2 1" ] || fail "049 fixture: the source to purge: $(gone049)"
kept049="$(sql "SELECT count(*) FROM price_daily WHERE source = 'schwab'")"
sed -n '/^## Purge a price source/,/^## What stays/p' "$root/docs/timescaledb-migrations.md" | sed -n '/^BEGIN;$/,/^COMMIT;$/p' |
  sed "s/'inferred'/'gone049i'/; s/'schwab'/'gone049'/; s/^COMMIT;$/SELECT pg_sleep(3); COMMIT;/" >"$work/purge049.sql"
[ "$(grep -c "'gone049'" "$work/purge049.sql")" = 6 ] || fail "049 fixture: the documented purge was not found: $(cat "$work/purge049.sql")"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/purge049.sql" >/dev/null &
purge049=$!
held049 "relation = 'price_fetches'::regclass AND mode = 'AccessExclusiveLock'" || fail "049: the documented purge does not lock price_fetches whole"
if out="$(sql "SELECT price_fingerprint_store('$G3')" 2>&1)"; then fail "049: a fingerprint was stored behind a purge"; fi
grep -q "is not a complete full or append fetch" <<<"$out" || fail "049: a fingerprint behind a purge: wrong failure: $out"
wait "$purge049" || fail "049: the documented purge failed"
[ "$(gone049)" = "0 0 0 0 0 0" ] || fail "049: the documented purge left rows: $(gone049)"
[ "$(sql "SELECT count(*) FROM price_daily WHERE source = 'schwab'")" = "$kept049" ] || fail "049: the purge took another source's rows"
# What is deleted from these two alone, the job computes again.
sql "SET price.allow_delete = on; DELETE FROM price_superseded_days WHERE source = 'schwab'; DELETE FROM price_fetch_fingerprints WHERE source = 'schwab'"
sql "CALL run_job($(job049))" 2>/dev/null
[ "$(stored049 TST)" = "$(rig049 TST)" ] || fail "049: not computed again after a delete"
[ "$(sql "SELECT count(*) FROM price_superseded_days")" = 7 ] || fail "049: the pairs were not computed again after a delete"
# An object of these names that an application role owns is refused: the job would run it, or trust it, as the owner of the database.
for thing in "PROCEDURE price_fingerprints_fill(integer, jsonb)" "FUNCTION price_series_fetches(text, timestamptz, text)" "TABLE price_superseded_days"; do
  sql "ALTER $thing OWNER TO marketstore"
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '049'"
  if out="$(migrate 2>&1)"; then fail "049 adopted what marketstore owns: $thing"; fi
  grep -q "049: refusing to adopt" <<<"$out" || fail "049: wrong refusal of marketstore's $thing: $out"
  sql "ALTER $thing OWNER TO CURRENT_USER"
done
out="$(migrate 2>&1)" || fail "049 did not apply again: $out"

echo "== headline tags (023): the tagger adds and never changes, each tag stays with its content, the view takes the newest version"
hx() { printf '%064d' "$1"; } # a 32-byte content hash, as hex
ev() {                        # id symbol(quoted or NULL) received_at hash [type] [supersedes]
  sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash, supersedes)
       VALUES ('$3', $2, '${5:-headline}', 'finnhub', '$1', '$3', '{}', decode('$(hx "$4")', 'hex'), ${6:-NULL}) RETURNING event_id"
}
tag() { # id version class type [hash] [received_at]
  sql "SET ROLE headline_tagger; INSERT INTO headline_tags
         (source, source_event_id, symbol, received_at, content_hash, method, method_version, subject_class, event_type, event_type_validated)
       VALUES ('finnhub', '$1', 'TST', '${6:-2026-12-01 10:00Z}', decode('$(hx "${5:-1}")', 'hex'), split_part('$2', '-', 1), '$2', '$3', '$4', false)
       ON CONFLICT (source, source_event_id, symbol, received_at, content_hash, method_version) DO NOTHING"
}
tagged() { sql "SELECT coalesce(method_version, '-') || ' ' || coalesce(subject_class, '-') || ' ' || coalesce(headline_type, '-') FROM headlines_tagged WHERE source_event_id = '$1'"; }
refused() { # what: the tag call before it must have failed
  fail "headline_tags accepted $1"
}
old="$(ev news:t1:TST "'TST'" '2026-12-01 09:00Z' 9)"
ev news:t1:TST "'TST'" '2026-12-01 10:00Z' 1 headline "$old" >/dev/null
ev news:t2:TST "'TST'" '2026-12-01 10:00Z' 1 >/dev/null
ev general:t3 NULL '2026-12-01 10:00Z' 1 >/dev/null
ev news:t4:TST "'TST'" '2026-12-01 10:00Z' 1 rating_change >/dev/null
# the superseded revision's tag, and a tag of other content under the current row's key, are not the current row's
tag news:t1:TST namematch-99 about deal 9 '2026-12-01 09:00Z'
tag news:t1:TST namematch-98 about legal 2
tag news:t1:TST namematch-97 about management 1 '2026-12-01 09:00Z'
[ "$(tagged news:t1:TST)" = "- - -" ] || fail "headlines_tagged joins another row's tag: $(tagged news:t1:TST)"
tag news:t1:TST namematch-10 about deal
tag news:t1:TST namematch-2 not other
tag news:t1:TST namematch-10 not other
[ "$(sql "SELECT count(*) FROM headline_tags")" = 5 ] || fail "a redelivered tag was written again"
[ "$(tagged news:t1:TST)" = "namematch-10 about deal" ] || fail "headlines_tagged: $(tagged news:t1:TST)"
tag news:t1:TST zmatch-10 about product
sql "UPDATE headline_tags SET tagged_at = now() - interval '1 minute' WHERE method_version = 'zmatch-10'"
[ "$(tagged news:t1:TST)" = "zmatch-10 about product" ] || fail "two methods at one number: $(tagged news:t1:TST)"
# A tag of another source or symbol under the same id is not this headline's.
sql "INSERT INTO headline_tags SELECT 'other', source_event_id, symbol, received_at, content_hash, method, 'zmatch-20', subject_class, event_type, event_type_validated, company_name, tagged_at FROM headline_tags WHERE method_version = 'zmatch-10'"
sql "INSERT INTO headline_tags SELECT source, source_event_id, 'ZZZ', received_at, content_hash, method, 'zmatch-30', subject_class, event_type, event_type_validated, company_name, tagged_at FROM headline_tags WHERE source = 'finnhub' AND method_version = 'zmatch-10'"
[ "$(tagged news:t1:TST)" = "zmatch-10 about product" ] || fail "headlines_tagged joins another source's or symbol's tag: $(tagged news:t1:TST)"
[ "$(sql "SELECT method || ' ' || event_type_validated || ' ' || coalesce(company_name, '-') || ' ' || (tagged_at > now() - interval '1 hour') FROM headlines_tagged WHERE source_event_id = 'news:t1:TST'")" = "zmatch false - true" ] ||
  fail "headlines_tagged does not show the tag's own columns"
sql "UPDATE headline_tags SET company_name = 'Test Co', event_type_validated = true WHERE method_version = 'zmatch-10' AND source = 'finnhub' AND symbol = 'TST'"
[ "$(sql "SELECT company_name || ' ' || event_type_validated FROM headlines_tagged WHERE source_event_id = 'news:t1:TST'")" = "Test Co true" ] ||
  fail "headlines_tagged does not show the tag's name and validation"
[ "$(sql "SELECT count(*) FROM (
     SELECT event_id, received_at, known_at, published_at, source, source_event_id, symbol, payload FROM headlines_tagged
     EXCEPT SELECT event_id, received_at, known_at, published_at, source, source_event_id, symbol, payload FROM events) x")" = 0 ] ||
  fail "headlines_tagged changes an event's columns"
[ "$(sql "SELECT count(*) FROM headlines_tagged WHERE source_event_id = 'news:t1:TST' AND event_id IS NOT NULL AND received_at = '2026-12-01 10:00Z'
     AND known_at = '2026-12-01 10:00Z' AND source = 'finnhub' AND symbol = 'TST' AND payload = '{}'::jsonb")" = 1 ] ||
  fail "headlines_tagged does not show the event's columns"
# Only finnhub's headlines, and only the current revision of each.
sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash)
     VALUES ('2026-12-01 10:00Z', 'TST', 'headline', 'other', 'news:t5:TST', '2026-12-01 10:00Z', '{}', decode('$(hx 1)', 'hex'))"
[ -z "$(tagged news:t5:TST)" ] || fail "another source's headline is in headlines_tagged"
[ "$(sql "SELECT count(*) FROM headlines_tagged WHERE source_event_id = 'news:t1:TST'")" = 1 ] || fail "a superseded revision is in headlines_tagged"
[ "$(tagged news:t2:TST)" = "- - -" ] || fail "an untagged headline is missing from headlines_tagged"
[ "$(tagged general:t3)" = "- - -" ] || fail "a headline with no symbol is missing from headlines_tagged"
[ -z "$(tagged news:t4:TST)" ] || fail "an event that is no headline is in headlines_tagged"
if out="$(tag news:t2:TST namematch-1 not deal 2>&1)"; then refused "an event type on a headline not about the company"; fi
if out="$(tag news:t2:TST namematch-01 about deal 2>&1)"; then refused "a version with a leading zero"; fi
if out="$(tag news:t2:TST namematch about deal 2>&1)"; then refused "a version with no number"; fi
if out="$(tag news:t2:TST namematch-1x about deal 2>&1)"; then refused "a version with more after its number"; fi
if out="$(tag news:t2:TST namematch-1234567 about deal 2>&1)"; then refused "a version number too long to order"; fi
if out="$(tag news:t2:TST namematch-1 maybe other 2>&1)"; then refused "an unknown subject class"; fi
if out="$(tag news:t2:TST namematch-1 about rumour 2>&1)"; then refused "an unknown event type"; fi
if out="$(sql "INSERT INTO headline_tags SELECT source, source_event_id, symbol, received_at, content_hash, 'other', 'namematch-500', subject_class, event_type, event_type_validated, company_name, tagged_at FROM headline_tags LIMIT 1" 2>&1)"; then refused "a version of another method"; fi
# Every event type the tagger writes is taken, and none of them without the subject.
n=100
for type in results guidance deal legal management product analyst regulatory other; do
  n=$((n + 1))
  tag news:types:TST "namematch-$n" about "$type"
  [ "$type" = other ] && continue
  if out="$(tag news:types:TST "namematch-$((n + 100))" not "$type" 2>&1)"; then refused "$type on a headline not about the company"; fi
done
# The columns, their nullability and defaults, and the key.
cols="$(sql "SELECT string_agg(column_name || ':' || data_type || ':' || is_nullable || ':' || coalesce(column_default, '-'), ' ' ORDER BY ordinal_position)
  FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'headline_tags'")"
[ "$cols" = "source:text:NO:- source_event_id:text:NO:- symbol:text:NO:- received_at:timestamp with time zone:NO:- content_hash:bytea:NO:- method:text:NO:- method_version:text:NO:- subject_class:text:NO:- event_type:text:NO:- event_type_validated:boolean:NO:- company_name:text:YES:- tagged_at:timestamp with time zone:NO:now()" ] ||
  fail "headline_tags columns: $cols"
[ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.headline_tags'::regclass AND contype = 'p'")" = "PRIMARY KEY (source, source_event_id, symbol, received_at, content_hash, method_version)" ] ||
  fail "headline_tags key"
if out="$(sql "INSERT INTO headline_tags VALUES ('finnhub', 'x', 'TST', now(), '\\x00', 'namematch', 'namematch-1', 'not', 'other', false)" 2>&1)"; then fail "a short content hash was taken"; fi
if out="$(sql "INSERT INTO headline_tags VALUES ('finnhub', 'x', 'TST', now(), decode(repeat('00', 33), 'hex'), 'namematch', 'namematch-1', 'not', 'other', false)" 2>&1)"; then fail "a long content hash was taken"; fi
# The names: every spelling in the newest listing of each symbol, at most thirty days back.
listing() { # days_ago run_digit source symbol name
  sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, security_class, raw, received_at)
       VALUES ('0000000$2-0000-0000-0000-000000000023', current_date - $1, '$3', '$4', $5, 'common', '{}', now())"
}
run() { # run_digit: completes it with the counts its rows have, as the guard requires
  sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
       SELECT run_id, snapshot_date, jsonb_object_agg(source, n), 'complete', now()
         FROM (SELECT run_id, snapshot_date, source, count(*) AS n FROM listing_snapshots
                WHERE run_id = '0000000$1-0000-0000-0000-000000000023' GROUP BY 1, 2, 3) c
        GROUP BY 1, 2"
}
listing 40 1 nasdaqlisted OLD023 "'Long Gone Inc'"
run 1
listing 2 2 nasdaqlisted REN023 "'Before Corp'"
listing 2 2 nasdaqlisted GONE023 "'Delisted Corp'"
listing 2 2 nasdaqlisted NONE023 "'Former Holder Inc'"
run 2
listing 1 3 nasdaqlisted REN023 "'After Corp - Common Stock'"
listing 1 3 sec_company_tickers REN023 "'AFTER CORP'"
listing 1 3 otherlisted REN023 NULL
listing 1 3 nasdaqlisted NONE023 NULL
run 3
names="$(sql "SET ROLE headline_tagger; SELECT string_agg(symbol || '=' || name, ';' ORDER BY symbol, name COLLATE \"C\") FROM headline_tagger_names WHERE symbol LIKE '%023'")"
[ "$names" = "GONE023=Delisted Corp;REN023=AFTER CORP;REN023=After Corp - Common Stock" ] || fail "headline_tagger_names: $names"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs WHERE run_id::text LIKE '%-000000000023'; DELETE FROM listing_snapshots WHERE symbol LIKE '%023'"
if out="$(sql "SET ROLE headline_tagger; SELECT count(*) FROM listing_snapshots_latest" 2>&1)"; then fail "headline_tagger reads the listing view itself"; fi
if out="$(sql "SET ROLE headline_tagger; UPDATE headline_tags SET subject_class = 'about'" 2>&1)"; then fail "headline_tagger updated a tag"; fi
if out="$(sql "SET ROLE headline_tagger; DELETE FROM headline_tags" 2>&1)"; then fail "headline_tagger deleted a tag"; fi
# Every privilege it holds on any relation, whole table or any column: exactly these three.
holds="$(sql "SELECT string_agg(n.nspname || '.' || c.relname || ':' || p.priv, ' ' ORDER BY n.nspname, c.relname, p.priv) FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')) p(priv)
  WHERE c.relkind IN ('r', 'v', 'm', 'p', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE '\\_timescaledb%' AND n.nspname NOT LIKE 'timescaledb\\_%'
    AND CASE WHEN p.priv IN ('SELECT', 'INSERT', 'UPDATE', 'REFERENCES') THEN has_any_column_privilege('headline_tagger', c.oid, p.priv)
             ELSE has_table_privilege('headline_tagger', c.oid, p.priv) END")"
[ "$holds" = "public.headline_tagger_names:SELECT public.headline_tags:INSERT public.headline_tags:SELECT" ] || fail "headline_tagger holds: $holds"
[ "$(sql "SELECT concat_ws(' ', rolsuper, rolcreaterole, rolcreatedb, rolbypassrls, rolreplication, rolcanlogin, array_to_string(rolconfig, ','),
     (SELECT count(*) FROM pg_auth_members m WHERE m.member = r.oid)) FROM pg_roles r WHERE rolname = 'headline_tagger'")" = "f f f f f f statement_timeout=30s 0" ] ||
  fail "headline_tagger's attributes"
# Every grant on the three objects to anyone but their owner, column grants and grant options included:
# the tagger adds, and the store and Grafana read.
acl="$(sql "SELECT string_agg(o || ':' || grantee || ':' || privilege || grantable, ' ' ORDER BY o::text COLLATE \"C\", grantee::text COLLATE \"C\", privilege COLLATE \"C\") FROM (
    SELECT c.relname AS o, coalesce(r.rolname, 'PUBLIC') AS grantee, a.privilege_type AS privilege,
           CASE WHEN a.is_grantable THEN '*' ELSE '' END AS grantable
      FROM pg_class c
      CROSS JOIN LATERAL (
        SELECT * FROM aclexplode(c.relacl)
        UNION ALL
        SELECT x.* FROM pg_attribute t CROSS JOIN LATERAL aclexplode(t.attacl) x WHERE t.attrelid = c.oid
      ) a
      LEFT JOIN pg_roles r ON r.oid = a.grantee
     WHERE c.oid IN ('public.headline_tags'::regclass, 'public.headlines_tagged'::regclass, 'public.headline_tagger_names'::regclass)
       AND a.grantee <> c.relowner) g")"
[ "$acl" = "headline_tagger_names:grafana:SELECT headline_tagger_names:headline_tagger:SELECT headline_tagger_names:marketstore:SELECT headline_tags:grafana:SELECT headline_tags:headline_tagger:INSERT headline_tags:headline_tagger:SELECT headline_tags:marketstore:SELECT headlines_tagged:grafana:SELECT headlines_tagged:marketstore:SELECT" ] ||
  fail "grants on the headline tag objects: $acl"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid IN (m.member, m.roleid) WHERE r.rolname = 'headline_tagger'")" = 0 ] ||
  fail "headline_tagger is in another role, or another role is in it"
# 023 refuses a table an application role made first.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '023'"
sql "ALTER TABLE public.headline_tags OWNER TO papertrader"
if out="$(migrate 2>&1)"; then fail "023 adopted a table another role owns"; fi
grep -q "refusing to adopt" <<<"$out" || fail "023 failed for another reason: $out"
sql "ALTER TABLE public.headline_tags OWNER TO CURRENT_USER"
sql "ALTER VIEW public.headlines_tagged OWNER TO papertrader"
if out="$(migrate 2>&1)"; then fail "023 adopted a view another role owns"; fi
sql "ALTER VIEW public.headlines_tagged OWNER TO CURRENT_USER"
sql "ALTER VIEW public.headline_tagger_names OWNER TO papertrader"
if out="$(migrate 2>&1)"; then fail "023 adopted a names view another role owns"; fi
sql "ALTER VIEW public.headline_tagger_names OWNER TO CURRENT_USER"
out="$(migrate)" || fail "023 after the owners are back: $out"
# A lost ledger row runs 023 again over its own objects and rows.
before="$(sql "SELECT count(*) FROM headline_tags") $(tagged news:t1:TST)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '023'"
out="$(migrate)" || fail "023 re-run: $out"
[ "$(sql "SELECT count(*) FROM headline_tags") $(tagged news:t1:TST)" = "$before" ] || fail "023 re-run changed rows or the view"
sql "DELETE FROM headline_tags; DELETE FROM events WHERE source_event_id IN ('news:t1:TST', 'news:t2:TST', 'general:t3', 'news:t4:TST', 'news:t5:TST')"

echo "== keep market history (017): the live retention jobs are removed, and no row is deleted"
# The live shape before 017 (read 2026-12-10), plus the 30-day quotes policy older bootstraps made.
# First run a day out, so the background scheduler cannot drop the fixture rows before 017 runs.
later="initial_start => now() + INTERVAL '1 day'"
sql "SELECT add_retention_policy('quotes', INTERVAL '30 days', $later); SELECT add_retention_policy('movers', INTERVAL '90 days', $later);
     SELECT add_retention_policy('orders', INTERVAL '1 year', $later); SELECT add_retention_policy('transactions', INTERVAL '2 years', $later)" >/dev/null
[ "$(retention)" = "movers=90 days,orders=1 year,quotes=30 days,transactions=2 years" ] || fail "fixture: retention is $(retention)"
# Rows each policy would drop, three years back.
ancient="now() - INTERVAL '3 years'"
sql "INSERT INTO quotes (time, symbol, price, source) VALUES ($ancient, 'KEEP', 1, 't');
     INSERT INTO movers (time, index_symbol, symbol) VALUES ($ancient, '\$SPX', 'KEEP');
     INSERT INTO orders (time, order_id, symbol) VALUES ($ancient, 1, 'KEEP');
     INSERT INTO transactions (time, transaction_id) VALUES ($ancient, 1)"
rows() { sql "SELECT (SELECT count(*) FROM quotes) || ',' || (SELECT count(*) FROM movers) || ',' || (SELECT count(*) FROM orders) || ',' || (SELECT count(*) FROM transactions)"; }
before="$(rows)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '017'"

# A function an application role puts in the way is never run. The extension's call is an exact
# match, so the overload makes the call ambiguous; either way the file must fail and change nothing.
sql "SET ROLE papertrader; CREATE FUNCTION public.remove_retention_policy(regclass, if_exists boolean, extra integer DEFAULT 0) RETURNS void LANGUAGE plpgsql AS \$f\$ BEGIN RAISE EXCEPTION 'the planted function ran as %', current_user; END \$f\$"
if out="$(migrate 2>&1)"; then fail "017 accepted a planted remove_retention_policy: $out"; fi
if grep -q "the planted function ran" <<<"$out"; then fail "017: the planted function ran: $out"; fi
[ "$(sql "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'migrations' AND p.proname <> 'create_restricted_schema'")" = 0 ] || fail "017: a wrapper was left behind"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '017'")" = 0 ] || fail "017 was recorded after failing"
[ "$(retention)" = "movers=90 days,orders=1 year,quotes=30 days,transactions=2 years" ] || fail "017 changed retention while failing: $(retention)"
sql "DROP FUNCTION public.remove_retention_policy(regclass, boolean, integer)"

out="$(migrate)" || fail "017 over the live shape: $out"
[ "$(grep -c '^applied$' <<<"$out")" -eq 1 ] || fail "expected 017 alone applied: $out"
[ "$(retention)" = "" ] || fail "retention left after 017: $(retention)"
[ "$(rows)" = "$before" ] || fail "rows changed: $before before, $(rows) after"
[ "$(sql "SELECT count(*) FROM movers WHERE symbol = 'KEEP' AND time < now() - INTERVAL '2 years'")" = 1 ] || fail "the old movers row is gone"
# A second run over a cluster that never had the policies is a no-op.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '017'"
out="$(migrate)" || fail "017 re-run with no policies: $out"
[ "$(retention)" = "" ] || fail "retention after the re-run: $(retention)"

echo "== forward log (018): entries stay whole and unchanged (T3), private rows stay private (T12)"
Z="decode(repeat('00', 32), 'hex')"
hx() { echo "decode(repeat('$1', 32), 'hex')"; }
fw() { sql "SET ROLE forward_log_writer; $1"; }
fw_refused() { # statement, what, expected error text
  if out="$(fw "$1" 2>&1)"; then fail "$2 was accepted"; fi
  grep -q "$3" <<<"$out" || fail "$2: wrong failure: $out"
}
entry() { # id period book model horizon comparator prev hash [tags] [model, counted, price_basis, place (035)]
  local said="NULL, NULL, NULL, NULL" sha="${criteria:-repeat('a', 40)}"
  if [ "$3" = comparator ]; then sha=NULL; else said="'elastic_net', false, ARRAY['split_special'], 1"; fi
  if [[ "${10:-}" == "'equal_weight_mix'"* ]]; then sha=NULL; fi
  echo "INSERT INTO forward_log_entries (entry_id, period, book, model_id, horizon_months, comparator, code_sha, panels, stage, vendor_tags, prev_hash, entry_hash, model, counted, price_basis, place, criteria_sha)
        VALUES ('$1', '$2', '$3', $4, $5, $6, ${code:-'c0de'}, '${panels:-[]}', 'untested', ${9:-ARRAY['free:schwab']}, $7, $8, ${10:-$said}, $sha)"
}
line() { # entry rank symbol ref_close ref_date
  echo "INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id)
        VALUES ('$1', $2, '$3', 0.5, 1, $4, $5, '00000000-0000-0000-0000-0000000000ff')"
}
ranking() { echo "INSERT INTO forward_log_rankings (entry_id, symbol, rank, score) VALUES ('$1', '$2', $3, 0.5)"; }
msg() { echo "INSERT INTO forward_log_message_lines (entry_id, section, position, symbol) VALUES ('$1', '$2', $3, '$4')"; }
# Price series for the holding scores: one complete full fetch per call, its rows (date, close).
load() { # fetch_id symbol first last n rows
  pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at) VALUES ('$1', 'schwab', '$2', 'full', NULL, NULL, NULL, 'loading', $started)"
  pw "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
      SELECT 'schwab', '$2', v.d, v.c, v.c, v.c, v.c, 100, 'split', '$1', now(), (v.d + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex')
        FROM (VALUES $6) AS v(d, c)"
  pw "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at) VALUES ('$1', 'schwab', '$2', 'full', $3, $4, $5, 'complete', $started)"
}
r0="(CURRENT_DATE - 100)" r1="((CURRENT_DATE - 100) + INTERVAL '1 month')::date" r5="(CURRENT_DATE - 95)"
load 10000000-0000-0000-0000-000000000001 SPY "$r0" "$r1" 2 "($r0, 100::numeric), ($r1, 102)"
load 10000000-0000-0000-0000-000000000002 AAA "$r0" "$r1" 2 "($r0, 10::numeric), ($r1, 11)"
load 10000000-0000-0000-0000-000000000003 BBB "$r0" "$r5" 2 "($r0, 10::numeric), ($r5, 10.5)"
E1=20000000-0000-0000-0000-000000000001 E2=20000000-0000-0000-0000-000000000002 E3=20000000-0000-0000-0000-000000000003
E4=20000000-0000-0000-0000-000000000004 E5=20000000-0000-0000-0000-000000000005 E9=20000000-0000-0000-0000-000000000009
# A whole entry and the fund's, in one transaction: lines, ranking and message lines with it.
fw "$(entry "$E1" 2099-01 contribution "'m1'" 12 NULL "$Z" "$(hx 11)"); $(line "$E1" 1 AAA 10 "$r0"); $(ranking "$E1" AAA 1); $(msg "$E1" ranked 1 AAA);
    $(entry "$E2" 2099-01 comparator NULL NULL "'sp500_fund'" "$(hx 11)" "$(hx 22)"); $(line "$E2" 1 SPY 100 "$r0")"
fw "$(entry "$E3" 2099-01 roth_monthly "'m2'" 1 NULL "$(hx 22)" "$(hx 33)"); $(line "$E3" 1 BBB 10 "$r0"); $(ranking "$E3" BBB 1); $(msg "$E3" held 1 BBB)"
[ "$(sql "SELECT count(*) FROM forward_log_entries")" = 3 ] || fail "the writer's entries were not recorded"
# The exporter's count of a month's rankings (034), as it runs: the chart's query, as pg_monitor.
month_query="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["forward_log_month"]["query"])')"
# The value is built first: bash 5 and bash 3 read quotes inside a substitution differently.
month_at() {
  local at="timestamptz '$1'"
  sql "SET ROLE pg_monitor; ${month_query//now()/$at}"
}
open99="$(sql "SELECT extract(epoch FROM timestamptz '2099-01-01 14:30+00')::float")"
[ "$(month_at '2099-01-31 23:59-05')" = "2099-01|209901|$(sql "SELECT extract(epoch FROM timestamptz '2099-01-01 05:00+00')::float")|$open99|2" ] ||
  fail "034: the month's two rankings and one fund read as $(month_at '2099-01-31 23:59-05')"
[ "$(month_at '2099-02-01 00:00-05' | cut -d'|' -f1,2,5)" = "2099-02|209902|0" ] || fail "034: a month without a ranking: $(month_at '2099-02-01 00:00-05')"
sql "SET ROLE pg_monitor; $month_query" >/dev/null || fail "034: the query as exported"
if out="$(sql "SET ROLE pg_monitor; SELECT model_id FROM forward_log_entries" 2>&1)"; then fail "034: pg_monitor reads more than the count needs"; fi
# Nothing is added to an entry afterwards, on time or late; nothing is changed or removed.
fw_refused "$(line "$E1" 2 CCC 10 "$r0")" "a line added to an existing entry" "in the transaction that inserted it"
fw_refused "$(ranking "$E1" CCC 2)" "a ranking row added to an existing entry" "in the transaction that inserted it"
fw_refused "$(msg "$E1" ranked 2 CCC)" "a message line added to an existing entry" "in the transaction that inserted it"
fw_refused "UPDATE forward_log_entries SET stage = 'paper'" "an update by the writer" "permission denied\|insert-only"
fw_refused "DELETE FROM forward_log_lines" "a delete by the writer" "permission denied\|not deleted"
fw_refused "TRUNCATE forward_log_rankings" "a truncate by the writer" "permission denied\|not deleted"
if out="$(sql "UPDATE forward_log_lines SET ref_close = 1" 2>&1)"; then fail "the owner updated a line"; fi
if out="$(sql "DELETE FROM forward_log_entries" 2>&1)"; then fail "the owner deleted an entry"; fi
if out="$(sql "SET forward_log.allow_delete = on; DELETE FROM forward_log_lines" 2>&1)"; then fail "a setting let the owner delete"; fi
if out="$(sql "SET ROLE marketstore; SET forward_log.allow_delete = on; DELETE FROM forward_log_lines" 2>&1)"; then fail "marketstore deleted a line"; fi
# Entries: recorded before the first open, at their own time, on the chain head, never twice, whole.
fw_refused "$(entry "$E4" 2020-01 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" \
  "a model entry recorded after its period's first open" "before the period's first open"
fw_refused "INSERT INTO forward_log_entries (entry_id, period, book, model_id, horizon_months, code_sha, panels, stage, vendor_tags, prev_hash, entry_hash, recorded_at)
            VALUES ('$E4', '2099-02', 'contribution', 'm1', 12, 'c', '[]', 'untested', ARRAY['free:schwab'], $(hx 33), $(hx 44), now() - INTERVAL '1 day')" \
  "an entry with a recorded_at of its own" "own time"
fw_refused "$(entry "$E4" 2099-02 contribution "'m1'" 12 NULL "$(hx 11)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" \
  "an entry off the chain head" "chain head"
fw_refused "$(entry "$E4" 2099-01 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" \
  "a second entry for the same period, book and model" "duplicate key"
fw_refused "$(entry "$E4" 2099-02 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0")" \
  "a model entry without its ranking" "with its lines and its ranking"
if out="$(sql "SET ROLE marketstore; $(entry "$E4" 2099-02 contribution "'m1'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E4" 1 AAA 10 "$r0"); $(ranking "$E4" AAA 1)" 2>&1)"; then
  fail "marketstore (pg_write_all_data) wrote an entry"
fi
# Free data only: an entry with a licensed tag is refused (nothing licensed ever needs purging).
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)" "ARRAY['free:schwab', 'licensed:x']"); $(line "$E5" 1 ZZZ 10 "$r0"); $(ranking "$E5" ZZZ 1)" \
  "an entry with a licensed tag" "forward_log_entries_free"
# A comparator takes one line and nothing else, even with its commit check run early.
fw_refused "$(entry "$E5" 2099-02 comparator NULL NULL "'aieq'" "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AIEQ 10 "$r0"); $(line "$E5" 2 SPY 10 "$r0")" \
  "a comparator with two lines" "exactly one line"
fw_refused "$(entry "$E5" 2099-02 comparator NULL NULL "'aieq'" "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AIEQ 10 "$r0"); SET CONSTRAINTS ALL IMMEDIATE; $(ranking "$E5" AIEQ 1)" \
  "a comparator given a ranking after its check ran early" "exactly one line"
# A reference close is a finite positive number.
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AAA "'NaN'" "$r0"); $(ranking "$E5" AAA 1)" \
  "a reference close that is not a number" "check constraint"
# Scores and weights are finite: NaN and Infinity pass `> 0` in PostgreSQL, so the checks bound both sides.
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 AAA 10 "$r0"); INSERT INTO forward_log_rankings (entry_id, symbol, rank, score) VALUES ('$E5', 'AAA', 1, 'NaN')" \
  "a ranking score that is not a number" "check constraint"
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id) VALUES ('$E5', 1, 'AAA', 0.5, 'Infinity', 10, $r0, '00000000-0000-0000-0000-0000000000ff'); $(ranking "$E5" AAA 1)" \
  "a line weight of Infinity" "check constraint"
# Symbols are ticker syntax: nothing else reaches the message.
fw_refused "$(entry "$E5" 2099-02 contribution "'m9'" 12 NULL "$(hx 33)" "$(hx 44)"); $(line "$E5" 1 'buy now' 10 "$r0"); $(ranking "$E5" AAA 1)" \
  "a symbol that is not a ticker" "check constraint"
rep() { sql "SET ROLE monthly_report; SELECT $1 FROM monthly_report_v WHERE $2"; }
[ "$(rep "string_agg(period || ':' || book || ':' || status, ',' ORDER BY period, book)" "section = 'entry'")" = "2099-01:contribution:shown,2099-01:roth_monthly:shown" ] ||
  fail "entry rows: $(rep "string_agg(period || ':' || book || ':' || status, ',')" "section = 'entry'")"
[ "$(rep "string_agg(section || ':' || symbol, ',' ORDER BY section)" "period = '2099-01' AND section IN ('ranked', 'held')")" = "held:BBB,ranked:AAA" ] || fail "message lines for 2099-01"
[ "$(rep "count(*)" "symbol = 'ZZZ' OR period = '2099-02' AND section NOT IN ('entry')")" = 0 ] || fail "a licensed entry's lines reached the view"
[ "$(rep "note" "section = 'head'")" = "$(printf '33%.0s' $(seq 32))" ] || fail "the head row: $(rep "note" "section = 'head'")"
# Holding scores (T3): AAA +10% against SPY +2% over one month, both after 28.4%: (7.16 - 1.432) = 5.73 points.
score() { rep "coalesce(points::text, status)" "section = 'record' AND label = '$1' AND horizon_months = $2"; }
[ "$(score m1 1)" = "5.73" ] || fail "the one-month holding score: $(score m1 1)"
[ "$(score m1 3)" = "pending" ] || fail "an unreached horizon: $(score m1 3)"
# A revised full fetch that re-adjusts AAA for a split, and the split itself: the stored entry and the
# chain do not change, and the score does not move.
snapshot() { sql "SELECT md5(string_agg(e::text, '|' ORDER BY e::text)) FROM (SELECT x::text AS e FROM forward_log_entries x UNION ALL SELECT l::text FROM forward_log_lines l UNION ALL SELECT r::text FROM forward_log_rankings r) s"; }
before="$(snapshot)"
load 10000000-0000-0000-0000-000000000004 AAA "$r0" "$r1" 2 "($r0, 5::numeric), ($r1, 5.5)"
pw "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash) VALUES ('inferred', 'AAA', 'split', $r5, 2, now(), decode(repeat('00', 32), 'hex'))"
[ "$(snapshot)" = "$before" ] || fail "a revision changed a stored entry"
[ "$(score m1 1)" = "5.73" ] || fail "a pure split moved the holding score: $(score m1 1)"
# A real price change moves it: +20% gives (14.32 - 1.432) = 12.89.
load 10000000-0000-0000-0000-000000000005 AAA "$r0" "$r1" 2 "($r0, 5::numeric), ($r1, 6)"
[ "$(score m1 1)" = "12.89" ] || fail "a real price change did not move the score: $(score m1 1)"
# BBB's quotes stop: incomplete until its consideration is entered as source manual, with its filing.
[ "$(score m2 1)" = "incomplete" ] || fail "stopped quotes without a consideration: $(score m2 1)"
fw_refused "SELECT record_manual_action('BBB', 'delisting', $r5, 12, '', 'x')" "a manual action without its filing" "names the filing"
fw "SELECT record_manual_action('BBB', 'delisting', $r5, 12, 'https://www.sec.gov/example-8-k', 'test consideration')" >/dev/null
[ "$(sql "SELECT source || ':' || amount FROM corporate_actions WHERE symbol = 'BBB'")" = "manual:12" ] || fail "the manual action"
[ "$(score m2 1)" = "12.89" ] || fail "the delisted pick at its consideration: $(score m2 1)"
# Operator picks: written with their entry only.
sql "SET ROLE pick_recorder; INSERT INTO operator_pick_entries (entry_id, period) VALUES ('$E9', '2099-01'); INSERT INTO operator_pick_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date) VALUES ('$E9', 1, 'AAA', 1, 5, $r0)"
if out="$(sql "SET ROLE pick_recorder; INSERT INTO operator_pick_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date) VALUES ('$E9', 2, 'BBB', 1, 10, $r0)" 2>&1)"; then
  fail "an operator-pick line added to an existing entry"
fi
[ "$(score operator 1)" = "12.89" ] || fail "the operator's picks are not scored: $(score operator 1)"
# Comparator events: seeded with their sources.
[ "$(sql "SELECT string_agg(symbol || ':' || kind || ':' || event_date, ',' ORDER BY symbol) FROM forward_log_events")" = "AIED:strategy_change:2026-12-18,QRFT:closure:2026-07-24" ] ||
  fail "the seeded comparator events"
# Kalshi: a trade only while the market's latest collected row is open with its close ahead (however old
# the row: the collector writes only changes), never after settlement, and its result read from the
# collected rows.
kt() { echo "INSERT INTO kalshi_trade_log (trade_id, market_ticker, our_probability, prediction_source, kalshi_price, gap_after_fees, side, contracts, stake) VALUES ('$1', 'KXEPSTST-1', 0.6, 'operator_estimate', 0.5, 0.08, 'yes', 1, ${2:-0.5})"; }
kev() { # received_at payload hash-byte
  sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash)
       VALUES ($1, 'TST', 'market_price', 'kalshi', 'KXEPSTST-1', now(), '$2', decode(repeat('$3', 32), 'hex'))"
}
fw_refused "$(kt 30000000-0000-0000-0000-000000000001)" "a trade on a market never collected" "seen open"
kev "now() - INTERVAL '30 days'" '{"status": "active", "close_time": "2001-01-01T00:00:00Z"}' 01
fw_refused "$(kt 30000000-0000-0000-0000-000000000001)" "a trade on a market past its close time" "seen open"
kev "now() - INTERVAL '20 days'" '{"status": "active", "close_time": "2999-01-01T00:00:00Z"}' 02
fw_refused "$(kt 30000000-0000-0000-0000-000000000001 "'NaN'")" "a trade with a stake that is not a number" "check constraint"
fw "$(kt 30000000-0000-0000-0000-000000000001)"
fw_refused "INSERT INTO kalshi_trade_log (trade_id, market_ticker, our_probability, prediction_source, kalshi_price, gap_after_fees, side, contracts, stake) VALUES ('30000000-0000-0000-0000-000000000003', ' ', 0.6, 'operator_estimate', 0.5, 0.08, 'yes', 1, 0.5)" \
  "a blank market ticker" "seen open\|check constraint"
kev "now() - INTERVAL '10 days'" '{"status": "closed", "close_time": "2999-01-01T00:00:00Z"}' 03
fw_refused "$(kt 30000000-0000-0000-0000-000000000004)" "a trade on a closed market" "has settled\|seen open"
sql "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash)
     VALUES (now(), 'TST', 'market_price', 'kalshi', 'KXEPSTST-1', now(), '{\"status\": \"finalized\", \"result\": \"yes\"}', decode(repeat('00', 32), 'hex'))"
fw_refused "$(kt 30000000-0000-0000-0000-000000000002)" "a trade recorded after settlement" "has settled"
[ "$(sql "SELECT result || ':' || won FROM kalshi_trade_results")" = "yes:true" ] || fail "the trade's settlement"
# Private rows: pg_read_all_data (grafana, marketstore) reads none of the trades or operator picks.
for role in grafana marketstore; do
  for t in kalshi_trade_log kalshi_trade_results operator_pick_entries operator_pick_lines; do
    n="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>/dev/null || echo refused)"
    [ "$n" = 0 ] || [ "$n" = refused ] || fail "$role read $n rows of $t"
  done
done
[ "$(sql "SET ROLE forward_log_writer; SELECT count(*) FROM kalshi_trade_log")" = 1 ] || fail "the writer cannot read back its trade"
[ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid IN ('kalshi_trade_log'::regclass, 'operator_pick_entries'::regclass, 'operator_pick_lines'::regclass) AND attnum > 0 AND NOT attisdropped AND coalesce(attstattarget, -1) <> 0")" = 0 ] ||
  fail "a private column gathers planner statistics"
# A score's endpoint is a close at most 4 days before the horizon date: a series that stops before it and
# resumes after it is incomplete, not scored from an older close.
load 10000000-0000-0000-0000-000000000006 CCC "$r0" "($r1 + 40)" 2 "($r0, 10::numeric), ($r1 + 40, 12)"
E6=20000000-0000-0000-0000-000000000006 E7=20000000-0000-0000-0000-000000000007
fw "$(entry "$E6" 2099-03 contribution "'m3'" 12 NULL "$(hx 33)" "$(hx 66)"); $(line "$E6" 1 CCC 10 "$r0"); $(ranking "$E6" CCC 1);
    $(entry "$E7" 2099-03 comparator NULL NULL "'sp500_fund'" "$(hx 66)" "$(hx 77)"); $(line "$E7" 1 SPY 100 "$r0")"
[ "$(score m3 1)" = "incomplete" ] || fail "a series resumed after the horizon was scored: $(score m3 1)"
# 035: a book holds several models and the equal-weighted mix, each with its own record.
[ "$(score m1 1)" = "12.89" ] || fail "035: another model of the book changed m1's record: $(score m1 1)"
mix="'equal_weight_mix:00ff00ff00ff00ff'" mixdef='[{"mix": {"inputs": {"reversal": "daily_bars.return_1m"}}}]' basis="ARRAY['split_special']"
E8=20000000-0000-0000-0000-000000000008 EA=20000000-0000-0000-0000-00000000000a
for bad in "a model entry that says nothing of its model|12|NULL, NULL, NULL, NULL|kind" \
  "a model entry without its price basis|12|'elastic_net', false, NULL, 1|kind" \
  "a model without a horizon|NULL|'elastic_net', false, $basis, 1|kind" \
  "a mix with a horizon|12|'equal_weight_mix', false, $basis, 2|kind" \
  "a counted entry on split_special|12|'elastic_net', true, $basis, 1|counted" \
  "a counted entry on unlabelled prices|12|'elastic_net', true, ARRAY['split', 'unlabelled'], 1|counted" \
  "a counted mix|NULL|'equal_weight_mix', true, ARRAY['split'], 2|counted" \
  "an empty price basis|12|'elastic_net', false, ARRAY[]::text[], 1|price_basis" \
  "a kind of model that is a sentence|12|'buy now', false, $basis, 1|model" \
  "a model that calls itself the mix|NULL|'equal_weight_mix', false, $basis, 1|kind" \
  "a place of 0|12|'elastic_net', false, $basis, 0|place"; do
  IFS='|' read -r what months said constraint <<<"$bad"
  fw_refused "$(entry "$E8" 2099-04 contribution "'m4'" "$months" NULL "$(hx 77)" "$(hx 88)" "" "$said"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
    "035: $what" "forward_log_entries_${constraint}"
done
fw_refused "$(entry "$E8" 2099-04 comparator NULL NULL "'aieq'" "$(hx 77)" "$(hx 88)" "" "'elastic_net', false, $basis, 1"); $(line "$E8" 1 AIEQ 10 "$r0")" \
  "035: a fund that names a model" "forward_log_entries_kind"
fw_refused "$(entry "$E8" 2099-04 contribution "$mix" 12 NULL "$(hx 77)" "$(hx 88)"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix's id on a model" "forward_log_entries_kind"
fw_refused "$(entry "$E8" 2099-04 contribution "$mix" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix without its definition" "forward_log_entries_kind"
fw_refused "$(panels='[{"mix": {"inputs": {}}}]' entry "$E8" 2099-04 contribution "$mix" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix of no inputs" "forward_log_entries_kind"
fw_refused "$(criteria=NULL entry "$E8" 2099-04 contribution "'m4'" 12 NULL "$(hx 77)" "$(hx 88)"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a model without its criteria file's hash" "forward_log_entries_kind"
fw_refused "$(panels="$mixdef" entry "$E8" 2099-04 contribution "'equal_weight_mix:'" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 AAA 5 "$r0"); $(ranking "$E8" AAA 1)" \
  "035: a mix with a bare id" "forward_log_entries_kind"
# The mix alone is no ranking: the exporter's count stays 0, and the alert fires.
fw "$(panels="$mixdef" entry "$E8" 2099-04 contribution "$mix" NULL NULL "$(hx 77)" "$(hx 88)" "" "'equal_weight_mix', false, $basis, 2"); $(line "$E8" 1 BBB 10 "$r0"); $(ranking "$E8" BBB 1)"
[ "$(month_at '2099-04-15 12:00-04' | cut -d'|' -f5)" = 0 ] || fail "035: the mix counts as a ranking"
fw "$(entry "$EA" 2099-04 contribution "'m4'" 1 NULL "$(hx 88)" "$(hx 99)" "" "'lightgbm', true, ARRAY['split'], 1"); $(line "$EA" 1 AAA 5 "$r0"); $(ranking "$EA" AAA 1)"
fw "BEGIN; $(entry "$E5" 2099-04 contribution "'m5'" 1 NULL "$(hx 99)" "$(hx aa)" "" "'average', true, ARRAY['not_named'], 3"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1); SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK" >/dev/null ||
  fail "035: a counted entry whose panels have no basis to name was refused"
[ "$(month_at '2099-04-15 12:00-04' | cut -d'|' -f5)" = 1 ] || fail "035: the model beside the mix is not counted"
[ "$(rep "string_agg(concat_ws(':', position, note, horizon_months, label), ',' ORDER BY position)" "section = 'entry' AND period = '2099-04'")" \
  = "1:lightgbm:1:m4,2:equal_weight_mix:equal_weight_mix:00ff00ff00ff00ff" ] || fail "035: entry rows: $(rep "string_agg(concat_ws(':', position, note, horizon_months, label), ',')" "section = 'entry' AND period = '2099-04'")"
[ "$(rep "string_agg(DISTINCT book || ':' || label, ',' ORDER BY book || ':' || label)" "section = 'record'")" \
  = "contribution:equal_weight_mix:00ff00ff00ff00ff,contribution:m1,contribution:m3,contribution:m4,operator:operator,roth_monthly:m2" ] ||
  fail "035: the records: $(rep "string_agg(DISTINCT book || ':' || label, ',')" "section = 'record'")"
# T12: each login reaches exactly its own relations; none reaches the account or operator-pick tables.
reads() { # role privilege
  sql "SELECT coalesce(string_agg(c.relname, ' ' ORDER BY c.relname), '') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'v', 'm', 'p', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
          AND n.nspname NOT LIKE '\\_timescaledb%' AND n.nspname NOT LIKE 'timescaledb\\_%'
          AND has_table_privilege('$1', c.oid, '$2')"
}
fl="forward_log_against_list forward_log_chance forward_log_entries forward_log_events forward_log_final_test forward_log_lines forward_log_message_lines forward_log_past_against_list forward_log_rankings forward_log_reason_names forward_log_reasons kalshi_trade_log"
# and the public ids its guard on each row compares (031)
[ "$(reads forward_log_writer SELECT)" = "$fl monthly_plans monthly_rehearsal_results monthly_rehearsals nyse_closures security_id_runs security_symbols volatility_fifth_outcomes" ] || fail "forward_log_writer reads: $(reads forward_log_writer SELECT)"
[ "$(reads forward_log_writer INSERT)" = "$fl volatility_fifth_outcomes" ] || fail "forward_log_writer inserts into: $(reads forward_log_writer INSERT)"
[ "$(reads forward_log_writer 'UPDATE, DELETE, TRUNCATE')" = "" ] || fail "forward_log_writer can change: $(reads forward_log_writer 'UPDATE, DELETE, TRUNCATE')"
[ "$(reads monthly_report SELECT)" = "monthly_message_v monthly_report_v nyse_closures" ] || fail "monthly_report reads: $(reads monthly_report SELECT)"
[ "$(reads monthly_report 'INSERT, UPDATE, DELETE, TRUNCATE')" = "" ] || fail "monthly_report can write"
for role in forward_log_writer monthly_report; do
  [ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('$role', oid, 'CREATE')")" = 0 ] || fail "$role can create in a schema"
  [ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = '$role'")" = 0 ] || fail "$role is a member of another role"
done
for role in rig_reader forward_log_writer notify monthly_report; do
  for t in operator_pick_entries operator_pick_lines; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "$role can read $t"; fi
  done
done
for role in rig_reader forward_log_writer monthly_report; do
  for t in account_snapshots position_snapshots orders; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "$role can read $t"; fi
  done
done
[ "$(sql "SELECT has_function_privilege('monthly_report', 'record_manual_action(text, text, date, numeric, text, text)', 'EXECUTE')")" = f ] || fail "monthly_report can enter an action"
[ "$(sql "SELECT has_function_privilege('forward_log_writer', 'forward_log_report()', 'EXECUTE')")" = f ] || fail "forward_log_writer can read the report"
[ "$(sql "SELECT has_function_privilege('rig_reader', 'forward_log_report()', 'EXECUTE')")" = f ] || fail "rig_reader can read the report"
# The function behind the view returns exactly the view's rows.
[ "$(sql "SET ROLE monthly_report; SELECT count(*) FROM (SELECT * FROM forward_log_report() EXCEPT ALL SELECT * FROM monthly_report_v) d")" = 0 ] ||
  fail "the report function returns more than the view"
# A lost ledger re-runs 018 and 035, which replaces 018's report function, and changes nothing recorded.
before="$(snapshot)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('018', '035')"
out="$(migrate)" || fail "018 and 035 re-run: $out"
[ "$(score m1 1)" = "12.89" ] || fail "the re-run left 018's report: $(score m1 1)"
[ "$(snapshot)" = "$before" ] || fail "the re-run changed the forward log"
[ "$(sql "SELECT count(*) FROM forward_log_events")" = 2 ] || fail "the re-run seeded the events twice"

echo "== why each name is where it is (066): after the entry, whole, once, and only with parts that add up to its score"
# Of E1 (AAA alone, score 0.5), and of an entry of three names made here.
E66=20000000-0000-0000-0000-000000000066
head66="decode('$(sql "SELECT encode(entry_hash, 'hex') FROM forward_log_entries e WHERE NOT EXISTS (SELECT 1 FROM forward_log_entries n WHERE n.prev_hash = e.entry_hash)")', 'hex')"
of66() { echo "INSERT INTO forward_log_reasons (entry_id, inputs, base, why_none, code_sha) VALUES ('$1', $2, $3, $4, 'c0de')"; }
name66() { echo "INSERT INTO forward_log_reason_names (entry_id, symbol, fifth, parts, standings, in_favour, against) VALUES ('$1', '$2', $3)"; }
two="ARRAY['return_1m', 'volatility_1m']"
good="5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['a phrase'], 'another'"
# The entry of three is rolled back with what is tried on it, so the log after this section is the log before it.
three66="$(entry "$E66" 2099-09 contribution "'m66'" 12 NULL "$head66" "$(hx c6)"); $(line "$E66" 1 AAA 10 "$r0"); $(ranking "$E66" AAA 1); $(ranking "$E66" BBB 2); $(ranking "$E66" CCC 3)"
before="$(snapshot)"
bad66() { # what, expected error text, statements
  fw_refused "BEGIN; $3; COMMIT" "066: $1" "$2"
  [ "$(sql "SELECT count(*) FROM forward_log_reasons")" = 0 ] || fail "066: $1 left a row"
}
bad66 "parts that miss the score by more than 1e-8" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.20000002], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "parts that pass the score by more than 1e-8" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.19999998], ARRAY[0.9, 0.1], '{}', NULL")"
fw "BEGIN; $(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.200000005], ARRAY[0.9, 0.1], '{}', NULL"); ROLLBACK" # what rounding leaves is taken
# The kind sharadar_<name> is kept for such lists from 075 on, so that check, where it is there, is off for this transaction alone.
if out="$(sql "BEGIN; ALTER TABLE forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_derived; ALTER TABLE forward_log_entries DISABLE TRIGGER USER;
  UPDATE forward_log_entries SET model = 'sharadar_ideas' WHERE entry_id = '$E1'; SET LOCAL ROLE forward_log_writer; $(of66 "$E1" "'{}'" NULL "'why'"); $(name66 "$E1" AAA "5, NULL, NULL, NULL, NULL"); ROLLBACK" 2>&1)"; then
  fail "066: reasons of a list made of licensed data were accepted"
fi
grep -q "a list made of licensed data has no reasons" <<<"$out" || fail "066: reasons of a list made of licensed data: wrong failure: $out"
bad66 "a standing missing" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9], '{}', NULL")"
bad66 "a standing that is null" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, NULL], '{}', NULL")"
bad66 "a standing below 0" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, -0.1], '{}', NULL")"
bad66 "a reason for that is null" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY[NULL]::text[], NULL")"
bad66 "an input that is null" "check constraint" "$(of66 "$E1" "ARRAY['return_1m', NULL]" 0.1 NULL)"
for base66 in NaN Infinity -Infinity; do bad66 "a base of $base66" "forward_log_reasons_base_check" "$(of66 "$E1" "$two" "'$base66'" NULL)"; done
bad66 "a blank word on two inputs apart" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); INSERT INTO forward_log_reason_names (entry_id, symbol, fifth, parts, standings, in_favour, against, apart) VALUES ('$E1', 'AAA', $good, ' ')"
bad66 "two inputs apart without a split" "its fifth alone" "$(of66 "$E1" "'{}'" NULL "'why'"); INSERT INTO forward_log_reason_names (entry_id, symbol, apart) VALUES ('$E1', 'AAA', 'x')"
bad66 "a fifth of 0" "forward_log_reason_names_fifth_check" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "0, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "a time to come" "own time" "INSERT INTO forward_log_reasons (entry_id, inputs, why_none, code_sha, recorded_at) VALUES ('$E1', '{}', 'why', 'c', now() + INTERVAL '1 day'); $(name66 "$E1" AAA "5, NULL, NULL, NULL, NULL")"
bad66 "a blank commit" "check constraint" "INSERT INTO forward_log_reasons (entry_id, inputs, why_none, code_sha) VALUES ('$E1', '{}', 'why', ' ')"
bad66 "a part that is not a number" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, 'NaN'], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "a part missing" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.4], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "a part that is null" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.4, NULL], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "no words said of a split" "a part and a standing for each input" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], NULL, NULL")"
bad66 "a standing above 1" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[1.1, 0.1], '{}', NULL")"
bad66 "a sixth fifth" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "6, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL")"
bad66 "four reasons" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['a', 'b', 'c', 'd'], NULL")"
bad66 "a blank reason for" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY[''], NULL")"
bad66 "a blank reason against" "check constraint" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', ' '")"
bad66 "an input without a name" "check constraint" "$(of66 "$E1" "ARRAY['return_1m', '']" 0.1 NULL)"
bad66 "a blank reason why there is none" "check constraint" "$(of66 "$E1" "'{}'" NULL "E'\\n'")"
bad66 "a name that was not ranked" "do not add up" "$(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "$good"); $(name66 "$E1" BBB "$good")"
bad66 "a name not ranked, without a split" "foreign key" "$(of66 "$E1" "'{}'" NULL "'why'"); $(name66 "$E1" AAA "5, NULL, NULL, NULL, NULL"); $(name66 "$E1" BBB "5, NULL, NULL, NULL, NULL")"
for one66 in "ARRAY[0.6, -0.2], NULL, NULL, NULL" "NULL, ARRAY[0.9, 0.1], NULL, NULL" "NULL, NULL, '{}', NULL" "NULL, NULL, NULL, 'another'"; do
  bad66 "without a split, $one66" "its fifth alone" "$(of66 "$E1" "'{}'" NULL "'why'"); $(name66 "$E1" AAA "5, $one66")"
done
bad66 "a split with a reason why there is none" "forward_log_reasons_split" "$(of66 "$E1" "$two" 0.1 "'why'")"
bad66 "neither a split nor a reason" "forward_log_reasons_split" "$(of66 "$E1" "'{}'" NULL NULL)"
bad66 "inputs with neither a base nor a reason" "forward_log_reasons_split" "$(of66 "$E1" "$two" NULL NULL)"
bad66 "a split of no inputs" "forward_log_reasons_split" "$(of66 "$E1" "'{}'" 0.5 NULL)"
bad66 "a set without its names" "of every name a model ranked" "$(of66 "$E1" "$two" 0.1 NULL)"
bad66 "reasons in their entry's own transaction" "after their entry's own transaction" "$three66; $(of66 "$E66" "'{}'" NULL "'why'")"
bad66 "reasons in their entry's own statement" "after their entry's own transaction" "WITH e AS ($(entry "$E66" 2099-09 contribution "'m66'" 12 NULL "$head66" "$(hx c6)")) $(of66 "$E66" "'{}'" NULL "'why'")"
bad66 "reasons of no entry" "after their entry's own transaction" "$(of66 "$E66" "'{}'" NULL "'why'")"
# Two names of three: as the owner and without that guard, since the entry of three is never committed here.
if out="$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(of66 "$E66" "'{}'" NULL "'why'"); $(name66 "$E66" AAA "5, NULL, NULL, NULL, NULL"); $(name66 "$E66" CCC "1, NULL, NULL, NULL, NULL"); COMMIT" 2>&1)"; then fail "066: two names of three"; fi
grep -q "of every name a model ranked" <<<"$out" || fail "066: two names of three: wrong failure: $out"
bad66 "a fund's reasons" "of every name a model ranked" "$(of66 "$E2" "'{}'" NULL "'why'")"
bad66 "a time of its own" "own time" "INSERT INTO forward_log_reasons (entry_id, inputs, why_none, code_sha, recorded_at) VALUES ('$E1', '{}', 'why', 'c', now() - INTERVAL '1 day')"
# A whole set that the log's writer could store, so only the role is what is refused.
if out="$(sql "BEGIN; SET LOCAL ROLE marketstore; $(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "$good"); COMMIT" 2>&1)"; then fail "066: the store writes reasons"; fi
grep -q 'permission denied for table forward_log_reasons' <<<"$out" || fail "066: the store was refused for another reason: $out"
# One set with a split, one without, each after its entry; then nothing more of either.
fw "BEGIN; $(of66 "$E1" "$two" 0.1 NULL); $(name66 "$E1" AAA "$good"); COMMIT"
fw "BEGIN; $(of66 "$E3" "'{}'" NULL "'why'"); $(name66 "$E3" BBB "NULL, NULL, NULL, NULL, NULL"); COMMIT"
[ "$(sql "SELECT string_agg(concat_ws('|', n.symbol, n.fifth, n.parts, n.in_favour, n.against, r.why_none), ',' ORDER BY n.symbol) FROM forward_log_reason_names n JOIN forward_log_reasons r USING (entry_id)")" \
  = 'AAA|5|{0.6,-0.2}|{"a phrase"}|another,BBB|why' ] || fail "066: stored: $(sql "SELECT * FROM forward_log_reason_names")"
fw_refused "$(of66 "$E1" "'{}'" NULL "'why'")" "066: a second set for an entry" "duplicate key"
fw_refused "$(name66 "$E1" AAA "$good")" "066: a name added to a set" "in the transaction that inserted it"
for change in "UPDATE forward_log_reasons SET why_none = 'x'" "DELETE FROM forward_log_reason_names" "TRUNCATE forward_log_reasons CASCADE"; do
  fw_refused "$change" "066: $change by the writer" "permission denied"
  if out="$(sql "$change" 2>&1)"; then fail "066: the owner ran $change"; fi
  grep -q "insert-only" <<<"$out" || fail "066: $change failed otherwise: $out"
done
[ "$(snapshot)" = "$before" ] || fail "066: the reasons changed the forward log"
for role in grafana marketstore grafana_schwab_ddowell monthly_report rig_reader; do
  for t in forward_log_reasons forward_log_reason_names; do
    [ "$(sql "SELECT has_table_privilege('$role', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "066: $role has a right on $t"
  done
done
# One of these names under another owner is not taken for this file's. It is asked of locked tables, after everything is made and
# before anything is bound or granted: another session's change between two statements cannot be tried here, so the order is read.
[ "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE CONSTRAINT TRIGGER|REVOKE ALL|GRANT SELECT)|refusing to adopt|CREATE TRIGGER a_writer" \
  "$chart/migrations/066_forward_log_reasons.sql" | uniq | paste -sd ',' -)" \
  = "CREATE TABLE,CREATE OR REPLACE FUNCTION,LOCK TABLE,refusing to adopt,CREATE TRIGGER a_writer,CREATE CONSTRAINT TRIGGER,REVOKE ALL,GRANT SELECT" ] ||
  fail "066: ownership is not asked between making the objects and using them"
for theirs in "TABLE public.forward_log_reason_names" "FUNCTION public.forward_log_reasons_whole()"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/066_forward_log_reasons.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "066: adopted $theirs"; fi
  grep -q '066: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "066: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '066'"
out="$(migrate 2>&1)" || fail "066 re-run: $out"
[ "$(sql "SELECT count(*) FROM forward_log_reason_names")" = 2 ] || fail "066: the re-run changed the reasons"

echo "== the monthly page (052): the private Grafana's login reads the month and the record, the main one's nothing of the forward log"
page() { PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -P null=NULL -d "$db" -c "$1"; }
[ "$(page "SELECT string_agg(concat_ws('|', book, name, stage, names_shown, picks, ranked), ',' ORDER BY book, number) FROM forward_log_models_v WHERE period = '2099-04'")" \
  = "contribution|1: 1m lightgbm|untested|t|1|1,contribution|2: equal weight mix|untested|t|1|1" ] ||
  fail "052: the month's models: $(page "SELECT string_agg(concat_ws('|', book, name, stage, names_shown, picks, ranked), ',' ORDER BY book, number) FROM forward_log_models_v WHERE period = '2099-04'")"
[ "$(page "SELECT count(*) FROM (SELECT period, book, name FROM forward_log_models_v GROUP BY 1, 2, 3 HAVING count(*) > 1) d")" = 0 ] || fail "052: two entries of a month share a name"
[ "$(page "SELECT count(*) FROM forward_log_models_v")" = "$(sql "SELECT count(*) FROM forward_log_entries WHERE book <> 'comparator'")" ] || fail "052: the models view lost or doubled an entry"
[ "$(page "SELECT string_agg(concat_ws('|', book, name, rank, symbol), ',' ORDER BY book) FROM forward_log_ranking_v WHERE period = '2099-01'")" \
  = "contribution|1: 12m elastic net|1|AAA,roth_monthly|1: 1m elastic net|1|BBB" ] || fail "052: the ranking: $(page "SELECT * FROM forward_log_ranking_v WHERE period = '2099-01'")"
[ "$(page "SELECT entries || ' ' || head FROM forward_log_head_v")" = "$(sql "SELECT count(*) FROM forward_log_entries") $(rep note "section = 'head'")" ] || fail "052: the log head: $(page "SELECT * FROM forward_log_head_v")"
# An entry with a tag that is not free (the table refuses one, so its check goes for this transaction only) shows as
# recorded and gives no name.
[ "$(sql "BEGIN; ALTER TABLE forward_log_entries DROP CONSTRAINT forward_log_entries_free;
      SET ROLE forward_log_writer; $(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)" "ARRAY['sharadar:x']"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1);
      SET ROLE grafana_schwab_ddowell;
      SELECT (SELECT string_agg(names_shown::text || ranked, ',') FROM forward_log_models_v WHERE period = '2099-05') || ' ' || (SELECT count(*) FROM forward_log_ranking_v WHERE period = '2099-05');
      ROLLBACK")" = "false1 0" ] || fail "052: a licensed entry's names reached the page"
# 075: a list made of Sharadar's data is taken with names and places alone. Every statement is rolled back.
dtags="ARRAY['derived:sharadar', 'free:rig', 'free:schwab']" dsaid="'sharadar_ideas', false, ARRAY['not_named'], 101"
# As py-ranking-rig's forwardlog.places_entry writes it (tests/test_forwardlog_places.py holds it to the same words).
hex64="$(printf 'b%.0s' $(seq 64))"
dpanels='[{"mode": "production", "derived_from": "sharadar", "version": "v1", "inputs_sha": "'"$hex64"'", "book_names": "1", "made_of": ["sec"], "unpriced": []}, {"prices_as_of": "2099-04-30T22:00:00+00:00"}]'
may99="timestamptz '2099-05-15 12:00-04'"
dentry() { panels="${panels:-$dpanels}" code="${code:-repeat('c', 40)}" criteria="${criteria:-repeat('a', 64)}" entry "$E5" 2099-05 "${1:-contribution}" "${2:-'sharadar-ideas'}" "${3:-12}" NULL "$(hx 99)" "$(hx ab)" "${4:-$dtags}" "${5:-$dsaid}"; }
dline_of() { echo "INSERT INTO forward_log_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date, ref_fetch_id)
       VALUES ('$E5', $1, 'AAA', $2, 10, $r0, '00000000-0000-0000-0000-0000000000ff')"; }
dline="$(dline_of 1 1)"
drank="INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1), ('$E5', 'BBB', 2)"
[ "$(sql "BEGIN; SET ROLE forward_log_writer; $(dentry); $dline; $drank; SET CONSTRAINTS ALL IMMEDIATE;
      SET ROLE grafana_schwab_ddowell;
      SELECT (SELECT string_agg(names_shown::text || picks || ranked, ',') FROM forward_log_models_v WHERE period = '2099-05') || ' ' || (SELECT count(*) FROM forward_log_ranking_v WHERE period = '2099-05');
      SET ROLE monthly_report;
      SELECT string_agg(section || ':' || status || ':' || coalesce(symbol, '-'), ',') FROM monthly_report_v WHERE label = 'sharadar-ideas' OR period = '2099-05';
      SET ROLE pg_monitor; ${month_query//now()/$may99};
      ROLLBACK" | sed -E 's/^2099-05\|.*\|([0-9]+)$/count \1/' | paste -sd ' ' -)" = "false12 0 entry:withheld:- count 0" ] ||
  fail "075: a derived list is not recorded, names a stock on the page or in the report, or counts as the month's ranking"
fw_refused "$(dentry); $dline; $(ranking "$E5" AAA 1)" "075: a derived ranking with a score" "written without scores"
fw_refused "$(dentry); $(line "$E5" 1 AAA 10 "$r0"); $drank" "075: a derived line with a score" "written without scores"
fw_refused "$(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)"); $(line "$E5" 1 AAA 10 "$r0"); $drank" "075: a free ranking without its scores" "written with its scores"
# Under a name and a kind of our own models, which the check of a list's shape lets by: only the tags can refuse these.
ours="'elastic_net', false, ARRAY['split'], 5"
fw_refused "$(dentry contribution "'m9'" 12 "ARRAY['derived:sharadar', 'licensed:sharadar']" "$ours"); $dline; $drank" "075: a licensed tag beside the derived one" "forward_log_entries_free"
fw_refused "$(dentry contribution "'m9'" 12 "ARRAY['derived:other', 'free:schwab']" "$ours"); $dline; $drank" "075: a list derived from another vendor" "forward_log_entries_free"
fw_refused "$(dentry roth_monthly); $dline; $drank" "075: a derived Roth book" "forward_log_entries_derived"
fw_refused "$(dentry); $(dline_of 1 0.6137); $drank" "075: a weight that is not one over the names held" "at one weight"
fw_refused "$(dentry); $(dline_of 2 1); $drank" "075: a line past the names held" "at one weight"
fw_refused "$(dentry); $dline; INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1), ('$E5', 'BBB', 48213)" "075: a figure for a place" "by its places"
fw_refused "$(dentry); $dline; INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 2)" "075: places that do not start at 1" "by its places"
fw_refused "$(dentry contribution "'three-ideas'"); $dline; $drank" "075: a list under a name like our own models'" "forward_log_entries_derived"
# As the login itself (038's way): what it had refused, at once or at commit, reaches the server's log without the names.
sql "ALTER ROLE forward_log_writer LOGIN PASSWORD 'writer-test'"
as075() { PGPASSWORD=writer-test psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -h "${PGHOST:-localhost}" -U forward_log_writer -d "$db" -c "$1"; }
[ "$(as075 "SHOW log_min_messages")" = "panic" ] || fail "075: a refused row's names would reach the server's log"
if out="$(as075 "SET log_min_messages = 'warning'" 2>&1)"; then fail "075: the writer can turn its logging back on"; fi
marked() { echo "$(panels="${dpanels/\"unpriced\": []/\"unpriced\": [\"$1\"]}" dentry contribution "" 12 "$dtags" "'sharadar_ideas', false, ARRAY['not_named'], $2"); $dline; $drank"; }
if docker inspect pg >/dev/null 2>&1; then
  fw_refused "$(marked MARK075OWNER 5)" "075: a marked list, by the owner's session" "forward_log_entries_derived"
  if out="$(as075 "$(marked MARK075NOW 5)" 2>&1)"; then fail "075: a marked list at place 5 was accepted"; fi
  grep -q "forward_log_entries_derived" <<<"$out" || fail "075: the login's list: wrong failure at once: $out"
  if out="$(as075 "$(marked MARK075LATE 101)" 2>&1)"; then fail "075: a marked list with a name past its book was accepted"; fi
  grep -q "is its first names, each with a line" <<<"$out" || fail "075: the login's list: wrong failure at commit: $out"
  sleep 1
  log="$(docker logs pg 2>&1)"
  grep -q MARK075OWNER <<<"$log" || fail "075: the server's log does not hold a refused list, so this shows nothing"
  if grep -qE 'MARK075(NOW|LATE)' <<<"$log"; then fail "075: a name of a list the writer had refused is in the server's log"; fi
elif [ -n "${CI:-}" ]; then
  fail "075: no container pg to read the server's log from"
fi
sql "ALTER ROLE forward_log_writer NOLOGIN PASSWORD NULL"
for at in 0001-01-01T00:00:00 2099-04-20T22:00:00 2099-05-20T22:00:00 9999-12-31T23:59:59.482130; do
  fw_refused "$(panels="${dpanels/2099-04-30T22:00:00/$at}" dentry); $dline; $drank" "075: a figure as the time of the prices: $at" "of the days around its first open"
done
fw_refused "$(panels="${dpanels/2099-04-30T22/2099-04-31T22}" dentry); $dline; $drank" "075: a day that does not exist" "out of range"
fw_refused "$(dentry); $dline; $drank; $(msg "$E5" ranked 48213 AAA)" "075: a derived list with a message line" "has no message line"
fw_refused "$(dentry contribution "'m9'" 12 "ARRAY['derived:sharadar', 'free:roe=0.31']" "$ours"); $dline; $drank" "075: a figure for a source" "forward_log_entries_free"
fw_refused "$(dentry contribution "" 12 "$dtags" "'elastic_net', false, ARRAY['not_named'], 101"); $dline; $drank" "075: a list under a kind of our own models" "forward_log_entries_derived"
fw_refused "$(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)" "" "'sharadar_ideas', false, ARRAY['split'], 5"); $(line "$E5" 1 AAA 10 "$r0"); $(ranking "$E5" AAA 1)" "075: a model of ours under a list's kind, which the alert's count leaves out" "forward_log_entries_derived"
fw_refused "$(entry "$E5" 2099-05 contribution "'sharadar-ideas'" 12 NULL "$(hx 99)" "$(hx ab)"); $(line "$E5" 1 AAA 10 "$r0"); $(ranking "$E5" AAA 1)" "075: a model of ours under a list's name" "forward_log_entries_derived"
for at in 5 100 10000 48213; do
  fw_refused "$(dentry contribution "" 12 "$dtags" "'sharadar_ideas', false, ARRAY['not_named'], $at"); $dline; $drank" "075: a list at place $at" "forward_log_entries_derived"
done
staged="$(dentry)"
fw_refused "${staged/untested/paper}; $dline; $drank" "075: a list of another stage" "forward_log_entries_derived"
# The book is the ranking's first names, each with its line or said to have no price. Two held, of three ranked.
two075="${dpanels/\"book_names\": \"1\"/\"book_names\": \"2\"}"
book075() { # names without a price, then lines "rank symbol weight"; the ranking is AAA, BBB, CCC
  local said="${two075/\"unpriced\": []/\"unpriced\": [$1]}" l; shift
  panels="$said" dentry
  echo "; INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1), ('$E5', 'BBB', 2), ('$E5', 'CCC', 3)"
  for l in "$@"; do
    set -- $l
    echo "; INSERT INTO forward_log_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date, ref_fetch_id) VALUES ('$E5', $1, '$2', $3, 10, $r0, '00000000-0000-0000-0000-0000000000ff')"
  done
}
for good075 in '|1 AAA 0.5|2 BBB 0.5' '"BBB"|1 AAA 0.5'; do
  IFS='|' read -r -a parts <<<"$good075"
  fw "BEGIN; $(book075 "${parts[@]}"); SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK" >/dev/null || fail "075: a whole book is refused: $good075"
done
for bad in '|1 AAA 0.5' '|2 BBB 0.5' '|1 AAA 0.5|2 CCC 0.5' '|1 BBB 0.5|2 AAA 0.5' '"CCC"|1 AAA 0.5' '"BBB", "CCC"|1 AAA 0.5' '"BBB", "BBB"|1 AAA 0.5'; do
  IFS='|' read -r -a parts <<<"$bad"
  fw_refused "BEGIN; $(book075 "${parts[@]}"); COMMIT" "075: a book that is not the ranking's first names: $bad" "is its first names, each with a line"
done
fw_refused "BEGIN; $(book075 '"BBB"' '1 AAA 0.5' '2 BBB 0.5'); COMMIT" "075: a line of a name said to have no price" "first names that have a price"
fw_refused "$(panels="$two075" dentry); INSERT INTO forward_log_lines (entry_id, rank, symbol, weight, ref_close, ref_close_date, ref_fetch_id) VALUES ('$E5', 1, 'AAA', 0.5, 10, $r0, '00000000-0000-0000-0000-0000000000ff'), ('$E5', 2, 'BBB', 0.5, 10, $r0, '00000000-0000-0000-0000-0000000000ff'); INSERT INTO forward_log_rankings (entry_id, symbol, rank) VALUES ('$E5', 'AAA', 1)" "075: more held than ranked" "is its first names, each with a line"
# Each other shape of what the list says of itself, a figure written as text among them.
derived_panels() { sql "SELECT public.forward_log_derived_panels($1)"; }
[ "$(derived_panels "'$dpanels'")" = t ] || fail "075: the shape the rig writes is refused"
[ "$(derived_panels "jsonb_set('$dpanels', '{0,unpriced}', '[\"BRK.B\", \"AAA\"]')")" = t ] || fail "075: names without a price are refused"
[ "$(derived_panels "jsonb_set('$dpanels', '{1,prices_as_of}', '\"2099-04-30T22:00:00.123456+00:00\"')")" = t ] || fail "075: a time with its fraction is refused"
while IFS='|' read -r at value; do
  [ "$(derived_panels "jsonb_set('$dpanels', '{$at}', '$value')")" = f ] || fail "075: panels with $value at $at are taken"
done <<'BAD'
0,score|"0.5"
0,score|0.5
0,version|"0.5"
0,version|"roe0-31"
0,version|0.5
0,version|null
0,mode|"0.5"
0,derived_from|"norgate"
0,inputs_sha|"0.5"
0,book_names|"0"
0,book_names|"1000"
0,book_names|"1.5"
0,book_names|1
0,made_of|"sec"
0,made_of|["roe=0.31"]
0,made_of|["roe31"]
0,made_of|["___"]
0,made_of|[0.31]
0,unpriced|"AAA"
0,unpriced|["0.5"]
0,unpriced|[0.5]
0,unpriced|["AAA", null]
0,unpriced|[["AAA"]]
1,prices_as_of|"0.5"
1,prices_as_of|null
1,roe|"0.31"
0|"AAA"
1|7
2|{"roe": "0.31"}
BAD
for bad in "NULL" "'null'" "'{}'" "'[]'" "'7'" "'\"0.5\"'" "'[{}, {}]'" "'$dpanels'::jsonb - 1" "'$dpanels'::jsonb #- '{0,book_names}'"; do
  [ "$(derived_panels "$bad")" = f ] || fail "075: panels $bad are taken"
done
fw_refused "$(panels='[{"score": "0.5"}]' dentry); $dline; $drank" "075: a figure as text in what a derived list says of itself" "forward_log_entries_derived"
fw_refused "$(dentry contribution "'0.5'"); $dline; $drank" "075: a figure for a derived list's model" "forward_log_entries_derived"
fw_refused "$(code="'0.5'" dentry); $dline; $drank" "075: a figure for a derived list's code" "forward_log_entries_derived"
fw_refused "$(criteria="'0.5'" dentry); $dline; $drank" "075: a figure for a derived list's definition" "forward_log_entries_derived"
fw_refused "$(panels="$mixdef" dentry contribution "$mix" NULL "$dtags" "'equal_weight_mix', false, ARRAY['not_named'], 101"); $dline; $drank" "075: a derived mix, which breaks several parts of the shape" "forward_log_entries_derived"
# 075 again, as after a lost ledger, changes nothing; and a function of its names that an application role owns is not adopted.
rules() { sql "SELECT md5(string_agg(d, '|' ORDER BY d)) FROM (
  SELECT conname || pg_get_constraintdef(oid) AS d FROM pg_constraint WHERE conrelid::regclass::text LIKE 'forward_log%'
  UNION ALL SELECT tgrelid::regclass::text || pg_get_triggerdef(oid) || tgenabled::text FROM pg_trigger WHERE tgrelid::regclass::text LIKE 'forward_log%' AND NOT tgisinternal
  UNION ALL SELECT pg_get_functiondef(oid) || coalesce(proacl::text, '') FROM pg_proc WHERE proname LIKE 'forward_log%' AND prokind = 'f'
  UNION ALL SELECT attrelid::regclass::text || attname || attnotnull::text FROM pg_attribute WHERE attrelid::regclass::text LIKE 'forward_log%' AND attnum > 0) x"; }
before="$(snapshot) $(rules)"
again075() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '075'"
  migrate 2>&1
}
out="$(again075)" || fail "075 re-run: $out"
[ "$(snapshot) $(rules)" = "$before" ] || fail "the re-run of 075 changed the forward log or a rule of it"
for f in "forward_log_tags_derived(text[], text[])" "forward_log_derived_panels(jsonb)" "forward_log_score_guard()" "forward_log_derived_whole()"; do
  sql "ALTER FUNCTION $f OWNER TO marketstore"
  if out="$(again075)"; then fail "075 adopted $f, which marketstore owns"; fi
  grep -q "refusing to replace functions not owned by" <<<"$out" || fail "075: wrong refusal of marketstore's function: $out"
  sql "ALTER FUNCTION $f OWNER TO CURRENT_USER"
done
out="$(again075)" || fail "075 re-run: $out"
if out="$(sql "BEGIN; ALTER TABLE forward_log_entries DISABLE TRIGGER USER; UPDATE forward_log_entries SET subscription_ids = ARRAY['sharadar/x'], vendor_tags = $dtags WHERE entry_id = '$E1'; ROLLBACK" 2>&1)"; then fail "075: a derived entry names a subscription"; fi
grep -q forward_log_entries_free <<<"$out" || fail "075: a derived entry with a subscription: wrong failure: $out"
# Every query of the page, as that login: a month with entries, and one with none.
page_sql() { # month
  DASH="$chart/../../../platform/observability/files/private-orgs/monthly-ranking.json" MONTH="$1" python3 -I - <<'PY'
import json, os
d = json.load(open(os.environ["DASH"]))
panels = [q for p in d["panels"] for q in [p, *p.get("panels", [])]]   # those inside the closed row too
queries = [v["query"] for v in d["templating"]["list"]] + [t["rawSql"] for p in panels for t in p.get("targets", [])]
assert len(queries) == 21, len(queries)
for q in queries:
    q = q.replace("$period", os.environ["MONTH"])
    assert "$" not in q, q
    print(q + ";")
PY
}
for month in 2099-04 1999-01; do
  page_sql "$month" >"$work/page052.sql" || fail "052: reading the page's queries"
  PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page052.sql" >"$work/page052.$month" || fail "052: a query of the page fails as the login"
done
grep -q "^$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM')")$" "$work/page052.1999-01" || fail "052: the current month is not offered"
[ "$(grep -c 'no ranking recorded for this month' "$work/page052.1999-01")" = 2 ] || fail "052: an empty month does not say so for both books"
[ "$(grep -c 'no ranking recorded for this month' "$work/page052.2099-04")" = 1 ] || fail "052: the Roth book without a ranking does not say so"
grep -q '^New money|[0-9]*: 12m elastic net|untested|12.89|' "$work/page052.2099-04" ||
  fail "052: the record: $(cat "$work/page052.2099-04")"
grep -q '|2099-01|m1$' "$work/page052.2099-04" || fail "052: the record does not say which model and month a line is: $(cat "$work/page052.2099-04")"
grep -q '^New money|[0-9]*: 12m elastic net|.*|1m: 1|' "$work/page052.2099-04" || fail "052: the record does not count its months: $(cat "$work/page052.2099-04")"
# The operator's picks are scored in the report (above) and nowhere in what this login can read.
[ "$(page "SELECT string_agg(DISTINCT book, ',' ORDER BY book) FROM forward_log_record_v")" = "contribution,roth_monthly" ] || fail "052: the record's books: $(page "SELECT string_agg(DISTINCT book, ',') FROM forward_log_record_v")"
[ "$(sql "SELECT count(*) FROM (SELECT book, label, horizon_months, points, entries, status FROM forward_log_report() WHERE section = 'record' AND book <> 'operator' EXCEPT ALL SELECT book, label, horizon_months, points, entries, status FROM forward_log_record_v) d")" = 0 ] || fail "052: the record differs from the report"
for q in "SELECT count(*) FROM monthly_report_v" "SELECT count(*) FROM forward_log_report()"; do
  if out="$(page "$q" 2>&1)"; then fail "052: the private Grafana can run: $q"; fi
  grep -q "permission denied" <<<"$out" || fail "052: $q failed otherwise: $out"
done
if out="$(sql "SET ROLE grafana; SELECT count(*) FROM forward_log_record()" 2>&1)"; then fail "052: the main Grafana runs the record"; fi
for t in forward_log_entries forward_log_lines forward_log_rankings forward_log_message_lines forward_log_events monthly_report_v \
  forward_log_models_v forward_log_ranking_v forward_log_head_v forward_log_record_v; do
  if out="$(sql "SET ROLE grafana; SELECT count(*) FROM $t" 2>&1)"; then fail "052: the main Grafana reads $t"; fi
  grep -q "permission denied" <<<"$out" || fail "052: reading $t failed otherwise: $out"
done
if out="$(sql "SET ROLE grafana; SELECT count(*) FROM forward_log_report()" 2>&1)"; then fail "052: the main Grafana runs the report"; fi
for t in forward_log_entries forward_log_rankings forward_log_lines kalshi_trade_log operator_pick_entries operator_pick_lines; do
  if out="$(page "SELECT count(*) FROM $t" 2>&1)"; then fail "052: the private Grafana reads the table $t"; fi
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '052'"
out="$(migrate)" || fail "052 re-run: $out"

echo "== how each fifth of volatility turned out (067): written whole and once by the log's writer, and never changed"
[ "$(sql "SELECT count(*) FROM volatility_fifth_outcomes")" = 0 ] || fail "067: figures in the migration"
out67() { # fifth months figures [source] [day it was made]
  echo "INSERT INTO volatility_fifth_outcomes (fifth, months, first_month, last_month, doubled, lost_half, middle, average, source, made_at) VALUES ($1, $2, '1998-03', '2016-12', $3, '${4:-a test}', TIMESTAMPTZ '2020-01-0${5:-1} 00:00:00+00')"
}
day67="TIMESTAMPTZ '2020-01-01 00:00:00+00'"
set67() { # [when it was made] [source]
  echo "INSERT INTO volatility_fifth_outcomes (source, made_at, fifth, months, first_month, last_month, doubled, lost_half, middle, average)
        SELECT '${2:-a result}', ${1:-$day67}, f, m, '1998-03', '2016-12', 0.1, 0.1, 0, 0 FROM generate_series(1, 5) f, unnest(ARRAY[12, 36]) m"
}
now67="SET CONSTRAINTS ALL IMMEDIATE" # what a commit would check
[ "$(fw "BEGIN; $(set67); $now67; SELECT count(*) FROM volatility_fifth_outcomes; ROLLBACK")" = 10 ] || fail "067: a whole result is refused"
[ "$(fw "BEGIN; $(set67); $(set67 "$day67" another); $now67; SELECT count(*) FROM volatility_fifth_outcomes; ROLLBACK")" = 20 ] || fail "067: a second result is refused"
# Each limit is itself allowed: all lost, none doubled, all doubled, and one month alone.
[ "$(fw "BEGIN; INSERT INTO volatility_fifth_outcomes SELECT 'x', now(), f, m, '2016-12', '2016-12', d, 1 - d, -1, -1 FROM generate_series(1, 5) f, unnest(ARRAY[12, 36], ARRAY[0, 1]) u (m, d);
  $now67; SELECT count(*) FROM volatility_fifth_outcomes; ROLLBACK")" = 10 ] || fail "067: figures at their limits are refused"
fw_refused "BEGIN; $(set67) LIMIT 9; $now67; COMMIT" "067: nine rows of ten" "five fifths at 12 and at 36 months"
fw_refused "BEGIN; $(set67 "$day67 + f * INTERVAL '1 day'"); $now67; COMMIT" "067: a result made at five times" "all made at one time"
for ahead67 in "TIMESTAMPTZ 'infinity'" "now() + INTERVAL '1 second'"; do fw_refused "$(set67 "$ahead67")" "067: a result made at $ahead67" "check constraint"; done
for i67 in 0 1 4 5 6 7 8 9; do # every column but the two of the key that say which row
  row67=("'x'" "$day67" 5 12 "'1998-03'" "'2016-12'" 0.1 0.1 0.1 0.1)
  row67[i67]=NULL
  fw_refused "INSERT INTO volatility_fifth_outcomes VALUES ($(
    IFS=,
    echo "${row67[*]}"
  ))" "067: a row without its value $i67" "not-null constraint"
done
fw_refused "BEGIN; $(set67); $(set67); COMMIT" "067: a result twice" "duplicate key"
fw_refused "INSERT INTO volatility_fifth_outcomes VALUES ('x', '2020-01-01', 5, 12, '1998-03', '2016-12', 0, 0, 0, 0, now() - INTERVAL '1 day')" "067: an earlier time" "own time"
fw_refused "INSERT INTO volatility_fifth_outcomes VALUES ('x', '2020-01-01', 5, 12, '1998-03', '2016-12', 0, 0, 0, 0, now() + INTERVAL '1 day')" "067: a time to come" "own time"
for change in "UPDATE volatility_fifth_outcomes SET doubled = 0" "DELETE FROM volatility_fifth_outcomes" "TRUNCATE volatility_fifth_outcomes"; do
  fw_refused "$change" "067: $change by the writer" "permission denied"
  if out="$(sql "$change" 2>&1)"; then fail "067: the owner ran $change"; fi
  grep -q "insert-only" <<<"$out" || fail "067: $change failed otherwise: $out"
done
if out="$(sql "BEGIN; GRANT INSERT ON volatility_fifth_outcomes TO marketstore; SET LOCAL ROLE marketstore; INSERT INTO volatility_fifth_outcomes VALUES ('x', '2020-01-01', 5, 12, '1998-03', '2016-12', 0, 0, 0, 0, '2020-01-02'); ROLLBACK" 2>&1)"; then fail "067: the store wrote the history"; fi
grep -q "is written only by forward_log_writer" <<<"$out" || fail "067: the store was refused for another reason: $out"
for bad in "0 12 0.1, 0.1, 0, 0" "5 12 0.1, 0.1, 'Infinity', 0" "5 12 0.1, 0.1, 0, 'Infinity'" "6 12 0.1, 0.1, 0, 0" "5 24 0.1, 0.1, 0, 0" "5 12 -0.1, 0.1, 0, 0" "5 12 0.1, -0.1, 0, 0" "5 12 0.6, 0.6, 0, 0" \
  "5 12 0.1, 0.1, -1.1, 0" "5 12 0.1, 0.1, 0, -1.1" "5 12 0.1, 0.1, 'NaN', 0" "5 12 0.1, 0.1, 0, 'NaN'"; do
  read -r f67 m67 rest67 <<<"$bad"
  if out="$(sql "$(out67 "$f67" "$m67" "$rest67")" 2>&1)"; then fail "067: history of $bad"; fi
  grep -q "check constraint" <<<"$out" || fail "067: $bad failed otherwise: $out"
done
for bad in "'1998-13', '2016-12', 0.1, 0.1, 0, 0, 'a'" "'1998-00', '2016-12', 0.1, 0.1, 0, 0, 'a'" "'1998-03', '2016-13', 0.1, 0.1, 0, 0, 'a'" "'1998-03', '2016', 0.1, 0.1, 0, 0, 'a'" "'2016-12', '1998-03', 0.1, 0.1, 0, 0, 'a'" "'1998-03', '2016-12', 0.1, 0.1, 0, 0, ' '"; do
  if out="$(sql "INSERT INTO volatility_fifth_outcomes (fifth, months, first_month, last_month, doubled, lost_half, middle, average, source, made_at) VALUES (5, 12, $bad, '2020-01-01')" 2>&1)"; then fail "067: history of $bad"; fi
  grep -q "check constraint" <<<"$out" || fail "067: $bad failed otherwise: $out"
done
for role in marketstore grafana grafana_schwab_ddowell; do # the page reads the view of 068
  [ "$(sql "SELECT has_table_privilege('$role', 'volatility_fifth_outcomes', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "067: $role has a right on the history"
done
[ "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE TRIGGER|CREATE CONSTRAINT TRIGGER|REVOKE ALL|GRANT SELECT)|refusing to adopt" \
  "$chart/migrations/067_volatility_fifth_outcomes.sql" | uniq | paste -sd ',' -)" \
  = "CREATE TABLE,CREATE OR REPLACE FUNCTION,LOCK TABLE,refusing to adopt,CREATE TRIGGER,CREATE CONSTRAINT TRIGGER,REVOKE ALL,GRANT SELECT" ] ||
  fail "067: ownership is not asked between making the objects and using them" # as 066's
for theirs in "TABLE volatility_fifth_outcomes" "FUNCTION volatility_fifth_outcomes_guard()" "FUNCTION volatility_fifth_outcomes_whole()"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/067_volatility_fifth_outcomes.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "067: adopts the store's $theirs"; fi
  grep -q '067: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "067: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '067'"
out="$(migrate 2>&1)" || fail "067 re-run: $out"

echo "== the picks and why (068): in words, with the history of their fifth beside them"
picks68="SELECT string_agg(concat_ws('|', name, rank, symbol, counted_for, coalesce(counted_against, '-'), coalesce(fifth::text, '-'), coalesce(note, '-')), ',' ORDER BY book, number, rank) FROM forward_log_picks_v WHERE period ="
is68() { [ "$2" = "$3" ] || fail "068: $1: $2"; }
# E1 has a split, E3 a reason why there is none, and the entries of April were recorded without either.
is68 "a split, and none" "$(page "$picks68 '2099-01'")" "1: 12m elastic net|1|AAA|a phrase|another|5|-,1: 1m elastic net|1|BBB|no reasons: why|-|-|no fifths recorded for this model"
is68 "entries without reasons" "$(page "SELECT string_agg(DISTINCT concat_ws('|', counted_for, coalesce(counted_against, '-'), coalesce(fifth::text, '-'), coalesce(note, '-')), ',') FROM forward_log_picks_v WHERE period = '2099-04'")" "no reasons recorded|-|-|-"
[ "$(page "SELECT count(*) FROM forward_log_picks_v")" = "$(sql "SELECT count(*) FROM forward_log_lines JOIN forward_log_entries USING (entry_id) WHERE book <> 'comparator'")" ] || fail "068: the view lost or doubled a pick"
# Four names ranked and three held, so a pick's place is not its position among the picks and BBB is no pick. The set is of a
# later day: small parts, two reasons for with none against, and a name without a fifth.
is68 "held and ranked, small parts, no fifth, recorded later" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(ranking "$E66" DDD 4); $(line "$E66" 2 CCC 10 "$r0"); $(line "$E66" 3 DDD 10 "$r0");
  INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-08-31 23:00:00-04');
  $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL"); $(name66 "$E66" BBB "2, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['not held'], NULL");
  $(name66 "$E66" CCC "1, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one', 'two'], NULL"); $(name66 "$E66" DDD "NULL, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], 'two'");
  SET LOCAL ROLE grafana_schwab_ddowell; $picks68 '2099-09'; ROLLBACK")" \
  "1: 12m elastic net|1|AAA|nothing stands out|-|5|reasons recorded later, on 2099-08-31,1: 12m elastic net|3|CCC|one; two|-|1|reasons recorded later, on 2099-08-31,1: 12m elastic net|4|DDD|one|two|-|reasons recorded later, on 2099-08-31; no fifth recorded for this stock"
# A held name that its ranking lacks (018 does not ask for it) is shown, without a place, reasons or
# a fifth, never as neutral, and without the day the others' reasons were recorded.
is68 "a pick its ranking lacks" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(line "$E66" 2 ZZZ 10 "$r0"); 
  INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-08-31 23:00:00-04');
  $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], 'two'");
  SELECT string_agg(concat_ws('|', coalesce(rank::text, '-'), symbol, counted_for, coalesce(counted_against, '-'), coalesce(fifth::text, '-'), coalesce(note, '-')), ',' ORDER BY symbol) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" \
  "1|AAA|one|two|5|reasons recorded later, on 2099-08-31,-|ZZZ|no reasons recorded|-|-|not in the recorded ranking"
# Later is more than a day after the entry, or from the month's first open on: here an hour before it and at it, of an entry of that morning.
# The first open is worked out in the view, so it is compared with 018's own for three years of months.
[ "$(sql "SELECT count(*) FROM generate_series(DATE '2027-01-01', DATE '2029-12-01', INTERVAL '1 month') m, LATERAL (SELECT m::date AS first) f
  WHERE (f.first + CASE extract(isodow FROM f.first) WHEN 6 THEN 2 WHEN 7 THEN 1 ELSE 0 END + TIME '09:30') AT TIME ZONE 'America/New_York' = forward_log_first_open(to_char(m, 'YYYY-MM'))")" = 36 ] || fail "068: the first open is not 018's"
for h68 in "08:30 -" "09:30 2099-09-01"; do
  is68 "recorded at ${h68% *} on the first weekday" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; SET LOCAL session_replication_role = replica;
    UPDATE forward_log_entries SET recorded_at = TIMESTAMPTZ '2099-09-01 07:00:00-04' WHERE entry_id = '$E66'; SET LOCAL session_replication_role = origin;
    INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-09-01 ${h68% *}:00-04');
    $(name66 "$E66" AAA "$good"); SELECT coalesce(max(reasons_later)::text, '-') FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "${h68#* }"
done
for h68 in "23 0" "25 1"; do
  is68 "recorded ${h68% *} hours after its entry" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66;
    INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', now() + INTERVAL '${h68% *} hours');
    $(name66 "$E66" AAA "$good"); SELECT count(note) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "${h68#* }"
done
# A late set that says why there are no reasons added none: neither the note nor the day says so.
is68 "no reasons, said late" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66;
  INSERT INTO forward_log_reasons (entry_id, inputs, base, why_none, code_sha, recorded_at) VALUES ('$E66', '{}', NULL, 'why', 'c0de', TIMESTAMPTZ '2099-09-01 12:00:00-04');
  $(name66 "$E66" AAA "4, NULL, NULL, NULL, NULL"); SELECT concat_ws('|', count(*), max(counted_for), count(note), count(reasons_later)) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "1|no reasons: why|0|0"
# An entry with a tag that is not free gives no name here either.
is68 "a licensed entry's names" "$(sql "BEGIN; ALTER TABLE forward_log_entries DROP CONSTRAINT forward_log_entries_free;
  $(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)" "ARRAY['sharadar:x']"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1);
  SET LOCAL ROLE grafana_schwab_ddowell; SELECT count(*) FROM forward_log_picks_v WHERE period = '2099-05'; ROLLBACK")" 0
# The page's own query puts each holding period's history beside its fifth, and leaves the columns empty without one.
{
  echo "BEGIN; $(out67 5 12 "0.12, 0.13, -0.01, 0.14"); $(out67 5 36 "0.36, 0.37, -0.02, 0.38"); $(out67 1 12 "0.9, 0.05, 0.6, 0.7"); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} >"$work/page068.sql"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page068.sql" >"$work/page068" || fail "068: a query of the page fails"
grep -qxF '1: 12m elastic net|1|AAA||a phrase|another||5, most volatile|0.12|0.13|-0.01|0.14|0.36|0.37|-0.02|0.38|' "$work/page068" || fail "068: the page's picks: $(cat "$work/page068")"
grep -qxF '1: 1m elastic net|1|BBB||no reasons: why||||||||||||no fifths recorded for this model' "$work/page068" || fail "068: the page's picks without a fifth: $(cat "$work/page068")"
# Of two results the page shows the one made last, whichever its name and whichever was copied last; of two made at once always the same.
for made68 in "1 2 b 0.2|0.2" "2 1 a 0.1|0.1" "1 1 b 0.2|0.2"; do
  read -r a68 b68 which68 want68 <<<"$made68"
  # The older result is copied a day after the newer one, so an order by the time of the copy would show it.
  {
    echo "BEGIN; ALTER TABLE volatility_fifth_outcomes DISABLE TRIGGER USER;"
    for m68 in 12 36; do
      out67 5 "$m68" "0.1, 0.1, 0.1, 0.1" a "$a68"
      echo ";"
      out67 5 "$m68" "0.2, 0.2, 0.2, 0.2" b "$b68"
      echo ";"
    done
    echo "UPDATE volatility_fifth_outcomes SET recorded_at = recorded_at + INTERVAL '1 day' WHERE source <> '$which68';"
    echo "SET LOCAL ROLE grafana_schwab_ddowell;"
    page_sql 2099-01
    echo "ROLLBACK;"
  } >"$work/page068.sql"
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page068.sql" >"$work/page068" || fail "068: a query of the page fails with two results"
  [ "$(grep -F '|AAA||a phrase|' "$work/page068")" = "1: 12m elastic net|1|AAA||a phrase|another||5, most volatile|$want68|$want68|$want68|$want68|" ] || fail "068: not result $which68, made last: $(cat "$work/page068")"
done
# A mix has no split and still has its fifths, with their history beside them. The page puts them in order, whichever was stored first.
{
  echo "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $(out67 5 12 "0.12, 0.13, -0.01, 0.14"); $(out67 3 36 "0.36, 0.37, -0.02, 0.38"); $(out67 1 36 "0.46, 0.47, -0.03, 0.48"); $three66; $(ranking "$E66" DDD 4); $(line "$E66" 3 DDD 10 "$r0"); $(line "$E66" 2 CCC 10 "$r0"); $(of66 "$E66" "'{}'" NULL "'why'");
  $(name66 "$E66" AAA "5, NULL, NULL, NULL, NULL"); $(name66 "$E66" BBB "2, NULL, NULL, NULL, NULL"); $(name66 "$E66" CCC "3, NULL, NULL, NULL, NULL"); $(name66 "$E66" DDD "1, NULL, NULL, NULL, NULL"); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-09
  echo "ROLLBACK;"
} >"$work/page068.sql"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page068.sql" >"$work/page068" || fail "068: a query of the page fails for a mix"
[ "$(grep '^1: .*|no reasons: why|' "$work/page068")" = '1: 12m elastic net|1|AAA||no reasons: why|||5, most volatile|0.12|0.13|-0.01|0.14|||||
1: 12m elastic net|3|CCC||no reasons: why|||3|||||0.36|0.37|-0.02|0.38|
1: 12m elastic net|4|DDD||no reasons: why|||1, calmest|||||0.46|0.47|-0.03|0.48|' ] || fail "068: the page's picks of a mix: $(cat "$work/page068")"
# The company beside the symbol: the listing's name without the kind of share. A pick without a security id has none.
while IFS='|' read -r listed68 want68; do
  is68 "the company of '$listed68'" "$(sql "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; ALTER TABLE forward_log_lines DISABLE TRIGGER USER; $three66; $(line "$E66" 2 CCC 10 "$r0");
    INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for) VALUES ($listed68, 'common', '2099-08-01', gen_random_uuid(), 'new_symbol');
    UPDATE forward_log_lines SET security_id = (SELECT max(security_id) FROM securities) WHERE entry_id = '$E66' AND symbol = 'AAA'; SET CONSTRAINTS ALL DEFERRED;
    INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha) VALUES ('$E66', $two, 0.1, 'c0de');
    INSERT INTO forward_log_reason_names (entry_id, symbol, fifth, parts, standings, in_favour, against, apart) VALUES ('$E66', 'AAA', $good, 'one; two');
    SET LOCAL ROLE grafana_schwab_ddowell; SELECT string_agg(concat_ws('|', symbol, coalesce(company, '-'), coalesce(apart, '-')), ',' ORDER BY symbol) FROM forward_log_picks_v WHERE period = '2099-09'; ROLLBACK")" "AAA|$want68|one; two,CCC|-|-"
done <<'NAMES'
'Apple Inc. - Common Stock'|Apple Inc.
'Agilent Technologies, Inc. Common Stock'|Agilent Technologies, Inc.
'Alphabet Inc. - Class A Common Stock'|Alphabet Inc.
'Berkshire Hathaway Inc. Class B Common Stock, $5 par'|Berkshire Hathaway Inc.
'Baidu, Inc. - American Depositary Shares, each representing 8 ordinary shares'|Baidu, Inc.
'Accenture plc Class A Ordinary Shares (Ireland)'|Accenture plc
'Common Stock'|-
'Classic Cars Series 7 Co.'|Classic Cars Series 7 Co.
NULL|-
NAMES
for view68 in forward_log_picks_v volatility_fifth_history_v; do
  for role in marketstore grafana forward_log_writer; do
    [ "$(sql "SELECT has_table_privilege('$role', '$view68', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "068: $role has a right on $view68"
  done
  if out="$( (
    echo "BEGIN; ALTER VIEW $view68 OWNER TO marketstore;"
    cat "$chart/migrations/068_monthly_page_picks.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "068: adopts the store's $view68"; fi
  grep -q "068: refusing to adopt objects not owned by .*: $view68 owned by marketstore" <<<"$out" || fail "068: $view68: $out"
done
# Another session could make a view between a check and the CREATE, which cannot be tried here: the order is read.
is68 "the order of the ownership check" "$(grep -oE "^(CREATE OR REPLACE VIEW|REVOKE ALL|GRANT SELECT)|refusing to adopt" "$chart/migrations/068_monthly_page_picks.sql" | uniq | paste -sd ',' -)" \
  "CREATE OR REPLACE VIEW,refusing to adopt,REVOKE ALL,GRANT SELECT"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '068'"
out="$(migrate 2>&1)" || fail "068 re-run: $out"

echo "== the picks against the whole list (069): added once each by the log's writer, when they have come due, and averaged for the page"
[ "$(sql "SELECT count(*) FROM forward_log_against_list")" = 0 ] || fail "069: figures in the migration"
a69() { # period model_id months models picks picks_stopped listed listed_stopped picks_return list_return [recorded_at]
  echo "INSERT INTO forward_log_against_list (period, book, model_id, months, models, picks, picks_stopped, stopped, listed, listed_stopped, picks_return, list_return, code_sha, recorded_at)
        VALUES ('$1', 'contribution', '$2', $3, $4, $5, $6, ${names69:-ARRAY(SELECT 'S' || i FROM generate_series(1, $6) i)}, $7, $8, $9, ${10}, 'c0de', ${11:-now()})"
}
view69="SELECT string_agg(concat_ws('|', model, coalesce(horizon_months::text, '-'), months_held, coalesce(round(picks_return, 4)::text, '-'), coalesce(round(list_return, 4)::text, '-'), coalesce(round(points, 2)::text, '-'), months_behind, picks_stopped, listed_stopped), ',' ORDER BY model, horizon_months, months_held) FROM forward_log_against_list_v"
is69() { [ "$2" = "$3" ] || fail "069: $1: $2"; }
is69 "before any result" "$(page "$view69")" "all|-|1|-|-|-|0|0|0,all|-|3|-|-|-|0|0|0,all|-|12|-|-|-|0|0|0,all|-|36|-|-|-|0|0|0,elastic_net|12|1|-|-|-|0|0|0,elastic_net|12|3|-|-|-|0|0|0,elastic_net|12|12|-|-|-|0|0|0,elastic_net|12|36|-|-|-|0|0|0,lightgbm|1|1|-|-|-|0|0|0,lightgbm|1|3|-|-|-|0|0|0,lightgbm|1|12|-|-|-|0|0|0,lightgbm|1|36|-|-|-|0|0|0"
last69="$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York' - INTERVAL '1 month', 'YYYY-MM')")"
this69="$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM')")"
fw_refused "$(a69 2099-01 m1 1 1 1 0 1 0 0.1 0.1)" "069: a month still to come" "have not been held 1 months"
fw_refused "$(a69 "$this69" all 2 1 1 0 1 0 0.1 0.1)" "069: two months of a month that has begun" "have not been held 2 months"
fw_refused "$(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1)" "069: a month the log has no entry of" "the log has no entry of all"
fw_refused "$(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1 "now() - INTERVAL '1 day'")" "069: an earlier time" "own time"
# An entry of a month gone by cannot be made here through the log's own guards, so they are off for these transactions alone.
gone69="ALTER TABLE forward_log_entries DISABLE TRIGGER USER; ALTER TABLE forward_log_lines DISABLE TRIGGER USER; $(entry "$E66" "$last69" contribution "'m69'" 12 NULL "$head66" "$(hx c6)"); $(line "$E66" 1 S1 10 "$r0"); $(line "$E66" 2 S2 10 "$r0"); SET LOCAL ROLE forward_log_writer"
is69 "a month that has come due" "$(sql "BEGIN; $gone69; $(a69 "$last69" m69 1 1 1 0 2 1 -1 0.1); $(a69 "$last69" all 1 4 1 1 1 1 0.1 -1); SELECT count(*) FROM forward_log_against_list; ROLLBACK")" 2
bad69() { # what, expected error text, statements
  if out="$(sql "BEGIN; $gone69; $3; ROLLBACK" 2>&1)"; then fail "069: $1 was accepted"; fi
  grep -q "$2" <<<"$out" || fail "069: $1: wrong failure: $out"
}
bad69 "a model the month has no entry of" "the log has no entry of m70" "$(a69 "$last69" m70 1 1 1 0 1 0 0.1 0.1)"
bad69 "a result twice" "duplicate key" "$(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1)"
bad69of="$(
  names69="ARRAY['S1', 'S2']"
  a69 "$last69" all 1 1 5 1 5 1 0.1 0.1
)"
bad69 "two names for one that stopped" "check constraint" "$bad69of"
bad69 "a name that is null" "named twice, or was not picked" "$(
  names69="ARRAY[NULL]::text[]"
  a69 "$last69" all 1 1 5 1 5 1 0.1 0.1
)"
bad69 "a stopped pick named twice" "named twice, or was not picked" "$(
  names69="ARRAY['S1', 'S1']"
  a69 "$last69" all 1 1 5 2 5 2 0.1 0.1
)"
bad69 "a stopped stock that was not picked" "named twice, or was not picked" "$(
  names69="ARRAY['S3']"
  a69 "$last69" m69 1 1 5 1 5 1 0.1 0.1
)"
# A list made of licensed data beside the month's model: no result of its own, and its stocks are no picks of ours.
apart69="ALTER TABLE forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_derived; ${gone69%SET LOCAL ROLE forward_log_writer}"
apart69+="$(entry 20000000-0000-0000-0000-000000000691 "$last69" contribution "'sharadar-ideas'" 12 NULL "$(hx c6)" "$(hx c7)" "" "'sharadar_ideas', false, ARRAY['split_special'], 101"); $(line 20000000-0000-0000-0000-000000000691 1 S9 10 "$r0"); SET LOCAL ROLE forward_log_writer"
gone69="$apart69" bad69 "a result of a list made of licensed data" "the log has no entry of sharadar-ideas" "$(a69 "$last69" sharadar-ideas 1 1 1 0 1 0 0.1 0.1)"
gone69="$apart69" bad69 "a stopped stock that such a list alone has" "named twice, or was not picked" "$(
  names69="ARRAY['S9']"
  a69 "$last69" all 1 1 5 1 5 1 0.1 0.1
)"
# A month is over at the close of its last session, whatever weekend or closure follows it.
is69 "last sessions" "$(fw "SELECT string_agg(forward_log_last_session(d)::text, ' ' ORDER BY d) FROM unnest(ARRAY['2024-03-05', '2026-12-31', '2027-01-01', '2027-05-31', '2028-02-10']::date[]) d")" "2024-03-28 2026-12-31 2027-01-29 2027-05-28 2028-02-29"
ends69() { echo "CREATE OR REPLACE FUNCTION public.forward_log_last_session(of_day date) RETURNS date LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS 'SELECT CASE WHEN of_day = to_date(''$last69'', ''YYYY-MM'') THEN (now() AT TIME ZONE ''America/New_York'' - TIME ''16:00'')::date + $1 END'"; }
is69 "a month whose last session has closed" "$(sql "BEGIN; $(ends69 0); $gone69; $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); SELECT count(*) FROM forward_log_against_list; ROLLBACK")" 1
if out="$(sql "BEGIN; $(ends69 1); $gone69; $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); ROLLBACK" 2>&1)"; then fail "069: a month whose last session has not closed"; fi
grep -q "have not been held 1 months" <<<"$out" || fail "069: a month not over failed otherwise: $out"
bad69 "two models under one name" "check constraint" "$(a69 "$last69" m69 1 2 1 0 1 0 0.1 0.1)"
for row69 in "1 0 0 1 0 0.1 0.1" "1 1 2 2 2 0.1 0.1" "1 2 0 1 0 0.1 0.1" "1 1 1 2 0 0.1 0.1" "1 1 0 2 3 0.1 0.1" "0 1 0 1 0 0.1 0.1" "1 1 0 1 0 -1.1 0.1" "1 1 0 1 0 0.1 -1.1" \
  "1 1 0 1 0 'NaN' 0.1" "1 1 0 1 0 0.1 'NaN'" "1 1 0 1 0 'Infinity' 0.1" "1 1 0 1 0 0.1 'Infinity'"; do
  read -r -a of69 <<<"$row69"
  bad69 "a row of $row69" "check constraint" "$(a69 "$last69" all 1 "${of69[@]}")"
done
if out="$(sql "BEGIN; ALTER TABLE forward_log_against_list DISABLE TRIGGER guard; $(a69 2099-01 all 37 1 1 0 1 0 0.1 0.1); ROLLBACK" 2>&1)"; then fail "069: 37 months"; fi
grep -q "check constraint" <<<"$out" || fail "069: 37 months failed otherwise: $out"
if out="$(sql "BEGIN; GRANT INSERT ON forward_log_against_list TO marketstore; SET LOCAL ROLE marketstore; $(a69 "$last69" all 1 1 1 0 1 0 0.1 0.1); ROLLBACK" 2>&1)"; then fail "069: the store wrote a result"; fi
grep -q "is written only by forward_log_writer" <<<"$out" || fail "069: the store was refused for another reason: $out"
for change in "UPDATE forward_log_against_list SET picks_return = 0" "DELETE FROM forward_log_against_list" "TRUNCATE forward_log_against_list"; do
  fw_refused "$change" "069: $change by the writer" "permission denied"
  if out="$(sql "$change" 2>&1)"; then fail "069: the owner ran $change"; fi
  grep -q "insert-only" <<<"$out" || fail "069: $change failed otherwise: $out"
done
act69() { echo "INSERT INTO corporate_actions (source, symbol, action, effective_date, amount, known_at, row_hash) VALUES ('manual', '$1', '$2', '$3', 1, now(), sha256('$1$2$3'))"; }
# A month counts once; m3 took m1's place and goes on with its record; what is held two months has no line.
some69="ALTER TABLE forward_log_against_list DISABLE TRIGGER guard; $(a69 2099-01 all 1 1 10 1 100 5 0.10 0.05); $(a69 2099-04 all 1 1 10 0 100 2 0.02 0.05); $(a69 2099-01 all 2 1 10 1 100 5 9 9);
  $(a69 2099-01 m1 1 1 10 1 100 5 0.10 0.05); $(a69 2099-03 m3 1 1 10 2 100 5 0.30 0.05); $(a69 2099-01 m1 12 1 10 3 100 9 0.40 0.50); $(act69 S1 delisting 2099-01-20);
  $(act69 S1 merger 2099-01-20); $(act69 S2 delisting 2099-04-10); $(act69 S3 merger 2100-02-01); $(act69 S3 merger 2098-12-24)"
is69 "averages" "$(sql "BEGIN; $some69; SET LOCAL ROLE grafana_schwab_ddowell; $view69 WHERE months_behind > 0; ROLLBACK")" \
  "all|-|1|0.0600|0.0500|1.00|2|1|7,elastic_net|12|1|0.2000|0.0500|15.00|2|3|10,elastic_net|12|12|0.4000|0.5000|-10.00|1|3|9"
# How a stopped pick ended is the operator's last word on it, for a day while it was held: S1 was taken over in January and is not known of from March, S3's days are both outside.
is69 "how the stopped picks ended" "$(sql "BEGIN; $some69; SET LOCAL ROLE grafana_schwab_ddowell; SELECT string_agg(concat_ws('|', model, months_held, picks, picks_stopped, picks_taken_over, picks_failed, listed, listed_stopped), ',' ORDER BY model, months_held)
  FROM forward_log_against_list_v WHERE months_behind > 0; ROLLBACK")" "all|1|20|1|1|0|200|7,elastic_net|1|20|3|1|1|200|10,elastic_net|12|10|3|1|1|100|9"
# The page's own queries: these averages, and a month of two models and the mix after a month of as many.
F69=20000000-0000-0000-0000-000000000069 G69=20000000-0000-0000-0000-00000000006a H69=20000000-0000-0000-0000-00000000006b I69=20000000-0000-0000-0000-00000000006c
{
  echo "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $some69; $(out67 1 36 "0.11, 0.05, 0, 0"); $(out67 5 36 "0.15, 0.27, 0, 0"); $three66;
    $(entry "$I69" 2099-09 contribution "'m68'" 1 NULL "$(hx c6)" "$(hx c7)" "" "'lightgbm', false, ARRAY['split_special'], 2"); $(line "$I69" 1 BBB 10 "$r0"); $(ranking "$I69" BBB 1);
    $(entry "$F69" 2099-10 contribution "'m69'" 12 NULL "$(hx c7)" "$(hx d1)"); $(line "$F69" 1 AAA 10 "$r0"); $(line "$F69" 2 CCC 10 "$r0"); $(ranking "$F69" AAA 1); $(ranking "$F69" CCC 2);
    $(entry "$G69" 2099-10 contribution "'m70'" 1 NULL "$(hx d1)" "$(hx d2)" "" "'lightgbm', false, ARRAY['split_special'], 2"); $(line "$G69" 1 AAA 10 "$r0"); $(ranking "$G69" AAA 1);
    $(panels="$mixdef" entry "$H69" 2099-10 contribution "$mix" NULL NULL "$(hx d2)" "$(hx d3)" "" "'equal_weight_mix', false, ARRAY['split_special'], 3"); $(line "$H69" 1 DDD 10 "$r0"); $(ranking "$H69" DDD 1);
    $(of66 "$F69" "$two" 0.1 NULL); $(name66 "$F69" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one', 'two'], 'x'"); $(name66 "$F69" CCC "1, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['three'], NULL");
    SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-10
  echo "ROLLBACK;"
} >"$work/page069.sql"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/page069.sql" >"$work/page069" || fail "069: a query of the page fails"
while IFS= read -r want69; do
  [ "$(grep -cxF -- "$want69" "$work/page069")" = 1 ] || fail "069: the page does not say once: $want69: $(cat "$work/page069")"
done <<'ROWS'
1 stock
Simple model, 1 year ahead|1 of its 2 mainly because: one
Tree model, 1 month ahead|no reasons recorded
AAA||2 of 2|one|x|bumpiest||No check on record
CCC||1 of 2|three||calmest|new|No check on record
ROWS
grep -qE '^Live\|1 month later\|0\.0600*\|0\.0500*\|1\.00*\|2\|1 of 20 picks; 7 of 200 on the list\|taken over: 1, failed: 0, not known: 0$' "$work/page069" || fail "069: the page's record: $(cat "$work/page069")"
grep -qxF 'Live|3 years later||||0||' "$work/page069" || fail "069: an age nothing has reached: $(cat "$work/page069")"
grep -qE '^Simple model, 1 year ahead\|Live\|1 month later\|0\.2000*\|0\.0500*\|15\.00*\|2\|3 of 20 picks; 10 of 200 on the list\|taken over: 1, failed: 1, not known: 1$' "$work/page069" || fail "069: a model's record: $(cat "$work/page069")"
[ "$(grep -cE '^(Simple|Tree) model, 1 (year|month) ahead\|Live\|[13]+2? (month|months|year|years) later\|' "$work/page069")" = 8 ] || fail "069: two models at four ages each: $(cat "$work/page069")"
grep -qE '^Among the calmest\|0\.110*\|0\.050*$' "$work/page069" || fail "069: the risk of the calmest: $(cat "$work/page069")"
grep -qE '^All stocks\|0\.130*\|0\.160*$' "$work/page069" || fail "069: the risk of all stocks: $(cat "$work/page069")"
{
  echo "BEGIN; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 1999-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "069: a query of the page fails for an empty month"
grep -qxF '0 stocks' "$work/page069" || fail "069: an empty month: $(cat "$work/page069")"
if grep -q '^All stocks' "$work/page069"; then fail "069: a risk line without any history"; fi
{
  echo "BEGIN; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "069: a query of the page fails for the first month"
grep -qxF 'AAA||1 of 1|a phrase|another|bumpiest||No check on record' "$work/page069" || fail "069: the first month's pick: $(cat "$work/page069")"
if grep -q 'added later' "$work/page069"; then fail "069: reasons of the recording run said to be added later"; fi
# What the check of a pick found, what is open and of which day it is stand beside the pick, and a takeover in the table above too (082).
{
  echo "BEGIN; INSERT INTO derived.pick_checks (run_id, period, ranked_on, ranking_read_at, symbol, second_source, being_bought, found, still_open, headlines_unread, answers_known, code_version, checked_at)
    VALUES ('00000000-0000-0000-0000-000000000082', '2099-01', '2098-12-31', '2099-01-01 02:00+00', 'AAA', 'agrees', true, '{Agreed to be bought,slow}', '{unread}', 1, 0, 'unknown', '2099-01-02 02:00+00'); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "082: a query of the page fails for a checked month"
grep -qxF 'AAA||1 of 1|a phrase|another|bumpiest||Not fully checked (as of January 1). Found: Agreed to be bought; slow. Still open: unread' "$work/page069" || fail "082: the check beside the pick: $(cat "$work/page069")"
grep -qxF 'AAA||1|Agreed to be bought; slow|January 1' "$work/page069" || fail "082: the takeover: $(cat "$work/page069")"
{
  echo "BEGIN; ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-09-01 12:00:00-04');
    $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], NULL"); SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-09
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page069" || fail "069: a query of the page fails for late reasons"
grep -qxF "**This month's reasons were added later,** on September 1, 2099, from the prices the ranking was made with. The picks did not change." "$work/page069" || fail "069: late reasons are not said to be: $(cat "$work/page069")"
for role in marketstore grafana monthly_report rig_reader; do
  for t in forward_log_against_list forward_log_against_list_v; do
    is69 "$role on $t" "$(sql "SELECT has_table_privilege('$role', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
  done
done
is69 "the page's login on the table" "$(sql "SELECT has_table_privilege('grafana_schwab_ddowell', 'forward_log_against_list', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
is69 "the order of the ownership check" "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE TRIGGER|CREATE OR REPLACE VIEW|REVOKE ALL|GRANT SELECT)|refusing to adopt" \
  "$chart/migrations/069_forward_log_against_list.sql" | uniq | paste -sd ',' -)" \
  "CREATE TABLE,CREATE OR REPLACE FUNCTION,CREATE OR REPLACE VIEW,LOCK TABLE,refusing to adopt,CREATE TRIGGER,REVOKE ALL,GRANT SELECT" # as 066's
for theirs in "TABLE forward_log_against_list" "FUNCTION forward_log_against_list_guard()" "FUNCTION forward_log_last_session(date)" "VIEW forward_log_against_list_v"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/069_forward_log_against_list.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "069: adopts the store's $theirs"; fi
  grep -q '069: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "069: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '069'"
out="$(migrate 2>&1)" || fail "069 re-run: $out"

echo "== the past beside it, and where the final test stands (073): written by the log's writer, and no word of either in the migration"
is73() { [ "$2" = "$3" ] || fail "073: $1: $2"; }
is73 "figures in the migration" "$(sql "SELECT (SELECT count(*) FROM forward_log_past_against_list) + (SELECT count(*) FROM forward_log_final_test) + (SELECT count(*) FROM forward_log_chance)")" 0
day73="TIMESTAMPTZ '2026-12-31 12:00:00+00'"
set73() { # [source] [when it was made] [the return of the picks]
  echo "INSERT INTO forward_log_past_against_list (source, made_at, model, horizon_months, months_held, first_month, last_month, months_behind, picks_return, list_return, picks_stopped, listed_stopped, picks_taken_over, picks_failed)
        SELECT '${1:-a}', ${2:-$day73}, m, h, k, '2006-12', '2018-12', 145, ${3:-0.05}, 0.09, 0.2, 0.05, 0.5, 0.125 FROM (VALUES ('all', 0), ('elastic_net', 1), ('elastic_net', 12), ('lightgbm', 1), ('lightgbm', 12)) x (m, h), unnest(ARRAY[1, 3, 12, 36]) k"
}
now73="SET CONSTRAINTS ALL IMMEDIATE"
is73 "a whole result" "$(fw "BEGIN; $(set73); $now73; SELECT count(*) FROM forward_log_past_against_list; ROLLBACK")" 20
fw_refused "BEGIN; $(set73) LIMIT 19; $now73; COMMIT" "073: nineteen rows of twenty" "at 1, 3, 12 and 36 months"
fw_refused "BEGIN; $(set73) WHERE m <> 'all'; $now73; COMMIT" "073: a result without all the models together" "at 1, 3, 12 and 36 months"
fw_refused "BEGIN; $(set73) WHERE m = 'all'; $now73; COMMIT" "073: a result without any model by itself" "every model of the results before it"
fw_refused "BEGIN; $(set73); $now73; $(set73 b) WHERE (m, h) <> ('lightgbm', 12); COMMIT" "073: a result that lost a model" "every model of the results before it"
fw_refused "BEGIN; $(set73 a "$day73 - k * INTERVAL '1 day'"); $now73; COMMIT" "073: a result made at four times" "all made at one time"
fw_refused "$(set73 a "now() + INTERVAL '1 second'")" "073: a result made later" "check constraint"
fw_refused "$(set73 a "'infinity'")" "073: a result made at no time" "check constraint"
fw_refused "BEGIN; $(set73); $(set73); COMMIT" "073: a result twice" "duplicate key"
row73() { echo "INSERT INTO forward_log_past_against_list (source, made_at, model, horizon_months, months_held, first_month, last_month, months_behind, picks_return, list_return, picks_stopped, listed_stopped, picks_taken_over, picks_failed, recorded_at) VALUES ($1, ${2:-now()})"; }
fw_refused "$(row73 "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "now() - INTERVAL '1 day'")" "073: an earlier time" "own time"
for bad73 in "' ', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 12, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'lightgbm', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 6, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2019-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-13', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 0, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, -1.1, 0.1, 0.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 'NaN', 0.2, 0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 1.2, 0.1, 0.5, 0.1" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, -0.1, 0.5, 0.1" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, NULL" \
  "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.6, 0.5" "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 1.1"; do
  fw_refused "$(row73 "$bad73")" "073: a row of $bad73" "check constraint"
done
# The page's table: the past alone, then beside the live months, until a live year is there; of two past results the one made last, whichever was copied last.
page73="SELECT string_agg(concat_ws('|', part, months_held, round(picks_return, 2), round(points, 1), months_behind), ',' ORDER BY part DESC, months_held) FROM forward_log_page_against_list_v WHERE model = 'all'"
is73 "nothing of either" "$(page "SELECT count(*) || '|' || string_agg(DISTINCT part, ',') || '|' || max(months_behind) FROM forward_log_page_against_list_v")" "12|live|0"
is73 "the past alone, the one made last" "$(sql "BEGIN; $(set73 b "$day73 + INTERVAL '1 hour'" 0.07); $(set73 a); SET LOCAL ROLE grafana_schwab_ddowell; $page73; ROLLBACK")" "past|1|0.07|-2.0|145,past|3|0.07|-2.0|145,past|12|0.07|-2.0|145,past|36|0.07|-2.0|145"
live73="ALTER TABLE forward_log_against_list DISABLE TRIGGER guard; $(a69 2099-01 all 1 1 10 1 100 5 0.10 0.05); $(a69 2099-01 m1 12 1 10 1 100 5 0.10 0.05)"
is73 "the past beside a live month" "$(sql "BEGIN; $(set73); $live73; SET LOCAL ROLE grafana_schwab_ddowell; $page73; ROLLBACK")" "past|1|0.05|-4.0|145,past|3|0.05|-4.0|145,past|12|0.05|-4.0|145,past|36|0.05|-4.0|145,live|1|0.10|5.0|1"
is73 "a live year" "$(sql "BEGIN; $(set73); $live73; $(a69 2099-01 all 12 1 10 1 100 5 0.10 0.05); SET LOCAL ROLE grafana_schwab_ddowell; $page73; ROLLBACK")" "live|1|0.10|5.0|1,live|3|0,live|12|0.10|5.0|1,live|36|0"
{
  echo "BEGIN; $(set73); $live73; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: a query of the page fails"
grep -qE '^Past, not live: 2006 to 2019\|1 year later\|0\.05\|0\.09\|-4\.00*\|145\|at least 20% of the picks; 5% of the list\|taken over: at least 50%, failed: at least 12%$' "$work/page073" || fail "073: the page's past line: $(cat "$work/page073")"
grep -qE '^Past, not live: 2006 to 2021\|3 years later\|' "$work/page073" || fail "073: the years of a past line: $(cat "$work/page073")"
grep -qE '^Live\|1 month later\|0\.100*\|0\.050*\|5\.00*\|1\|1 of 10 picks; 5 of 100 on the list\|' "$work/page073" || fail "073: the page's live line: $(cat "$work/page073")"
if grep -qE '^Live\|3 months later' "$work/page073"; then fail "073: an empty live line beside the past"; fi
for held73 in "NULL, NULL, NULL, NULL||" "0.2, 0.05, NULL, NULL|at least 20% of the picks; 5% of the list|too few to say" "0.2, NULL, NULL, NULL|at least 20% of the picks|too few to say" "0.2, 0.05, 0.9, 0|at least 20% of the picks; 5% of the list|taken over: at least 90%, failed: too few to say"; do
  {
    echo "BEGIN; ALTER TABLE forward_log_past_against_list DISABLE TRIGGER whole; $(row73 "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.05, 0.09, ${held73%%|*}"); SET LOCAL ROLE grafana_schwab_ddowell;"
    page_sql 2099-01
    echo "ROLLBACK;"
  } |
    psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: a query of the page fails for $held73"
  [ "$(grep '^Past' "$work/page073" | cut -d '|' -f 7-)" = "${held73#*|}" ] || fail "073: how the past picks ended, of $held73: $(cat "$work/page073")"
done

# The line on chance (made-up figures): once a result, there with the table's first figure, of the result made last.
luck73() { echo "INSERT INTO forward_log_chance (source, made_at, stocks, first_month, until_month, ahead_month, tenth_month, ahead_year, tenth_year, tenth_12_month, tenth_12_year, tenth_12_year_kept) VALUES ('${1:-a}', ${2:-$day73}, 20, '${3:-1990-12}', '1999-12', 0.514, 0.0123, ${4:-0.505}, 0.1, 0.0045, 0.02, 0.0349)"; }
page_luck73() { {
  echo "BEGIN; $1; SET LOCAL ROLE grafana_schwab_ddowell;"
  page_sql 2099-01
  echo "ROLLBACK;"
} | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: a query of the page fails beside chance"; }
page_luck73 "$(luck73)"
if grep -qi 'by chance' "$work/page073"; then fail "073: a line on chance under a table without a figure"; fi
page_luck73 "$(set73); $(luck73 b "$day73 + INTERVAL '1 hour'"); $(luck73 a "" 1980-01 0.9)"
while IFS= read -r want73; do
  [ "$(grep -cxF -- "$want73" "$work/page073")" = 1 ] || fail "073: the page does not say once: $want73: $(cat "$work/page073")"
done <<'ROWS'
**How far chance alone can go:** from December 1990 to December 1999, before trading costs, 51 of 100 lists of 20 stocks picked by chance from our list did better than the whole list over a year, and the best tenth were ahead by about 10.0 points or more. So one good or bad year says little about skill. This is no test of our picks.
How far chance alone can go. From December 1990 to December 1999, before trading costs, 51 of 100 lists of 20 stocks picked by chance from our list of each month did better than that whole list over a month. The best tenth were ahead by about 1.2 points or more. Over a year it was 51 of 100, and about 10.0 points.
The average of 12 monthly lists strays less. Held a month each, the best tenth were ahead by about 0.5 points or more. Held a year each, it was about 2.0 points when every list had new names, and about 3.5 when many names stayed.
This is no test of our picks: it shows only how far chance went in those years.
ROWS
fw_refused "BEGIN; $(luck73); $(luck73); COMMIT" "073: a result on chance twice" "duplicate key"
fw_refused "$(luck73 a "now() + INTERVAL '1 second'")" "073: a result on chance made later" "check constraint"
fw_refused "$(luck73 a "" 1999-12)" "073: a result on chance of no months" "check constraint"
for bad73 in 1.1 "'NaN'" -0.1; do fw_refused "$(luck73 a "" "" "$bad73")" "073: a share of $bad73" "check constraint"; done

# The final test: its looks in turn, of one model, none after one that was passed; and the top line that each makes, the same day.
today73="(now() AT TIME ZONE 'America/New_York')::date"
said73="$(sql "SELECT to_char($today73, 'FMMonth FMDD, YYYY')")"
to73() { echo "(date_trunc('month', now() AT TIME ZONE 'America/New_York') - make_interval(months => $1) - INTERVAL '1 day')::date"; } # the end of a month: 0 is last month's
look73() {                                                                                                                             # look passed [model] [day] [when it was added] [the month's end it read to: 72 months before the last at the opening]
  echo "INSERT INTO forward_log_final_test (finding, look, found_on, model_id, passed, source, recorded_at, read_to) VALUES ('look', $1, ${4:-$today73}, '${3:-m1}', $2, 'a run', ${5:-now()}, ${6:-$(to73 "72 - 12 * coalesce($1, 0)")})"
}
year73() { echo "INSERT INTO forward_log_final_test (finding, found_on, model_id, passed, source, read_to) VALUES ('live_year', $today73, '${2:-m1}', $1, 'a run', $(to73 0))"; }
log73() { # how many months up to last month have an entry of m1
  echo "ALTER TABLE forward_log_entries DISABLE TRIGGER USER;
        INSERT INTO forward_log_entries (entry_id, period, book, model_id, horizon_months, code_sha, panels, stage, vendor_tags, prev_hash, entry_hash, model, counted, price_basis, place, criteria_sha)
        SELECT gen_random_uuid(), to_char($(to73 0) - make_interval(months => i), 'YYYY-MM'), 'contribution', 'm1', 12, 'c0de', '[]', 'untested', ARRAY['free:schwab'], sha256(('p' || i)::bytea), sha256(('e' || i)::bytea), 'elastic_net', false, ARRAY['split_special'], 1, repeat('a', 40)
          FROM generate_series(0, $1 - 1) i"
}
missed73="$(look73 0 false)"
for k in 1 2 3 4; do missed73+="; $(look73 "$k" false)"; done
line73() { # what, statements, the state, the top line, the sentence under it
  {
    echo "BEGIN; $(log73 12); SET LOCAL ROLE forward_log_writer; $2; SET LOCAL ROLE grafana_schwab_ddowell; SELECT 'state ' || state || ' ' || looks || CASE WHEN opened <> (looks > 0) THEN ' wrong' ELSE '' END FROM forward_log_final_test_v;"
    page_sql 2099-01
    echo "ROLLBACK;"
  } |
    psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page073" || fail "073: $1: a query fails"
  for want73 in "state $3" "$4" "$5"; do [ "$(grep -cxF -- "$want73" "$work/page073")" = 1 ] || fail "073: $1: not once: $want73: $(cat "$work/page073")"; done
}
line73 "before the opening" "SELECT" "not opened 0" "Not known yet. This page is not yet a reason to buy." "The final test, on years no model has seen, has not been opened yet."
line73 "opened, not passed" "$(look73 0 false)" "missed 1" "The model did not pass the final test when it was opened on $said73. This page is not a reason to buy." \
  "This is not the last word: the same test is looked at once a year for five years, and only the last look is final. Looks taken: 1 of 6."
line73 "four yearly looks, none passed" "$missed73" "missed 5" "The model has not passed the final test, last looked at on $said73. This page is not a reason to buy." \
  "This is not the last word: the same test is looked at once a year for five years, and only the last look is final. Looks taken: 5 of 6."
line73 "passed at the opening" "$(look73 0 true)" "passed 1" "Not known yet, but the model passed the final test on $said73. This page is not yet a reason to buy." "Still missing: 12 months of live picks in the range the test predicts."
line73 "passed, and a live year out of the range" "$(look73 0 true); $(year73 false)" "passed 1" "Not known yet, but the model passed the final test on $said73. This page is not yet a reason to buy." "Still missing: 12 months of live picks in the range the test predicts."
line73 "passed at the last look, and a live year in the range" "$missed73; $(look73 5 true); $(year73 false); $(year73 true)" "yes 6" "Yes, so far. The model passed the final test on $said73, and its live picks do as the test predicts." "Yes is about the model: real money stays a decision of its own."
line73 "not passed at any look" "$missed73; $(look73 5 false)" "no 6" "No. The model did not pass the final test at any of its six looks." "The last look was on $said73."
fw_refused "$(look73 1 false)" "073: a yearly look before the opening" "taken in turn"
fw_refused "BEGIN; $(look73 0 false); $(look73 2 false); COMMIT" "073: a look left out" "taken in turn"
fw_refused "BEGIN; $(look73 0 false); $(look73 0 true); COMMIT" "073: the opening twice" "taken in turn"
fw_refused "BEGIN; $(look73 0 true); $(look73 1 true); COMMIT" "073: a look after one that was passed" "taken in turn"
fw_refused "BEGIN; $missed73; $(look73 5 false); $(look73 6 true); COMMIT" "073: a seventh look" "check constraint"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 true m2); COMMIT" "073: another model" "of one model"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 true m1 "$today73 - 1"); COMMIT" "073: a look before the last" "older than the last"
fw_refused "$(look73 0 true m1 "" "" "$(to73 -2)")" "073: an opening that reads up to next month" "was not over"
fw_refused "BEGIN; $(look73 0 false m1 "" "" "$(to73 10)"); $(look73 1 true m1 "" "" "$(to73 -2)"); COMMIT" "073: a yearly look before its year is over" "was not over"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 true m1 "" "" "$(to73 61)"); COMMIT" "073: a yearly look at eleven months" "reads up to 12 months after"
fw_refused "BEGIN; $(look73 0 false); $(look73 1 false); $(look73 2 true m1 "" "" "$(to73 60)"); COMMIT" "073: a second look at the first's months" "reads up to 24 months after"
fw_refused "$(look73 0 true m1 "" "" "$(to73 3) - 1")" "073: a look up to the middle of a month" "check constraint"
fw_refused "$(look73 0 true m1 "$(to73 0) - 10" "" "$(to73 0)")" "073: a look found before its months were over" "was not over"
if out="$(sql "BEGIN; $(log73 11); SET LOCAL ROLE forward_log_writer; $(look73 0 true); $(year73 true); ROLLBACK" 2>&1)"; then fail "073: a live year of eleven months"; fi
grep -q "fewer than 12 months" <<<"$out" || fail "073: eleven live months failed otherwise: $out"
fw_refused "$(look73 0 true m1 "$today73 + 1")" "073: a look of tomorrow" "a day to come"
fw_refused "$(look73 0 true m1 "$today73" "now() - INTERVAL '1 day'")" "073: a look added at another time" "own time"
fw_refused "$(year73 true)" "073: a live year before the test" "a test that was passed"
fw_refused "BEGIN; $(look73 0 false); $(year73 true); COMMIT" "073: a live year of a test not passed" "a test that was passed"
fw_refused "$(look73 NULL true)" "073: a look without its number" "check constraint"
fw_refused "INSERT INTO forward_log_final_test (finding, look, found_on, model_id, passed, source, read_to) VALUES ('live_year', 0, $today73, 'm1', true, 'a run', $(to73 0))" "073: a live year with a look's number" "a test that was passed"
for table73 in forward_log_past_against_list forward_log_final_test forward_log_chance; do
  for change in "UPDATE $table73 SET source = 'x'" "DELETE FROM $table73" "TRUNCATE $table73"; do
    fw_refused "$change" "073: $change by the writer" "permission denied"
    if out="$(sql "$change" 2>&1)"; then fail "073: the owner ran $change"; fi
    grep -q "insert-only" <<<"$out" || fail "073: $change failed otherwise: $out"
  done
done
for into73 in "forward_log_past_against_list|$(row73 "'a', $day73, 'all', 0, 12, '2006-12', '2018-12', 145, 0.1, 0.1, 0.2, 0.1, 0.5, 0.1")" "forward_log_final_test|$(look73 0 true)" "forward_log_chance|$(luck73)"; do
  if out="$(sql "BEGIN; GRANT SELECT, INSERT ON ${into73%%|*} TO marketstore; SET LOCAL ROLE marketstore; ${into73#*|}; ROLLBACK" 2>&1)"; then fail "073: the store wrote into ${into73%%|*}"; fi
  grep -q "is written only by forward_log_writer" <<<"$out" || fail "073: the store was refused for another reason: $out"
done
for t in forward_log_past_against_list forward_log_final_test forward_log_chance forward_log_page_against_list_v forward_log_final_test_v forward_log_chance_v; do
  for role in marketstore grafana monthly_report rig_reader; do
    is73 "$role on $t" "$(sql "SELECT has_table_privilege('$role', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
  done
done
for t in forward_log_past_against_list forward_log_final_test forward_log_chance; do is73 "the page's login on $t" "$(sql "SELECT has_table_privilege('grafana_schwab_ddowell', '$t', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f; done
is73 "the order of the ownership check" "$(grep -oE "^(CREATE TABLE|CREATE OR REPLACE FUNCTION|LOCK TABLE|CREATE CONSTRAINT TRIGGER|CREATE OR REPLACE VIEW|REVOKE ALL|GRANT SELECT)|refusing to adopt" \
  "$chart/migrations/073_monthly_page_past_and_verdict.sql" | uniq | paste -sd ',' -)" \
  "CREATE TABLE,CREATE OR REPLACE FUNCTION,CREATE OR REPLACE VIEW,LOCK TABLE,refusing to adopt,CREATE CONSTRAINT TRIGGER,REVOKE ALL,GRANT SELECT" # as 066's
for theirs in "TABLE forward_log_past_against_list" "TABLE forward_log_final_test" "TABLE forward_log_chance" "VIEW forward_log_chance_v" "FUNCTION forward_log_past_against_list_guard()" "FUNCTION forward_log_past_against_list_whole()" "FUNCTION forward_log_final_test_guard()" \
  "VIEW forward_log_page_against_list_v" "VIEW forward_log_final_test_v"; do
  if out="$( (
    echo "BEGIN; ALTER $theirs OWNER TO marketstore;"
    cat "$chart/migrations/073_monthly_page_past_and_verdict.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "073: adopts the store's $theirs"; fi
  grep -q '073: refusing to adopt objects not owned by .* owned by marketstore' <<<"$out" || fail "073: $theirs: $out"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '073'"
out="$(migrate 2>&1)" || fail "073 re-run: $out"

echo "== the monthly message (074): the month's picks for new money, a row a stock, and only names the gate let through"
is74() { [ "$2" = "$3" ] || fail "074: $1: $2"; }
said74="SELECT coalesce(string_agg(concat_ws('|', models, models_withheld, models_explained, coalesce(symbol, '-'), coalesce(company, '-'), coalesce(picked_by::text, '-'), coalesce(rank::text, '-'), coalesce(main_for, '-'), coalesce(main_against, '-'), coalesce(risk, '-'), coalesce(explained_later::text, '-'), coalesce(is_new::text, '-')), ',' ORDER BY symbol), 'no row') FROM monthly_message_v WHERE period ="
is74 "a month of one model" "$(sql "SET ROLE monthly_report; $said74 '2099-01'")" "1|0|1|AAA|-|1|1|a phrase|another|bumpiest|-|-"
is74 "a month that was not recorded" "$(sql "SET ROLE monthly_report; $said74 '2098-12'")" "no row"
is74 "whether the final test was opened" "$(sql "SET ROLE monthly_report; SELECT opened FROM forward_log_final_test_v")" f
for c in state looks opened_on last_look_on; do
  if out="$(sql "SET ROLE monthly_report; SELECT $c FROM forward_log_final_test_v" 2>&1)"; then fail "074: the message can read $c of the final test"; fi
  grep -q "permission denied" <<<"$out" || fail "074: reading $c of the final test failed otherwise: $out"
done
# September: a model with reasons; one without, which places CCC higher; one whose names were withheld; and the equal mix, which is no model.
# October: AAA again and DDD, with a set that says why there are none, which is no explanation, and a pick with no message line, which is told nowhere; what is new is not known, since
# September has a model withheld. November: AAA again, FFF, which October picked and did not tell, and GGG, which is new. December: nothing may be named.
e74() { echo "20000000-0000-0000-0000-00000000074$1"; }
mix74="'equal_weight_mix', false, ARRAY['split_special'], 4"
months74="ALTER TABLE forward_log_reasons DISABLE TRIGGER guard; $three66; $(line "$E66" 2 CCC 10 "$r0"); $(msg "$E66" ranked 1 AAA); $(msg "$E66" ranked 2 CCC);
  $(entry "$(e74 1)" 2099-09 contribution "'m74a'" 1 NULL "$(hx c6)" "$(hx d1)"); $(line "$(e74 1)" 1 CCC 10 "$r0"); $(ranking "$(e74 1)" CCC 1); $(msg "$(e74 1)" ranked 1 CCC);
  $(entry "$(e74 2)" 2099-09 contribution "'m74b'" 1 NULL "$(hx d1)" "$(hx d2)"); $(line "$(e74 2)" 1 BBB 10 "$r0"); $(ranking "$(e74 2)" BBB 1);
  $(panels="$mixdef" entry "$(e74 3)" 2099-09 contribution "$mix" NULL NULL "$(hx d2)" "$(hx d3)" "" "$mix74"); $(line "$(e74 3)" 1 EEE 10 "$r0"); $(ranking "$(e74 3)" EEE 1); $(msg "$(e74 3)" ranked 1 EEE);
  $(entry "$(e74 4)" 2099-10 contribution "'m66'" 12 NULL "$(hx d3)" "$(hx d4)"); $(line "$(e74 4)" 1 AAA 10 "$r0"); $(line "$(e74 4)" 2 DDD 10 "$r0"); $(line "$(e74 4)" 3 FFF 10 "$r0");
  $(ranking "$(e74 4)" AAA 1); $(ranking "$(e74 4)" DDD 2); $(ranking "$(e74 4)" FFF 3); $(msg "$(e74 4)" ranked 1 AAA); $(msg "$(e74 4)" ranked 2 DDD);
  $(entry "$(e74 5)" 2099-11 contribution "'m66'" 12 NULL "$(hx d4)" "$(hx d5)"); $(line "$(e74 5)" 1 AAA 10 "$r0"); $(line "$(e74 5)" 2 GGG 10 "$r0"); $(line "$(e74 5)" 3 FFF 10 "$r0"); $(ranking "$(e74 5)" FFF 3); $(msg "$(e74 5)" ranked 3 FFF);
  $(ranking "$(e74 5)" AAA 1); $(ranking "$(e74 5)" GGG 2); $(msg "$(e74 5)" ranked 1 AAA); $(msg "$(e74 5)" ranked 2 GGG);
  $(entry "$(e74 6)" 2099-12 contribution "'m66'" 12 NULL "$(hx d5)" "$(hx d6)"); $(line "$(e74 6)" 1 AAA 10 "$r0"); $(ranking "$(e74 6)" AAA 1);
  INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$E66', $two, 0.1, 'c0de', TIMESTAMPTZ '2099-09-01 12:00:00-04');
  $(name66 "$E66" AAA "5, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one', 'two'], 'three'"); $(name66 "$E66" CCC "1, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], '{}', NULL");
  $(of66 "$(e74 4)" "'{}'" NULL "'why'"); $(name66 "$(e74 4)" AAA "4, NULL, NULL, NULL, NULL");"
for want74 in "2099-09 3|1|1|AAA|-|1|1|one|three|bumpiest|2099-09-01|-,3|1|1|CCC|-|2|3|nothing stands out|-|calmest|2099-09-01|-" "2099-10 1|0|0|AAA|-|1|1|-|-|bumpy|-|-,1|0|0|DDD|-|1|2|-|-|-|-|-" \
  "2099-11 1|0|0|AAA|-|1|1|-|-|-|-|false,1|0|0|FFF|-|1|3|-|-|-|-|false,1|0|0|GGG|-|1|2|-|-|-|-|true" "2099-12 1|1|0|-|-|-|-|-|-|-|-|-"; do
  is74 "${want74%% *}" "$(sql "BEGIN; $months74 SET LOCAL ROLE monthly_report; $said74 '${want74%% *}'; ROLLBACK")" "${want74#* }"
done
# A list made of licensed data, in October and November, is no model: the months read as before, and it has no line beside the whole list.
# Its kind is kept for such entries from 075 on, so that check, where it is there, is off for these transactions alone.
apart74="ALTER TABLE forward_log_entries DROP CONSTRAINT IF EXISTS forward_log_entries_derived; $months74"
for at74 in "7 2099-10 d6 d7" "8 2099-11 d7 d8"; do
  read -r n74 of74 before74 hash74 <<<"$at74"
  apart74+=" $(entry "$(e74 "$n74")" "$of74" contribution "'sharadar-ideas'" 12 NULL "$(hx "$before74")" "$(hx "$hash74")" "" "'sharadar_ideas', false, ARRAY['split_special'], 101"); $(line "$(e74 "$n74")" 1 GGG 10 "$r0"); $(ranking "$(e74 "$n74")" GGG 1);"
done
is74 "a month with a list made of licensed data" "$(sql "BEGIN; $apart74 SET LOCAL ROLE monthly_report; $said74 '2099-11'; ROLLBACK")" "1|0|0|AAA|-|1|1|-|-|-|-|false,1|0|0|FFF|-|1|3|-|-|-|-|false,1|0|0|GGG|-|1|2|-|-|-|-|true"
is74 "the kinds beside the whole list" "$(sql "BEGIN; $apart74 SELECT count(*) || ' of ' || (SELECT count(*) FROM forward_log_entries WHERE starts_with(model, 'sharadar_')) FROM forward_log_against_list_v WHERE starts_with(model, 'sharadar_'); ROLLBACK")" "0 of 2"
# A second model in November and one in October: that second one may have picked a stock the month before, had it been there, so nothing is said to be new, however many stocks that month has.
more74="$(entry "$(e74 7)" 2099-11 contribution "'m74a'" 1 NULL "$(hx d6)" "$(hx d7)"); $(line "$(e74 7)" 1 BBB 10 "$r0"); $(ranking "$(e74 7)" BBB 1); $(msg "$(e74 7)" ranked 1 BBB);
  $(line "$(e74 7)" 2 GGG 10 "$r0"); $(ranking "$(e74 7)" GGG 3); $(msg "$(e74 7)" ranked 2 GGG);
  $(line "$(e74 4)" 4 MMM 10 "$r0"); $(ranking "$(e74 4)" MMM 4); $(line "$(e74 4)" 5 NNN 10 "$r0"); $(ranking "$(e74 4)" NNN 5); $(msg "$(e74 4)" ranked 3 MMM); $(msg "$(e74 4)" ranked 4 NNN);"
is74 "a month after one of fewer models" "$(sql "BEGIN; $months74 $more74 SET LOCAL ROLE monthly_report;
  SELECT string_agg(concat_ws('|', models, symbol, picked_by, coalesce(is_new::text, '-')), ',' ORDER BY symbol) FROM monthly_message_v WHERE period = '2099-11'; ROLLBACK")" "2|AAA|1|-,2|BBB|1|-,2|FFF|1|-,2|GGG|2|-"
# And a month of more models before it, none withheld, does say what is new, with fewer stocks too: HHH and JJJ, and not GGG, which the second model alone had picked.
prior74="$(entry "$(e74 8)" 2099-10 contribution "'m74a'" 1 NULL "$(hx d6)" "$(hx d7)"); $(line "$(e74 8)" 1 GGG 10 "$r0"); $(ranking "$(e74 8)" GGG 1); $(msg "$(e74 8)" ranked 1 GGG);
  $(line "$(e74 5)" 4 HHH 10 "$r0"); $(ranking "$(e74 5)" HHH 4); $(msg "$(e74 5)" ranked 4 HHH);
  $(line "$(e74 5)" 5 JJJ 10 "$r0"); $(ranking "$(e74 5)" JJJ 5); $(msg "$(e74 5)" ranked 5 JJJ);"
is74 "a month after one of more models" "$(sql "BEGIN; $months74 $prior74 SET LOCAL ROLE monthly_report;
  SELECT string_agg(concat_ws('|', models, symbol, coalesce(is_new::text, '-')), ',' ORDER BY symbol) FROM monthly_message_v WHERE period = '2099-11'; ROLLBACK")" "1|AAA|false,1|FFF|false,1|GGG|false,1|HHH|true,1|JJJ|true"
# Two models in both months: GGG is new and both pick it, one of them on two lines of its message, which is one model still. Only the second model's reasons came later,
# and the message shows the first's for GGG. A Roth model of the same number picks AAA too, and is no second model for it.
late74() { echo "INSERT INTO forward_log_reasons (entry_id, inputs, base, code_sha, recorded_at) VALUES ('$(e74 "$1")', $two, 0.1, 'c0de', TIMESTAMPTZ '$2 12:00:00-05')"; } # entry day
why74() { name66 "$(e74 "$1")" "$2" "4, ARRAY[0.6, -0.2], ARRAY[0.9, 0.1], ARRAY['one'], NULL"; }                                                                            # entry symbol
two74="$more74 $(msg "$(e74 7)" ranked 3 GGG); $(entry "$(e74 9)" 2099-10 contribution "'m74a'" 1 NULL "$(hx d7)" "$(hx d8)"); $(line "$(e74 9)" 1 BBB 10 "$r0"); $(ranking "$(e74 9)" BBB 1); $(msg "$(e74 9)" ranked 1 BBB);
  $(entry "$(e74 a)" 2099-11 roth_monthly "'m2'" 1 NULL "$(hx d8)" "$(hx d9)"); $(line "$(e74 a)" 1 AAA 10 "$r0"); $(ranking "$(e74 a)" AAA 1);"
first74="$(of66 "$(e74 5)" "$two" 0.1 NULL); $(why74 5 AAA); $(why74 5 GGG); $(late74 7 2099-11-03); $(why74 7 BBB); $(why74 7 GGG);"
both74="$(late74 5 2099-11-04); $(why74 5 AAA); $(why74 5 GGG); $(late74 7 2099-11-03); $(why74 7 GGG);"
for case74 in "$first74 - 2099-11-03 -" "$both74 2099-11-04 - 2099-11-04"; do # the days for AAA, BBB and GGG, whose reasons shown are the first model's
  late="${case74##*; }"
  read -r aaa74 bbb74 ggg74 <<<"$late"
  is74 "a new stock both models pick, its reasons later: $late" "$(sql "BEGIN; $months74 $two74 ${case74%; *}; SET LOCAL ROLE monthly_report;
    SELECT string_agg(concat_ws('|', models, symbol, picked_by, coalesce(is_new::text, '-'), coalesce(explained_later::text, '-')), ',' ORDER BY symbol) FROM monthly_message_v WHERE period = '2099-11'; ROLLBACK")" \
    "2|AAA|1|false|$aaa74,2|BBB|1|false|$bbb74,2|FFF|1|false|-,2|GGG|2|true|$ggg74"
done
page74() { # month, more statements, each stock with what the page says of new: the table of shared picks first, then the one behind the click
  {
    echo "BEGIN; $months74 $2 SET LOCAL ROLE grafana_schwab_ddowell;"
    page_sql "$1"
    echo "ROLLBACK;"
  } | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/page074" || fail "074: a query of the page fails"
  [ "$(awk -F'|' 'NF == 8 && $3 ~ /^[0-9]+ of [0-9]+$/ { print $1 ":" $7 }' "$work/page074" | paste -sd, -)" = "$3" ] || fail "074: what the page calls new: $(cat "$work/page074")"
}
page74 2099-11 "" "AAA:,GGG:new,FFF:" # the page's tables say the same
page74 2099-11 "$prior74" "AAA:,GGG:,FFF:,HHH:new,JJJ:new"
page74 2099-11 "$more74" "GGG:,AAA:,BBB:,FFF:"
grep -q '^GGG||2 of 2|' "$work/page074" || fail "074: a stock both models pick: $(cat "$work/page074")"
page74 2099-11 "$two74 $both74" "GGG:new,AAA:,BBB:,FFF:"
grep -q "^\*\*This month's reasons were added later,\*\* the last of them on November 4, 2099, " "$work/page074" || fail "074: reasons that all came later, on two days: $(cat "$work/page074")"
page74 2099-11 "$two74 $first74" "GGG:new,AAA:,BBB:,FFF:"
grep -q "^\*\*Some of this month's reasons were added later,\*\* on November 3, 2099, " "$work/page074" || fail "074: reasons of which some came later: $(cat "$work/page074")"
page74 2099-09 "" "CCC:,AAA:,BBB:"
grep -qxF 'CCC||2 of 3|nothing stands out||calmest||No check on record' "$work/page074" || fail "074: the reasons of the model that has them: $(cat "$work/page074")" # not the one that places it higher
for role in marketstore grafana grafana_schwab_ddowell forward_log_writer rig_reader; do
  is74 "$role on the message" "$(sql "SELECT has_table_privilege('$role', 'monthly_message_v', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")" f
done
if out="$( (
  echo "BEGIN; ALTER VIEW monthly_message_v OWNER TO marketstore;"
  cat "$chart/migrations/074_monthly_message.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "074: adopts the store's view"; fi
grep -q '074: refusing to adopt objects not owned by .*: monthly_message_v owned by marketstore' <<<"$out" || fail "074: $out"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '074'"
out="$(migrate 2>&1)" || fail "074 re-run: $out"

echo "== early-close stamps (019): only full-fetch rows on early closes still at 16:00 move, to the close, compressed chunks too"
# Fixture rows written past the guards (replica), as the store wrote them before phase 37.
G=00000000-0000-0000-0000-000000000019 H=00000000-0000-0000-0000-00000000001a R=00000000-0000-0000-0000-00000000001b
ny() { echo "(DATE '$1' + TIME '$2') AT TIME ZONE 'America/New_York'"; }
ecl() { # fetch_id date assumed_known_at
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('schwab', 'ECL', DATE '$2', 1, 2, 3, 4, 5, 'split', '$1', TIMESTAMPTZ '2026-12-01 00:00:00.123456+00', $3, decode(repeat('ab', 32), 'hex'));"
}
done_at="TIMESTAMPTZ '2026-12-02 00:00:00+00'"
sql "SET session_replication_role = replica;
     INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at, completed_at)
       VALUES ('$G', 'schwab', 'ECL', 'full', NULL, DATE '1990-12-24', DATE '2024-07-03', 7, 'complete', $started, $done_at),
              ('$H', 'schwab', 'ECL', 'append', '$G', DATE '2024-11-29', DATE '2024-11-29', 1, 'complete', $started, $done_at),
              ('$R', 'schwab', NULL, 'raw_daily', NULL, DATE '2019-11-29', DATE '2019-11-29', 1, 'complete', $started, $done_at);
     $(ecl "$G" 1990-12-24 "$(ny 1990-12-24 16:00)") $(ecl "$G" 2002-07-03 "$(ny 2002-07-03 16:00)")
     $(ecl "$G" 2019-11-27 "$(ny 2019-11-27 16:00)") $(ecl "$G" 2019-11-29 "$(ny 2019-11-29 16:00)")
     $(ecl "$G" 2013-11-29 "$(ny 2013-11-29 15:00)")
     $(ecl "$G" 1992-11-27 "$(ny 1992-11-27 16:00)") $(ecl "$G" 2024-07-03 "$(ny 2024-07-03 16:00)")
     $(ecl "$H" 2024-11-29 "$(ny 2024-11-29 16:00)")
     $(ecl "$R" 2019-11-29 "$(ny 2019-11-29 16:00)")" >/dev/null
# Compress exactly the chunks that hold the early-close fixture rows, and check they are.
for d in 1990-12-24 1992-11-27 2013-11-29 2019-11-29 2024-07-03 2024-11-29; do
  sql "SELECT compress_chunk(c.chunk, if_not_compressed => true) FROM (SELECT format('%I.%I', chunk_schema, chunk_name)::regclass AS chunk
         FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND DATE '$d' >= range_start AND DATE '$d' < range_end) c" >/dev/null
  [ "$(sql "SELECT bool_and(is_compressed) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND DATE '$d' >= range_start AND DATE '$d' < range_end")" = t ] ||
    fail "019 fixture: the chunk holding $d is not compressed"
done
# Every column of every ECL row, timestamps to the microsecond.
rows019() { sql "SELECT string_agg(concat_ws('|', source, fetch_id, trade_date, open, high, low, close, volume, adjustment, received_at AT TIME ZONE 'UTC',
                   assumed_known_at AT TIME ZONE 'UTC', encode(row_hash, 'hex'), vendor, quote_nullable(subscription_id)), E'\n' ORDER BY trade_date, fetch_id) FROM price_daily WHERE symbol = 'ECL'"; }
want019() { # "fetch date stamp" per row, in rows019's order
  local out="" f d t
  while read -r f d t; do
    [ -n "$out" ] && out+=$'\n'
    out+="schwab|$f|$d|1|2|3|4|5|split|2026-12-01 00:00:00.123456|$d $t|$(printf 'ab%.0s' $(seq 32))|free|NULL"
  done
  printf '%s' "$out"
}
# The stamps as UTC: 16:00 New York is 21:00 in winter and 20:00 in summer.
before019="$G 1990-12-24 21:00:00
$G 1992-11-27 21:00:00
$G 2002-07-03 20:00:00
$G 2013-11-29 20:00:00
$G 2019-11-27 21:00:00
$G 2019-11-29 21:00:00
$R 2019-11-29 21:00:00
$G 2024-07-03 20:00:00
$H 2024-11-29 21:00:00"
# 1990-12-24 and 1992-11-27 closed at 14:00 EST, 2019-11-29 at 13:00 EST, 2024-07-03 at 13:00 EDT.
# 2002-07-03 had no early close, 2019-11-27 is ordinary, the 2013 row's stamp was not 16:00, and the
# append and raw_daily rows keep theirs.
after019="$G 1990-12-24 19:00:00
$G 1992-11-27 19:00:00
$G 2002-07-03 20:00:00
$G 2013-11-29 20:00:00
$G 2019-11-27 21:00:00
$G 2019-11-29 18:00:00
$R 2019-11-29 21:00:00
$G 2024-07-03 17:00:00
$H 2024-11-29 21:00:00"
[ "$(rows019)" = "$(want019 <<<"$before019")" ] || fail "019 fixture: $(rows019)"
# Rows elsewhere in the database (015's fixture is dated from today) can fall on an early close too: the
# file's own count must equal the full-fetch rows on its dates still at 16:00, ECL's four among them.
closes019="$(grep -o "(DATE '[0-9-]*', [0-9]*)" "$chart/migrations/019_price_early_close_stamps.sql" | paste -sd, -)"
[ "$(grep -o "DATE '" <<<"$closes019" | wc -l | tr -d ' ')" = 88 ] || fail "019 fixture: did not read 88 early closes from the file"
due019() { sql "WITH e(d, h) AS (VALUES $closes019) SELECT count(*) FROM price_daily p JOIN e ON e.d = p.trade_date
                WHERE p.assumed_known_at = (e.d + TIME '16:00') AT TIME ZONE 'America/New_York'
                  AND p.fetch_id IN (SELECT fetch_id FROM price_fetches WHERE kind = 'full')${1:-}"; }
[ "$(due019 " AND p.symbol = 'ECL'")" = 4 ] || fail "019 fixture: ECL rows due: $(due019 " AND p.symbol = 'ECL'")"
due="$(due019)"
# The role is only ever set LOCAL, so it cannot outlive the file's transaction.
if grep -Eiq "SET[[:space:]]+(SESSION[[:space:]]+)?session_replication_role" "$chart/migrations/019_price_early_close_stamps.sql"; then
  fail "019 sets session_replication_role without LOCAL"
fi
# In the file's own transaction, after it: the triggers are on again (rolled back, so nothing is applied yet).
role="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "BEGIN" -f "$chart/migrations/019_price_early_close_stamps.sql" \
  -c "SHOW session_replication_role" -c "ROLLBACK" 2>/dev/null | tail -1)"
[ "$role" = origin ] || fail "019 leaves session_replication_role at '$role' in its transaction"
[ "$(rows019)" = "$(want019 <<<"$before019")" ] || fail "019 fixture changed by the rolled-back run: $(rows019)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '019'"
# Under a decompression limit of one tuple: 019 must lift TimescaleDB's limit for itself to update compressed rows.
# (migrate.sh sets PGOPTIONS itself, so the limit is the scratch database's default for new sessions.)
sql "ALTER DATABASE \"$db\" SET timescaledb.max_tuples_decompressed_per_dml_transaction = 1"
out="$(migrate 2>&1)" || fail "019 run: $out"
sql "ALTER DATABASE \"$db\" RESET timescaledb.max_tuples_decompressed_per_dml_transaction"
[ "$(rows019)" = "$(want019 <<<"$after019")" ] || fail "019 rows: $(rows019)"
grep -q "re-stamped $due full-fetch rows" <<<"$out" || fail "019 did not report the $due rows due: $out"
[ "$(due019)" = 0 ] || fail "019 left $(due019) rows at 16:00"
# The triggers are on again after the file: an update is still refused.
if out="$(sql "UPDATE price_daily SET volume = 2 WHERE symbol = 'ECL'" 2>&1)"; then fail "an update was accepted after 019"; fi
grep -q "append-only" <<<"$out" || fail "019: wrong failure for an update: $out"
# A re-run updates nothing.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '019'"
out="$(migrate 2>&1)" || fail "019 re-run: $out"
grep -q "re-stamped 0 full-fetch rows" <<<"$out" || fail "019 re-run changed rows: $out"
[ "$(rows019)" = "$(want019 <<<"$after019")" ] || fail "019 re-run rows: $(rows019)"

echo "== restricted schemas (020, 021): no login reads everything, and the grants check holds"
export PGDATABASE="$db" EXPECT_DB="$db" # checks/restricted-grants.sh connects through the environment
# 020 and 022: with pg_read_all_data and pg_write_all_data gone, grafana and marketstore keep exactly what
# those roles gave them on every relation in public, less the four private ones (data-boundaries phase 2).
private020="'kalshi_trade_log', 'kalshi_trade_results', 'operator_pick_entries', 'operator_pick_lines'"
privs020() { # role
  sql "SELECT coalesce(string_agg(c.relname || ':' || p, ' ' ORDER BY c.relname, p), '')
       FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
       CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE')) v(p)
       WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND c.relname NOT IN ($private020)
         AND has_table_privilege('$1', c.oid, p)"
}
seqs020() { sql "SELECT coalesce(string_agg(c.relname || ':' || p, ' ' ORDER BY c.relname, p), '') FROM pg_class c
                 JOIN pg_namespace n ON n.oid = c.relnamespace CROSS JOIN (VALUES ('USAGE'), ('SELECT'), ('UPDATE')) v(p)
                 WHERE n.nspname = 'public' AND c.relkind = 'S' AND has_sequence_privilege('$1', c.oid, p)"; }
# The reference is what the predefined roles alone give, not the logins' state after 020 ran: two
# roles that hold only read-all, or read-all and write-all. Each login must match its reference exactly,
# so 020 neither keeps less nor adds more than read-all gave (sequences included).
sql "CREATE ROLE rt_ref_ra NOLOGIN IN ROLE pg_read_all_data; CREATE ROLE rt_ref_rw NOLOGIN IN ROLE pg_read_all_data, pg_write_all_data"
g_before="$(privs020 rt_ref_ra)" m_before="$(privs020 rt_ref_rw)" gs_before="$(seqs020 rt_ref_ra)" ms_before="$(seqs020 rt_ref_rw)"
sql "DROP ROLE rt_ref_ra; DROP ROLE rt_ref_rw"
# 023 takes the store's writes on the headline tag objects away (checked in its own section).
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(headline_tags|headlines_tagged|headline_tagger_names):(INSERT|UPDATE|DELETE)$' | paste -sd ' ' -)"
# 024 takes UPDATE and DELETE on finra_short_volume and every write on its view away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(finra_short_volume:(UPDATE|DELETE)|finra_short_volume_latest:(INSERT|UPDATE|DELETE))$' | paste -sd ' ' -)"
# 026 takes UPDATE and DELETE on quote_fundamentals away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^quote_fundamentals:(UPDATE|DELETE)$' | paste -sd ' ' -)"
# 031 takes every write on the security id tables away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(securities|security_symbols|security_id_runs):(INSERT|UPDATE|DELETE)$' | paste -sd ' ' -)"
# 036 takes UPDATE and DELETE on schwab_asset_types away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^schwab_asset_types:(UPDATE|DELETE)$' | paste -sd ' ' -)"
# 043 takes UPDATE and DELETE on instrument_snapshots away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^instrument_snapshots:(UPDATE|DELETE)$' | paste -sd ' ' -)"
# 040 takes every write on the NYSE closures away from the store: only a migration writes the calendar.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^nyse_closures:(INSERT|UPDATE|DELETE)$' | paste -sd ' ' -)"
# 046 takes the practice rankings away from the store, reading included.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^practice_ranking_(runs|lists|models|scores):' | paste -sd ' ' -)"
# 047 takes UPDATE and DELETE on the statement tables, and every write on their view, away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(statement_(fetches|submissions|concepts|values|filing_counts|fetch_counts):(UPDATE|DELETE)|statement_facts:(INSERT|UPDATE|DELETE))$' | paste -sd ' ' -)"
# 060 takes UPDATE and DELETE on the Kalshi book tables away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^kalshi_book(s|_sweeps):(UPDATE|DELETE)$' | paste -sd ' ' -)"
# 063 takes UPDATE and DELETE on the quotes of every listed stock away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^universe_quote(s|_passes):(UPDATE|DELETE)$' | paste -sd ' ' -)"
# 064 leaves the store SELECT and INSERT on sec_company_names, and no write on the rest of the renamed stocks' tables and views.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(sec_company_names:(UPDATE|DELETE)|(sec_companies_to_read|security_id_(jobs|joins|pointers)|security_rule_(lists|facts|ids|symbols|runs)):(INSERT|UPDATE|DELETE))$' | paste -sd ' ' -)"
# 065 takes UPDATE and DELETE on the annual reports' wording away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^annual_report_wording:(UPDATE|DELETE)$' | paste -sd ' ' -)"
# 070 takes UPDATE and DELETE on the annual reports' industry codes away from the store.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^annual_report_industry:(UPDATE|DELETE)$' | paste -sd ' ' -)"
# 077 takes UPDATE and DELETE on eleven tables the store only adds to away from it, and every write on their three views and its own.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^((events|option_snapshots|quotes|movers|finra_short_interest|listing_snapshots|listing_snapshot_runs|account_snapshots|position_snapshots|order_status_history|account_message_rejects):(UPDATE|DELETE)|(events_current|finra_short_interest_latest|listing_snapshot_complete_runs|earnings_forecast_age):(INSERT|UPDATE|DELETE))$' | paste -sd ' ' -)"
# 078 takes UPDATE and DELETE on the price gaps, and every write on their views, away from the store; price_writer, which it is a member of, adds them.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(price_gaps:(UPDATE|DELETE)|(price_gaps_open|price_gaps_told|price_series_stopped):(INSERT|UPDATE|DELETE))$' | paste -sd ' ' -)"
# 080 takes the monthly plans and their rehearsals away from the store, reading included, and the three tables from grafana.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^monthly_(plans|plan_state|rehearsals|rehearsal_results):' | paste -sd ' ' -)"
g_before="$(tr ' ' '\n' <<<"$g_before" | grep -v -E '^monthly_(plans|rehearsals|rehearsal_results):' | paste -sd ' ' -)"
# 049 takes the price fingerprints away from the store, reading included.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(price_fetch_fingerprints|price_superseded_days):' | paste -sd ' ' -)"
# 052 takes the forward log away from the main grafana, and its page's views from both (checked in its own section).
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^forward_log_(models|ranking|head|record)_v:' | paste -sd ' ' -)"
g_before="$(tr ' ' '\n' <<<"$g_before" | grep -v -E '^(forward_log_(entries|lines|rankings|message_lines|events|models_v|ranking_v|head_v|record_v)|monthly_report_v):' | paste -sd ' ' -)"
# 066 takes the reasons of a ranking away from the store and the main grafana, as 052 does the log.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^forward_log_reason(s|_names):' | paste -sd ' ' -)"
g_before="$(tr ' ' '\n' <<<"$g_before" | grep -v -E '^forward_log_reason(s|_names):' | paste -sd ' ' -)"
# 067 and 068 give the history of a fifth and the monthly page's picks to neither.
m_before="$(tr ' ' '\n' <<<"$m_before" | grep -v -E '^(forward_log_against_list|forward_log_against_list_v|forward_log_chance|forward_log_chance_v|forward_log_final_test|forward_log_final_test_v|forward_log_page_against_list_v|forward_log_past_against_list|forward_log_picks_v|monthly_message_v|pick_checks_now|pick_checks_v|volatility_fifth_history_v|volatility_fifth_outcomes):' | paste -sd ' ' -)"
g_before="$(tr ' ' '\n' <<<"$g_before" | grep -v -E '^(forward_log_against_list|forward_log_against_list_v|forward_log_chance|forward_log_chance_v|forward_log_final_test|forward_log_final_test_v|forward_log_page_against_list_v|forward_log_past_against_list|forward_log_picks_v|monthly_message_v|pick_checks_now|pick_checks_v|volatility_fifth_history_v|volatility_fifth_outcomes):' | paste -sd ' ' -)"
# 060 takes the Kalshi book tables away from the main grafana.
g_before="$(tr ' ' '\n' <<<"$g_before" | grep -v -E '^kalshi_book(s|_sweeps):' | paste -sd ' ' -)"
# 061 leaves the main grafana every column of an event but its payload.
g_before="$(tr ' ' '\n' <<<"$g_before" | grep -v -E '^(events|events_current):' | paste -sd ' ' -)"
# 033 takes the live account's tables away from grafana (checked in its own section).
g_before="$(tr ' ' '\n' <<<"$g_before" | grep -v -E '^(account_snapshots|position_snapshots|order_status_history|account_message_rejects|orders|transactions):SELECT$' | paste -sd ' ' -)"
counts020() { sql "SELECT (SELECT count(*) FROM price_daily) || ' ' || (SELECT count(*) FROM quotes) || ' ' || (SELECT count(*) FROM candles)"; }
c_before="$(counts020)"
# 022 takes read-all away. Given back as the bootstrap gave it before 022, the check names both logins,
# and 022 run again revokes it (a live database had the memberships when 022 first ran).
readall022() { sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid JOIN pg_roles r ON r.oid = m.member
                    WHERE r.rolname IN ('grafana', 'marketstore') AND g.rolname IN ('pg_read_all_data', 'pg_write_all_data')"; }
[ "$(readall022)" = 0 ] || fail "022: a login still holds read-all after the migrations ran"
sql "GRANT pg_read_all_data, pg_write_all_data TO marketstore; GRANT pg_read_all_data TO grafana"
out="$("$chart/checks/restricted-grants.sh" "$chart/restricted-schemas.yaml" 2>&1)" && fail "the grants check passed with read-all logins: $out"
grep -q "privileged-role | grafana | member of pg_read_all_data" <<<"$out" || fail "the grants check missed grafana's read-all: $out"
grep -q "privileged-role | marketstore | member of pg_read_all_data, member of pg_write_all_data" <<<"$out" || fail "the grants check missed marketstore's: $out"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '022'"
out="$(migrate 2>&1)" || fail "022 run again: $out"
[ "$(readall022)" = 0 ] || fail "022 left a read-all membership"
[ "$(privs020 grafana)" = "$g_before" ] || fail "020: grafana without read-all differs: $(diff <(tr ' ' '\n' <<<"$g_before") <(tr ' ' '\n' <<<"$(privs020 grafana)"))"
[ "$(privs020 marketstore)" = "$m_before" ] || fail "020: marketstore without read-all/write-all differs: $(diff <(tr ' ' '\n' <<<"$m_before") <(tr ' ' '\n' <<<"$(privs020 marketstore)"))"
[ "$(seqs020 marketstore)" = "$ms_before" ] || fail "020: marketstore's sequence rights differ: $(seqs020 marketstore) (read-all and write-all gave: $ms_before)"
[ "$(seqs020 grafana)" = "$gs_before" ] || fail "020: grafana's sequence rights differ: $(seqs020 grafana) (read-all gave: $gs_before)"
[ -n "$ms_before" ] || fail "020: no sequence in public to compare"
[ -n "$g_before" ] && [ -n "$m_before" ] || fail "020: no privileges were compared"
# Compressed chunks (019 compressed price_daily's) and chunks created after 020 read and write the same.
[ "$(sql "SET ROLE grafana; SELECT (SELECT count(*) FROM price_daily) || ' ' || (SELECT count(*) FROM quotes) || ' ' || (SELECT count(*) FROM candles)")" = "$c_before" ] ||
  fail "020: grafana reads other counts than postgres"
sql "SET ROLE marketstore; INSERT INTO quotes (time, symbol, price, volume, source) VALUES (TIMESTAMPTZ '2099-06-01 15:00:00+00', 'RT020', 1, 1, 't')"
[ "$(sql "SET ROLE grafana; SELECT count(*) FROM quotes WHERE symbol = 'RT020'")" = 1 ] || fail "020: grafana cannot read a row in a chunk created after 020"
[ "$(sql "SET ROLE marketstore; SELECT count(*) FROM price_daily")" = "${c_before%% *}" ] || fail "020: marketstore cannot read compressed price_daily"
for t in kalshi_trade_log operator_pick_entries operator_pick_lines; do
  for role in grafana marketstore; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "020: $role can read $t"; fi
  done
done
if out="$(sql "SET ROLE grafana; SELECT count(*) FROM migrations.schema_migrations" 2>&1)"; then fail "020: grafana can read the ledger"; fi
# A table and sequence papertrader makes after 020, as EnsureSchema does, reach both logins as read-all did.
sql "SET ROLE papertrader; CREATE TABLE public.rt_pt020 (id bigserial PRIMARY KEY, v int)"
[ "$(privs020 marketstore | tr ' ' '\n' | grep -c '^rt_pt020:')" = 4 ] || fail "020: marketstore lacks rights on a table papertrader made later: $(privs020 marketstore | tr ' ' '\n' | grep '^rt_pt020:')"
[ "$(privs020 grafana | tr ' ' '\n' | grep '^rt_pt020:')" = "rt_pt020:SELECT" ] || fail "020: grafana's rights on a table papertrader made later differ"
[ "$(seqs020 marketstore | tr ' ' '\n' | grep '^rt_pt020_id_seq:' | paste -sd ' ' -)" = "rt_pt020_id_seq:SELECT rt_pt020_id_seq:UPDATE" ] || fail "020: marketstore's rights on papertrader's later sequence: $(seqs020 marketstore)"
[ "$(seqs020 grafana | tr ' ' '\n' | grep '^rt_pt020_id_seq:')" = "rt_pt020_id_seq:SELECT" ] || fail "020: grafana's rights on papertrader's later sequence: $(seqs020 grafana)"
sql "DROP TABLE public.rt_pt020"
# Both logins reach public through their own USAGE, not PUBLIC's.
sql "REVOKE USAGE ON SCHEMA public FROM PUBLIC"
[ "$(sql "SET ROLE grafana; SELECT count(*) FROM public.quotes")" = "$(sql "SELECT count(*) FROM public.quotes")" ] || fail "020: grafana cannot read public without PUBLIC's USAGE"
sql "SET ROLE marketstore; INSERT INTO public.quotes (time, symbol, price, volume, source) VALUES (TIMESTAMPTZ '2099-06-02 15:00:00+00', 'RT020', 1, 1, 't')" ||
  fail "020: marketstore cannot write public without PUBLIC's USAGE"
sql "GRANT USAGE ON SCHEMA public TO PUBLIC"
# No login reads everything now, and nothing is declared: the check passes on the migrated database.
out="$("$chart/checks/restricted-grants.sh" "$chart/restricted-schemas.yaml" 2>&1)" || fail "the grants check on the migrated database: $out"

# 021: the function refuses what would weaken a set, and builds the layout.
sql "CREATE ROLE rt_reader NOLOGIN; CREATE ROLE rt_writer NOLOGIN; CREATE ROLE rt_outsider NOLOGIN"
for bad in "'public', 'rtest_owner', ARRAY['rt_reader']::name[]" "'_timescaledb_x', 'rtest_owner', ARRAY['rt_reader']::name[]" \
  "'rtest', 'grafana', ARRAY['rt_reader']::name[]" "'rtest', 'rtest_owner', ARRAY['no_such_role']::name[]" \
  "'rtest', 'rtest_owner', ARRAY['postgres']::name[]" "'rtest', 'rtest_owner', '{}'::name[]" "'rtest', 'rtest_owner', ARRAY['pg_monitor']::name[]" "'Rtest', 'rtest_owner', ARRAY['rt_reader']::name[]"; do
  if out="$(sql "SELECT migrations.create_restricted_schema($bad)" 2>&1)"; then fail "021 accepted ($bad)"; fi
done
# A reader with members would hand the set to them; an owner that exists already may carry defaults.
sql "CREATE ROLE rt_grp NOLOGIN; GRANT rt_grp TO rt_outsider"
if out="$(sql "SELECT migrations.create_restricted_schema('rtest', 'rtest_owner', ARRAY['rt_grp']::name[])" 2>&1)"; then fail "021 accepted a reader with members"; fi
grep -q "has members" <<<"$out" || fail "021: wrong refusal for a reader with members: $out"
if out="$(sql "SELECT migrations.create_restricted_schema('rtest', 'rt_writer', ARRAY['rt_reader']::name[])" 2>&1)"; then fail "021 accepted an existing role as a new set's owner"; fi
grep -q "a new set needs a new owner" <<<"$out" || fail "021: wrong refusal for an existing owner: $out"
# A schema made some other way may already carry grants: it is not taken over.
sql "CREATE ROLE rtest4_owner NOLOGIN NOINHERIT; CREATE SCHEMA rtest4 AUTHORIZATION rtest4_owner; GRANT USAGE ON SCHEMA rtest4 TO rt_outsider"
if out="$(sql "SELECT migrations.create_restricted_schema('rtest4', 'rtest4_owner', ARRAY['rt_reader']::name[])" 2>&1)"; then fail "021 took over a schema it did not make"; fi
grep -q "was not made by create_restricted_schema" <<<"$out" || fail "021: wrong refusal for a schema it did not make: $out"
sql "DROP SCHEMA rtest4"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE nspname = 'rtest'")" = 0 ] || fail "021: a refused call left a schema"
for role in grafana marketstore notify rt_reader; do
  [ "$(sql "SELECT has_function_privilege('$role', 'migrations.create_restricted_schema(name, name, name[], name[])', 'EXECUTE')")" = f ] ||
    fail "021: $role can run create_restricted_schema"
done
rts="SELECT migrations.create_restricted_schema('rtest', 'rtest_owner', ARRAY['rt_reader']::name[], ARRAY['rt_writer']::name[])"
sql "$rts"
sql "$rts" # idempotent
sql "SET ROLE rtest_owner;
     CREATE TABLE rtest.ledger (time timestamptz NOT NULL, v int NOT NULL);
     SELECT create_hypertable('rtest.ledger', 'time', chunk_time_interval => INTERVAL '1 day');
     CREATE TABLE rtest.plain (id int PRIMARY KEY);
     CREATE VIEW rtest.ledger_v AS SELECT time, v FROM rtest.ledger;
     INSERT INTO rtest.ledger VALUES ('2099-01-01', 1), ('2099-01-02', 2), ('2099-01-03', 3)" >/dev/null
# The aggregate as the owner, before compression.
out="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -Atq -d "$db" -c "SET ROLE rtest_owner" \
  -c "CREATE MATERIALIZED VIEW rtest.ledger_daily WITH (timescaledb.continuous) AS SELECT time_bucket('1 day', time) AS day, sum(v) AS v FROM rtest.ledger GROUP BY 1 WITH NO DATA" 2>&1)" ||
  fail "021 fixture: the continuous aggregate: $out"
# Compression is set as postgres, as a migration does after RESET ROLE (docs/timescaledb-migrations.md).
psql --no-psqlrc -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -Atq -d "$db" \
  -c "ALTER TABLE rtest.ledger SET (timescaledb.compress, timescaledb.compress_orderby = 'time DESC')" >/dev/null
if ! out="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -Atq -d "$db" \
  -c "SELECT compress_chunk(c) FROM show_chunks('rtest.ledger') c ORDER BY c LIMIT 1" 2>&1)"; then
  diag="$(sql "SELECT h.id, h.schema_name || '.' || h.table_name, c.relacl, (SELECT string_agg(a.attname || coalesce(':' || a.attacl::text, ''), ',' ORDER BY a.attnum) FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped)
               FROM _timescaledb_catalog.hypertable h JOIN pg_class c ON c.oid = format('%I.%I', h.schema_name, h.table_name)::regclass
               WHERE h.id = (SELECT id FROM _timescaledb_catalog.hypertable WHERE table_name = 'ledger') OR h.id = (SELECT compressed_hypertable_id FROM _timescaledb_catalog.hypertable WHERE table_name = 'ledger')" 2>&1)"
  fail "021 fixture: compress_chunk on rtest.ledger: $out; hypertables: $diag"
fi
decl021() { # extra YAML lines for the rtest set
  {
    echo "restricted_sets:"
    echo "  - {schema: rtest, owner: rtest_owner, readers: [rt_reader], writers: [rt_writer], why: CI fixture${1:+, $1}}"
  } >"$work/decl021.yaml"
}
check021() { "$chart/checks/restricted-grants.sh" "$work/decl021.yaml" 2>&1; }
breach021() { # kind description setup-sql undo-sql [declaration extra]
  local out
  out="$(sql "$3" 2>&1)" || fail "021: setting up $2 failed: $out"
  decl021 "${5:-}"
  if out="$(check021)"; then fail "the grants check missed $2: $out"; fi
  grep -q "^$1 | " <<<"$out" || fail "the grants check reported $2 as something else: $out"
  out="$(sql "$4" 2>&1)" || fail "021: undoing $2 failed: $out"
  decl021
  out="$(check021)" || fail "after undoing $2 the check still fails: $out"
}
decl021
out="$(check021)" || fail "the grants check on the rtest fixture: $out"
# What the layout gives: readers read, compressed chunks too; writers write; nobody else gets anything.
[ "$(sql "SET ROLE rt_reader; SELECT count(*) FROM rtest.ledger")" = 3 ] || fail "021: the reader cannot read the set"
[ "$(sql "SET ROLE rt_reader; SELECT count(*) FROM rtest.ledger_v")" = 3 ] || fail "021: the reader cannot read the set's view"
if out="$(sql "SET ROLE rt_reader; INSERT INTO rtest.ledger VALUES ('2099-01-04', 4)" 2>&1)"; then fail "021: the reader can write"; fi
sql "SET ROLE rt_writer; INSERT INTO rtest.ledger VALUES ('2099-02-01', 5)" # a new chunk, created by a writer
[ "$(sql "SET ROLE rt_reader; SELECT count(*) FROM rtest.ledger")" = 4 ] || fail "021: the reader cannot read the writer's new chunk"
chunk="$(sql "SELECT c FROM show_chunks('rtest.ledger') c ORDER BY c LIMIT 1")"
for role in grafana marketstore notify rig_reader monthly_report rt_outsider; do
  for t in rtest.ledger rtest.ledger_v rtest.plain rtest.ledger_daily "$chunk"; do
    if out="$(sql "SET ROLE $role; SELECT count(*) FROM $t" 2>&1)"; then fail "021: $role can read $t"; fi
  done
done
out="$(check021)" || fail "the grants check after new chunks and the aggregate: $out"
# Each way around the set, one at a time: the check names it, and passes again once it is undone.
breach021 relation-access "a table grant to an outsider" "GRANT SELECT ON rtest.plain TO rt_outsider" "REVOKE SELECT ON rtest.plain FROM rt_outsider"
# On a plain table: TimescaleDB 2.19.3 passes a column grant on a compressed hypertable on to its compressed
# table, and fails there (column "v" of relation "_compressed_hypertable_N" does not exist).
breach021 relation-access "a column grant to an outsider" "GRANT SELECT (id) ON rtest.plain TO rt_outsider" "REVOKE SELECT (id) ON rtest.plain FROM rt_outsider"
breach021 relation-access "a grant on one chunk" "GRANT SELECT ON $chunk TO rt_outsider" "REVOKE SELECT ON $chunk FROM rt_outsider"
breach021 relation-public "a grant to PUBLIC" "GRANT SELECT ON rtest.ledger TO PUBLIC" "REVOKE SELECT ON rtest.ledger FROM PUBLIC"
breach021 relation-reader-writes "a write grant to a reader" "GRANT INSERT ON rtest.plain TO rt_reader" "REVOKE INSERT ON rtest.plain FROM rt_reader"
breach021 relation-grant-option "a reader that may grant" "GRANT SELECT ON rtest.plain TO rt_reader WITH GRANT OPTION" "REVOKE GRANT OPTION FOR SELECT ON rtest.plain FROM rt_reader"
breach021 relation-owner "a relation another role owns" "ALTER TABLE rtest.plain OWNER TO rt_writer" "ALTER TABLE rtest.plain OWNER TO rtest_owner"
breach021 privileged-role "a login that reads everything" "GRANT pg_read_all_data TO rt_outsider" "REVOKE pg_read_all_data FROM rt_outsider"
breach021 privileged-role "a role that bypasses row security" "ALTER ROLE rt_outsider BYPASSRLS" "ALTER ROLE rt_outsider NOBYPASSRLS"
breach021 can-become "an outsider who is a member of a reader" "GRANT rt_reader TO rt_outsider" "REVOKE rt_reader FROM rt_outsider"
breach021 owner-member "an outsider who can act as the owner" "GRANT rtest_owner TO rt_outsider" "REVOKE rtest_owner FROM rt_outsider"
breach021 schema-usage "schema usage for an outsider" "GRANT USAGE ON SCHEMA rtest TO rt_outsider" "REVOKE USAGE ON SCHEMA rtest FROM rt_outsider"
breach021 schema-public "schema usage for PUBLIC" "GRANT USAGE ON SCHEMA rtest TO PUBLIC" "REVOKE USAGE ON SCHEMA rtest FROM PUBLIC"
breach021 unreleased-view "a view outside the set" "CREATE VIEW public.rt_leak AS SELECT * FROM rtest.ledger" "DROP VIEW public.rt_leak"
breach021 unreleased-function "a SECURITY DEFINER function anyone can run" \
  "CREATE FUNCTION public.rt_leak() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'" "DROP FUNCTION public.rt_leak()"
breach021 release-path "a reader that can write outside" "GRANT INSERT ON public.quotes TO rt_reader" "REVOKE INSERT ON public.quotes FROM rt_reader"
breach021 release-path "a writer that can create outside" "GRANT CREATE ON SCHEMA public TO rt_writer" "REVOKE CREATE ON SCHEMA public FROM rt_writer"
breach021 release-path "a writer that can create schemas" "GRANT CREATE ON DATABASE $db TO rt_writer" "REVOKE CREATE ON DATABASE $db FROM rt_writer"
breach021 release-path "a reader that owns a large object" "SELECT lo_create(424242); ALTER LARGE OBJECT 424242 OWNER TO rt_reader" "SELECT lo_unlink(424242)"
breach021 release-path "a reader that can SET ROLE to an outside writer" \
  "CREATE ROLE rt_outw NOLOGIN; CREATE TABLE public.rt_out2 (x int); GRANT INSERT ON public.rt_out2 TO rt_outw; GRANT rt_outw TO rt_reader WITH INHERIT FALSE" \
  "DROP TABLE public.rt_out2; DROP ROLE rt_outw"
breach021 release-path "a reader that can update another role's large object" \
  "SELECT lo_create(424243); ALTER LARGE OBJECT 424243 OWNER TO rt_outsider; GRANT UPDATE ON LARGE OBJECT 424243 TO rt_reader" "SELECT lo_unlink(424243)"
breach021 unreleased-function "a SECURITY DEFINER function a view calls" \
  "CREATE FUNCTION public.rt_vf() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'; REVOKE ALL ON FUNCTION public.rt_vf() FROM PUBLIC; CREATE VIEW public.rt_fv AS SELECT public.rt_vf() AS n" \
  "DROP VIEW public.rt_fv; DROP FUNCTION public.rt_vf()"
breach021 relation-access "sequence USAGE for an outsider" \
  "CREATE SEQUENCE rtest.rt_seq; ALTER SEQUENCE rtest.rt_seq OWNER TO rtest_owner; GRANT USAGE ON SEQUENCE rtest.rt_seq TO rt_outsider" "DROP SEQUENCE rtest.rt_seq"
breach021 unreleased-function "a SECURITY DEFINER function in a schema the outsider cannot use" \
  "CREATE FUNCTION rtest.rt_hidden() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'; ALTER FUNCTION rtest.rt_hidden() OWNER TO rtest_owner; GRANT EXECUTE ON FUNCTION rtest.rt_hidden() TO rt_outsider" \
  "DROP FUNCTION rtest.rt_hidden()"
breach021 unreleased-function "a SECURITY DEFINER aggregate component" \
  "CREATE FUNCTION public.rt_sfn(bigint, int) RETURNS bigint LANGUAGE sql SECURITY DEFINER AS 'SELECT count(*) FROM rtest.ledger'; REVOKE ALL ON FUNCTION public.rt_sfn(bigint, int) FROM PUBLIC; CREATE AGGREGATE public.rt_agg(int) (SFUNC = public.rt_sfn, STYPE = bigint, INITCOND = '0')" \
  "DROP AGGREGATE public.rt_agg(int); DROP FUNCTION public.rt_sfn(bigint, int)"
breach021 relation-reader-writes "sequence USAGE for a reader" \
  "CREATE SEQUENCE rtest.rt_seq2; ALTER SEQUENCE rtest.rt_seq2 OWNER TO rtest_owner; GRANT SELECT, USAGE ON SEQUENCE rtest.rt_seq2 TO rt_reader" "DROP SEQUENCE rtest.rt_seq2"
breach021 release-path "a reader that can delete outside" \
  "CREATE TABLE public.rt_out3 (x int); GRANT DELETE ON public.rt_out3 TO rt_reader" "DROP TABLE public.rt_out3"
breach021 foreign-server "a foreign server" "CREATE FOREIGN DATA WRAPPER rt_fdw; CREATE SERVER rt_srv FOREIGN DATA WRAPPER rt_fdw" "DROP SERVER rt_srv; DROP FOREIGN DATA WRAPPER rt_fdw"
breach021 can-become "a reader that can SET ROLE to the writer" "GRANT rt_writer TO rt_reader WITH INHERIT FALSE" "REVOKE rt_writer FROM rt_reader"
breach021 default-privilege "a default privilege for an outsider" \
  "ALTER DEFAULT PRIVILEGES FOR ROLE rtest_owner IN SCHEMA rtest GRANT SELECT ON TABLES TO rt_outsider" \
  "ALTER DEFAULT PRIVILEGES FOR ROLE rtest_owner IN SCHEMA rtest REVOKE SELECT ON TABLES FROM rt_outsider"
breach021 relation-reader-writes "a reader that may add triggers" "GRANT TRIGGER ON rtest.plain TO rt_reader" "REVOKE TRIGGER ON rtest.plain FROM rt_reader"
breach021 privileged-role "a login that sees other sessions' queries" "GRANT pg_monitor TO rt_outsider" "REVOKE pg_monitor FROM rt_outsider"
printf 'restricted_sets:\n  - {schema: rtest, owner: rtest_owner, readers: [rt_reader, rt_ghost], writers: [rt_writer], why: x}\n' >"$work/ghost021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/ghost021.yaml" 2>&1)"; then fail "the grants check missed a declared role that does not exist"; else rc=$?; fi
[ "$rc" = 1 ] && grep -q "^role-missing | rtest | rt_ghost" <<<"$out" || fail "a declared role that does not exist: exit $rc, $out"
breach021 publication "a publication of the set" "CREATE PUBLICATION rt_pub FOR TABLE rtest.plain" "DROP PUBLICATION rt_pub"
breach021 publication "a publication of the schema" "CREATE PUBLICATION rt_pub FOR TABLES IN SCHEMA rtest" "DROP PUBLICATION rt_pub"
breach021 publication "a publication of the chunks' schema" "CREATE PUBLICATION rt_pub FOR TABLES IN SCHEMA _timescaledb_internal" "DROP PUBLICATION rt_pub"
breach021 relation-parent "a parent outside the set" \
  "CREATE TABLE public.rt_parent (id int); ALTER TABLE rtest.plain INHERIT public.rt_parent" \
  "ALTER TABLE rtest.plain NO INHERIT public.rt_parent; DROP TABLE public.rt_parent"
breach021 relation-grant-option "a column grant a reader may pass on" "GRANT SELECT (id) ON rtest.plain TO rt_reader WITH GRANT OPTION" "REVOKE SELECT (id) ON rtest.plain FROM rt_reader; GRANT SELECT ON rtest.plain TO rt_reader"
breach021 release-path "a reader that can write one column outside" \
  "CREATE TABLE public.rt_out (x int); GRANT UPDATE (x) ON public.rt_out TO rt_reader" "DROP TABLE public.rt_out"
breach021 unreleased-function "a SECURITY DEFINER trigger nobody may execute" \
  "CREATE TABLE public.rt_trg_t (n bigint); CREATE FUNCTION public.rt_trg() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS 'BEGIN NEW.n := (SELECT count(*) FROM rtest.ledger); RETURN NEW; END'; REVOKE ALL ON FUNCTION public.rt_trg() FROM PUBLIC; CREATE TRIGGER rt_trg BEFORE INSERT ON public.rt_trg_t FOR EACH ROW EXECUTE FUNCTION public.rt_trg()" \
  "DROP TABLE public.rt_trg_t; DROP FUNCTION public.rt_trg()"
# A view in another restricted set is not a way out either.
sql "SELECT migrations.create_restricted_schema('rtest3', 'rtest3_owner', ARRAY['rt_outsider']::name[]); CREATE VIEW rtest3.leak AS SELECT * FROM rtest.ledger" >/dev/null
decl021
echo "  - {schema: rtest3, owner: rtest3_owner, readers: [rt_outsider], why: CI fixture}" >>"$work/decl021.yaml"
if out="$(check021)"; then fail "the grants check missed a view in another set: $out"; fi
grep -q "^unreleased-view | rtest3.leak" <<<"$out" || fail "the grants check reported a view in another set as something else: $out"
sql "DROP SCHEMA rtest3 CASCADE" >/dev/null
decl021
out="$(check021)" || fail "after dropping rtest3 the check still fails: $out"
# A check that cannot run, or stops early, is never a pass.
if out="$(PSQL=false "$chart/checks/restricted-grants.sh" "$work/decl021.yaml" 2>&1)"; then fail "the grants check passed without a database"; else rc=$?; fi
[ "$rc" = 2 ] || fail "the grants check without a database exited $rc, not 2: $out"
# A clean result from a database other than the one declared is not a pass.
if out="$(EXPECT_DB=market_elsewhere "$chart/checks/restricted-grants.sh" "$work/decl021.yaml" 2>&1)"; then fail "the grants check passed in the wrong database"; else rc=$?; fi
[ "$rc" = 2 ] || fail "the grants check in the wrong database exited $rc, not 2: $out"
breach021 undeclared-set "a set created and not declared" \
  "SELECT migrations.create_restricted_schema('rtest2', 'rtest2_owner', ARRAY['rt_reader']::name[])" \
  "DROP SCHEMA rtest2"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" \
  -c "CREATE MATERIALIZED VIEW public.rt_leak_daily WITH (timescaledb.continuous) AS SELECT time_bucket('1 day', time) AS day, count(*) AS n FROM rtest.ledger GROUP BY 1 WITH NO DATA" >/dev/null
decl021
if out="$(check021)"; then fail "the grants check missed an aggregate outside the set: $out"; fi
grep -q "^unreleased-aggregate | public.rt_leak_daily" <<<"$out" || fail "the grants check reported the aggregate as something else: $out"
sql "DROP MATERIALIZED VIEW public.rt_leak_daily" >/dev/null
# A released view is the way out, once declared.
sql "CREATE VIEW public.rt_summary AS SELECT count(*) AS n FROM rtest.ledger" >/dev/null
decl021 "released: [public.rt_summary]"
out="$(check021)" || fail "a declared released view still fails the check: $out"
decl021 "released: [public.rt_missing]"
sql "DROP VIEW public.rt_summary" >/dev/null
if out="$(check021)"; then fail "the grants check accepted a released object that does not exist"; fi
grep -q "^released-missing | " <<<"$out" || fail "a missing released object was reported as something else: $out"
# The declaration file itself is checked before anything connects.
printf 'restricted_sets:\n  - {schema: rtest, owner: rtest_owner, readers: [rt_reader]}\n' >"$work/bad021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/bad021.yaml" 2>&1)"; then fail "a set with no why passed"; fi
printf 'restricted_sets:\n  - {schema: rtest, owner: rtest_owner, readers: [pg_monitor], why: x}\n' >"$work/bad021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/bad021.yaml" 2>&1)"; then fail "a predefined role as a reader passed"; fi
printf 'restricted_sets:\n  - schema: rtest\n    owner: rtest_owner\n    readers: [rt_reader]\n    readers: [rt_reader, rt_outsider]\n    why: x\n' >"$work/bad021.yaml"
if out="$("$chart/checks/restricted-grants.sh" "$work/bad021.yaml" 2>&1)"; then fail "a declaration with a repeated key passed"; fi
grep -q "duplicate key 'readers'" <<<"$out" || fail "a repeated key was refused for another reason: $out"
echo "== split_special (025): from 015's checks over compressed chunks; refused unless the old or the new checks are in place and every row is in the new list"
# The headline-tag section redefined refused; this section's own helper runs a statement as price_writer.
spc_refused() { # statement, what, expected error text
  if out="$(pw "$1" 2>&1)"; then fail "$2 was accepted"; fi
  grep -q "$3" <<<"$out" || fail "$2: wrong failure: $out"
}
# Per relation (the hypertable and every chunk), every check on the adjustment column; adjchecks counts
# the relations whose only such check is exactly the given definition, and all relations.
new_adj="CHECK ((adjustment = ANY (ARRAY['none'::text, 'split'::text, 'split_dividend'::text, 'split_special'::text])))"
old_adj="CHECK ((adjustment = ANY (ARRAY['none'::text, 'split'::text, 'split_dividend'::text])))"
adjchecks() { # definition, as pg_get_constraintdef writes it (NOT VALID included)
  sql "WITH rels AS (SELECT 'price_daily'::regclass AS rel UNION ALL SELECT inhrelid::regclass FROM pg_inherits WHERE inhparent = 'price_daily'::regclass),
            c AS (SELECT r.rel, array_agg(k.conname || ' ' || pg_get_constraintdef(k.oid)) FILTER (WHERE k.oid IS NOT NULL) AS defs FROM rels r
                    JOIN pg_attribute a ON a.attrelid = r.rel AND a.attname = 'adjustment'
                    LEFT JOIN pg_constraint k ON k.conrelid = r.rel AND k.contype = 'c' AND a.attnum = ANY (k.conkey) GROUP BY r.rel)
       SELECT count(*) FILTER (WHERE defs = ARRAY['price_daily_adjustment_check ' || \$d\$$1\$d\$]) || '|' || count(*) FROM c"
}
# What a refused run must leave as it found: every check on both tables and every chunk, and 025's ledger row.
state025() {
  sql "SELECT coalesce(string_agg(k.conrelid::regclass::text || ' ' || k.conname || ' ' || pg_get_constraintdef(k.oid), E'\n'
                                             ORDER BY k.conrelid::regclass::text, k.conname), '') FROM pg_constraint k
                  WHERE k.contype = 'c' AND (k.conrelid IN ('price_daily'::regclass, 'corporate_actions'::regclass)
                        OR k.conrelid IN (SELECT inhrelid FROM pg_inherits WHERE inhparent = 'price_daily'::regclass))"
  sql "SELECT 'ledger ' || coalesce(string_agg(name, ','), 'none') FROM migrations.schema_migrations WHERE left(name, 3) = '025'"
}
# Each chunk, whether it is compressed and its relfilenode, and the rows: a refusal or a run that
# decompressed or rewrote a chunk would change it.
storage025() { sql "SELECT string_agg(format('%I.%I', ch.chunk_schema, ch.chunk_name) || ':' || ch.is_compressed || ':' || c.relfilenode, ' ' ORDER BY ch.chunk_name)
                           || ' rows ' || (SELECT count(*) FROM price_daily)
                    FROM timescaledb_information.chunks ch
                    JOIN pg_class c ON c.oid = format('%I.%I', ch.chunk_schema, ch.chunk_name)::regclass
                    WHERE ch.hypertable_name = 'price_daily'"; }
rels025="$(sql "SELECT count(*) + 1 FROM pg_inherits WHERE inhparent = 'price_daily'::regclass")"
[ "$(adjchecks "$new_adj")" = "$rels025|$rels025" ] || fail "025: adjustment checks (exactly new, validated|all) $(adjchecks "$new_adj"), want $rels025 of each"
[ "$(sql "SELECT count(*) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND is_compressed")" -ge 2 ] || fail "025 fixture: fewer than 2 compressed chunks"
o1="DATE '1992-11-27'"
[ "$(sql "SELECT bool_and(is_compressed) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND $o1 >= range_start AND $o1 < range_end")" = t ] ||
  fail "025 fixture: the chunk holding 1992-11-27 is not compressed"
SA=00000000-0000-0000-0000-000000000201 SB=00000000-0000-0000-0000-000000000202
SC=00000000-0000-0000-0000-000000000203 SD=00000000-0000-0000-0000-000000000204
spc_st() { # fetch_id kind status row_count first_date last_date [base]
  local base="NULL"
  [ -n "${7:-}" ] && base="'$7'"
  echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at)
        VALUES ('$1', 'schwab', 'SPC', '$2', $base, $5, $6, $4, '$3', $started)"
}
spc_row() { # fetch_id date close adjustment
  echo "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('schwab', 'SPC', $2, $3, $3, $3, $3, 100, '$4', '$1', now(), ($2 + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex'))"
}
ca() { # action ratio amount
  echo "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, amount, known_at, row_hash)
        VALUES ('inferred', 'SPC', '$1', $d1, $2, $3, now(), decode(repeat('01', 32), 'hex'))"
}
# The live database before 025: 015's checks, validated, on the hypertable, every chunk (compressed ones
# too) and corporate_actions, and 025 unapplied.
old015="ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
        ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend'));
        ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
        ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger'));
        DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '025'"
sql "$old015"
[ "$(adjchecks "$old_adj")" = "$rels025|$rels025" ] || fail "025 fixture: 015's checks are not back, validated, on every relation: $(adjchecks "$old_adj")"
# Before 025 the old checks refuse the new values, in a compressed chunk, a recent one and corporate_actions.
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$o1" 1 split_special)" "split_special before 025, in a compressed chunk" "price_daily_adjustment_check"
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$d1" 1 split_special)" "split_special before 025, in a recent chunk" "price_daily_adjustment_check"
spc_refused "$(ca special_dividend NULL 0.1)" "special_dividend before 025" "corporate_actions_action_check"
# 025 refuses to start from anything but the old or the new checks, and leaves everything as it found it.
# An event trigger reports every completed ALTER TABLE outside schema migrations (migrate.sh alters its
# ledger on every run) as a notice: a refusal must come before any of 025's drops.
sql "CREATE FUNCTION public.rt_ddl025() RETURNS event_trigger LANGUAGE plpgsql AS \$f\$
       DECLARE c record;
       BEGIN
         FOR c IN SELECT * FROM pg_event_trigger_ddl_commands() WHERE schema_name IS DISTINCT FROM 'migrations' LOOP
           RAISE NOTICE 'rt_ddl025: % %', c.command_tag, c.object_identity;
         END LOOP;
       END \$f\$;
     CREATE EVENT TRIGGER rt_ddl025 ON ddl_command_end WHEN TAG IN ('ALTER TABLE') EXECUTE FUNCTION public.rt_ddl025()"
breach025() { # description, setup sql, expected error text, undo sql, [rows: whether 025's ALTERs may run first]
  local out before storage
  sql "$2"
  before="$(state025)" storage="$(storage025)"
  [ "$(wc -l <<<"$before")" -ge 2 ] && grep -q '^ledger ' <<<"$before" || fail "025 fixture over $1: no checks read: $before"
  if out="$(migrate 2>&1)"; then fail "025 ran over $1"; fi
  grep -q "$3" <<<"$out" || fail "025 over $1: wrong failure: $out"
  if [ -z "${5:-}" ]; then
    if grep -q "rt_ddl025: ALTER TABLE" <<<"$out"; then fail "025 over $1 altered a table before refusing: $out"; fi
  else # the trap's control: here 025's ALTERs ran before the validation refused
    grep -q "rt_ddl025: ALTER TABLE public.price_daily" <<<"$out" || fail "025 over $1: the ALTER TABLE trap saw nothing: $out"
  fi
  [ "$(state025)" = "$before" ] || fail "025 over $1 changed the checks or the ledger: $(diff <(echo "$before") <(state025))"
  [ "$(storage025)" = "$storage" ] || fail "025 over $1 changed the chunks: $(storage025), was $storage"
  sql "$4"
}
breach025 "a second adjustment check" \
  "ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_extra CHECK (adjustment <> 'x') NOT VALID" \
  "before the change, these relations do not carry exactly the old or the new adjustment check" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_extra"
breach025 "a wider adjustment check under the same name" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
   ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend', 'raw')) NOT VALID" \
  "before the change, these relations do not carry exactly the old or the new adjustment check" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
   ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend'))"
breach025 "no adjustment check" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check" \
  "before the change, these relations do not carry exactly the old or the new adjustment check" \
  "ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend'))"
breach025 "no action check" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check" \
  "before the change, corporate_actions does not carry exactly the old or the new action check" \
  "ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger'))"
breach025 "a wider action check under the same name" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
   ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger', 'other'))" \
  "before the change, corporate_actions does not carry exactly the old or the new action check" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
   ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger'))"
breach025 "a second action check" \
  "ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_extra CHECK (action <> 'x')" \
  "before the change, corporate_actions does not carry exactly the old or the new action check" \
  "ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_extra"
# A second check on one chunk only (the uncompressed one), the hypertable as it should be.
chunk025="$(sql "SELECT format('%I.%I', chunk_schema, chunk_name) FROM timescaledb_information.chunks WHERE hypertable_name = 'price_daily' AND NOT is_compressed ORDER BY range_end DESC LIMIT 1")"
[ -n "$chunk025" ] || fail "025 fixture: no uncompressed price_daily chunk"
breach025 "a second adjustment check on one chunk" \
  "ALTER TABLE $chunk025 ADD CONSTRAINT rt_chunk_adjustment CHECK (adjustment <> 'x') NOT VALID" \
  "before the change, these relations do not carry exactly the old or the new adjustment check: $chunk025" \
  "ALTER TABLE $chunk025 DROP CONSTRAINT rt_chunk_adjustment"
# Rows outside the new list behind NOT VALID old checks (written while a check was missing): the
# validation refuses 025, after its preflight passed, and nothing changes.
BAD=00000000-0000-0000-0000-000000000299
breach025 "rows outside the lists behind NOT VALID old checks" \
  "ALTER TABLE price_daily DROP CONSTRAINT price_daily_adjustment_check;
   ALTER TABLE corporate_actions DROP CONSTRAINT corporate_actions_action_check;
   SET session_replication_role = replica;
   INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
     VALUES ('schwab', 'BAD', $d1, 1, 1, 1, 1, 1, 'bogus', '$BAD', now(), now(), decode(repeat('00', 32), 'hex'));
   SET session_replication_role = origin;
   ALTER TABLE price_daily ADD CONSTRAINT price_daily_adjustment_check CHECK (adjustment IN ('none', 'split', 'split_dividend')) NOT VALID;
   ALTER TABLE corporate_actions ADD CONSTRAINT corporate_actions_action_check CHECK (action IN ('split', 'dividend', 'delisting', 'symbol_change', 'merger')) NOT VALID" \
  "is violated by some row" \
  "SET session_replication_role = replica; DELETE FROM price_daily WHERE fetch_id = '$BAD'; SET session_replication_role = origin;
   $old015" rows
[ "$(sql "SELECT count(*) FROM price_daily WHERE fetch_id = '$BAD'")" = 0 ] || fail "025 fixture: the bad row is still there"
sql "DROP EVENT TRIGGER rt_ddl025; DROP FUNCTION public.rt_ddl025()"
[ "$(adjchecks "$old_adj")" = "$rels025|$rels025" ] || fail "025 fixture: 015's checks did not come back: $(adjchecks "$old_adj")"
# The first run, from 015's checks over compressed chunks: the new check on every relation, the chunks as they were.
storage_before="$(storage025)"
out="$(migrate 2>&1)" || fail "025 from 015's checks over compressed chunks: $out"
[ "$(adjchecks "$new_adj")" = "$rels025|$rels025" ] || fail "025: adjustment checks after the first run $(adjchecks "$new_adj")"
[ "$(storage025)" = "$storage_before" ] || fail "025 changed the chunks: $(storage025), was $storage_before"
[ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'corporate_actions'::regclass AND conname = 'corporate_actions_action_check' AND convalidated")" \
  = "CHECK ((action = ANY (ARRAY['split'::text, 'dividend'::text, 'delisting'::text, 'symbol_change'::text, 'merger'::text, 'special_dividend'::text, 'spinoff'::text])))" ] ||
  fail "025: the action check after the first run"
# A lost ledger re-runs 025 from its own checks.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '025'"
out="$(migrate 2>&1)" || fail "025 re-run over compressed chunks: $out"
[ "$(adjchecks "$new_adj")" = "$rels025|$rels025" ] || fail "025 re-run: adjustment checks $(adjchecks "$new_adj")"
[ "$(storage025)" = "$storage_before" ] || fail "025 re-run changed the chunks: $(storage025), was $storage_before"
# Rows: a split series, then its relabel. o1 is in a compressed chunk (019 compressed it).
spc_series() { sql "SELECT coalesce(string_agg(close::text || ':' || adjustment, ',' ORDER BY trade_date), '') FROM price_series('SPC', ${1:-now()})"; }
pw "$(spc_st "$SA" full loading NULL NULL NULL); $(spc_row "$SA" "$o1" 5 split); $(spc_row "$SA" "$d1" 10 split)"
pw "$(spc_st "$SA" full complete 2 "$o1" "$d1")"
sa_done="$(sql "SELECT completed_at FROM price_fetches_complete WHERE fetch_id = '$SA'")"
before025="$(spc_series "TIMESTAMPTZ '$sa_done'")"
[ "$before025" = "5:split,10:split" ] || fail "025: the split series: $before025"
# An append under the new label on a split base is refused: a relabel must be a full fetch.
pw "$(spc_st "$SB" append loading NULL NULL NULL "$SA"); $(spc_row "$SB" "$d3" 11 split_special)"
spc_refused "$(spc_st "$SB" append complete 1 "$d3" "$d3" "$SA")" "a split_special append on a split base" "adjustment basis"
# The relabelled full fetch: rows in a compressed chunk and a recent one.
pw "$(spc_st "$SC" full loading NULL NULL NULL); $(spc_row "$SC" "$o1" 4.9 split_special); $(spc_row "$SC" "$d1" 10 split_special); $(spc_row "$SC" "$d3" 11 split_special)"
pw "$(spc_st "$SC" full complete 3 "$o1" "$d3")"
[ "$(spc_series)" = "4.9:split_special,10:split_special,11:split_special" ] || fail "025: the relabelled series: $(spc_series)"
# As of the split fetch's completion the answer is the one read before the relabel.
[ "$(spc_series "TIMESTAMPTZ '$sa_done'")" = "$before025" ] || fail "025: the as-of read changed: $(spc_series "TIMESTAMPTZ '$sa_done'")"
# One way: a loader older than 28g appending split rows onto the relabelled base is refused too.
SE=00000000-0000-0000-0000-000000000205
pw "$(spc_st "$SE" append loading NULL NULL NULL "$SC"); $(spc_row "$SE" "$d4" 12 split)"
spc_refused "$(spc_st "$SE" append complete 1 "$d4" "$d4" "$SC")" "a split append on a split_special base" "adjustment basis"
# Labels and actions not in the lists are still refused, in a compressed chunk and a recent one.
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$o1" 1 special)" "an unknown adjustment in a compressed chunk" "price_daily_adjustment_check"
spc_refused "$(spc_st "$SD" full loading NULL NULL NULL); $(spc_row "$SD" "$d1" 1 special)" "an unknown adjustment in a recent chunk" "price_daily_adjustment_check"
pw "$(ca special_dividend NULL 0.1); $(ca spinoff 0.7980845 NULL)"
[ "$(sql "SELECT string_agg(action, ',' ORDER BY action) FROM corporate_actions WHERE symbol = 'SPC'")" = "special_dividend,spinoff" ] || fail "025: the new actions were not stored"
spc_refused "$(ca special 1 NULL)" "an unknown action" "corporate_actions_action_check"

echo "== balances, quote blocks and fundamentals (026): columns added over a compressed quotes chunk, the store only appends fundamentals"
cols026="close_price ext_bid ext_bid_size ext_ask ext_ask_size ext_last_price ext_last_size ext_mark ext_total_volume ext_quote_time ext_trade_time reg_last_price reg_last_size reg_net_change reg_percent_change reg_trade_time"
# The live database: quotes with a compressed chunk and none of 026's columns, 026 unapplied.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '026'"
for c in $cols026; do sql "ALTER TABLE quotes DROP COLUMN $c"; done
q026="INSERT INTO quotes (time, symbol, price, source) VALUES (date_trunc('day', now()) - INTERVAL '40 days', 'Q26', 1.5, 'old')"
sql "SET ROLE marketstore; $q026"
sql "SELECT compress_chunk(c, if_not_compressed => true) FROM show_chunks('quotes', older_than => INTERVAL '30 days') c" >/dev/null
# The chunk that holds the row, compressed, and the table its rows are kept in.
chunk026="$(sql "SELECT tableoid::regclass FROM quotes WHERE symbol = 'Q26' AND source = 'old'")"
[ "$(sql "SELECT is_compressed FROM timescaledb_information.chunks WHERE format('%I.%I', chunk_schema, chunk_name)::regclass = '$chunk026'::regclass")" = t ] ||
  fail "026 fixture: the chunk holding the row ($chunk026) is not compressed"
# account_snapshots as the live table is before 026: none of its columns, and a row.
for c in $(sql "SELECT string_agg(column_name, ' ') FROM information_schema.columns WHERE table_name = 'account_snapshots' AND column_name NOT IN
    ('time', 'source', 'origin', 'received_at', 'account_number_last4', 'total_value', 'day_gain_loss', 'buying_power', 'available_funds', 'maintenance_req')"); do
  sql "ALTER TABLE account_snapshots DROP COLUMN $c"
done
sql "SET ROLE marketstore; INSERT INTO account_snapshots (time, source, origin, received_at, total_value) VALUES (now() - INTERVAL '1 day', 's26-old', 'stream', now(), 7)"
# A recent quote too, so an uncompressed chunk holds a row.
sql "SET ROLE marketstore; INSERT INTO quotes (time, symbol, price, source) VALUES (now(), 'Q26', 1.75, 'old-recent')"
# 026 adds columns without rewriting: quotes, every quotes chunk (compressed and not), every compressed
# chunk's table and account_snapshots keep their relations and files; so does every other table.
# Every table of the database's own and TimescaleDB's chunk schemas, by oid and
# file, read from pg_class only (TimescaleDB's catalog changes shape between
# releases). quote_fundamentals is there from the first apply, holding two observations, and is kept too.
fund026="INSERT INTO quote_fundamentals (source, symbol, observed_at, received_at, div_amount, div_ex_date)"
sql "SET ROLE marketstore; $fund026 VALUES ('s26-old', 'Q26', '2026-12-01 15:30:00.123456+00', now(), 0.25, '2026-12-20T00:00:00Z'),
  ('s26-old', 'Q26', '2026-12-02 15:30:00+00', now(), NULL, '2026-12-20T00:00:00Z')"
fundrows026() { sql "SELECT string_agg(observed_at || ':' || coalesce(div_amount::text, 'NULL') || ':' || div_ex_date, ',' ORDER BY observed_at)
    FROM quote_fundamentals WHERE source = 's26-old'"; }
fundbefore026="$(fundrows026)"
# Live, 020's default privileges give the store UPDATE and DELETE on a new table and 026 takes them away
# in the same run; the first apply already took them, so give them back for the replay's REVOKE to remove.
sql "GRANT UPDATE, DELETE ON quote_fundamentals TO marketstore"
files026() { sql "SELECT string_agg(c.oid::regclass::text || ':' || c.oid || ':' || pg_relation_filenode(c.oid), ' ' ORDER BY c.oid::regclass::text)
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE c.relkind IN ('r', 'p') AND n.nspname IN ('public', '_timescaledb_internal')"; }
before026="$(files026)"
grep -q "$chunk026:" <<<"$before026" || fail "026 fixture: the compressed chunk is not among the relations compared: $before026"
grep -q "quote_fundamentals:" <<<"$before026" || fail "026 fixture: quote_fundamentals is not among the relations compared: $before026"
# TimescaleDB 2.32 keeps a compressed chunk's rows in <chunk>_compressed.
grep -q "${chunk026}_compressed:" <<<"$before026" || fail "026 fixture: the compressed chunk's table is not among the relations compared: $before026"
[ "$(sql "SELECT count(*) FROM show_chunks('quotes') c JOIN timescaledb_information.chunks i ON format('%I.%I', i.chunk_schema, i.chunk_name)::regclass = c WHERE NOT i.is_compressed")" -ge 1 ] ||
  fail "026 fixture: no uncompressed quotes chunk"
# Every column of the three tables 026 touches, with its type, nullability, default and stored "missing"
# value (a default added and dropped leaves one, which old rows read): 026 may only add its own columns.
inv026() { sql "SELECT string_agg(c.relname || '.' || a.attname || ':' || format_type(a.atttypid, a.atttypmod) || ':' ||
      CASE WHEN a.attnotnull THEN 'not null' ELSE 'null' END || CASE WHEN a.atthasdef THEN ':default' ELSE '' END ||
      CASE WHEN a.atthasmissing THEN ':missing' ELSE '' END, E'\\n' ORDER BY (c.relname || '.' || a.attname) COLLATE \"C\")
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'public' AND c.relname IN ('quotes', 'account_snapshots', 'quote_fundamentals') AND a.attnum > 0 AND NOT a.attisdropped"; }
invbefore026="$(inv026)"
out="$(migrate 2>&1)" || fail "026 over a compressed quotes chunk: $out"
[ "$(files026)" = "$before026" ] || fail "026 rewrote a table: before $before026, after $(files026)"
[ "$(fundrows026)" = "$fundbefore026" ] && [ "$(sql "SELECT count(*) FROM quote_fundamentals WHERE source = 's26-old'")" = 2 ] ||
  fail "026: the stored observations changed: before $fundbefore026, after $(fundrows026)"
# The store's conflict target exists: a redelivered observation inserts nothing, a new one is a row.
appendfund026() { sql "SET ROLE marketstore; WITH i AS ($fund026 VALUES ('s26-old', 'Q26', '$1', now(), 9, NULL)
    ON CONFLICT (source, symbol, observed_at) DO NOTHING RETURNING 1) SELECT count(*) FROM i" 2>&1; }
out="$(appendfund026 '2026-12-01 15:30:00.123456+00')"
[ "$out" = 0 ] || fail "026: a redelivered observation inserted: $out"
out="$(appendfund026 '2026-12-01 15:30:00.123457+00')"
[ "$out" = 1 ] || fail "026: a new observation was not inserted: $out"
[ "$(sql "SELECT total_value || ':' || (account_type IS NULL AND current_balances IS NULL) FROM account_snapshots WHERE source = 's26-old'")" = "7:true" ] ||
  fail "026: the account row from before reads otherwise"
[ "$(sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '026'")" = 1 ] || fail "026 not recorded: $out"
# 026's columns exactly: each table and column it adds or creates, its type, nullability and no default
# (a default would invent values for the rows already stored). Only these 57; quote_fundamentals has no other.
shape026="account_snapshots.account_type:text:null
account_snapshots.aggregated_balance:jsonb:null
account_snapshots.current_balances:jsonb:null
account_snapshots.current_cash_balance:double precision:null
account_snapshots.current_is_in_call:boolean:null
account_snapshots.current_liquidation_value:double precision:null
account_snapshots.current_maintenance_call:double precision:null
account_snapshots.current_pending_deposits:double precision:null
account_snapshots.current_reg_t_call:double precision:null
account_snapshots.initial_balances:jsonb:null
account_snapshots.initial_cash_available_for_trading:double precision:null
account_snapshots.initial_is_in_call:boolean:null
account_snapshots.is_closing_only_restricted:boolean:null
account_snapshots.is_day_trader:boolean:null
account_snapshots.is_intraday_margin:boolean:null
account_snapshots.is_portfolio_margin:boolean:null
account_snapshots.pfcb_flag:boolean:null
account_snapshots.projected_balances:jsonb:null
account_snapshots.projected_is_in_call:boolean:null
account_snapshots.round_trips:bigint:null
quote_fundamentals.avg_10_days_volume:double precision:null
quote_fundamentals.avg_1_year_volume:double precision:null
quote_fundamentals.declaration_date:timestamp with time zone:null
quote_fundamentals.div_amount:double precision:null
quote_fundamentals.div_ex_date:text:null
quote_fundamentals.div_freq:bigint:null
quote_fundamentals.div_pay_amount:double precision:null
quote_fundamentals.div_pay_date:timestamp with time zone:null
quote_fundamentals.div_yield:double precision:null
quote_fundamentals.eps:double precision:null
quote_fundamentals.fund_leverage_factor:double precision:null
quote_fundamentals.fund_strategy:text:null
quote_fundamentals.last_earnings_date:timestamp with time zone:null
quote_fundamentals.next_div_ex_date:timestamp with time zone:null
quote_fundamentals.next_div_pay_date:timestamp with time zone:null
quote_fundamentals.observed_at:timestamp with time zone:not null
quote_fundamentals.pe_ratio:double precision:null
quote_fundamentals.received_at:timestamp with time zone:not null
quote_fundamentals.shares_outstanding:double precision:null
quote_fundamentals.source:text:not null
quote_fundamentals.symbol:text:not null
quotes.close_price:double precision:null
quotes.ext_ask:double precision:null
quotes.ext_ask_size:bigint:null
quotes.ext_bid:double precision:null
quotes.ext_bid_size:bigint:null
quotes.ext_last_price:double precision:null
quotes.ext_last_size:bigint:null
quotes.ext_mark:double precision:null
quotes.ext_quote_time:timestamp with time zone:null
quotes.ext_total_volume:double precision:null
quotes.ext_trade_time:timestamp with time zone:null
quotes.reg_last_price:double precision:null
quotes.reg_last_size:bigint:null
quotes.reg_net_change:double precision:null
quotes.reg_percent_change:double precision:null
quotes.reg_trade_time:timestamp with time zone:null"
added026="account_snapshots.account_type account_snapshots.aggregated_balance account_snapshots.current_balances account_snapshots.current_cash_balance account_snapshots.current_is_in_call account_snapshots.current_liquidation_value account_snapshots.current_maintenance_call account_snapshots.current_pending_deposits account_snapshots.current_reg_t_call account_snapshots.initial_balances account_snapshots.initial_cash_available_for_trading account_snapshots.initial_is_in_call account_snapshots.is_closing_only_restricted account_snapshots.is_day_trader account_snapshots.is_intraday_margin account_snapshots.is_portfolio_margin account_snapshots.pfcb_flag account_snapshots.projected_balances account_snapshots.projected_is_in_call account_snapshots.round_trips quotes.close_price quotes.ext_ask quotes.ext_ask_size quotes.ext_bid quotes.ext_bid_size quotes.ext_last_price quotes.ext_last_size quotes.ext_mark quotes.ext_quote_time quotes.ext_total_volume quotes.ext_trade_time quotes.reg_last_price quotes.reg_last_size quotes.reg_net_change quotes.reg_percent_change quotes.reg_trade_time"
shapenow026() { sql "SELECT string_agg(c.relname || '.' || a.attname || ':' || format_type(a.atttypid, a.atttypmod) || ':' ||
      CASE WHEN a.attnotnull THEN 'not null' ELSE 'null' END || CASE WHEN a.atthasdef THEN ':default' ELSE '' END, E'\\n' ORDER BY (c.relname || '.' || a.attname) COLLATE \"C\")
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'public' AND a.attnum > 0 AND NOT a.attisdropped
     AND (c.relname = 'quote_fundamentals' OR (c.relname || '.' || a.attname) = ANY(string_to_array('$added026', ' ')))"; }
# Nothing that was there changed, and what is new is exactly 026's additions.
inv026 >"$work/inv026.after"
printf '%s\n' "$invbefore026" >"$work/inv026.before"
grep -v '^quote_fundamentals\.' <<<"$shape026" >"$work/inv026.want"
[ -z "$(LC_ALL=C comm -23 "$work/inv026.before" "$work/inv026.after")" ] || fail "026 changed or removed a column: $(LC_ALL=C comm -23 "$work/inv026.before" "$work/inv026.after")"
LC_ALL=C comm -13 "$work/inv026.before" "$work/inv026.after" | cmp -s - "$work/inv026.want" ||
  fail "026 added other than its columns: $(diff "$work/inv026.want" <(LC_ALL=C comm -13 "$work/inv026.before" "$work/inv026.after"))"
[ "$(shapenow026)" = "$shape026" ] || fail "026: the columns differ from 026's: $(diff <(echo "$shape026") <(shapenow026))"
# The PRIMARY KEY of quote_fundamentals is (source, symbol, observed_at), in that order.
[ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.quote_fundamentals'::regclass AND contype = 'p'")" = "PRIMARY KEY (source, symbol, observed_at)" ] ||
  fail "026: quote_fundamentals' key"
[ "$(sql "SELECT count(*) FROM information_schema.columns WHERE table_name = 'quotes' AND column_name = ANY(string_to_array('$cols026', ' '))")" = 16 ] ||
  fail "026: quotes lacks a column"
# The row in the compressed chunk reads NULL in every new column; the store writes all of them, into
# the compressed chunk's range and a recent one.
[ "$(sql "SELECT price || ':' || (close_price IS NULL AND ext_bid IS NULL AND reg_trade_time IS NULL) FROM quotes WHERE symbol = 'Q26' AND source = 'old'")" = "1.5:true" ] ||
  fail "026: the compressed row reads otherwise"
ins026() { sql "SET ROLE marketstore; INSERT INTO quotes (time, symbol, price, source, close_price, ext_bid, ext_bid_size, ext_ask, ext_ask_size,
  ext_last_price, ext_last_size, ext_mark, ext_total_volume, ext_quote_time, ext_trade_time, reg_last_price, reg_last_size,
  reg_net_change, reg_percent_change, reg_trade_time)
  VALUES ($1, 'Q26', 2, '$2', 1.25, 2.1, 3, 2.2, 4, 2.15, 5, 2.16, 1234.5, now(), now(), 2, 6, -0.5, -1.25, now())"; }
ins026 "date_trunc('day', now()) - INTERVAL '40 days' + INTERVAL '1 hour'" new-old
ins026 "now()" new-recent
[ "$(sql "SELECT string_agg(source || ':' || close_price || ':' || ext_bid_size || ':' || reg_percent_change, ',' ORDER BY source) FROM quotes WHERE symbol = 'Q26' AND source LIKE 'new-%'")" \
  = "new-old:1.25:3:-1.25,new-recent:1.25:3:-1.25" ] || fail "026: the new quote columns do not read back"
# account_snapshots takes the blocks as jsonb.
sql "SET ROLE marketstore; INSERT INTO account_snapshots (time, source, origin, received_at, account_type, current_reg_t_call, initial_is_in_call, current_balances)
  VALUES (now(), 's26', 'stream', now(), 'MARGIN', 0, false, '{\"regTCall\":0,\"cashBalance\":-1.5}')"
[ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT current_balances->>'cashBalance' FROM account_snapshots WHERE source = 's26'" | tail -n 1)" = "-1.5" ] ||
  fail "026: the balance block does not read back"
# quote_fundamentals: the store inserts and reads, never updates or deletes; grafana reads.
sql "SET ROLE marketstore; INSERT INTO quote_fundamentals (source, symbol, observed_at, received_at, div_amount, div_ex_date) VALUES ('s26', 'Q26', now(), now(), 0.25, '2026-12-20T00:00:00Z')"
[ "$(sql "SET ROLE grafana; SELECT div_amount FROM quote_fundamentals WHERE source = 's26'" | tail -n 1)" = "0.25" ] || fail "026: grafana cannot read quote_fundamentals"
for w in "UPDATE quote_fundamentals SET div_amount = 1" "DELETE FROM quote_fundamentals"; do
  if out="$(sql "SET ROLE marketstore; $w" 2>&1)"; then fail "026: the store may $w"; fi
  grep -q 'permission denied' <<<"$out" || fail "026: $w failed otherwise: $out"
done

echo "== raw fetches (027): one complete fetch a session and source, and unadjusted rows join only raw fetches"
raw_st() { # fetch_id status row_count date [source]
  echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, first_date, last_date, row_count, status, started_at)
        VALUES ('$1', '${5:-schwab}', NULL, 'raw_daily', $4, $4, $3, '$2', $started)"
}
raw_row() { # fetch_id date [source] [adjustment]
  echo "INSERT INTO price_daily (source, symbol, trade_date, close, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
        VALUES ('${3:-schwab}', 'RAW', $2, 5, '${4:-none}', '$1', now(), now(), decode(repeat('00', 32), 'hex'))"
}
raw_whole() {
  pw "$(raw_st "$1" loading NULL "$2" "${3:-schwab}"); $(raw_row "$1" "$2" "${3:-schwab}")"
  pw "$(raw_st "$1" complete 1 "$2" "${3:-schwab}")"
}
guard027() { # the function, and its trigger on the hypertable and on every chunk
  sql "SELECT coalesce((SELECT md5(prosrc) || ' ' || pg_get_userbyid(proowner) FROM pg_proc WHERE oid = to_regprocedure('public.price_daily_unadjusted_guard()')), 'none')
       || ' ' || (SELECT count(*) FROM pg_trigger WHERE tgname = 'price_daily_unadjusted_guard' AND tgenabled = 'O' AND tgqual IS NOT NULL
                   AND (tgrelid = 'public.price_daily'::regclass OR tgrelid IN (SELECT inhrelid FROM pg_inherits WHERE inhparent = 'public.price_daily'::regclass)))"
}
index027() { sql "SELECT coalesce((SELECT pg_get_indexdef(indexrelid) || ' ' || indisvalid FROM pg_index WHERE indexrelid = to_regclass('public.price_fetches_one_raw_daily')), 'none')"; }
ledger027() { sql "SELECT count(*) FROM migrations.schema_migrations WHERE left(name, 3) = '027'"; }
rows027() { sql "SELECT (SELECT count(*) FROM price_daily) || ' ' || (SELECT count(*) FROM price_fetches)"; }
w1="(CURRENT_DATE - 10)" w2="(CURRENT_DATE - 9)"
RA=00000000-0000-0000-0000-000000000301 RB=00000000-0000-0000-0000-000000000302 RC=00000000-0000-0000-0000-000000000303
RD=00000000-0000-0000-0000-000000000304 RE=00000000-0000-0000-0000-000000000305 RF=00000000-0000-0000-0000-000000000306
RG=00000000-0000-0000-0000-000000000307
new027="$(guard027)"
[ "${new027##* }" = "$(sql "SELECT count(*) + 1 FROM pg_inherits WHERE inhparent = 'public.price_daily'::regclass")" ] || fail "027: the trigger is not on price_daily and every chunk: $new027"
# An unadjusted row in a full fetch is refused. 015's section replayed 015 with 027 recorded, so this also
# shows that a replay of 015 does not undo it.
refused_in_full027() {
  spc_refused "$(st "$RC" full loading NULL NULL NULL); $(row "$RC" "$1" 10 | sed "s/'split'/'none'/")" "an unadjusted row in a full fetch$2" "is of kind full: only a raw_daily fetch takes unadjusted rows"
}
refused_in_full027 "$d1" " after a replay of 015"
# A chunk made after the trigger has it too.
refused_in_full027 "DATE '2101-06-01'" " in a new chunk"
want027="CREATE UNIQUE INDEX price_fetches_one_raw_daily ON public.price_fetches USING btree (source, first_date) WHERE ((kind = 'raw_daily'::text) AND (status = 'complete'::text)) true"
# The live database before 027: no trigger of its own, no index.
sql "DROP TRIGGER price_daily_unadjusted_guard ON price_daily; DROP FUNCTION public.price_daily_unadjusted_guard();
     DROP INDEX price_fetches_one_raw_daily; DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '027'"
old027="$(guard027)"
[ "$old027" = "none 0" ] || fail "027 fixture: not as before 027: $old027"
# Before it, an unadjusted row joins a full fetch (rolled back) and a session completes twice.
sql "BEGIN; SET LOCAL ROLE price_writer; $(st "$RC" full loading NULL NULL NULL); $(row "$RC" "$d1" 10 | sed "s/'split'/'none'/"); ROLLBACK"
raw_whole "$RA" "$w1"
raw_whole "$RB" "$w1"
# Two complete fetches of one session: 027 fails and leaves the trigger, the index and the ledger as they were.
if out="$(migrate 2>&1)"; then fail "027 ran over a session with two complete fetches"; fi
grep -q 'could not create unique index "price_fetches_one_raw_daily"' <<<"$out" || fail "027 over two complete fetches: wrong failure: $out"
[ "$(guard027) $(index027) $(ledger027)" = "$old027 none 0" ] || fail "027 refused and changed something: $(guard027) $(index027) $(ledger027)"
sql "SET price.allow_delete = on; DELETE FROM price_daily WHERE fetch_id = '$RB'; DELETE FROM price_fetches WHERE fetch_id = '$RB'"
# A function of its name that another role owns is not adopted.
sql "CREATE FUNCTION public.price_daily_unadjusted_guard() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'; ALTER FUNCTION public.price_daily_unadjusted_guard() OWNER TO marketstore"
if out="$(migrate 2>&1)"; then fail "027 adopted a function owned by marketstore"; fi
grep -q "027: refusing to replace public.price_daily_unadjusted_guard" <<<"$out" || fail "027 over a foreign function: wrong failure: $out"
sql "DROP FUNCTION public.price_daily_unadjusted_guard()"
# The first run, over stored rows: nothing stored changes.
before027="$(rows027)"
out="$(migrate 2>&1)" || fail "027: $out"
[ "$(guard027)" = "$new027" ] && [ "$(index027)" = "$want027" ] && [ "$(ledger027)" = 1 ] || fail "027: $(guard027) / $(index027) / $(ledger027)"
[ "$(rows027)" = "$before027" ] || fail "027 changed the rows: $(rows027), was $before027"
# A second fetch of the session loads, is refused its completion, and can then be failed.
pw "$(raw_st "$RB" loading NULL "$w1"); $(raw_row "$RB" "$w1")"
spc_refused "$(raw_st "$RB" complete 1 "$w1")" "a second complete fetch of a session" 'duplicate key value violates unique constraint "price_fetches_one_raw_daily"'
pw "$(raw_st "$RB" failed 1 "$w1")"
[ "$(sql "SELECT string_agg(fetch_id::text, ',') FROM price_fetches_complete WHERE kind = 'raw_daily' AND first_date = $w1")" = "$RA" ] || fail "027: the session's complete fetches"
# A failed and a still-loading fetch do not hold a session; another source's fetch of it is its own.
pw "$(raw_st "$RC" loading NULL "$w2"); $(raw_row "$RC" "$w2")"
pw "$(raw_st "$RC" failed 1 "$w2")"
pw "$(raw_st "$RD" loading NULL "$w2"); $(raw_row "$RD" "$w2")"
raw_whole "$RE" "$w2"
raw_whole "$RF" "$w2" other
# The index is only of raw fetches: many full fetches of a symbol complete on the same dates (A and N in 015's section).
# An unadjusted row joins no full or append fetch; a raw fetch still takes nothing else.
pw "$(st "$RG" full loading NULL NULL NULL)"
spc_refused "$(row "$RG" "$d1" 10 | sed "s/'split'/'none'/")" "an unadjusted row in a full fetch" "is of kind full: only a raw_daily fetch takes unadjusted rows"
pw "$(row "$RG" "$d1" 10); $(row "$RG" "$d2" 11)"
pw "$(st "$RG" full complete 2 "$d1" "$d2")"
RH=00000000-0000-0000-0000-000000000308
pw "$(st "$RH" append loading NULL NULL NULL "$RG")"
spc_refused "$(row "$RH" "$d3" 12 | sed "s/'split'/'none'/")" "an unadjusted row in an append" "is of kind append: only a raw_daily fetch takes unadjusted rows"
spc_refused "$(raw_row "$RD" "$w2" schwab split)" "an adjusted row in a raw fetch" "takes unadjusted rows"
spc_refused "$(raw_row "$RD" "$w1")" "a raw row of another session" "takes unadjusted rows"
# 015's refusals come first, and stand.
spc_refused "$(raw_row 00000000-0000-0000-0000-0000000003ff "$w1")" "a row before its fetch is recorded" "has no status"
spc_refused "$(raw_row "$RE" "$w2")" "a row joining a complete raw fetch" "is complete: no row may join it"
spc_refused "$(raw_row "$RD" "$w2" other)" "a row of another source" "a row from other"
spc_refused "$(row "$RH" "$d3" 12 | sed "s/'TST'/'OTH'/")" "a row of another symbol" "a row for OTH"
# A lost ledger row re-runs it to the same end.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '027'"
out="$(migrate 2>&1)" || fail "027 re-run: $out"
[ "$(guard027)" = "$new027" ] && [ "$(index027)" = "$want027" ] && [ "$(ledger027)" = 1 ] || fail "027 re-run: $(guard027) / $(index027) / $(ledger027)"

echo "== the private Grafana organization's login (028, 032, 052): the account's six tables, the bars, the movers and the monthly page's views, read only, and nothing else"
holds028() { sql "SELECT coalesce(string_agg(n.nspname || '.' || c.relname || ':' || p.priv, ' ' ORDER BY c.relname COLLATE \"C\", p.priv), '')
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) AS p(priv)
  WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE '\\_timescaledb%' AND n.nspname NOT LIKE 'timescaledb%'
    AND n.nspname NOT LIKE 'pg\\_%' AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
    AND has_table_privilege('grafana_schwab_ddowell', c.oid, p.priv)"; }
want028="public.account_message_rejects:SELECT public.account_snapshots:SELECT public.candles:SELECT public.forward_log_against_list_v:SELECT public.forward_log_chance_v:SELECT public.forward_log_final_test_v:SELECT public.forward_log_head_v:SELECT public.forward_log_models_v:SELECT public.forward_log_page_against_list_v:SELECT public.forward_log_picks_v:SELECT public.forward_log_ranking_v:SELECT public.forward_log_record_v:SELECT public.movers:SELECT public.order_status_history:SELECT public.orders:SELECT public.pick_checks_v:SELECT public.position_snapshots:SELECT public.transactions:SELECT public.volatility_fifth_history_v:SELECT"
[ "$(holds028)" = "$want028" ] || fail "028: the login holds: $(holds028)"
# The Job that writes the dashboards first asks whether the login reads what they read: all of the page's views, and nothing it has no right to.
boards028="$chart/../../../platform/observability"
asked028=" $(sed -n '/name: DB_TABLES$/{n;s/.*value: "\(.*\)"$/\1/p;}' "$boards028/templates/grafana-private-org.yaml") "
[ "$(wc -w <<<"$asked028")" -gt 10 ] || fail "028: the tables the dashboards' Job asks for: $asked028"
for t in $asked028; do [[ " $want028 " == *" public.$t:SELECT "* ]] || fail "028: the dashboards' Job asks for $t, which the login may not read"; done
for t in $(grep -oE '(forward_log|volatility_fifth|pick_checks)_[a-z_]+' "$boards028/files/private-orgs/monthly-ranking.json" | sort -u); do
  [[ "$asked028" == *" $t "* ]] || fail "028: the monthly page reads $t, and the dashboards' Job does not ask for it"
done
[ "$(sql "SELECT concat_ws(' ', rolsuper, rolcreaterole, rolcreatedb, rolreplication, rolbypassrls, (SELECT string_agg(s, ',' ORDER BY s) FROM unnest(rolconfig) s),
     (SELECT count(*) FROM pg_auth_members m WHERE r.oid IN (m.member, m.roleid))) FROM pg_roles r WHERE rolname = 'grafana_schwab_ddowell'")" \
  = "f f f f f default_transaction_read_only=on,statement_timeout=30s 0" ] || fail "028: the login's attributes"
# It reads a row in a chunk made after the grant, and no other table.
sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES ('2101-01-05', 's28', 'stream', now(), 0, 'T28')"
[ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT count(*) FROM position_snapshots WHERE source = 's28'" | tail -n 1)" = 1 ] || fail "028: the login cannot read a new position row"
for t in quotes price_daily price_fetches events headline_tags quote_fundamentals; do
  if out="$(sql "SET ROLE grafana_schwab_ddowell; SELECT count(*) FROM $t" 2>&1)"; then fail "028: the login reads $t"; fi
  grep -q "permission denied" <<<"$out" || fail "028: reading $t failed otherwise: $out"
done
sql "DELETE FROM position_snapshots WHERE source = 's28'"
# A lost ledger row re-runs it to the same end.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('028', '032')"
out="$(migrate 2>&1)" || fail "028 re-run: $out"
[ "$(holds028)" = "$want028" ] || fail "028 re-run: the login holds: $(holds028)"

# Every query of the private dashboard runs as that login, with Grafana's macros filled in.
DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" python3 -I - >"$work/dash028.sql" <<'PY' || fail "028: reading the dashboard's queries"
import json, os, re
d = json.load(open(os.environ["DASH"]))
queries = [v["query"] for v in d["templating"]["list"]]
def walk(panels):
    for p in panels:
        queries.extend(t["rawSql"] for t in p.get("targets", []) if "rawSql" in t)
        walk(p.get("panels", []))
walk(d["panels"])
assert len(queries) == 14, len(queries)
for q in queries:
    q = re.sub(r"\$__timeFilter\((\w+)\)", r"\1 BETWEEN now() - INTERVAL '30 days' AND now()", q).replace("$account", "s28")
    q = q.replace("$__timeFrom()", "(now() - INTERVAL '30 days')").replace("$__timeTo()", "now()").replace("$__interval_ms", "2000000").replace("$symbol", "S28")
    assert "$" not in q, q
    print(q + ";")
PY
PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -f "$work/dash028.sql" >/dev/null || fail "028: a dashboard query fails as the login"
# The Unrealized P&L tile: a long stock, a short one and an option; then one position that cannot be valued; then
# none held; then no snapshot at all.
tile028() { PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -P null=NULL -d "$db" -f "$work/tile028.sql"; }
DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" python3 -I - >"$work/tile028.sql" <<'PY' || fail "028: the Unrealized P&L query"
import json, os
d = json.load(open(os.environ["DASH"]))
[q] = [p["targets"][0]["rawSql"] for p in d["panels"] if p.get("title") == "Unrealized P&L"]
print(q.replace("$account", "s28") + ";")
PY
snap028() { # minutes ago, then each position as "item type long short average value"
  local ago="$1" p; shift
  sql "INSERT INTO account_snapshots (time, source, origin, received_at) VALUES (date_trunc('minute', now()) - INTERVAL '$ago minutes', 's28', 'stream', now())"
  for p in "$@"; do
    read -r item type long short average value <<<"$p"
    sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol, asset_type, long_quantity, short_quantity, average_price, market_value)
         SELECT max(time), 's28', 'stream', now(), $item, 'P$item', '$type', $long, $short, $average, $value FROM account_snapshots WHERE source = 's28'"
  done
}
[ "$(tile028)" = NULL ] || fail "028: unrealized P&L without a snapshot: $(tile028)"
snap028 45 "0 EQUITY 10 0 5 70" "1 EQUITY 0 4 10 -30" "2 OPTION 2 0 1.5 500"
[ "$(tile028)" = 230 ] || fail "028: unrealized P&L of three positions: $(tile028), not 20 + 10 + 200"
snap028 30 "0 EQUITY 10 0 5 70" "1 EQUITY 4 0 NULL 30"
[ "$(tile028)" = NULL ] || fail "028: unrealized P&L with a position of unknown cost: $(tile028)"
snap028 20 "0 EQUITY 10 0 5 70" "1 EQUITY 4 0 5 30"
sql "UPDATE position_snapshots SET asset_type = NULL WHERE source = 's28' AND item = 1"
[ "$(tile028)" = NULL ] || fail "028: unrealized P&L with a position of unknown type: $(tile028)"
snap028 15
[ "$(tile028)" = 0 ] || fail "028: unrealized P&L with nothing held: $(tile028)"
# A row dated in the future is not the latest snapshot.
snap028 -60 "0 EQUITY 10 0 5 70"
[ "$(tile028)" = 0 ] || fail "028: unrealized P&L read a future snapshot: $(tile028)"
sql "DELETE FROM position_snapshots WHERE source = 's28'; DELETE FROM account_snapshots WHERE source = 's28'"
# The panels that depend on the date, run as the login at a fixed time, against literal answers. 2101-01-06 is a Thursday.
at028() { # title, the time now is, days shown, milliseconds a point, the columns to keep, the answer, what it shows
  local got
  DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" TITLE="$1" NOW="'$2'::timestamptz" DAYS="$3" MS="$4" \
    python3 -I - >"$work/at028.sql" <<'PY' || fail "028: the query of $1"
import json, os, re
d = json.load(open(os.environ["DASH"]))
[q] = [p["targets"][0]["rawSql"] for p in d["panels"] if p.get("title") == os.environ["TITLE"] and p["type"] != "row"]
start = f"(now() - INTERVAL '{os.environ['DAYS']} days')"
q = re.sub(r"\$__timeFilter\((\w+)\)", rf"\1 BETWEEN {start} AND now()", q).replace("$__timeFrom()", start).replace("$__timeTo()", "now()")
q = q.replace("$account", "s28").replace("$symbol", "S28").replace("$__interval_ms", os.environ["MS"]).replace("now()", os.environ["NOW"])
assert "$" not in q, q
print(q + ";")
PY
  PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -P null=NULL -d "$db" -f "$work/at028.sql" >"$work/at028.out" ||
    fail "028: $7: the query fails"
  got="$(cut -d'|' -f"$5" "$work/at028.out" | paste -sd' ' -)"
  [ "$got" = "$6" ] || fail "028: $7: got '$got', not '$6'"
}
# The account's value: the liquidation value, the total for a cash account alone, and otherwise nothing.
sql "INSERT INTO account_snapshots (time, source, origin, received_at, account_type, total_value, current_liquidation_value) VALUES
  ('2103-01-05 15:00+00', 's28', 'stream', now(), 'MARGIN', 100, 130), ('2103-01-05 15:15+00', 's28', 'stream', now(), 'CASH', 200, NULL),
  ('2103-01-05 15:30+00', 's28', 'stream', now(), NULL, 300, NULL), ('2103-01-05 15:35+00', 's28', 'stream', now(), 'CASH', 500, 520),
  ('2103-01-05 15:45+00', 's28', 'stream', now(), 'MARGIN', 400, NULL), ('2103-01-05 15:55+00', 's28', 'stream', now(), 'CASH', 600, 540),
  ('2020-01-07 15:00+00', 's28', 'stream', now(), NULL, 250, NULL), ('2020-01-07 15:01+00', 's28', 'stream', now(), NULL, 260, 270),
  ('2020-01-07 15:02+00', 's28', 'stream', now(), 'MARGIN', 280, NULL), ('2026-12-18 23:59:59+00', 's28', 'stream', now(), NULL, 290, NULL),
  ('2026-12-19 00:00:00+00', 's28', 'stream', now(), NULL, 295, NULL)"
# A panel is named by its columns, which at028 does not read: the header of the query it ran last.
header028() { # the columns, what is being named
  PGOPTIONS="-c role=grafana_schwab_ddowell" psql --no-psqlrc -v ON_ERROR_STOP=1 -Aq -d "$db" -f "$work/at028.sql" >"$work/at028.out" ||
    fail "028: $2: the query fails"
  [ "$(head -n 1 "$work/at028.out")" = "$1" ] || fail "028: $2: $(head -n 1 "$work/at028.out")"
}
at028 "Account Value" "2103-01-05 15:05+00" 1 1 1 "130" "a margin account's value"
at028 "Account Value" "2103-01-05 15:20+00" 1 1 1 "200" "a cash account's value without a liquidation value"
at028 "Account Value" "2103-01-05 15:40+00" 1 1 1 "520" "a cash account's value with a liquidation value"
at028 "Account Value" "2103-01-05 15:50+00" 1 1 1 "NULL" "a margin account's value without a liquidation value"
at028 "Account Value" "2103-01-05 15:57+00" 1 1 1 "540" "a cash account's liquidation value below its total"
header028 "Account Value" "the account value tile's column name"
# The chart draws equity as a second series, only for a snapshot without either column from before they were recorded.
at028 "Account Value Over Time" "2103-01-05 15:57+00" 1 1 2- "130|NULL 200|NULL NULL|NULL 520|NULL NULL|NULL 540|NULL" "the account's value over time"
at028 "Account Value Over Time" "2020-01-07 15:05+00" 1 1 2- "NULL|250 270|NULL NULL|NULL" "the equity of an older snapshot"
at028 "Account Value Over Time" "2026-12-19 00:05+00" 1 1 2- "NULL|290 NULL|NULL" "the older equity's cutoff"
header028 "time|Account Value|Equity (older snapshots)" "the account value chart's column names"
# A range with one point a series draws nothing without its point.
DASH="$chart/../../../platform/observability/files/private-orgs/schwab-account.json" python3 -I - <<'PY' || fail "028: the account value chart's points are not shown in auto mode"
import json, os, sys
d = json.load(open(os.environ["DASH"]))
[p] = [p for p in d["panels"] if p.get("title") == "Account Value Over Time"]
sys.exit(p["fieldConfig"]["defaults"]["custom"]["showPoints"] != "auto")
PY
sql "DELETE FROM account_snapshots WHERE source = 's28' AND (time >= '2103-01-01' OR time < '2101-01-01')"
chart028='$symbol Price, 20-bar Average and Bollinger Bands'
sat='2101-01-08 17:00+00'
at028 "Day P&L" "$sat" 1 1 1- "" "a day P&L without a snapshot"
# Thursday and Friday trade, Friday with volume before the open and one Schwab bar without its open; Saturday has a quote
# bar without volume and a stray Schwab one with some.
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES
  ('2101-01-06 20:55+00', 'S28', '5m', 1, 1, 1, 40, 5, 'quote'), ('2101-01-07 20:55+00', 'S28', '5m', 1, 1, 1, 50, 5, 'quote'),
  ('2101-01-07 14:00+00', 'S28', '5m', 1, 1, 1, 50, 5, 'quote'), ('2101-01-07 20:50+00', 'S28', '5m', 2, 3, 1, 45, 4, 'quote'),
  ('2101-01-07 20:50+00', 'S28', '5m', NULL, 3, 1, 46, 7, 's28'), ('2101-01-07 20:50+00', 'S28', '5m', 2, 3, 0, 46, 7, 's28b'),
  ('2101-01-07 20:55+00', 'S28', '5m', 2, 4, 1, 51, 6, 's28'), ('2101-01-08 15:00+00', 'S28', '5m', 1, 1, 1, 50, 0, 'quote'),
  ('2101-01-08 15:30+00', 'S28', '5m', 1, 1, 1, 50, 3, 's28')"
# Friday 2:50 AM in New York is still Thursday's, 3:10 AM may be either side of the reset, and Saturday 4 AM is after it.
sql "INSERT INTO account_snapshots (time, source, origin, received_at, day_gain_loss) VALUES ('2101-01-07 07:50+00', 's28', 'stream', now(), 40),
  ('2101-01-07 08:10+00', 's28', 'stream', now(), 99), ('2101-01-07 21:00+00', 's28', 'stream', now(), -12.5), ('2101-01-08 09:00+00', 's28', 'stream', now(), 0.0000001)"
at028 "Day P&L" "$sat" 1 1 1- "Fri Jan 07|-12.5" "day P&L on a Saturday"
at028 "Day P&L" "2101-01-07 14:20+00" 1 1 1- "Thu Jan 06|40" "day P&L before Friday's open"
# Saturday's table: an option, a long stock, one each whose quantity, cost or type changed, a short one, and a symbol Friday held twice.
sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol, asset_type, long_quantity, short_quantity, average_price,
    market_value, current_price, day_gain_loss, day_gain_loss_pct) SELECT t, 's28', 'stream', now(), i, s, a, l, h, c, v, v / (l + h), g, p FROM (VALUES
  ('2101-01-07 21:00+00'::timestamptz, 6, 'PRC', 'EQUITY', 1, 0, 10, 50, 9, 9), ('2101-01-07 21:00+00', 7, 'TYP', 'ETF', 1, 0, 10, 40, 9, 9),
  ('2101-01-08 09:00+00', 5, 'PRC', 'EQUITY', 1, 0, 11, 50, 0, 0), ('2101-01-08 09:00+00', 6, 'TYP', 'EQUITY', 1, 0, 10, 40, 0, 0),
  ('2101-01-07 21:00+00', 0, 'OPT', 'OPTION', 2, 0, 1.5, 500, 7, 8), ('2101-01-07 21:00+00', 1, 'LNG', 'EQUITY', 10, 0, 5, 70, 3, 4),
  ('2101-01-07 21:00+00', 2, 'CHG', 'EQUITY', 9, 0, 10, 180, 5, 6), ('2101-01-07 21:00+00', 3, 'SHT', 'EQUITY', 0, 4, 10, -40, 1, 2),
  ('2101-01-07 21:00+00', 4, 'TWO', 'EQUITY', 1, 0, 1, 1, 1, 1), ('2101-01-07 21:00+00', 5, 'TWO', 'EQUITY', 1, 0, 1, 1, 2, 2),
  ('2101-01-08 09:00+00', 0, 'SHT', 'EQUITY', 0, 4, 10, -40, 0, 0), ('2101-01-08 09:00+00', 1, 'OPT', 'OPTION', 2, 0, 1.5, 500, 0, 0),
  ('2101-01-08 09:00+00', 2, 'LNG', 'EQUITY', 10, 0, 5, 70, 0, 0), ('2101-01-08 09:00+00', 3, 'CHG', 'EQUITY', 3, 0, 10, 60, 0, 0),
  ('2101-01-08 09:00+00', 4, 'TWO', 'EQUITY', 1, 0, 1, 1, 0, 0)) v(t, i, s, a, l, h, c, v, g, p)"
at028 "Positions" "$sat" 1 1 1- "OPT|2|1.5|2.5|500|200|7|8 LNG|10|5|7|70|20|3|4 CHG|3|10|20|60|30|NULL|NULL PRC|1|11|50|50|39|NULL|NULL TYP|1|10|40|40|30|NULL|NULL TWO|1|1|1|1|0|NULL|NULL SHT|-4|10|10|-40|0|1|2" "the positions"
at028 "Day P&L by Position" "$sat" 1 1 2 "9 9 7 5 3 2 1 1" "Friday's day P&L by position on a Saturday"
# A day that ends flat shows its own zero, and a day without a snapshot shows nothing.
sql "UPDATE account_snapshots SET day_gain_loss = 0 WHERE source = 's28' AND time = '2101-01-07 21:00+00'"
at028 "Day P&L" "$sat" 1 1 1- "Fri Jan 07|0" "day P&L of a flat day"
sql "DELETE FROM account_snapshots WHERE source = 's28' AND time = '2101-01-07 21:00+00'"
at028 "Day P&L" "$sat" 1 1 1- "" "day P&L of a day without a snapshot"
# The chart. Five minutes: Schwab's bar over the quotes', unless it lacks a price.
at028 "$chart028" "2101-01-07 21:00+00" 0.1 300000 2-9 "2|3|1|45|4|NULL|NULL|NULL 2|4|1|51|6|NULL|NULL|NULL" "the 5-minute chart"
# Days: closes 1 to 29 from December 10. Thursday's Schwab bar has no high, so the day is built from its two quote bars in
# regular hours, not the one before the open or the stored daily one. Schwab has Friday twice; the 06:00 copy is the one to keep.
sql "DELETE FROM candles WHERE symbol = 'S28'"
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source)
  SELECT '2100-12-10 15:00+00'::timestamptz + i * INTERVAL '1 day', 'S28', '5m', 1, 1, 1, i + 1, CASE WHEN i < 29 THEN 5 ELSE 0 END, 'quote' FROM generate_series(0, 29) i WHERE i <> 27"
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES
  ('2101-01-06 14:00+00', 'S28', '5m', 99, 99, 0, 99, 5, 'quote'), ('2101-01-06 15:00+00', 'S28', '5m', 26, 30, 25, 27, 2, 'quote'),
  ('2101-01-06 20:00+00', 'S28', '5m', 27, 29, 20, 28, 3, 'quote'), ('2101-01-06 00:00+00', 'S28', '1d', 99, 99, 0, 98, 10, 'quote'),
  ('2101-01-06 06:00+00', 'S28', '1d', 26, NULL, 20, 77, 9, 's28'),
  ('2101-01-07 05:00+00', 'S28', '1d', 28, 31, 27, 29, 7, 's28'), ('2101-01-07 06:00+00', 'S28', '1d', 28, 31, 27, 29, 8, 's28')"
at028 "$chart028" "$sat" 3 2000000 2-7 "26|30|20|28|5|18.5 28|31|27|29|8|19.5" "the daily chart"
# 20 closes in a row have a sample deviation of the square root of 35: 18.5 + 2 x 5.916 and 18.5 - 2 x 5.916.
[ "$(head -n 1 "$work/at028.out" | awk -F'|' '{printf "%.3f %.3f", $8, $9}')" = "30.332 6.668" ] || fail "028: the bands: $(head -n 1 "$work/at028.out")"
sql "DELETE FROM position_snapshots WHERE source = 's28'; DELETE FROM account_snapshots WHERE source = 's28'; DELETE FROM candles WHERE symbol = 'S28'"

echo "== price levels as known at a time (029)"
# Rows are placed at chosen times, which the triggers refuse (completed_at and recorded_at are the
# database's clock), so the fixture inserts with triggers off, as the superuser; the guards have their
# own sections above, and recorded_at's is below.
# SYM, SRC, ACTION and HOUR before a call change its symbol, source, action and time of day.
at() { echo "TIMESTAMPTZ '$1 ${HOUR:-12}:00:00+00'"; }
lv() { sql "SET session_replication_role = replica; $1"; }
lv_fetch() { # fetch_id kind day completed [base, or for a full fetch the one it replaced [rows]]: the fetch alone, its bars by lv_bar
  local sym="'${SYM:-LVL}'" base="NULL" details="NULL"
  [ "$2" = raw_daily ] && sym="NULL"
  [ "$2" = append ] && base="'$5'"
  [ "$2" = full ] && [ -n "${5:-}" ] && details="jsonb_build_object('loader', jsonb_build_object('previous_fetch_id', '$5'))"
  lv "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at, completed_at, recorded_at, details)
      VALUES ('$1', '${SRC:-schwab}', $sym, '$2', $base, '$3', '$3', ${6:-1}, 'complete', $(at "$4"), $(at "$4"), $(at "$4"), $details)"
}
lv_raw() { # day close: the day's raw fetch, complete that day, and its bar
  local id="00000000-0000-0000-0000-00000009${1:5:2}${1:8:2}"
  lv_fetch "$id" raw_daily "$1" "$1"
  lv_bar "$id" "$1" "$2" none
}
lv_bar() { # fetch_id day close adjustment: open, high and low are the close and 1, 2 and -3 tenths of it
  lv "INSERT INTO price_daily (source, symbol, trade_date, open, high, low, close, volume, adjustment, fetch_id, received_at, assumed_known_at, row_hash)
      VALUES ('${SRC:-schwab}', '${SYM:-LVL}', '$2', $3 * 1.1, $3 * 1.2, $3 * 0.7, $3, 100, '$4', '$1', now(), (DATE '$2' + TIME '16:00') AT TIME ZONE 'America/New_York', decode(repeat('00', 32), 'hex'))"
}
lv_split() { # effective latest(- when exact, ? when not given) ratio recorded previous new
  local d
  d="'previous_fetch_id', '$5', 'new_fetch_id', '$6', 'effective_date_exact', $([ "$2" = - ] && echo true || echo false)"
  case "$2" in - | '?') ;; *) d="$d, 'effective_date_latest', '$2'" ;; esac
  lv "INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, details, known_at, recorded_at, row_hash)
      VALUES ('${SRC:-inferred}', '${SYM:-LVL}', '${ACTION:-split}', '$1', $3, jsonb_build_object($d), '$1', $(at "$4"), sha256('$1$3$5$6'::bytea))"
}
levels() { # as_of: date:close:volume:basis:adjustment in the function's own order, or date:[why it is missing]; BAD when the other columns do not follow
  sql "SELECT coalesce(string_agg(to_char(l.trade_date, 'MMDD') || ':' ||
           CASE WHEN l.missing IS NOT NULL AND num_nonnulls(l.open, l.high, l.low, l.close, l.volume, l.basis, l.adjustment, l.fetch_id, l.known_at) = 0 THEN '[' || l.missing || ']'
                WHEN l.missing IS NULL AND l.open = l.close * 1.1 AND l.high = l.close * 1.2 AND l.low = l.close * 0.7
                 AND (l.fetch_id, l.known_at, l.adjustment) = (SELECT f.fetch_id, f.completed_at, d.adjustment FROM price_fetches f JOIN price_daily d USING (fetch_id)
                       WHERE f.fetch_id = l.fetch_id AND d.trade_date = l.trade_date AND d.symbol = '${SYM:-LVL}')
                THEN trim_scale(l.close) || ':' || l.volume || ':' || l.basis || ':' || l.adjustment ELSE 'BAD' END, ' '), '')
       FROM price_levels('${SYM:-LVL}', $(at "$1")${2:+, '$2'}) l"
}
lacks() {
  local d
  for d in $2; do printf '%s:[the newest fetch lacks the split recorded for %s] ' "$d" "$1"; done
}
unsure() {
  local d
  for d in $2; do printf '%s:[the newest fetch is not known to hold the split recorded for %s] ' "$d" "$1"; done
}
rawonly() {
  local d
  for d in $2; do printf '%s:[the newest fetch does not have this date, and its unadjusted bar may be from before the split recorded for %s] ' "$d" "$1"; done
}
F=100:fetch:split_special R=100:raw:none
levels_are() {
  local got
  got="$(levels "$1")"
  [ "$got" = "${2% }" ] || fail "price_levels as of $1 ($3): $got, not $2"
}
floor5() { sql "SELECT close > 5 FROM price_levels('LVL', $(at "$1")) ORDER BY trade_date DESC LIMIT 1"; }
L1=00000000-0000-0000-0000-000000000401 L2=00000000-0000-0000-0000-000000000402 L3=00000000-0000-0000-0000-000000000403
L4=00000000-0000-0000-0000-000000000404 L5=00000000-0000-0000-0000-000000000405 L6=00000000-0000-0000-0000-000000000406
L7=00000000-0000-0000-0000-000000000407 L8=00000000-0000-0000-0000-000000000408 L9=00000000-0000-0000-0000-000000000409
M1=00000000-0000-0000-0000-000000000411 M3=00000000-0000-0000-0000-000000000413
M4=00000000-0000-0000-0000-000000000414 LOST=00000000-0000-0000-0000-000000000499 # LOST never completes
A1=00000000-0000-0000-0000-000000000421 T1=00000000-0000-0000-0000-000000000422 T2=00000000-0000-0000-0000-000000000423
# The first fetch, complete on 10 February 2020: bars of 3 and 4 February.
lv_fetch "$L1" full 2020-02-03 2020-02-10
lv_bar "$L1" 2020-02-03 6 split_special
lv_bar "$L1" 2020-02-04 7 split_special
levels_are 2020-02-07 "" "no level was known before the first fetch"
[ "$(sql "SELECT count(*) FROM price_series('LVL', $(at 2020-02-07))")" = 2 ] || fail "029: price_series no longer backdates the first fetch"
first="0203:6:$F 0204:7:$F"
levels_are 2020-02-11 "$first" "the first fetch"
# An append of two days, then raw bars of the second and of two days more: raw is served once its fetch is complete.
lv_fetch "$L2" append 2020-02-11 2020-02-14 "$L1"
lv_bar "$L2" 2020-02-11 7.5 split_special
lv_bar "$L2" 2020-02-12 8 split_special
levels_are 2020-02-13 "$first" "before the append"
levels_are 2020-02-15 "$first 0211:7.5:$F 0212:8:$F" "after the append"
lv_fetch "$L3" raw_daily 2020-02-12 2020-02-16
lv_bar "$L3" 2020-02-12 8.5 none
lv_fetch "$L4" raw_daily 2020-02-18 2020-02-19
lv_bar "$L4" 2020-02-18 9 none
levels_are 2020-02-15 "$first 0211:7.5:$F 0212:8:$F" "the raw bar is not known yet"
before="$first 0211:7.5:$F 0212:8.5:$R 0218:9:$R"
levels_are 2020-02-20 "$before" "raw before fetch"
# None of these is LVL's split or Schwab's price of it: an empty full fetch (it replaces nothing, as in
# price_series), another source's fetch, another symbol's bars and split, and a special dividend.
lv_fetch "$L5" full 2020-02-03 2020-02-17 "" 0
SRC=alpaca lv_fetch "$A1" full 2020-02-03 2020-02-17
SRC=alpaca lv_bar "$A1" 2020-02-03 60 split
SYM=OTH lv_fetch "$T1" full 2020-02-03 2020-02-17
SYM=OTH lv_bar "$T1" 2020-02-03 70 split_special
SYM=OTH lv_bar "$L4" 2020-02-18 71 none
SYM=OTH lv_split 2020-02-17 - 2 2020-02-17 "$T1" "$T2"
ACTION=special_dividend lv_split 2020-02-17 - NULL 2020-02-17 "$L1" "$T2"
levels_are 2020-02-20 "$before" "rows that are not its own"
[ "$(levels 2020-02-20 alpaca)" = "0203:60:100:fetch:split" ] || fail "029: another source: $(levels 2020-02-20 alpaca)"
[ "$(floor5 2020-02-20)" = t ] || fail "029: the last close of 9 is not above 5"
# C2b: a 3-for-1 split effective on 19 February, claimed known then and recorded on 25 February, as missing
# from the first fetch, changes no answer before its record.
lv_split 2020-02-19 - 3 2020-02-25 "$L1" "$L6"
levels_are 2020-02-20 "$before" "a split recorded later"
levels_are 2020-02-24 "$before" "the day before its record"
[ "$(floor5 2020-02-24)" = t ] || fail "029: a split recorded later changed the floor"
# Recorded, and the fetch that holds it not complete: no price from before it is served, and each says why.
levels_are 2020-02-26 "$(lacks 2020-02-19 "0203 0204 0211 0212")$(rawonly 2020-02-19 0218)" "the split recorded"
# Its fetch: Schwab's adjusted bars in place of the raw ones, and the floor sees the split.
lv_fetch "$L6" full 2020-02-03 2020-02-27 "$L1"
lv_bar "$L6" 2020-02-03 2 split_special
lv_bar "$L6" 2020-02-18 3 split_special
held="0203:2:$F $(rawonly 2020-02-19 0212)0218:3:$F"
levels_are 2020-02-28 "$held" "the fetch that holds the split"
[ "$(floor5 2020-02-28)" = f ] || fail "029: the recorded split did not reach the last close"
# An inexact split, effective from 10 to 12 March, with raw bars before, inside and after the window, and an
# append's bar inside it.
lv_raw 2020-03-09 8
lv_raw 2020-03-10 8.2
lv_raw 2020-03-11 4.1
lv_raw 2020-03-12 4.2
lv_fetch "$M4" append 2020-03-10 2020-03-11 "$L6"
lv_bar "$M4" 2020-03-10 8.1 split_special
levels_are 2020-03-12 "$held 0309:8:$R 0310:8.2:$R 0311:4.1:$R 0312:4.2:$R" "before the second split is recorded"
lv_split 2020-03-10 2020-03-12 2 2020-03-13 "$L6" "$L7"
levels_are 2020-03-14 "$(lacks 2020-03-10 0203)$(rawonly 2020-03-10 0212)$(lacks 2020-03-10 0218)$(rawonly 2020-03-10 0309)$(lacks 2020-03-10 0310)$(rawonly 2020-03-10 0311)0312:4.2:$R" "the second split recorded"
lv_fetch "$L7" full 2020-02-03 2020-03-15 "$L6"
lv_bar "$L7" 2020-02-03 1 split_special
lv_bar "$L7" 2020-03-09 4 split_special
lv_bar "$L7" 2020-03-10 4.15 split_special
lv_bar "$L7" 2020-03-11 4.1 split_special
levels_are 2020-03-16 "0203:1:$F $(rawonly 2020-03-10 "0212 0218")0309:4:$F 0310:4.15:$F 0311:4.1:$F 0312:4.2:$R" "the second split's fetch"
# A refetch published its split and never completed. The record has no latest date, so it is open to five
# days past its storing, the evening of 20 March in New York.
HOUR=02 lv_split 2020-03-19 '?' 2 2020-03-21 "$L7" "$LOST"
lv_raw 2020-03-24 3
lv_raw 2020-03-25 4
levels_are 2020-03-26 "$(lacks 2020-03-19 0203)$(rawonly 2020-03-19 "0212 0218")$(lacks 2020-03-19 "0309 0310 0311")$(rawonly 2020-03-19 "0312 0324")0325:4:$R" "the split of a fetch that never completed"
# Its retry completes, and the same split's record was dropped as a duplicate: nothing says the new fetch holds it.
lv_fetch "$L8" full 2020-02-03 2020-03-27 "$L7"
lv_bar "$L8" 2020-02-03 0.5 split_special
lv_bar "$L8" 2020-03-12 2.1 split_special
dropped="$(unsure 2020-03-19 0203)$(rawonly 2020-03-19 "0212 0218 0309 0310 0311")$(unsure 2020-03-19 0312)$(rawonly 2020-03-19 0324)0325:4:$R"
levels_are 2020-03-28 "$dropped" "a retry whose record was dropped"
# A retry that recorded the split with other dates does not say it for the failed save's record either; alone, it does.
lv_split 2020-03-18 2020-03-25 2 2020-03-29 "$L7" "$L8"
levels_are 2020-03-29 "$dropped" "a retry's own record beside the failed save's"
lv "DELETE FROM corporate_actions WHERE symbol = 'LVL' AND effective_date = '2020-03-19'"
levels_are 2020-03-29 "0203:0.5:$F $(rawonly 2020-03-18 "0212 0218 0309 0310 0311")0312:2.1:$F $(rawonly 2020-03-18 0324)0325:4:$R" "a split recorded after its fetch"
# Two loader runs at once replace the same fetch: the one that showed the split is read while it is the
# newest, and when the other completes last, its bars from before the split are not served.
lv_split 2020-03-26 - 2 2020-03-30 "$L8" "$L9"
lv_fetch "$L9" full 2020-02-03 2020-03-30 "$L8"
lv_bar "$L9" 2020-02-03 0.25 split_special
olds="0212 0218 0309 0310 0311 0312 0324 0325"
levels_are 2020-03-30 "0203:0.25:$F $(rawonly 2020-03-26 "$olds")" "the run that showed the split"
lv_fetch "$M3" full 2020-02-03 2020-03-31 "$L8"
lv_bar "$M3" 2020-02-03 0.5 split_special
lv_raw 2020-03-31 5
two="$(unsure 2020-03-26 0203)$(rawonly 2020-03-26 "$olds")0331:5:$R"
levels_are 2020-04-01 "$two" "two runs at once"
# Two full fetches complete at one instant: the higher id, as in price_series.
lv_fetch "$M1" full 2020-02-03 2020-03-31 "$L8"
lv_bar "$M1" 2020-02-04 0.6 split_special
levels_are 2020-04-01 "$two" "a tie in completion"
# Another source's split: nothing until it takes effect, then no bar from before it, whatever it claims to show.
SRC=vendor lv_split 2020-04-20 '?' 2 2020-04-04 "$L8" "$M3"
lv_raw 2020-04-15 10
lv_raw 2020-04-20 5.1
levels_are 2020-04-15 "$two 0415:10:$R" "a split announced and not yet effective"
levels_are 2020-04-21 "$(unsure 2020-04-20 0203)$(rawonly 2020-04-20 "$olds 0331 0415")0420:5.1:$R" "another source's split"
# Two splits of one ratio, a day apart, missing from one fetch: the save that showed the first failed, and the
# next one's record of the second says nothing of the first.
T3=00000000-0000-0000-0000-000000000431 T4=00000000-0000-0000-0000-000000000432
SYM=TWO lv_fetch "$T3" full 2020-05-04 2020-05-08
SYM=TWO lv_bar "$T3" 2020-05-04 16 split_special
SYM=TWO lv_bar "$T3" 2020-05-05 8 split_special
SYM=TWO lv_bar "$T3" 2020-05-06 4 split_special
SYM=TWO lv_split 2020-05-05 - 2 2020-05-09 "$T3" "$LOST"
SYM=TWO lv_split 2020-05-06 - 2 2020-05-10 "$T3" "$T4"
SYM=TWO lv_fetch "$T4" full 2020-05-04 2020-05-10 "$T3"
SYM=TWO lv_bar "$T4" 2020-05-04 8 split_special
SYM=TWO lv_bar "$T4" 2020-05-05 4 split_special
SYM=TWO lv_bar "$T4" 2020-05-06 4 split_special
SYM=TWO levels_are 2020-05-11 "$(unsure 2020-05-05 0504)0505:4:$F 0506:4:$F" "two splits of one ratio"
# A Monday's split, in Schwab's prices and recorded on the Saturday: Friday's raw bar gives way that day.
W1=00000000-0000-0000-0000-000000000441 W2=00000000-0000-0000-0000-000000000442
SYM=WKD lv_fetch "$W1" full 2020-05-14 2020-05-14
SYM=WKD lv_bar "$W1" 2020-05-14 8 split_special
SYM=WKD lv_raw 2020-05-15 8
SYM=WKD levels_are 2020-05-15 "0514:8:$F 0515:8:$R" "the Friday before a Monday's split"
SYM=WKD lv_split 2020-05-18 '?' 2 2020-05-16 "$W1" "$W2"
SYM=WKD lv_fetch "$W2" full 2020-05-14 2020-05-16 "$W1"
SYM=WKD lv_bar "$W2" 2020-05-14 4 split_special
SYM=WKD lv_bar "$W2" 2020-05-15 4 split_special
SYM=WKD levels_are 2020-05-17 "0514:4:$F 0515:4:$F" "a Monday's split on the Sunday"
# recorded_at is the database's clock: an insert that gives its own is refused, and one that leaves it is stored.
act="INSERT INTO corporate_actions (source, symbol, action, effective_date, ratio, known_at, row_hash"
if out="$(pw "$act, recorded_at) VALUES ('inferred', 'RCN', 'split', '2020-03-30', 2, now(), sha256('r'), now() - INTERVAL '1 day')" 2>&1)"; then fail "029: a recorded_at of the writer's own was stored"; fi
grep -q "recorded at its transaction's own time" <<<"$out" || fail "029: recorded_at: wrong failure: $out"
pw "$act) VALUES ('inferred', 'RCN', 'split', '2020-03-30', 2, now(), sha256('r'))"
[ "$(sql "SELECT count(*) FROM corporate_actions WHERE symbol = 'RCN'")" = 1 ] || fail "029: a plain insert was not stored"
# A time too close to now, later than it, or none is refused: a fetch completing now could change the answer.
for t in "now()" "now() - INTERVAL '59 seconds'" "now() + INTERVAL '1 day'" "'infinity'" "NULL"; do
  if out="$(sql "SELECT count(*) FROM price_levels('LVL', $t)" 2>&1)"; then fail "029: price_levels served as of $t"; fi
  grep -q "is not at least 60 seconds before this transaction began" <<<"$out" || fail "029: as of $t: wrong failure: $out"
done
for t in 60 61; do sql "SELECT count(*) FROM price_levels('LVL', now() - INTERVAL '$t seconds')" >/dev/null || fail "029: refused $t seconds ago"; done
# The readers of the tables can call it, with their own rights; a role without them cannot read through it.
for role in rig_reader pricereader; do
  [ "$(sql "SET ROLE $role; SELECT count(*) FROM price_levels('LVL', $(at 2020-02-20))")" = 5 ] || fail "029: $role cannot read price_levels"
done
if out="$(sql "SET ROLE rt_outsider; SELECT count(*) FROM price_levels('LVL', $(at 2020-02-20))" 2>&1)"; then fail "029: a role without the tables read price_levels"; fi
grep -q "permission denied" <<<"$out" || fail "029: rt_outsider: wrong failure: $out"
# A function of another role's under this name is not adopted; a lost ledger row re-runs 029 to the same end.
sql "DROP FUNCTION public.price_levels(text, timestamptz, text); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '029';
     CREATE FUNCTION public.price_levels(p_symbol text, p_as_of timestamptz, p_source text DEFAULT 'schwab') RETURNS TABLE (trade_date date, open numeric, high numeric, low numeric, close numeric, volume bigint, basis text, adjustment text, missing text, fetch_id uuid, known_at timestamptz) LANGUAGE sql AS 'SELECT NULL::date, 1::numeric, 1::numeric, 1::numeric, 1::numeric, 1::bigint, NULL::text, NULL::text, NULL::text, NULL::uuid, NULL::timestamptz';
     ALTER FUNCTION public.price_levels(text, timestamptz, text) OWNER TO marketstore"
if out="$(migrate 2>&1)"; then fail "029 adopted a function owned by marketstore"; fi
grep -q "029: refusing to replace public.price_levels" <<<"$out" || fail "029 over a foreign function: wrong failure: $out"
sql "DROP FUNCTION public.price_levels(text, timestamptz, text); ALTER FUNCTION public.corporate_action_recorded_now() OWNER TO marketstore"
if out="$(migrate 2>&1)"; then fail "029 adopted a trigger function owned by marketstore"; fi
grep -q "029: refusing to replace public.corporate_action_recorded_now" <<<"$out" || fail "029 over a foreign trigger function: wrong failure: $out"
sql "ALTER FUNCTION public.corporate_action_recorded_now() OWNER TO CURRENT_USER"
rows029="$(rows027)"
out="$(migrate 2>&1)" || fail "029 re-run: $out"
[ "$(rows027)" = "$rows029" ] || fail "029 changed the rows: $(rows027), was $rows029"
levels_are 2020-02-20 "$before" "after the re-run"

echo "== security ids (031): kept through renames and new numbers, minted for another company, one row a source"
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name = 'assign_security_ids'" >/dev/null
sql "DELETE FROM security_symbols; DELETE FROM security_id_runs; DELETE FROM securities"
[ "$(sql "SELECT count(*) FROM listing_snapshot_complete_runs WHERE snapshot_date >= DATE '2090-01-01'")" = 0 ] || fail "031 fixture: listing runs after 2090 are there already"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs; DELETE FROM listing_snapshots"
listing031() { # date, then each row as symbol|name|class|cik ("" for none); T_ is a test issue
  local day="$1" run p symbol name class cik test src; shift
  run="$(sql "SELECT gen_random_uuid()")"
  sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$run', '$day', 'loading')"
  sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, is_etf, is_test_issue, security_class, raw, received_at)
       VALUES ('$run', '$day', 'otherlisted', 'ZXZZT', 'Test', false, true, 'common', '{}', now())"
  src=otherlisted # the first symbol is the other exchange list's, the rest Nasdaq's
  for p in "$@"; do
    IFS='|' read -r symbol name class cik <<<"$p"
    test=false
    [ "${symbol#ZZT}" = "$symbol" ] || test=true
    sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, is_etf, is_test_issue, security_class, raw, received_at)
         VALUES ('$run', '$day', '$src', '$symbol', '$name', false, $test, '$class', '{}', now())"
    src=nasdaqlisted
    [ -z "$cik" ] || sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, cik, security_class, raw, received_at)
         VALUES ('$run', '$day', 'sec_company_tickers', replace('$symbol', '.', '-'), '$name', $cik, 'other', '{}', now())"
  done
  sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
       SELECT '$run', '$day', (SELECT jsonb_object_agg(source, n) FROM (SELECT source, count(*) n FROM listing_snapshots WHERE run_id = '$run' GROUP BY 1) c), 'complete', now()"
}
assign031() { sql "SELECT assign_security_ids(NULL, ${1:-NULL})" >/dev/null; }
refused031() { # what, expected error text, config
  local out
  if out="$(sql "SELECT assign_security_ids(NULL, ${3:-NULL})" 2>&1)"; then fail "031: $1 was taken"; fi
  grep -q "$2" <<<"$out" || fail "031: wrong refusal of $1: $out"
}
id031() { sql "SELECT security_id FROM security_symbols WHERE source = '${3:-listing}' AND symbol = '$1' AND valid_from <= '$2' AND (valid_to IS NULL OR valid_to >= '$2')"; }
run031() { sql "SELECT concat_ws(' ', listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous) FROM security_id_runs WHERE snapshot_date = '$1'"; }
same031() {
  local a b
  a="$(id031 "$1" "$2")" b="$(id031 "$3" "$4")"
  [ -n "$a" ] && [ "$a" = "$b" ] || fail "031: $1 on $2 is id '$a', $3 on $4 is '$b': $5"
}
other031() {
  local a b
  a="$(id031 "$1" "$2")" b="$(id031 "$3" "$4")"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ] || fail "031: $1 on $2 and $3 on $4 are ids '$a' and '$b': $5"
}
keep=("KEEP|Keep Inc|common|1" "BRK.B|Berk Class B|common|2" "NE.A|Noble A|warrant|3" "NEA|Nuveen|other|4" "AGM\$G|Pref G|preferred|" "ZZT|Test|common|")
trust=("FA|Fund A|other|50" "FB|Fund B|other|50")
listing031 2090-01-02 "${keep[@]}" "${trust[@]}" "SYY|Sysco Holdings|common|96021" "OMEX|Minerals|common|7" "RYET|Formind|common|8" "HAND|Old Co|common|9" "AWAY|Away Co|common|10" "TWO|Twin|common|" "TWP|Twin|common|" "MOVE|Mover|common|20"
refused031 "a first list of 15 symbols" "one of its sources holds 1 symbols"
refused031 "a first list with one source cut short" "one of its sources holds 1 symbols" "'{\"first_min\": 2}'"
assign031 "'{\"first_min\": 1}'"
[ "$(run031 2090-01-02)" = "15 15 0 0 0 0 0 0" ] || fail "031: the first run: $(run031 2090-01-02)"
[ -z "$(id031 ZZT 2090-01-02)" ] || fail "031: a test issue has an id"
same031 BRK.B 2090-01-02 BRK.B 2090-01-02 "present"
for pair in "BRKB finra" "BRK-B sec" "BRK.B schwab"; do
  read -r s src <<<"$pair"
  [ "$(id031 "$s" 2090-01-02 "$src")" = "$(id031 BRK.B 2090-01-02)" ] || fail "031: $s in $src does not join BRK.B"
done
[ -z "$(id031 NEA 2090-01-02 finra)" ] || fail "031: FINRA's NEA names one of two securities"
[ -z "$(id031 "AGM\$G" 2090-01-02 schwab)" ] || fail "031: a preferred share has a schwab symbol by rule"
# Sysco's number alone; OMEX renamed with its name and no number yet; RYET renamed by its number under a new name;
# HAND to another company; MOVE's holder to MOVD on the day another company takes MOVE; one fund of a trust gone and one new; AWAY gone; one Twin for two that went.
listing031 2090-01-03 "${keep[@]}" "FA|Fund A|other|50" "FC|Fund C|other|50" "SYY|Sysco Holdings|common|2134688" "AOMC|Minerals|common|" "FMND|Formind Group|common|8" "HAND|New Co|common|11" "TWQ|Twin|common|" "MOVE|Taker|common|21" "MOVD|Mover|common|20"
assign031
[ "$(run031 2090-01-03)" = "14 4 3 0 6 3 2 1" ] || fail "031: the second run: $(run031 2090-01-03)"
same031 SYY 2090-01-02 SYY 2090-01-03 "a new number alone"
same031 OMEX 2090-01-02 AOMC 2090-01-03 "a rename the SEC has not filed yet"
same031 RYET 2090-01-02 FMND 2090-01-03 "a rename by company number"
other031 HAND 2090-01-02 HAND 2090-01-03 "a symbol given to another company"
same031 MOVE 2090-01-02 MOVD 2090-01-03 "renamed while its symbol was taken"
other031 MOVE 2090-01-02 MOVE 2090-01-03 "the taker of a symbol"
other031 FB 2090-01-02 FC 2090-01-03 "two funds of one trust"
other031 TWO 2090-01-02 TWQ 2090-01-03 "a match with two"
[ -z "$(id031 OMEX 2090-01-03)" ] || fail "031: OMEX is still open after its rename"
[ "$(sql "SELECT cik FROM securities WHERE security_id = $(id031 SYY 2090-01-03)")" = 2134688 ] || fail "031: the new number was not recorded"
[ "$(sql "SELECT minted_for FROM securities WHERE security_id = $(id031 HAND 2090-01-03)")" = handed_over ] || fail "031: HAND's reason"
# AWAY comes back as itself, OMEX as another company; the SEC's file skips BRK-B and its row stays.
listing031 2090-01-06 "${keep[@]/BRK.B|Berk Class B|common|2/BRK.B|Berk Class B|common|}" "FA|Fund A|other|50" "FC|Fund C|other|50" "SYY|Sysco Holdings|common|2134688" "AOMC|Minerals|common|7" "FMND|Formind Group|common|8" "HAND|New Co|common|11" "TWQ|Twin|common|" "AWAY|Away Co|common|10" "OMEX|Omega|common|12" "MOVE|Taker|common|21" "MOVD|Mover|common|20"
assign031
[ "$(run031 2090-01-06)" = "16 1 0 1 0 0 0 0" ] || fail "031: the third run: $(run031 2090-01-06)"
same031 AWAY 2090-01-02 AWAY 2090-01-06 "back after an absence"
other031 OMEX 2090-01-02 OMEX 2090-01-06 "a retired symbol taken by another company"
[ "$(id031 BRK-B 2090-01-06 sec)" = "$(id031 BRK.B 2090-01-02)" ] || fail "031: the SEC's symbol was dropped when its file skipped a day"
[ "$(sql "SELECT cik FROM securities WHERE security_id = $(id031 AOMC 2090-01-06)")" = 7 ] || fail "031: AOMC's number"
# Nothing new to read: nothing changes. Every open symbol has one id, and every id of a run one listing symbol.
state031() { sql "SELECT md5(string_agg(t::text, '' ORDER BY t::text)) FROM (SELECT y::text FROM security_symbols y UNION ALL SELECT s::text FROM securities s UNION ALL SELECT r::text FROM security_id_runs r) t"; }
before031="$(state031)"
assign031
job031() { sql "SELECT alter_job(job_id, scheduled => $1, schedule_interval => INTERVAL '$2') FROM timescaledb_information.jobs WHERE proc_name = 'assign_security_ids'" >/dev/null; }
# 041 and 044 replace 031's function, so a re-run of 031 is followed by one of each: every case here is read by 044's.
again031() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('031', '041', '044')"
  migrate 2>&1
}
for odd in "false 1_hour" "true 1_day"; do # a job someone paused or slowed is reported, not passed over
  read -r on every <<<"$odd"
  job031 "$on" "${every/_/ }"
  if out="$(again031)"; then fail "031 ran over a job with scheduled $on, every $every"; fi
  grep -q "another job than this file" <<<"$out" || fail "031: wrong refusal of a changed job: $out"
done
job031 true "1 hour"
# A function of this name that an application role owns is refused: the job would run it as the owner of the database.
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO marketstore"
if out="$(again031)"; then fail "031 adopted a function marketstore owns"; fi
grep -q "refusing to adopt functions" <<<"$out" || fail "031: wrong refusal of marketstore's function: $out"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO CURRENT_USER"
out="$(again031)" || fail "031 re-run: $out"
job031 false "1 hour"
[ "$(state031)" = "$before031" ] || fail "031: a second read of the same runs, or of the file, changed rows"
[ "$(sql "SELECT count(*) FROM timescaledb_information.jobs WHERE proc_name = 'assign_security_ids'")" = 1 ] || fail "031: the job is there more than once"
[ "$(sql "SELECT count(*) FROM (SELECT security_id FROM security_symbols WHERE source = 'listing' AND valid_to IS NULL GROUP BY 1 HAVING count(*) > 1) x")" = 0 ] || fail "031: an id holds two symbols"
# The SEC's file late: LATE's new name comes a day before its new number, SWP's holder takes its number to SWQ while
# SWP's new company has none yet. RB's number changes alone. OLDA becomes OLDB.
name031() { sql "SELECT name FROM securities WHERE security_id = $1"; }
listing031 2090-01-07 "${keep[@]}" "LATE|Elder Works|common|30" "SYSH|Sysco Corporation|common|35" "FRST|First Alpha|common|37" "RB|Reb|common|31" "SWP|Swap Co|common|32" "OLDA|Alias|common|33"
listing031 2090-01-08 "${keep[@]}" "LATE|Junior Works|common|30" "SYSH|Sysco Holdings Corporation|common|35" "FRST|First Beta|common|38" "RB|Reb|common|31" "SWP|Swap Taker|common|" "SWQ|Swap Holder|common|32" "OLDB|Alias|common|33"
listing031 2090-01-09 "${keep[@]}" "LATE|Junior Works|common|40" "SYSH|Sysco Holdings Corporation|common|36" "RB|Reb|common|41" "SWP|Swap Taker|common|42" "SWQ|Swap Holder|common|32"
# Both of OLDA and OLDB back at once, and FB under another fund of its trust.
listing031 2090-01-10 "${keep[@]}" "LATE|Junior Works|common|40" "SYSH|Sysco Holdings Corporation|common|36" "RB|Reb|common|41" "OLDA|Alias|common|33" "OLDB|Alias|common|33" "FB|Fund Z|other|50"
assign031
same031 LATE 2090-01-07 LATE 2090-01-08 "a new name alone"
other031 LATE 2090-01-08 LATE 2090-01-09 "a new number a day after a new name"
[ "$(name031 "$(id031 LATE 2090-01-07)")/$(name031 "$(id031 LATE 2090-01-09)")" = "Elder Works/Junior Works" ] || fail "031: LATE's two companies are not named apart"
same031 RB 2090-01-07 RB 2090-01-09 "a new number alone, again"
same031 SYSH 2090-01-07 SYSH 2090-01-09 "a new parent under a name that starts the same"
other031 FRST 2090-01-07 FRST 2090-01-08 "two companies whose names start with a common word"
other031 SWP 2090-01-07 SWP 2090-01-08 "a symbol whose company took its number to another symbol"
same031 SWP 2090-01-07 SWQ 2090-01-08 "the company that moved"
same031 SWP 2090-01-08 SWP 2090-01-09 "the taker's number, when it comes"
same031 OLDA 2090-01-07 OLDB 2090-01-08 "renamed"
other031 OLDA 2090-01-07 OLDA 2090-01-10 "one id claimed by two symbols"
other031 OLDA 2090-01-10 OLDB 2090-01-10 "two symbols back at once"
other031 FB 2090-01-02 FB 2090-01-10 "another fund of one trust under a returning symbol"
[ "$(sql "SELECT ambiguous FROM security_id_runs WHERE snapshot_date = '2090-01-10'")" = 2 ] || fail "031: two claims on an id were not counted"
rejected031() { # what, statement, the constraint or message that must refuse it
  local out
  if out="$(sql "$2" 2>&1)"; then fail "031: $1 was taken"; fi
  grep -q "$3" <<<"$out" || fail "031: wrong refusal of $1: $out"
}
rb="$(id031 RB 2090-01-10)"
[ -n "$rb" ] || fail "031: RB has no id"
rejected031 "a second open listing symbol of one id" "INSERT INTO security_symbols (security_id, source, symbol, valid_from) VALUES ($rb, 'listing', 'RBX', '2090-01-10')" security_symbols_one_listing
rejected031 "a symbol that names two securities on a date" "INSERT INTO security_symbols (security_id, source, symbol, valid_from, valid_to) VALUES ($rb, 'listing', 'LATE', '2090-01-01', '2090-01-07')" "already names a security"
# Matched by name alone, then another number: PROV renamed to PROW, BACK gone a day. SAME's number agrees, and a new one
# later is SAME's own.
listing031 2090-01-11 "${keep[@]}" "RB|Reb|common|41" "PROV|Pro Co|common|60" "BACK|Bac Co|common|61" "SAME|Sam Co|common|62"
listing031 2090-01-12 "${keep[@]}" "RB|Reb|common|41" "PROW|Pro Co|common|" "SAMF|Sam Co|common|"
listing031 2090-01-13 "${keep[@]}" "RB|Reb|common|41" "PROW|Pro Co|common|70" "BACK|Bac Co|common|" "SAMF|Sam Co|common|62"
listing031 2090-01-14 "${keep[@]}" "RB|Reb|common|41" "PROW|Pro Co|common|70" "BACK|Bac Co|common|71" "SAMF|Sam Co|common|72"
assign031
same031 PROV 2090-01-11 PROW 2090-01-12 "renamed, by name alone"
other031 PROW 2090-01-12 PROW 2090-01-13 "a name match whose number was another"
same031 BACK 2090-01-11 BACK 2090-01-13 "back, by name alone"
other031 BACK 2090-01-13 BACK 2090-01-14 "a return whose number was another"
same031 SAME 2090-01-11 SAMF 2090-01-14 "a name match whose number agreed, and changed later"
# Two securities claim CNF at once: CNF's own holder back, and CNI renamed to it on the same day.
listing031 2090-01-15 "${keep[@]}" "RB|Reb|common|41" "CNF|Con Co|preferred|" "CNI|Con Two|common|"
listing031 2090-01-16 "${keep[@]}" "RB|Reb|common|41" "CNI|Con Two|common|"
assign031
sql "UPDATE securities SET name = 'Con Both', security_class = 'common' WHERE security_id IN ($(id031 CNF 2090-01-15), $(id031 CNI 2090-01-16))"
listing031 2090-01-17 "${keep[@]}" "RB|Reb|common|41" "CNF|Con Both|common|"
assign031
other031 CNF 2090-01-15 CNF 2090-01-17 "a symbol two securities claim: its own"
other031 CNI 2090-01-16 CNF 2090-01-17 "a symbol two securities claim: the renamed one"
[ "$(sql "SELECT ambiguous FROM security_id_runs WHERE snapshot_date = '2090-01-17'")" = 1 ] || fail "031: CNF's two claims were not counted"
# A cosmetic change after COSM's new name does not hide that another company has the symbol. OWN's first holder is back
# after a second one held it. ONE's company has two common shares today, so its number alone does not name ONF.
listing031 2090-01-18 "${keep[@]}" "RB|Reb|common|41" "COSM|Elder Works|common|80" "OWN|Own Co|common|82" "ONE|One Co|common|84" "TWE|Two Co|common|"
listing031 2090-01-19 "${keep[@]}" "RB|Reb|common|41" "COSM|Junior Works|common|80" "OWN|Pwn Co|common|83" "TWE|Two Co|common|84" "ONF|One Renamed|common|84"
listing031 2090-01-20 "${keep[@]}" "RB|Reb|common|41" "COSM|Junior Works Inc|common|80"
listing031 2090-01-21 "${keep[@]}" "RB|Reb|common|41" "COSM|Junior Works Inc|common|81" "OWN|Own Co|common|82"
assign031
same031 COSM 2090-01-18 COSM 2090-01-20 "two new names"
other031 COSM 2090-01-20 COSM 2090-01-21 "a new number after two new names"
other031 OWN 2090-01-18 OWN 2090-01-19 "a second holder"
same031 OWN 2090-01-18 OWN 2090-01-21 "the first holder, back after the second"
other031 ONE 2090-01-18 ONF 2090-01-19 "a number its company has on two securities"
# KIND's ordinary share replaces its ADR, GUESS's class is only guessed anew. HOLD's number moves to a new symbol while
# a company whose name starts the same takes HOLD. SOLE is back while its company lists a second common share.
listing031 2090-01-22 "${keep[@]}" "RB|Reb|common|41" "KIND|Kind Co ADR|adr|90" "GUESS|Guess Co|common|91" "HOLD|Holder One|common|92" "SOLE|Sole Co|common|93" "TURN|Turn Co PLC|common|95"
listing031 2090-01-23 "${keep[@]}" "RB|Reb|common|41" "KIND|Kind Co|common|90" "GUESS|Guess Co|other|91" "HOLD|Holder Two|common|94" "HOLE|Holder One|common|92" "TURN|Turn Co|other|95"
listing031 2090-01-24 "${keep[@]}" "RB|Reb|common|41" "GUESS|Guess Co|common|91" "SOLE|Sole A|common|93" "SOLF|Sole B|common|93" "TURN|Turn Co ADS|adr|95" "HOLG|Holder One|other|92"
assign031
other031 KIND 2090-01-22 KIND 2090-01-23 "another class and another name under one symbol"
same031 TURN 2090-01-22 TURN 2090-01-23 "a class the name no longer tells, again"
other031 TURN 2090-01-23 TURN 2090-01-24 "another class after one the name did not tell"
same031 HOLE 2090-01-23 HOLG 2090-01-24 "renamed while its class is not told"
same031 GUESS 2090-01-22 GUESS 2090-01-24 "a class the name no longer tells"
other031 HOLD 2090-01-22 HOLD 2090-01-23 "a symbol whose old number is on a new one"
same031 HOLD 2090-01-22 HOLE 2090-01-23 "the holder that moved"
other031 SOLE 2090-01-22 SOLE 2090-01-24 "a number two shares have on the day of the return"
# A date that has no listing, or was read, is no date to skip.
refused031 "the skip of a date that has no listing" "nothing was skipped" "'{\"skip\": \"2090-02-18\"}'"
refused031 "a mistyped skip" "unknown option" "'{\"skp\": \"2090-02-18\"}'"
refused031 "the skip of a date already read" "nothing was skipped" "'{\"skip\": \"2090-01-24\"}'"
# A run that lost a row since it completed is refused, the date before it kept; skipping it loses no other date.
for day in 20 21; do listing031 "2090-02-$day" "${keep[@]}" "RB|Reb|common|41"; done
for day in 22 23 24; do listing031 "2090-02-$day" "${keep[@]}"; done
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshots WHERE snapshot_date = '2090-02-21' AND symbol = 'RB' AND source = 'nasdaqlisted' OR snapshot_date = '2090-02-22' AND symbol = 'NEA' AND source = 'nasdaqlisted'"
refused031 "the skip of a date after a bad one" "2090-02-21 holds rows" "'{\"skip\": \"2090-02-23\"}'"
[ -z "$(run031 2090-02-20)" ] || fail "031: a refused skip kept a date"
assign031 2>/dev/null
[ -n "$(run031 2090-02-20)" ] || fail "031: the date before a bad one was lost"
refused031 "a run that lost a row" "holds rows"
assign031 "'{\"skip\": \"2090-02-21\"}'" # with the next date bad as well
refused031 "the next run that lost a row" "2090-02-22 holds rows"
assign031 "'{\"skip\": \"2090-02-22\"}'"
assign031
[ "$(sql "SELECT string_agg(snapshot_date || ' ' || skipped, ', ' ORDER BY snapshot_date) FROM security_id_runs WHERE snapshot_date > '2090-01-24'")" = "2090-02-20 false, 2090-02-21 true, 2090-02-22 true, 2090-02-23 false, 2090-02-24 false" ] || fail "031: the skip"
[ "$(sql "SELECT max(valid_to) FROM security_symbols WHERE source = 'listing' AND symbol = 'RB'")" = 2090-02-20 ] || fail "031: RB ends on a date that was not read"
# The forward log takes only the id a symbol had on the entry's reference date, once that date's listing was read.
# The writer before the column sends none, and is taken.
head031="decode('$(sql "SELECT encode(entry_hash, 'hex') FROM forward_log_entries e WHERE NOT EXISTS (SELECT 1 FROM forward_log_entries n WHERE n.prev_hash = e.entry_hash)")', 'hex')"
E31=20000000-0000-0000-0000-000000000031
log031() { # symbol, line's id, ranking's id, date, and what to add: the ranking is written first
  echo "BEGIN; $(entry "$E31" 2099-03 contribution "'m31'" 12 NULL "$head031" "$(hx 31)");
    INSERT INTO forward_log_rankings (entry_id, symbol, rank, score, security_id) VALUES ('$E31', '$1', 1, 0.5, $3);
    INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id, security_id)
      VALUES ('$E31', 1, '$1', 0.5, 1, 10, '$4', '00000000-0000-0000-0000-0000000000ff', $2); ${5:-}
    SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK"
}
was="$(id031 LATE 2090-01-08)" is="$(id031 LATE 2090-01-09)"
fw "$(log031 LATE "$is" "$is" 2090-01-09)" >/dev/null || fail "031: the log refused the right id"
fw "$(log031 NOID NULL NULL 2090-01-09)" >/dev/null || fail "031: the log refused a name without an id"
fw_refused "$(log031 LATE "$was" "$is" 2090-01-09)" "a pick with its symbol's old id" "forward_log_lines: LATE is written with security id $was"
fw_refused "$(log031 LATE "$is" "$was" 2090-01-09)" "a ranked name with its symbol's old id" "forward_log_rankings: LATE is written with security id $was"
fw "BEGIN; $(entry "$E31" 2099-03 contribution "'m31'" 12 NULL "$head031" "$(hx 31)");
    INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id)
      VALUES ('$E31', 1, 'LATE', 0.5, 1, 10, '2090-01-09', '00000000-0000-0000-0000-0000000000ff');
    INSERT INTO forward_log_rankings (entry_id, symbol, rank, score) VALUES ('$E31', 'LATE', 1, 0.5);
    SET CONSTRAINTS ALL IMMEDIATE; ROLLBACK" >/dev/null || fail "031: the log refused the writer before the column"
keepid="$(id031 KEEP 2090-02-24)"
fw "$(log031 KEEP "$keepid" "$keepid" 2090-02-24)" >/dev/null || fail "031: the log refused an id of the last date read"
fw_refused "$(log031 KEEP "$keepid" "$keepid" 2090-02-25)" "an id on a date not read yet" "the listing of 2090-02-25 was not read"
fw_refused "$(log031 KEEP "$keepid" "$keepid" 2090-02-21)" "an id on a date passed over" "the listing of 2090-02-21 was not read"
fw_refused "$(log031 LATE "$is" "$is" 2090-01-09 "INSERT INTO forward_log_lines (entry_id, rank, symbol, score, weight, ref_close, ref_close_date, ref_fetch_id)
      VALUES ('$E31', 2, 'KEEP', 0.4, 1, 10, '2090-01-08', '00000000-0000-0000-0000-0000000000ff');")" "picks of two dates" "closes of two dates"
for src in listing schwab sec finra; do # what ids are made from, and looked up in, is free
  rejected031 "a licensed row of $src" "INSERT INTO security_symbols (security_id, source, symbol, valid_from, vendor, subscription_id) VALUES ($keepid, '$src', 'LIC', '2090-02-20', 'acme', 'sub-1')" security_symbols_free_sources
done
# Two writers at once: the second waits for the first and then sees its row.
two031="INSERT INTO security_symbols (security_id, source, symbol, valid_from, valid_to, vendor, subscription_id) VALUES ($keepid, 'acme', 'RACE'"
sql "BEGIN; $two031, '2090-01-01', '2090-01-09', 'acme', 'sub-1'); SELECT pg_sleep(6); COMMIT" >/dev/null &
first031=$!
for _ in $(seq 50); do
  [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'")" = 0 ] || break
  sleep 0.1
done
rejected031 "an overlap written at the same time" "$two031, '2090-01-05', '2090-01-12', 'acme', 'sub-1')" "already names a security" &
second031=$!
waits=0
for _ in $(seq 30); do
  waits="$(sql "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted")"
  [ "$waits" = 0 ] || break
  sleep 0.1
done
[ "$waits" = 1 ] || fail "031: the second writer did not wait for the first"
rejected031 "a write that would not see another's" "BEGIN ISOLATION LEVEL REPEATABLE READ; $two031, '2090-02-01', '2090-02-02', 'acme', 'sub-1'); COMMIT" "written at read committed"
wait "$second031" || fail "031: the second of two writers"
wait "$first031" || fail "031: the first of two writers failed"
sql "DELETE FROM security_symbols WHERE vendor = 'acme'"
# A list without the numbers of 301 symbols, or cut short by 301, is refused whole until someone says it is real, and that
# counts for the first waiting date alone.
sql "INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for) SELECT 'X' || g, 'common', DATE '2090-01-06', gen_random_uuid(), 'new_symbol' FROM generate_series(1, 301) g;
     INSERT INTO security_symbols (security_id, source, symbol, valid_from) SELECT security_id, 'listing', name, first_seen FROM securities WHERE name ~ '^X[0-9]+$'"
sql "UPDATE securities SET cik = 1000000 + security_id WHERE name ~ '^X[0-9]+$'"
xs=()
for g in $(seq 1 301); do xs+=("X$g|X$g|common|"); done
listing031 2090-02-26 "${keep[@]}" "${xs[@]}"
refused031 "a list without 301 company numbers" "no company number for 301 symbols"
listing031 2090-02-27 "${keep[@]}"
refused031 "an allowance for no run" "go together" "'{\"allow_gone\": 5000}'"
allow031() { echo "'{\"allow_gone\": 5000, \"run\": \"$(sql "SELECT run_id FROM listing_snapshot_complete_runs WHERE snapshot_date = '$1'")\"}'"; }
none031="$(allow031 2090-02-26)"
refused031 "an allowance of nothing" "no company number for 301 symbols" "${none031/5000/null}"
assign031 "$(allow031 2090-02-26)" 2>/dev/null
[ -n "$(run031 2090-02-26)" ] || fail "031: the list was not taken when it was allowed"
refused031 "a list without 301 of the symbols" "not taken as the market"
refused031 "the next list, by an allowance sent again" "not taken as the market" "$(allow031 2090-02-26)"
[ -z "$(run031 2090-02-27)" ] || fail "031: the refused run was recorded"
assign031 "$(allow031 2090-02-27)"
[ -n "$(run031 2090-02-27)" ] || fail "031: the drop was not taken when it was allowed"
# After a purge of the listing symbols no list is read until the ids have them back; then KEEP is the same id. A preferred
# share, whose symbol no other source's row holds, starts again.
pref="$(id031 "AGM\$G" 2090-02-27)"
[ -n "$pref" ] || fail "031: AGM\$G has no id"
sql "UPDATE securities SET name = NULL, former_name = NULL, is_etf = NULL, security_class = 'other'; DELETE FROM security_symbols WHERE source = 'listing'"
listing031 2090-02-28 "${keep[@]}"
refused031 "a list after a purge" "to compare with (a purge)"
sql "INSERT INTO security_symbols (security_id, source, symbol, valid_from) SELECT security_id, 'listing', symbol, valid_from FROM security_symbols WHERE source = 'schwab' AND valid_to IS NULL"
assign031
[ "$(id031 KEEP 2090-02-28)" = "$keepid" ] || fail "031: KEEP has another id after a purge and its repair"
[ "$(id031 "AGM\$G" 2090-02-28)" -gt "$pref" ] || fail "031: AGM\$G did not start a new id after a purge"
# The names that list put back are no change of name: the next day's new company has KEEP. SLID's name changes twice, 27
# days apart, and its number 9 days after that. BLNK has no name for a list, then another company's. HOLP's holder moves
# to HOLQ under a name that tells no class.
listing031 2090-03-01 "${keep[@]:1}" "KEEP|Zeta Corp|common|999" "SLID|Alpha Works|common|96" "BLNK|Blank One|common|98" "HOLP|Palace One|common|110" "NUMB|Figure One|common|120" "FDA|Trust Growth|other|130" "QABC|Orion Corp|common|140"
listing031 2090-03-05 "${keep[@]:1}" "SLID|Beta Works|common|96" "BLNK||other|98" "HOLP|Palace Two|common|111" "HOLQ|Palace One|other|110" "NUMB|Figure One|common|121" "FDA|Trust Value|other|130" "FDB|Trust Growth|other|130" "QABC|Orion Corp Inc|common|140" "QXYZ|Orion Corp|common|"
listing031 2090-04-01 "${keep[@]:1}" "SLID|Gamma Works|common|96" "BLNK|Other Two|common|99" "NUMB|Digit Two|common|121"
listing031 2090-04-10 "${keep[@]:1}" "SLID|Gamma Works|common|97"
assign031
other031 KEEP 2090-02-28 KEEP 2090-03-01 "another company the day after a purge's repair"
same031 BLNK 2090-03-01 BLNK 2090-03-05 "a list without its name"
other031 BLNK 2090-03-05 BLNK 2090-04-01 "another company after a list without the name"
other031 HOLP 2090-03-01 HOLP 2090-03-05 "a symbol whose old number is on a new one of no told class"
other031 FDA 2090-03-01 FDA 2090-03-05 "another fund of the trust in its place"
same031 QABC 2090-03-01 QABC 2090-03-05 "a newcomer under its old name, with no number"
other031 QABC 2090-03-05 QXYZ 2090-03-05 "the newcomer"
same031 FDA 2090-03-01 FDB 2090-03-05 "the fund that moved"
same031 NUMB 2090-03-01 NUMB 2090-03-05 "a new number alone, once more"
other031 NUMB 2090-03-05 NUMB 2090-04-01 "a new name 27 days after a new number"
same031 HOLP 2090-03-01 HOLQ 2090-03-05 "the holder that moved, its class not told"
same031 SLID 2090-03-01 SLID 2090-04-01 "two new names 27 days apart"
other031 SLID 2090-04-01 SLID 2090-04-10 "a new number 9 days after the second"
echo "== a company, a closed-end fund and a business development company are one kind of security (041)"
# ELLI becomes a fund and AFCG a business development company; ARCC's name told no type before; MEDL gives the status up.
# OLDF is renamed on the day it is retyped. HNDF's symbol goes to another company. PREF was typed preferred, another kind,
# and keeps its id by its name (044). GONE is back a day later, retyped; TWIN's number names two of the kind that day.
class041() { sql "SELECT security_class FROM securities WHERE security_id = $(id031 "$1" "$2")"; }
listing031 2090-04-11 "${keep[@]:1}" "ELLI|Ellington Credit|common|150" "AFCG|Advanced Flower|common|151" "ARCC|Ares Capital|other|153" "MEDL|Medallion|bdc|155" "OLDF|Old Fund|common|157" "HNDF|Handed Fund|fund|158" "PREF|Preferred Income Fund|preferred|154" "GONE|Gone Fund|fund|156" "TWIN|Twin Fund|fund|159"
listing031 2090-04-12 "${keep[@]:1}" "ELLI|Ellington Credit|fund|150" "AFCG|Advanced Flower|bdc|151" "ARCC|Ares Capital|bdc|153" "MEDL|Medallion|common|155" "NEWF|Old Fund|fund|157" "HNDF|Other Works|common|160" "PREF|Preferred Income Fund|fund|154"
listing031 2090-04-13 "${keep[@]:1}" "ELLI|Ellington Credit|other|150" "AFCG|Advanced Flower|bdc|151" "ARCC|Ares Capital|bdc|153" "MEDL|Medallion|common|155" "GONE|Gone Renamed|common|156" "TWIN|Twin Renamed|common|159" "TWIO|Twin Other|bdc|159" "MINT|New Fund|fund|161"
assign031
[ "$(class041 MINT 2090-04-13) $(class041 TWIO 2090-04-13)" = "fund bdc" ] || fail "041: a new fund and a new bdc are stored as $(class041 MINT 2090-04-13) and $(class041 TWIO 2090-04-13)"
for want in "ELLI fund" "AFCG bdc" "ARCC bdc" "MEDL common"; do
  read -r s041 c041 <<<"$want"
  same031 "$s041" 2090-04-11 "$s041" 2090-04-13 "retyped among common, fund and bdc"
  [ "$(class041 "$s041" 2090-04-13)" = "$c041" ] || fail "041: $s041 is typed $(class041 "$s041" 2090-04-13), not $c041"
done
same031 OLDF 2090-04-11 NEWF 2090-04-12 "renamed and retyped on one day"
same031 GONE 2090-04-11 GONE 2090-04-13 "back under another type, by its number"
other031 HNDF 2090-04-11 HNDF 2090-04-12 "a fund's symbol given to a company"
same031 PREF 2090-04-11 PREF 2090-04-12 "preferred to fund under one name"
other031 TWIN 2090-04-11 TWIN 2090-04-13 "a number that two of one kind have, of two types"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO marketstore; DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('041', '044')"
if out="$(migrate 2>&1)"; then fail "041 adopted a function marketstore owns"; fi
grep -q "041: refusing to replace functions" <<<"$out" || fail "041: wrong refusal of marketstore's function: $out"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO CURRENT_USER"
out="$(migrate 2>&1)" || fail "041 re-run: $out"
run041="$(sql "SELECT gen_random_uuid()")"
sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$run041', '2090-04-14', 'loading')"
row041() { sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, security_class, is_registered_fund, is_bdc, raw, received_at)
                VALUES ('$run041', '2090-04-14', 'sec_company_tickers', '$1', '$2', false, true, '{}', now())"; }
row041 GOOD bdc || fail "041: a bdc row was refused"
if out="$(row041 BAD etf 2>&1)"; then fail "041: an unknown type was stored"; fi
grep -q listing_snapshots_security_class_check <<<"$out" || fail "041: wrong refusal of an unknown type: $out"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs WHERE run_id = '$run041'; DELETE FROM listing_snapshots WHERE run_id = '$run041'"
[ "$(sql "SELECT count(*) FROM information_schema.columns WHERE table_name IN ('listing_snapshots', 'listing_snapshots_latest') AND column_name IN ('is_registered_fund', 'is_bdc')")" = 4 ] || fail "041: the SEC's facts are not on the table and its view"
echo "== a class that changes under one symbol and name is the same security (044)"
# Names as the exchanges list them, with the class by name (LISTING_TYPES_FROM_SOURCES off) and by Schwab and the SEC (on).
# CONV's kind changes with its name, NUMB's with its company number. LATE4's facts come a day after the others'. AWAY4 is gone the day the switch goes on.
off044=("BP|BP p.l.c. Common Stock|common|313807" "AMX|America Movil, S.A.B. de C.V. American Depositary Shares (each representing the right to receive twenty)|right|1129137" "BNS|Bank Nova Scotia Halifax Pfd 3 Ordinary Shares|preferred|9631" "FFC|Flaherty Preferred and Income Securities Fund|preferred|1201935" "TVC|Tennessee Valley Authority Common Stock|common|1376986" "LATE4|Late Facts plc Common Stock|common|170")
on044=("BP|BP p.l.c. Common Stock|adr|313807" "AMX|America Movil, S.A.B. de C.V. American Depositary Shares (each representing the right to receive twenty)|adr|1129137" "BNS|Bank Nova Scotia Halifax Pfd 3 Ordinary Shares|common|9631" "FFC|Flaherty Preferred and Income Securities Fund|fund|1201935" "TVC|Tennessee Valley Authority Common Stock|other|1376986")
listing031 2090-04-20 "${keep[@]:1}" "${off044[@]}" "CONV|Convert Co 5% Preferred Stock|preferred|171" "NUMB|Number Co|preferred|173" "AWAY4|Away plc Common Stock|common|172"
listing031 2090-04-21 "${keep[@]:1}" "${on044[@]}" "LATE4|Late Facts plc Common Stock|common|170" "CONV|Convert Co Common Stock|common|171" "NUMB|Number Co|common|174"
listing031 2090-04-22 "${keep[@]:1}" "${on044[@]}" "LATE4|Late Facts plc Common Stock|adr|170" "CONV|Convert Co Common Stock|common|171" "NUMB|Number Co|common|174" "AWAY4|Away plc Common Stock|adr|172"
# Without this migration the same listings mint new ids: the unread ones read under 041's function, and rolled back.
file041="$(ls "$chart"/migrations/041_*.sql)"
under041() { # under041 WHAT EXPECTED: symbols handed over in each unread listing after 2090-04-20
  local out
  out="$(psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <<SQL
BEGIN;
CREATE TEMP TABLE read044 ON COMMIT DROP AS SELECT snapshot_date FROM public.security_id_runs;
\\i $file041
SET LOCAL search_path = public, pg_temp;
SELECT assign_security_ids(NULL, NULL);
SELECT string_agg(handed_over::text, ' ' ORDER BY snapshot_date) FROM security_id_runs WHERE snapshot_date > '2090-04-20' AND snapshot_date NOT IN (SELECT snapshot_date FROM read044);
ROLLBACK;
SQL
  )" || fail "044: 041's function on $1: $out"
  [ "$(tail -1 <<<"$out")" = "$2" ] || fail "044: under 041 $1 hands over $(tail -1 <<<"$out") symbols, not $2"
}
classes044() { # classes044 WHAT EXPECTED: the stored class of each symbol, which follows the list while the id stays
  local got
  got="$(sql "SELECT string_agg(y.symbol || ' ' || s.security_class, ', ' ORDER BY y.symbol COLLATE \"C\") FROM securities s JOIN security_symbols y USING (security_id) WHERE y.source = 'listing' AND y.valid_to IS NULL AND y.symbol IN ('BP', 'AMX', 'BNS', 'FFC', 'LATE4', 'AWAY4')")"
  [ "$got" = "$2" ] || fail "044: classes after $1: $got"
}
under041 "the switch on" "6 1"
assign031
classes044 "the switch on" "AMX adr, AWAY4 adr, BNS common, BP adr, FFC fund, LATE4 adr"
listing031 2090-04-23 "${keep[@]:1}" "${off044[@]}" "CONV|Convert Co Common Stock|common|171" "NUMB|Number Co|common|174" "AWAY4|Away plc Common Stock|common|172"
under041 "the switch off" "6"
assign031
classes044 "the switch off" "AMX right, AWAY4 common, BNS preferred, BP common, FFC preferred, LATE4 common"
for s044 in BP AMX BNS FFC TVC LATE4 AWAY4; do
  for day in 21 22 23; do
    [ "$s044 $day" = "AWAY4 21" ] || same031 "$s044" 2090-04-20 "$s044" "2090-04-$day" "another class under one name"
  done
done
other031 CONV 2090-04-20 CONV 2090-04-21 "another kind under another name"
other031 NUMB 2090-04-20 NUMB 2090-04-21 "another kind with another company number"
[ "$(sql "SELECT string_agg(minted || ' ' || handed_over, ', ' ORDER BY snapshot_date) FROM security_id_runs WHERE snapshot_date > '2090-04-20'")" = "2 2, 0 0, 0 0" ] || fail "044: ids minted and handed over"
before044="$(state031)"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO marketstore; DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '044'"
if out="$(migrate 2>&1)"; then fail "044 adopted a function marketstore owns"; fi
grep -q "044: refusing to replace functions" <<<"$out" || fail "044: wrong refusal of marketstore's function: $out"
sql "ALTER FUNCTION assign_security_ids(integer, jsonb) OWNER TO CURRENT_USER"
out="$(migrate 2>&1)" || fail "044 re-run: $out"
[ "$(state031)" = "$before044" ] || fail "044 changed rows"
# A licensed row is tagged; a free one is not; nobody but the owner writes, or runs the job's function.
tagged="INSERT INTO security_symbols (security_id, source, symbol, valid_from, vendor, subscription_id) SELECT min(security_id), 'acme', 'Q', DATE '2090-01-02'"
sql "BEGIN; $tagged, 'acme', 'sub-1' FROM securities; ROLLBACK" || fail "031: a licensed row with its subscription was refused"
for tag in "'acme', NULL" "'free', 'sub-1'" "'free', NULL"; do
  rejected031 "a row tagged ($tag)" "$tagged, $tag FROM securities" "security_symbols_[tf]"
done
for role in marketstore rig_reader grafana; do
  if sql "SET ROLE $role; DELETE FROM security_symbols" >/dev/null 2>&1; then fail "031: $role deletes symbols"; fi
  if sql "SET ROLE $role; SELECT assign_security_ids(NULL, NULL)" >/dev/null 2>&1; then fail "031: $role runs the function"; fi
done

echo "== the main Grafana login (033): none of the account's six tables, chunks included, and the private login keeps them"
account033="account_message_rejects account_snapshots order_status_history orders position_snapshots transactions"
hyper033="VALUES ('position_snapshots'::regclass), ('orders'), ('transactions')" # the three that have chunks
# Where their rows lie: the chunks, and the separate table a compressed chunk keeps its rows in.
store033="SELECT c FROM ($hyper033) h(t), show_chunks(h.t) c
  UNION ALL SELECT s.compress_relid FROM ($hyper033) h(t), show_chunks(h.t) c JOIN _timescaledb_catalog.compression_settings s ON s.relid = c WHERE s.compress_relid IS NOT NULL"
reach033() { # login: how many of the tables and of their chunks, compressed ones too, it can reach
  sql "SELECT (SELECT count(*) FROM unnest(string_to_array('$account033', ' ')) t WHERE has_table_privilege('$1', 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE'))
    || ' ' || (SELECT count(*) FROM ($store033) c(r) WHERE has_table_privilege('$1', r, 'SELECT'))"
}
sql "INSERT INTO position_snapshots (time, source, origin, received_at, item, symbol) VALUES ('2101-02-05', 's33', 'stream', now(), 0, 'T33'), ('2101-05-05', 's33', 'stream', now(), 0, 'T33')"
sql "SELECT compress_chunk(c) FROM show_chunks('position_snapshots', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
sql "INSERT INTO orders (time, order_id, symbol) VALUES ('2101-02-05', 33, 'T33'); INSERT INTO transactions (time, transaction_id) VALUES ('2101-02-05', 33)"
[ "$(sql "SELECT bool_and((SELECT count(*) FROM show_chunks(h.t)) >= 1) FROM ($hyper033) h(t)")" = t ] || fail "033: a table without a chunk to check"
[ "$(sql "SELECT count(*) > (SELECT count(*) FROM ($hyper033) h(t), show_chunks(h.t)) FROM ($store033) c(r)")" = t ] || fail "033: no compressed chunk to check"
chunks="$(sql "SELECT count(*) FROM ($store033) c(r)")"
[ "$(reach033 grafana)" = "0 0" ] || fail "033: grafana reaches $(reach033 grafana)"
# As the live database had it: the grants of 020, on chunks that exist.
for t in $account033; do sql "GRANT SELECT ON public.$t TO grafana"; done
[ "$(reach033 grafana)" = "6 $chunks" ] || fail "033: the grants to take away: $(reach033 grafana), not 6 $chunks"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '033'"
out="$(migrate 2>&1)" || fail "033 re-run: $out"
[ "$(reach033 grafana)" = "0 0" ] || fail "033 re-run: grafana reaches $(reach033 grafana)"
[ "$(reach033 grafana_schwab_ddowell)" = "6 $chunks" ] || fail "033: the private login reaches $(reach033 grafana_schwab_ddowell)"
[ "$(sql "SELECT has_table_privilege('marketstore', 'position_snapshots', 'INSERT') AND has_table_privilege('notify', 'position_snapshots', 'SELECT') AND has_table_privilege('grafana', 'candles', 'SELECT')")" = t ] ||
  fail "033: another login or table lost something"
for t in $account033; do
  if out="$(sql "SET ROLE grafana; SELECT count(*) FROM $t" 2>&1)"; then fail "033: grafana reads $t"; fi
  grep -q "permission denied" <<<"$out" || fail "033: reading $t failed otherwise: $out"
done
sql "SELECT decompress_chunk(c) FROM show_chunks('position_snapshots', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
sql "DELETE FROM position_snapshots WHERE source = 's33'; DELETE FROM orders WHERE order_id = 33; DELETE FROM transactions WHERE transaction_id = 33"
# 020's default privileges give grafana every later table in public. One that sounds like an account's fails here: revoke
# it in its migration, or add it below if it is simulated or public data.
named="$(sql "SELECT coalesce(string_agg(c.relname, ' ' ORDER BY c.relname), '') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p', 'v', 'm', 'f') AND c.relname ~ '(account|position|order|transaction|balance|portfolio|holding)'
    AND c.relname !~ '^paper_' AND has_table_privilege('grafana', c.oid, 'SELECT')")"
[ -z "$named" ] || fail "033: the main Grafana login reads $named: is that the live account?"

echo "== the weekly comparison with Sharadar reads what it needs and adds counts, never fewer than ten securities (038)"
reads038="$(sql "SELECT string_agg(n.nspname || '.' || c.relname, ' ' ORDER BY n.nspname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^_?timescaledb'
    AND has_any_column_privilege('sharadar_compare', c.oid, 'SELECT')")"
[ "$reads038" = "public.listing_snapshots_latest public.option_snapshots public.price_daily public.price_fetches public.price_fetches_complete public.security_symbols" ] ||
  fail "038: sharadar_compare reads $reads038"
[ "$(sql "SELECT string_agg(c.oid::regclass::text || ':' || p, ' ') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN (VALUES ('INSERT'), ('UPDATE')) v(p) WHERE c.relkind IN ('r', 'p', 'v', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^_?timescaledb' AND has_any_column_privilege('sharadar_compare', c.oid, p)")" = "derived.sharadar_checks:INSERT" ] || fail "038: sharadar_compare writes elsewhere"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('sharadar_compare', oid, 'CREATE')")" = 0 ] || fail "038: sharadar_compare can create in a schema"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'sharadar_compare'")" = 0 ] || fail "038: sharadar_compare is a member of a role"
[ "$(sql "SELECT count(*) FROM pg_roles WHERE rolname IN ('grafana', 'marketstore', 'papertrader', 'notify') AND has_schema_privilege(rolname, 'derived', 'USAGE')")" = 0 ] || fail "038: another login reaches derived"
row038() { # value population grouping [measure] [code]
  echo "SET ROLE sharadar_compare; INSERT INTO derived.sharadar_checks (run_id, check_name, measure, grouping, value, population, pull, compared_on, code_version)
    VALUES ('00000000-0000-0000-0000-000000000038', 'types', '${4:-pair}', '$3', $1, $2, 3, '2026-12-14', '${5:-unknown}')"
}
bad038() { # what, constraint or message, statement
  if out="$(sql "$3" 2>&1)"; then fail "038: took $1"; fi
  grep -q "$2" <<<"$out" || fail "038: $1 refused for another reason: $out"
}
sql "$(row038 0 10 '{"ours": "common"}')"
[ "$(sql "SELECT value || ' ' || population || ' ' || (recorded_at > now() - INTERVAL '1 minute') FROM derived.sharadar_checks")" = "0 10 true" ] || fail "038: the row as stored"
bad038 "a count over nine securities" "sharadar_checks_population" "$(row038 1 9 '{}')"
bad038 "an id as the population" "sharadar_checks_population" "$(row038 1 199059 '{}')"
bad038 "an id as the pull" "sharadar_checks_pull" "$(row038 1 10 '{}' | sed "s/, 3, '2026-12-14'/, 199059, '2026-12-14'/")"
bad038 "a count below zero" "sharadar_checks_value" "$(row038 -1 10 '{}')"
bad038 "a count above its population" "sharadar_checks_value" "$(row038 11 10 '{}')"
for g in '{"symbol": "AAPL"}' '["AAPL"]' '"AAPL"' '{"ours": "AAPL"}' '{"ours": null}' '{"ours": ["common"]}' '{"category": "AAPL"}' '{"exchange": "AAPL"}' \
  '{"types": "AAPL"}' '{"withheld": "AAPL"}' '{"withheld": null}'; do
  bad038 "the group $g" "sharadar_checks_words" "$(row038 1 10 "$g")"
done
bad038 "a ticker as the measure" "sharadar_checks_words" "$(row038 1 10 '{}' aapl)"
sql "BEGIN; $(row038 1 10 '{"ours": "adr", "types": "live", "category": "ADR Common Stock", "exchange": "NYSE"}'); $(row038 1 10 '{"withheld": true}'); ROLLBACK"
bad038 "another text as the version" "sharadar_checks_version" "$(row038 1 10 '{}' pair AAPL)"
bad038 "one count twice" "sharadar_checks_pkey" "$(row038 5 10 '{"ours": "common"}')"
bad038 "a time of its own" "permission denied" "SET ROLE sharadar_compare; INSERT INTO derived.sharadar_checks (run_id, check_name, measure, grouping, value, population, pull, compared_on, code_version, recorded_at) VALUES (gen_random_uuid(), 'types', 'pair', '{}', 1, 10, 3, '2026-12-14', 'unknown', '2020-01-01')"
bad038 "a read of the counts" "permission denied" "SET ROLE sharadar_compare; SELECT count(*) FROM derived.sharadar_checks"
for f in "lo_creat(-1)" "lo_create(0)" "lo_from_bytea(0, 'x')"; do
  bad038 "a large object by $f" "permission denied" "SET ROLE sharadar_compare; SELECT $f"
done
bad038 "a change" "permission denied" "SET ROLE sharadar_compare; UPDATE derived.sharadar_checks SET value = 1"
bad038 "a deletion" "permission denied" "SET ROLE sharadar_compare; DELETE FROM derived.sharadar_checks"
bad038 "a read of an account table" "permission denied" "SET ROLE sharadar_compare; SELECT count(*) FROM orders"
# As the login itself (SET ROLE takes no role settings): what it had refused reaches the server's log without the row.
sql "ALTER ROLE sharadar_compare LOGIN PASSWORD 'compare-test'"
as038() { PGPASSWORD=compare-test psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -h "${PGHOST:-localhost}" -U sharadar_compare -d "$db" -c "$1"; }
[ "$(as038 "SHOW log_min_messages")" = "panic" ] || fail "038: what sharadar_compare has refused would be logged"
if out="$(as038 "SET log_min_messages = 'warning'" 2>&1)"; then fail "038: sharadar_compare can turn its logging back on"; fi
# The log itself, where the test can read it (CI runs the server in a container named pg): the superuser's refused value is
# there and this login's is not, whether the type or a rule refused it.
if docker inspect pg >/dev/null 2>&1; then
  if sql "SELECT 'MARK038OWNER'::int" >/dev/null 2>&1; then fail "038: a word as a number"; fi
  for s in "SELECT 'MARK038JOB'::int" "$(row038 1 10 '{"ours": "MARK038JOB"}' | sed 's/^SET ROLE sharadar_compare; //')"; do
    if as038 "$s" >/dev/null 2>&1; then fail "038: the login ran $s"; fi
  done
  sleep 1
  log="$(docker logs pg 2>&1)"
  grep -q MARK038OWNER <<<"$log" || fail "038: the server's log does not hold a refused value, so this shows nothing"
  if grep -q MARK038JOB <<<"$log"; then fail "038: a value sharadar_compare had refused is in the server's log"; fi
elif [ -n "${CI:-}" ]; then
  fail "038: no container pg to read the server's log from"
fi
sql "ALTER ROLE sharadar_compare NOLOGIN PASSWORD NULL"
# A lost ledger runs 038 again over its own table and rows; another role's table is refused.
rerun038() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '038'"
  migrate 2>&1
}
out="$(rerun038)" || fail "038 re-run: $out"
[ "$(sql "SELECT count(*) FROM derived.sharadar_checks")" = 1 ] || fail "038 re-run changed the rows"
sql "ALTER TABLE derived.sharadar_checks OWNER TO grafana"
if out="$(rerun038)"; then fail "038 adopted another role's table"; fi
grep -q "belongs to another role" <<<"$out" || fail "038 refused another role's table for another reason: $out"
sql "ALTER TABLE derived.sharadar_checks OWNER TO postgres"
words038="$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'sharadar_checks_words'")"
sql "ALTER TABLE derived.sharadar_checks DROP CONSTRAINT sharadar_checks_words"
if out="$(rerun038)"; then fail "038 took a table without its word list"; fi
grep -q "without the rules" <<<"$out" || fail "038 refused the table without its word list for another reason: $out"
sql "ALTER TABLE derived.sharadar_checks ADD CONSTRAINT sharadar_checks_words $words038"
out="$(rerun038)" || fail "038 after the owner was put back: $out"
sql "DELETE FROM derived.sharadar_checks"

echo "== the price comparison's rows count days, of ten stocks or more (039)"
row039() { # value population securities grouping [measure] [unit] [check]
  echo "SET ROLE sharadar_compare; INSERT INTO derived.sharadar_checks (run_id, check_name, measure, grouping, value, population, unit, securities, pull, compared_on, code_version)
    VALUES ('00000000-0000-0000-0000-000000000039', '${7:-prices}', '${5:-stock_days}', '$4', $1, $2, '${6:-days}', $3, 3, '2026-12-14', 'unknown')"
}
bad039() { bad038 "$1 (039)" "$2" "$3"; }
sql "$(row039 5 220000 5409 '{"month": "2024-02", "class": "unexplained_day"}')"
sql "$(row039 0 10 10 '{"band": "under_1", "class": "equal"}'); $(row039 7 900 300 '{"cause": "dividend", "explained": true}' price_changes); $(row039 7 900 300 '{"withheld": "volume", "class": "equal"}' volume_days)"
sql "$(row039 7 20 NULL '{"year": "2008"}' covered securities); $(row039 7 20 NULL '{"withheld": "status"}' covered securities)"
bad039 "days of nine stocks" "sharadar_checks_population" "$(row039 1 5000 9 '{}')"
bad039 "days without their stocks" "sharadar_checks_population" "$(row039 1 5000 NULL '{}')"
bad039 "fewer days than stocks" "sharadar_checks_population" "$(row039 1 11 12 '{}')"
bad039 "securities of a count of securities" "sharadar_checks_population" "$(row039 1 20 20 '{}' covered securities)"
bad039 "a unit of its own" "sharadar_checks_" "$(row039 1 5000 10 '{}' stock_days weeks)"
bad039 "days as securities" "sharadar_checks_words" "$(row039 1 20 NULL '{"month": "2024-02"}' covered securities)"
bad039 "a measure of days as securities" "sharadar_checks_words" "$(row039 1 20 NULL '{}' stock_days securities)"
bad039 "a ticker as the check" "sharadar_checks_words" "$(row039 1 5000 10 '{}' stock_days days AAPL)"
for g in '{"month": "AAPL"}' '{"month": "2024-13"}' '{"month": "2024-02 AAPL"}' '{"month": 202402}' '{"class": "AAPL"}' '{"class": null}' '{"band": "AAPL"}' '{"volume": "AAPL"}' \
  '{"cause": "AAPL"}' '{"explained": "AAPL"}' '{"explained": 1}' '{"withheld": "AAPL"}' '{"withheld": true}' '{"ours": "common"}' '{"ticker": "AAPL"}' '["AAPL"]'; do
  bad039 "the group $g" "sharadar_checks_words" "$(row039 1 5000 10 "$g")"
done
for g in '{"year": "AAPL"}' '{"year": 2008}' '{"year": "20081"}' '{"year": null}' '{"status": "AAPL"}' '{"withheld": "AAPL"}' '{"withheld": "month"}'; do
  bad039 "the group $g" "sharadar_checks_words" "$(row039 1 20 NULL "$g" covered securities)"
done
sql "SET ROLE sharadar_compare; SELECT count(*) FROM public.price_series('AAPL', now()); SELECT count(*) FROM public.price_fetches_complete" >/dev/null || fail "039: sharadar_compare cannot read the prices"
bad039 "a price of its own" "permission denied" "SET ROLE sharadar_compare; INSERT INTO public.price_daily (symbol) VALUES ('AAPL')"
rules039() { sql "SELECT string_agg(conname || ' ' || pg_get_constraintdef(oid), chr(10) ORDER BY conname) FROM pg_constraint WHERE conrelid = 'derived.sharadar_checks'::regclass"; }
before039="$(rules039)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('038', '039', '055', '056', '057', '059')"
out="$(migrate 2>&1)" || fail "038, 039, 055, 056, 057 and 059 re-run: $out"
[ "$(rules039)" = "$before039" ] || fail "039 re-run changed the rules"
[ "$(sql "SELECT count(*) FROM derived.sharadar_checks")" = 6 ] || fail "039 re-run changed the rows"
sql "DELETE FROM derived.sharadar_checks"

echo "== the checks after each pull count a table's rows by year and kind (055)"
sql "$(row039 1 20 NULL '{}' on_both securities sp500)" # 039's third check, still taken
sql "$(row039 0 100 10 '{"table": "stocks", "year": "1998"}' duplicate_keys days invariants)"
for m in nonpositive_price high_below_low; do
  sql "$(row039 1 100 10 '{"table": "funds", "year": "2024"}' "$m" days invariants)"
done
sql "$(row039 1 100 10 '{"table": "fundamentals", "year": "2024"}' no_known_at days invariants)"
for m in rows_added rows_retired rows_silent; do
  sql "$(row039 1 100 10 '{"table": "fundamentals", "year": "2024"}' "$m" days pulls)"
done
for k in price volume other; do sql "$(row039 1 100 10 "{\"table\": \"funds\", \"year\": \"2024\", \"kind\": \"$k\"}" rows_reversioned days pulls)"; done
sql "$(row039 1 100 10 '{"table": "events", "year": "2024", "kind": "other"}' rows_reversioned days pulls)"
# Each refusal below is wrong in one way only.
for g in '{}' '{"table": "stocks"}' '{"year": "2024"}' '{"table": "AAPL", "year": "2024"}' '{"table": null, "year": "2024"}' '{"table": "stocks", "year": 2024}' \
  '{"table": "stocks", "year": "2024", "ticker": "AAPL"}' '{"table": "stocks", "year": "2024", "kind": "other"}'; do
  bad038 "the group $g (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" rows_added days pulls)"
done
for g in '{"table": "stocks", "year": "2024"}' '{"table": "stocks", "year": "2024", "kind": "AAPL"}' '{"table": "stocks", "year": "2024", "kind": null}' \
  '{"table": "insiders", "year": "2024", "kind": "price"}'; do
  bad038 "the re-versioned group $g (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" rows_reversioned days pulls)"
done
g='{"table": "stocks", "year": "2024"}'
bad038 "a pull's count under prices (055)" "sharadar_checks_words" "$(row039 1 100 10 '{}' rows_added days prices)"
bad038 "a price count under invariants (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" stock_days days invariants)"
bad038 "an invariant under pulls (055)" "sharadar_checks_words" "$(row039 1 100 10 "$g" high_below_low days pulls)"
bad038 "a kind of invariant (055)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "stocks", "year": "2024", "kind": "other"}' high_below_low days invariants)"
bad038 "a price rule on a table without prices (055)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "daily", "year": "2024"}' high_below_low days invariants)"
bad038 "a silent count without a stamp (055)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "events", "year": "2024"}' rows_silent days pulls)"
bad038 "securities of an after-pull check (055)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" duplicate_keys securities invariants)"
bad038 "rows of nine securities (055)" "sharadar_checks_population" "$(row039 1 100 9 "$g" rows_added days pulls)"

echo "== the identifiers after each pull are counted by table (056)"
g='{"table": "stocks"}'
for m in no_permaticker two_tickers no_security_id; do sql "$(row039 1 20 NULL "$g" "$m" securities identifiers)"; done
sql "$(row039 0 20 NULL '{"table": "sp500"}' no_permaticker securities identifiers)"
for g in '{}' '{"table": "AAPL"}' '{"table": null}' '{"table": "stocks", "year": "2024"}' '{"table": "stocks", "ticker": "AAPL"}'; do
  bad038 "the group $g (056)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" two_tickers securities identifiers)"
done
g='{"table": "stocks"}'
bad038 "a ticker as the measure (056)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" aapl securities identifiers)"
bad038 "an identifier count under types (056)" "sharadar_checks_words" "$(row039 1 20 NULL '{}' two_tickers securities types)"
bad038 "a security id looked up outside prices (056)" "sharadar_checks_words" "$(row039 1 20 NULL '{"table": "events"}' no_security_id securities identifiers)"
bad038 "identifiers as days (056)" "sharadar_checks_words" "$(row039 1 100 10 "$g" two_tickers days identifiers)"
sql "SET ROLE sharadar_compare; SELECT count(*) FROM public.security_symbols WHERE source = 'listing' AND valid_from <= CURRENT_DATE AND (valid_to IS NULL OR valid_to >= CURRENT_DATE)" >/dev/null ||
  fail "056: the listed symbols cannot be read"
bad038 "a read of the security ids (056)" "permission denied" "SET ROLE sharadar_compare; SELECT security_id FROM public.security_symbols"
sql "DELETE FROM derived.sharadar_checks"

echo "== the adjusted close after each pull is counted by table, year and price band (057)"
for b in under_5 5_up; do sql "$(row039 1 100 10 "{\"table\": \"stocks\", \"year\": \"2024\", \"band\": \"$b\"}" closeadj_differs days closeadj)"; done
sql "$(row039 1 100 10 '{"table": "funds", "year": "1998", "band": "5_up"}' closeadj_uncompared days closeadj)"
for g in '{"table": "stocks", "year": "2024"}' '{"table": "stocks", "year": "2024", "band": "AAPL"}' '{"table": "stocks", "year": "2024", "band": null}' \
  '{"table": "daily", "year": "2024", "band": "5_up"}' '{"year": "2024", "band": "5_up"}' '{"table": "stocks", "band": "5_up"}' \
  '{"table": "stocks", "year": 2024, "band": "5_up"}' '{"table": "stocks", "year": "2024", "band": "5_up", "ticker": "AAPL"}'; do
  bad038 "the group $g (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" closeadj_differs days closeadj)"
done
bad038 "a total over the bands (057)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "stocks", "year": "2024"}' closeadj_uncompared days closeadj)"
g='{"table": "stocks", "year": "2024", "band": "5_up"}'
bad038 "a ticker as the measure (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" aapl days closeadj)"
bad038 "a pull's count under closeadj (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" rows_added days closeadj)"
bad038 "an adjusted close under pulls (057)" "sharadar_checks_words" "$(row039 1 100 10 "$g" closeadj_uncompared days pulls)"
bad038 "an adjusted close as securities (057)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" closeadj_uncompared securities closeadj)"
bad038 "more rows than ten securities have in a year (057)" "sharadar_checks_words" "$(row039 1 3661 10 "$g" closeadj_uncompared days closeadj)"
bad038 "rows of nine securities (057)" "sharadar_checks_population" "$(row039 1 100 9 "$g" closeadj_uncompared days closeadj)"
sql "DELETE FROM derived.sharadar_checks"

echo "== the weekly market cap check counts daily's rows by year (059)"
g='{"table": "daily", "year": "2024"}'
for m in daily_differs daily_uncompared; do sql "$(row039 1 100 10 "$g" "$m" days daily)"; done
for g in '{"table": "daily"}' '{"year": "2024"}' '{"table": "stocks", "year": "2024"}' '{"table": "daily", "year": 2024}' \
  '{"table": "daily", "year": "AAPL"}' '{"table": "daily", "year": "2024", "band": "5_up"}' '{"table": "daily", "year": "2024", "ticker": "AAPL"}'; do
  bad038 "the group $g (059)" "sharadar_checks_words" "$(row039 1 100 10 "$g" daily_differs days daily)"
done
g='{"table": "daily", "year": "2024"}'
bad038 "a ticker as the measure (059)" "sharadar_checks_words" "$(row039 1 100 10 "$g" aapl days daily)"
bad038 "a market cap count under closeadj (059)" "sharadar_checks_words" "$(row039 1 100 10 '{"table": "stocks", "year": "2024", "band": "5_up"}' daily_differs days closeadj)"
bad038 "a market cap count as securities (059)" "sharadar_checks_words" "$(row039 1 20 NULL "$g" daily_differs securities daily)"
bad038 "more rows than ten securities have in a year (059)" "sharadar_checks_words" "$(row039 1 3661 10 "$g" daily_differs days daily)"
bad038 "rows of nine securities (059)" "sharadar_checks_population" "$(row039 1 100 9 "$g" daily_differs days daily)"
sql "DELETE FROM derived.sharadar_checks"

echo "== the Backfill Gaps panel finds what the views define as a gap, with dates on every read"
# G1 misses bars on days that G2 has; nobody has a Schwab bar on the 9th, a closed day, so that is no gap.
bars() { # symbol frequency source time...
  local s="$1" f="$2" src="$3" t; shift 3
  for t in "$@"; do sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES ('$t', '$s', '$f', 1, 1, 1, 1, 5, '$src')"; done
}
bars G1 5m quote '2024-03-07 15:00+00' '2024-03-07 15:05+00' '2024-03-08 03:00+00' '2024-03-09 15:00+00'
bars G1 5m ddowell-individual '2024-03-07 15:00+00'
bars G2 5m ddowell-individual '2024-03-07 15:00+00' '2024-03-07 15:05+00'
bars G2 5m quote '2024-03-07 15:10+00'                                                                                                                                                                                      # another symbol's gap
sql "INSERT INTO candles (time, symbol, frequency, open, high, low, close, volume, source) VALUES ('2024-03-07 15:15+00', 'G1', '5m', 1, 1, 1, 1, 0, 'quote'), ('2024-03-07 16:30+00', 'G1', '1h', 1, 1, 1, 1, 0, 'quote')" # no trades
bars G1 1h quote '2024-03-07 15:00+00' '2024-03-07 16:00+00' '2024-03-07 17:00+00'
bars G1 30m ddowell-individual '2024-03-07 15:30+00'
bars G2 30m ddowell-individual '2024-03-07 15:30+00' '2024-03-07 16:30+00'
bars G1 1d quote '2024-03-07 00:00+00' '2024-03-08 00:00+00' '2024-03-09 00:00+00' '2024-03-20 00:00+00'
bars G1 1d ddowell-individual '2024-03-07 06:00+00' '2024-03-20 05:00+00' # the 20th: after the clocks change, and past the range's end
bars G2 1d ddowell-individual '2024-03-07 06:00+00' '2024-03-08 06:00+00'
for want in "5m 2 candle_backfill_gaps" "1h 1 candle_backfill_gaps_1h" "1d 1 candle_backfill_gaps_1d"; do
  read -r freq n view <<<"$want"
  for from in 2024-03-01 2024-03-08; do # the second starts inside the gaps
    query="$(python3 "$(dirname "$0")/gaps-panel-sql.py" G1 "$freq" "${from}T00:00:00Z" 2024-03-20T00:00:00Z)"
    panel="$(sql "SELECT coalesce(string_agg(\"Time\"::text, ' ' ORDER BY \"Time\"), '') FROM ($query) p")"
    views="$(sql "SELECT coalesce(string_agg(time::text, ' ' ORDER BY time), '') FROM $view WHERE symbol = 'G1' AND time BETWEEN '${from}T00:00:00Z' AND '2024-03-20T00:00:00Z'")"
    [ "$panel" = "$views" ] || fail "gaps panel $freq from $from: '$panel', the view has '$views'"
    [ "$from" != 2024-03-01 ] || [ "$(sql "SELECT count(*) FROM ($query) p")" = "$n" ] || fail "gaps panel $freq: '$panel', not $n gaps"
  done
done
sql "DELETE FROM candles WHERE symbol IN ('G1', 'G2')"

echo "== the NYSE's closures are a table go-notify's two logins read and neither writes (040)"
closed() { sql "SET ROLE ${2:-notify}; SELECT count(*) FROM nyse_closures WHERE closed_on = '$1'"; }
for role in notify monthly_report; do
  [ "$(closed 2026-12-25 "$role")" = 1 ] || fail "040: $role does not see Christmas 2026 as a closure"
  [ "$(closed 2026-12-28 "$role")" = 0 ] || fail "040: an ordinary Monday is a closure"
  [ "$(closed 2026-12-24 "$role")" = 0 ] || fail "040: a half day is a closure"
  [ "$(sql "SELECT has_table_privilege('$role', 'nyse_closures', 'INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "040: $role can write the closures"
done
# 020's default privileges would give marketstore writes on a new table; 040 takes them back.
[ "$(sql "SELECT has_table_privilege('marketstore', 'nyse_closures', 'INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] ||
  fail "040: marketstore can write the closures"
echo "== 040 refuses a calendar table an application role made"
sql "DROP VIEW price_series_stopped; DROP TABLE nyse_closures" # 078's view reads it, so 078 runs again too
sql "SET ROLE papertrader; CREATE TABLE public.nyse_closures (closed_on date PRIMARY KEY)"
sql "DELETE FROM migrations.schema_migrations WHERE name IN ('040_nyse_closures.sql', '078_price_gaps.sql')"
if out="$(migrate 2>&1)"; then fail "040 adopted papertrader's table: $out"; fi
grep -q 'is not a table this migration made' <<<"$out" || fail "040 failed for another reason: $out"
sql "DROP TABLE nyse_closures"
out="$(migrate 2>&1)" || fail "040 did not apply again: $out"

echo "== go-market-store's login reads which migrations have run, and nothing else in that schema; no other login does (042)"
all042="$(sql "SELECT string_agg(name, ',' ORDER BY name COLLATE \"C\") FROM migrations.schema_migrations")"
# As the PreSync Job of k8s/apps/schwab/go-market-store asks.
[ "$(sql "SET ROLE marketstore; SELECT name FROM migrations.schema_migrations" | LC_ALL=C sort | paste -sd , -)" = "$all042" ] ||
  fail "042: marketstore does not see every applied migration"
for stmt in "SELECT checksum FROM migrations.schema_migrations" "SELECT applied_at FROM migrations.schema_migrations" \
  "SELECT * FROM migrations.schema_migrations" \
  "INSERT INTO migrations.schema_migrations (name, checksum) VALUES ('999_x.sql', 'y')" \
  "UPDATE migrations.schema_migrations SET name = name" "DELETE FROM migrations.schema_migrations" \
  "TRUNCATE migrations.schema_migrations" "CREATE TABLE migrations.x (i int)"; do
  if out="$(sql "SET ROLE marketstore; $stmt" 2>&1)"; then fail "042: marketstore could run: $stmt"; fi
  grep -q 'permission denied' <<<"$out" || fail "042: marketstore was refused '$stmt' for another reason: $out"
done
[ "$(sql "SELECT has_function_privilege('marketstore', 'migrations.create_restricted_schema(name, name, name[], name[])', 'EXECUTE')")" = f ] ||
  fail "042: marketstore may create a restricted schema"
# Every other login the Cluster manages (here they are made NOLOGIN, so the chart is asked).
others042="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
c = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "Cluster"][0]
print(*sorted(r["name"] for r in c["spec"]["managed"]["roles"] if r.get("login") and r["name"] != "marketstore"))')"
[ "$(wc -w <<<"$others042" | tr -d ' ')" -ge 9 ] || fail "042: only these other logins were found: $others042"
for role in $others042; do
  if out="$(sql "SET ROLE $role; SELECT name FROM migrations.schema_migrations" 2>&1)"; then fail "042: $role can read the ledger"; fi
  grep -q 'permission denied' <<<"$out" || fail "042: $role was refused for another reason: $out"
done
# The only thing in the schema that is not the superuser's alone is that one column.
[ "$(sql "SELECT coalesce(string_agg(DISTINCT c.relname || coalesce('.' || a.attname, ''), ','), '') FROM pg_class c
          LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attacl IS NOT NULL
          WHERE c.relnamespace = 'migrations'::regnamespace AND (a.attname IS NOT NULL
            OR EXISTS (SELECT FROM aclexplode(c.relacl) x WHERE x.grantee <> c.relowner))")" = schema_migrations.name ] ||
  fail "042: something else in schema migrations is granted"
echo "== 042 can run again, and the Job still records a migration"
sql "DELETE FROM migrations.schema_migrations WHERE name = '042_read_applied_migrations.sql'"
if [ "$(sql "SET ROLE marketstore; SELECT count(*) FROM migrations.schema_migrations WHERE name = '042_read_applied_migrations.sql'")" != 0 ]; then
  fail "042: marketstore sees a migration that is not recorded"
fi
out="$(migrate 2>&1)" || fail "042 did not apply again: $out"
[ "$(sql "SET ROLE marketstore; SELECT count(*) FROM migrations.schema_migrations")" = "$all" ] || fail "042: marketstore does not see it after the second run"

echo "== a day's Schwab fundamentals: the store adds rows and changes none, the feed reads them (043)"
inst043() { sql "SET ROLE ${1}; $2"; }
row043="INSERT INTO public.instrument_snapshots (source, symbol, snapshot_date, observed_at, received_at, market_cap, raw)"
inst043 marketstore "$row043 VALUES ('t', 'BRK.B', '2026-12-22', now(), now(), 1.5e12, '{\"a\": 1}')" >/dev/null || fail "043: the store cannot add a row"
inst043 marketstore "$row043 VALUES ('t', 'BRK.B', '2026-12-22', now(), now(), 2, '{}') ON CONFLICT (source, symbol, snapshot_date) DO NOTHING" >/dev/null ||
  fail "043: a repeat is an error"
for write in "UPDATE public.instrument_snapshots SET market_cap = 0" "DELETE FROM public.instrument_snapshots" "TRUNCATE public.instrument_snapshots"; do
  if out="$(inst043 marketstore "$write" 2>&1)"; then fail "043: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "043: $write failed for another reason: $out"
done
[ "$(sql "SET ROLE pricereader; SELECT symbol || ' ' || market_cap FROM public.instrument_snapshots WHERE snapshot_date = '2026-12-22' AND source = 't'")" = "BRK.B 1500000000000" ] ||
  fail "043: the feed's login does not read the first row of the day"
[ "$(sql "SELECT has_table_privilege('pricereader', 'instrument_snapshots', 'INSERT, UPDATE, DELETE, TRUNCATE')")" = f ] || fail "043: pricereader can write"
[ -z "$(sql "SELECT attname FROM pg_attribute WHERE attrelid = 'public.instrument_snapshots'::regclass AND attnum > 0 AND NOT attisdropped
             AND col_description(attrelid, attnum) IS NULL")" ] || fail "043: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '043_instrument_snapshots.sql'"
out="$(migrate 2>&1)" || fail "043 re-run: $out"
[ "$(sql "SELECT count(*) FROM public.instrument_snapshots")" = 1 ] || fail "043 re-run changed the rows"
echo "== 043 refuses a table an application role made"
sql "DROP TABLE public.instrument_snapshots"
sql "SET ROLE papertrader; CREATE TABLE public.instrument_snapshots (symbol text)"
sql "DELETE FROM migrations.schema_migrations WHERE name = '043_instrument_snapshots.sql'"
if out="$(migrate 2>&1)"; then fail "043 adopted papertrader's table: $out"; fi
grep -q 'refusing to adopt relations' <<<"$out" || fail "043 failed for another reason: $out"
sql "DROP TABLE public.instrument_snapshots"
echo "== 043 refuses a table without the key the store's insert names"
sql "CREATE TABLE public.instrument_snapshots (source text, symbol text, snapshot_date date, PRIMARY KEY (symbol, source, snapshot_date))"
if out="$(migrate 2>&1)"; then fail "043 took a table with another key: $out"; fi
grep -q 'without the primary key' <<<"$out" || fail "043 failed for another reason: $out"
sql "DROP TABLE public.instrument_snapshots"
out="$(migrate 2>&1)" || fail "043 did not apply again: $out"

echo "== which companies issue Schedule K-1s: three columns on the listing rows and their view (045)"
run045="$(sql "SELECT gen_random_uuid()")"
sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$run045', '2091-04-14', 'loading')"
row045() { # row045 SOURCE SYMBOL STATUS BASIS ACCESSION, each of the last three as SQL
  sql "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, security_class, k1_status, k1_basis, k1_accession, raw, received_at)
       VALUES ('$run045', '2091-04-14', '$1', '$2', 'other', $3, $4, $5, '{}', now())"
}
# Each fact go-event-feed sends. go-market-store holds a copy of the check and compares that with its own list.
while read -r source symbol status basis accession; do
  row045 "$source" "$symbol" "$status" "$basis" "$accession" || fail "045: $source $status/$basis was refused"
done <<'EOS'
sec_company_tickers Sissuer 'issuer' 'report' '0-1'
sec_company_tickers Scorporation 'corporation' 'report' '0-1'
sec_company_tickers Sreviewed 'corporation' 'reviewed' '0-1'
sec_company_tickers Sreviewed2 'corporation' 'reviewed' NULL
sec_company_tickers Ssilent 'undecided' 'silent' '0-1'
sec_company_tickers Sunclear 'undecided' 'unclear' '0-1'
sec_company_tickers Snoreport 'undecided' 'no_report' NULL
sec_company_tickers Snotread 'undecided' 'not_read' NULL
sec_company_tickers Snone 'none' 'no_sign' NULL
sec_company_tickers SNULL NULL NULL NULL
otherlisted Xcandidate 'candidate' 'name' NULL
otherlisted Xnone 'none' 'no_sign' NULL
EOS
while read -r source status basis accession; do
  if out="$(row045 "$source" BAD "$status" "$basis" "$accession" 2>&1)"; then fail "045: $source $status/$basis/$accession was stored"; fi
  grep -q listing_snapshots_k1_status_check <<<"$out" || fail "045: wrong refusal of $source $status/$basis: $out"
done <<'EOS'
sec_company_tickers 'candidate' 'name' NULL
sec_company_tickers 'maybe' 'report' '0-1'
sec_company_tickers 'corporation' 'not_read' NULL
sec_company_tickers 'corporation' 'report' NULL
sec_company_tickers 'corporation' 'report' ''
sec_company_tickers 'undecided' 'unclear' NULL
sec_company_tickers 'issuer' NULL NULL
sec_company_tickers NULL 'report' '0-1'
otherlisted 'issuer' 'report' '0-1'
nasdaqlisted 'corporation' 'report' '0-1'
EOS
have045() { sql "SELECT string_agg(symbol || ' ' || coalesce(k1_status, '-'), ', ' ORDER BY symbol) FROM ${1:-listing_snapshots} WHERE snapshot_date = '2091-04-14'"; }
want045="SNULL -, Scorporation corporation, Sissuer issuer, Snone none, Snoreport undecided, Snotread undecided, Sreviewed corporation, Sreviewed2 corporation, Ssilent undecided, Sunclear undecided, Xcandidate candidate, Xnone none"
[ "$(sql "SELECT count(*) FROM listing_snapshots WHERE run_id = '$run045'")" = 12 ] || fail "045: rows stored"
sql "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
     VALUES ('$run045', '2091-04-14', '{\"sec_company_tickers\": 10, \"otherlisted\": 2}', 'complete', now())"
[ "$(sql "SELECT string_agg(symbol || ' ' || coalesce(k1_status, '-'), ', ' ORDER BY symbol COLLATE \"C\") FROM listing_snapshots_latest WHERE snapshot_date = '2091-04-14'")" = "$want045" ] || fail "045: the view gives $(have045 listing_snapshots_latest)"
sql "DELETE FROM migrations.schema_migrations WHERE name = '045_k1_issuers.sql'"
before045="$(have045)"
out="$(migrate 2>&1)" || fail "045 re-run: $out"
[ "$(have045)" = "$before045" ] || fail "045 re-run changed the rows"
[ "$(sql "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.listing_snapshots'::regclass AND conname = 'listing_snapshots_k1_status_check'")" = 1 ] || fail "045: the check is not there once"
sql "SET listing.allow_delete = on; DELETE FROM listing_snapshot_runs WHERE run_id = '$run045'; DELETE FROM listing_snapshots WHERE run_id = '$run045'"

echo "== a practice ranking is stored whole, by its own login, and never changed (046)"
pr="practice_ranking_lists practice_ranking_models practice_ranking_runs practice_ranking_scores"
[ "$(reads practice_ranking_writer SELECT)" = "$pr" ] || fail "046: practice_ranking_writer reads $(reads practice_ranking_writer SELECT)"
[ "$(reads practice_ranking_writer INSERT)" = "$pr" ] || fail "046: practice_ranking_writer inserts into $(reads practice_ranking_writer INSERT)"
[ "$(reads practice_ranking_writer 'UPDATE, DELETE, TRUNCATE')" = "" ] || fail "046: practice_ranking_writer can change something"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'practice_ranking_writer'")" = 0 ] || fail "046: practice_ranking_writer is a member of a role"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('practice_ranking_writer', oid, 'CREATE')")" = 0 ] || fail "046: practice_ranking_writer can create in a schema"
[ "$(reads practice_ranking_checker SELECT)" = "$pr security_id_runs security_symbols" ] || fail "046: practice_ranking_checker reads $(reads practice_ranking_checker SELECT)"
[ "$(reads practice_ranking_checker 'INSERT, UPDATE, DELETE, TRUNCATE')" = "" ] || fail "046: practice_ranking_checker can write"
[ "$(sql "SELECT rolcanlogin OR rolsuper OR EXISTS (SELECT FROM pg_auth_members m WHERE m.member = r.oid) FROM pg_roles r WHERE rolname = 'practice_ranking_checker'")" = f ] ||
  fail "046: practice_ranking_checker can log in, is a superuser or is a member of a role"
# The main Grafana reads them; no other login does, the private Grafana's and the store's included.
who046="$(sql "SELECT string_agg(DISTINCT r.rolname, ' ' ORDER BY r.rolname) FROM pg_roles r CROSS JOIN unnest(string_to_array('$pr', ' ')) t
  WHERE NOT r.rolsuper AND r.rolname !~ '^pg_' AND has_table_privilege(r.oid, 'public.' || t, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE')")"
[ "$who046" = "grafana practice_ranking_checker practice_ranking_writer" ] || fail "046: the tables are reached by $who046"
[ "$(sql "SELECT bool_or(has_table_privilege('grafana', 'public.' || t, 'INSERT, UPDATE, DELETE, TRUNCATE')) FROM unnest(string_to_array('$pr', ' ')) t")" = f ] || fail "046: grafana can write"
run046() { # id lists models [ids_as_of] [tags] [subscriptions] [stored_at]
  echo "INSERT INTO practice_ranking_runs (run_id, session, made_at, code_sha, lists, models, ids_as_of, vendor_tags, subscription_ids, document, document_sha256, stored_at)
    VALUES ('$1', '2099-01-05', now(), 'c0de', $2, $3, ${4:-NULL}, ${5:-ARRAY['free:schwab']}, ${6:-ARRAY[]::text[]}, '{\"kind\": \"preview\", \"practice\": true}', sha256('$1'), ${7:-now()})"
}
list046() { echo "INSERT INTO practice_ranking_lists (run_id, list_no, list_id, names) VALUES ('$1', $2, 'l$2', $3)"; }
model046() { # id place list_no [stock_list]
  echo "INSERT INTO practice_ranking_models (run_id, place, file, mix, model_id, model, price_basis, list_no, names, stock_list)
    VALUES ('$1', $2, 'f$2', false, 'f$2', 'elastic_net', '{split}', $3, '{AAA}', ${4:-NULL})"
}
score046() { echo "INSERT INTO practice_ranking_scores (run_id, list_no, rank, symbol, score, security_id) VALUES ('$1', $2, $3, '$4', ${5:-0.5}, ${6:-NULL})"; }
pw046() { sql "SET ROLE practice_ranking_writer; BEGIN; $1; COMMIT"; }
bad046() { # what, expected text, statements
  if out="$(pw046 "$3" 2>&1)"; then fail "046: took $1"; fi
  grep -q "$2" <<<"$out" || fail "046: $1 refused for another reason: $out"
}
P1=46000000-0000-0000-0000-000000000001 P2=46000000-0000-0000-0000-000000000002
whole046="$(run046 $P1 1 1); $(list046 $P1 1 2); $(model046 $P1 1 1); $(score046 $P1 1 1 AAA); $(score046 $P1 1 2 BBB)"
pw046 "$whole046" || fail "046: a whole run was refused"
start046="$(run046 $P2 1 1); $(list046 $P2 1 2); $(model046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a list one name short" "another number of names" "$start046"
bad046 "a list one name long" "place 3 of 2" "$start046; $(score046 $P2 1 2 BBB); $(score046 $P2 1 3 CCC)"
bad046 "a name added once the whole was checked" "place 3 of 2" "$start046; $(score046 $P2 1 2 BBB); SET CONSTRAINTS ALL IMMEDIATE; $(score046 $P2 1 3 CCC)"
bad046 "a score before its list, in one statement" "a list that is not there" "$(run046 $P2 1 1); WITH l AS ($(list046 $P2 1 1)) $(score046 $P2 1 1 AAA)"
bad046 "a list with a place left out" "another number of names" "$(run046 $P2 1 1); $(list046 $P2 1 2); $(model046 $P2 1 1); $(score046 $P2 1 2 AAA)"
bad046 "a list of no model" "a list that no model ranked" "$(run046 $P2 1 0); $(list046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a run without its model" "another number of lists or models" "$(run046 $P2 1 1); $(list046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a second list of one" "place 2 of 1" "$(run046 $P2 1 1); $(list046 $P2 1 1); $(list046 $P2 2 1)"
bad046 "a score of a list that is not there" "a list that is not there" "$(run046 $P2 1 1); $(score046 $P2 1 1 AAA)"
bad046 "a row for a run already stored" "in the transaction that inserted it" "$(score046 $P1 1 2 CCC)"
bad046 "a licensed row's run" "practice_ranking_runs_free" "$(run046 $P2 0 0 NULL "ARRAY['licensed:acme']" "ARRAY['acme/1']")"
bad046 "a time of its own" "own time" "$(run046 $P2 0 0 NULL '' '' "'2020-01-01'")"
bad046 "a score that is no number" "violates check constraint" "$start046; $(score046 $P2 1 2 BBB "'NaN'")"
bad046 "ids of a listing that was not read" "was not read" "$(run046 $P2 0 0 "'2199-01-01'")"
some_id="$(sql "SELECT min(security_id) FROM securities")" read046="$(sql "SELECT max(snapshot_date) FROM security_id_runs WHERE NOT skipped")"
bad046 "an id with no day" "did not have on no day" "$start046; $(score046 $P2 1 2 BBB 0.4 "$some_id")"
bad046 "an id its symbol did not have" "did not have on" "$(run046 $P2 1 1 "'$read046'"); $(list046 $P2 1 1); $(model046 $P2 1 1); $(score046 $P2 1 1 NOSUCH46 0.5 "$some_id")"
bad046 "a run whose document is no preview" "violates check constraint" "$(run046 $P2 0 0 | sed 's/{"kind": "preview", "practice": true}/{}/')"
# Two runs on two listing days: one company renamed, one symbol handed to another company, one name gone and one new.
P3=46000000-0000-0000-0000-000000000003 P4=46000000-0000-0000-0000-000000000004
sql "INSERT INTO security_id_runs (snapshot_date, run_id, listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous)
     SELECT d, gen_random_uuid(), 3, 0, 0, 0, 0, 0, 0, 0 FROM unnest(ARRAY[DATE '2091-01-01', DATE '2091-01-02']) d"
made046() { sql "INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for) VALUES ('$1', 'common', '2091-01-01', gen_random_uuid(), 'new_symbol') RETURNING security_id"; }
named046() { sql "INSERT INTO security_symbols (security_id, source, symbol, valid_from, valid_to) VALUES ($1, 'schwab', '$2', '$3', $4)"; }
r46="$(made046 R)" s46="$(made046 S)" t46="$(made046 T)" u46="$(made046 U)"
named046 "$r46" RENA 2091-01-01 "'2091-01-01'"
named046 "$r46" RENB 2091-01-02 NULL
named046 "$s46" STAY 2091-01-01 NULL
named046 "$t46" HAND 2091-01-01 "'2091-01-01'"
named046 "$u46" HAND 2091-01-02 NULL
pw046 "$(run046 $P3 1 1 "'2091-01-01'"); $(list046 $P3 1 4); $(model046 $P3 1 1 "'2091-01-01'"); $(score046 $P3 1 1 RENA 4 "$r46"); $(score046 $P3 1 2 STAY 3 "$s46"); $(score046 $P3 1 3 LEFT 2); $(score046 $P3 1 4 HAND 1 "$t46")" ||
  fail "046: a run with its symbols' own ids was refused"
pw046 "$(run046 $P4 1 1 "'2091-01-02'"); $(list046 $P4 1 4); $(model046 $P4 1 1 "'2091-01-02'"); $(score046 $P4 1 1 STAY 4 "$s46"); $(score046 $P4 1 2 RENB 3 "$r46"); $(score046 $P4 1 3 JOIN 2); $(score046 $P4 1 4 HAND 1 "$u46")" ||
  fail "046: the later run with its symbols' own ids was refused"
bad046 "an id of the day before" "did not have on 2091-01-02" "$(run046 $P2 1 1 "'2091-01-02'"); $(list046 $P2 1 1); $(model046 $P2 1 1 "'2091-01-02'"); $(score046 $P2 1 1 HAND 1 "$t46")"
bad046 "an id left out" "leaves out the security id its symbol had on 2091-01-02" "$(run046 $P2 1 1 "'2091-01-02'"); $(list046 $P2 1 2); $(model046 $P2 1 1 "'2091-01-02'"); $(score046 $P2 1 1 STAY 1 "$s46"); $(score046 $P2 1 2 HAND 1)"
bad046 "ids of another day than the list's" "ranked from another day's stock list" "$(run046 $P2 1 1 "'2091-01-02'"); $(list046 $P2 1 1); $(model046 $P2 1 1 "'2091-01-01'"); $(score046 $P2 1 1 HAND 1 "$u46")"
moved046="$(sql "SELECT concat_ws(' ', in_both, rank_correlation, kept_top_10, joined, gone) FROM practice_ranking_change('$P3', '$P4')")"
[ "$moved046" = "2 -1 2 {JOIN,HAND} {LEFT,HAND}" ] || fail "046: the change between two runs reads as $moved046"
for write in "UPDATE practice_ranking_runs SET image = 'x'" "DELETE FROM practice_ranking_scores" "TRUNCATE practice_ranking_runs CASCADE"; do
  if out="$(sql "$write" 2>&1)"; then fail "046: the owner may run: $write"; fi
  grep -q 'insert-only' <<<"$out" || fail "046: $write failed for another reason: $out"
done
[ "$(sql "SET ROLE grafana; SELECT files || ARRAY[in_both::text, kept_top_10::text, rank_correlation::text] FROM practice_ranking_change('$P1', '$P1')")" = "{f1,2,2,1}" ] ||
  fail "046: grafana's comparison: $(sql "SET ROLE grafana; SELECT * FROM practice_ranking_change('$P1', '$P1')")"
[ "$(sql "SELECT count(*) FROM pg_constraint WHERE contype = 'f' AND ((conrelid::regclass::text LIKE 'practice%' AND confrelid::regclass::text LIKE 'forward%')
  OR (conrelid::regclass::text LIKE 'forward%' AND confrelid::regclass::text LIKE 'practice%'))")" = 0 ] || fail "046: a key joins the practice rankings and the forward log"
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid::regclass::text = ANY (string_to_array('$pr', ' ')) AND attnum > 0
             AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "046: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '046_practice_rankings.sql'"
out="$(migrate 2>&1)" || fail "046 re-run: $out"
[ "$(sql "SELECT (SELECT count(*) FROM practice_ranking_runs) || ' ' || (SELECT count(*) FROM practice_ranking_scores)")" = "3 10" ] || fail "046 re-run changed the rows"
# A checker role that something can become is refused, and so is its function with a grant of its own.
for given in "GRANT practice_ranking_checker TO marketstore|REVOKE practice_ranking_checker FROM marketstore|has a power or a membership" \
  "GRANT EXECUTE ON FUNCTION practice_ranking_whole() TO marketstore|REVOKE EXECUTE ON FUNCTION practice_ranking_whole() FROM marketstore|is granted to, another role"; do
  IFS='|' read -r do046 undo046 why046 <<<"$given"
  sql "$do046"
  sql "DELETE FROM migrations.schema_migrations WHERE name = '046_practice_rankings.sql'"
  if out="$(migrate 2>&1)"; then fail "046 ran after: $do046"; fi
  grep -q "$why046" <<<"$out" || fail "046 refused for another reason after $do046: $out"
  sql "$undo046"
done
out="$(migrate 2>&1)" || fail "046 did not apply again: $out"

echo "== statement values: the store appends, a reader gets each value from when it was public (047)"
st047() { sql "SET ROLE marketstore; $1"; }
st047 "INSERT INTO statement_fetches (fetch_id, source, files, received_at) VALUES
         ('00000000-0000-8000-8000-000000000471', 'bulk', '[]', '2026-01-05 12:00+00'),
         ('00000000-0000-8000-8000-000000000472', 'filer', '[]', '2026-02-05 12:00+00');
       INSERT INTO statement_concepts (taxonomy, concept) VALUES ('us-gaap', 'Assets');
       INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no) VALUES
         (47, 4725000001, '10-Q', '2025-01-31', '2025-01-31 22:30+00', '{}', 1),   -- Friday 5:30 PM New York: public then
         (47, 4725000002, '10-Q', '2025-02-03', '2025-01-31 22:30:01+00', '{}', 1), -- a second later: Monday's open
         (47, 4725000003, '10-Q', '2025-01-31', '2025-01-31 23:00+00', '{}', 1),   -- late, filing date not moved: a week later
         (47, 4725000004, '10-Q', '2025-07-07', '2025-07-03 22:00+00', '{}', 1)    -- before a holiday weekend, in summer time
      " >/dev/null || fail "047: the store cannot add rows"
val047() { # val047 ACCESSION PERIOD_END FETCH_NO VALUE REVISED REMOVED
  st047 "INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
         SELECT 47, $1, concept_id, 'USD', '-infinity', '$2', 0, $3, $4, '2025-01-31', $5, $6 FROM statement_concepts WHERE concept = 'Assets'" >/dev/null
}
val047 4725000001 2024-12-31 1 10.50 false false && val047 4725000002 2024-12-31 1 11 false false &&
  val047 4725000003 2023-12-31 1 9 false false && val047 4725000004 2025-06-30 1 12 false false &&
  val047 4725000009 2025-06-30 1 99 false false && val047 4725000003 2023-12-31 2 NULL true true || fail "047: the store cannot add values"
known047() { sql "SET timezone = 'UTC'; SELECT coalesce(to_char(known_at, 'YYYY-MM-DD HH24:MI:SS'), 'never') FROM statement_facts WHERE cik = 47 AND accession = '$1' ORDER BY fetch_no DESC LIMIT 1"; }
[ "$(known047 0000000047-25-000001)" = "2025-01-31 22:30:00" ] || fail "047: a filing accepted by 5:30 PM is known $(known047 0000000047-25-000001)"
[ "$(known047 0000000047-25-000002)" = "2025-02-03 14:30:00" ] || fail "047: a later one is known $(known047 0000000047-25-000002)"
[ "$(known047 0000000047-25-000004)" = "2025-07-07 13:30:00" ] || fail "047: one before a holiday is known $(known047 0000000047-25-000004)"
[ "$(known047 0000000047-25-000009)" = never ] || fail "047: a filing with no acceptance time is known $(known047 0000000047-25-000009)"
[ "$(known047 0000000047-25-000003)" = "2026-02-05 12:00:00" ] || fail "047: a later version is known before its fetch: $(known047 0000000047-25-000003)"
[ "$(sql "SET timezone = 'UTC'; SELECT min(known_at) = '2025-02-07 14:30+00' FROM statement_facts WHERE cik = 47 AND accession = '0000000047-25-000003'")" = t ] ||
  fail "047: a late filing whose date did not move is not known a week later"
asof047() { sql "SET ROLE rig_reader; SELECT coalesce(string_agg(period_end || '=' || value, ' ' ORDER BY period_end), 'nothing') FROM statement_facts_as_of(47, '$1')"; }
[ "$(asof047 '2025-01-31 22:29:59+00')" = "nothing" ] || fail "047: known before it was accepted: $(asof047 '2025-01-31 22:29:59+00')"
[ "$(asof047 '2025-01-31 22:30+00')" = "2024-12-31=10.50" ] || fail "047: $(asof047 '2025-01-31 22:30+00')"
[ "$(asof047 '2025-02-03 14:30+00')" = "2024-12-31=11" ] || fail "047: the newer filing does not replace the value: $(asof047 '2025-02-03 14:30+00')"
[ "$(asof047 '2025-02-07 14:30+00')" = "2023-12-31=9 2024-12-31=11" ] || fail "047: $(asof047 '2025-02-07 14:30+00')"
[ "$(asof047 '2026-02-05 12:00+00')" = "2024-12-31=11 2025-06-30=12" ] || fail "047: a fact the SEC withdrew is still there, or an undated one appeared: $(asof047 '2026-02-05 12:00+00')"
# A load read before the live path's fetch and stored after it: the higher number is the older reading.
st047 "INSERT INTO statement_fetches (fetch_id, source, files, received_at) VALUES ('00000000-0000-8000-8000-000000000473', 'bulk', '[]', '2026-02-04 12:00+00')" >/dev/null &&
  val047 4725000004 2025-06-30 2 13 true false && val047 4725000004 2025-06-30 3 12.5 true false || fail "047: the store cannot add a third fetch"
[ "$(asof047 '2026-02-04 12:00+00')" = "2023-12-31=9 2024-12-31=11 2025-06-30=12.5" ] || fail "047: $(asof047 '2026-02-04 12:00+00')"
[ "$(asof047 '2026-02-05 12:00+00')" = "2024-12-31=11 2025-06-30=13" ] || fail "047: a version is ordered by its fetch's number, not its time: $(asof047 '2026-02-05 12:00+00')"
for write in "UPDATE statement_values SET value = 0" "DELETE FROM statement_values" "TRUNCATE statement_values" "DELETE FROM statement_filing_counts" \
  "UPDATE statement_submissions SET accepted_at = now()" "UPDATE statement_concepts SET concept = 'x'" "UPDATE statement_fetch_counts SET declared = 0"; do
  if out="$(st047 "$write" 2>&1)"; then fail "047: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "047: $write failed for another reason: $out"
done
st047 "UPDATE statement_concepts SET label = 'Assets', description = 'x' WHERE concept = 'Assets'" >/dev/null || fail "047: the store cannot describe a concept"
for words in "label = 'Other'" "description = NULL"; do
  if out="$(st047 "UPDATE statement_concepts SET $words WHERE concept = 'Assets'" 2>&1)"; then fail "047: a concept's words were replaced: $words"; fi
  grep -q 'already has its words' <<<"$out" || fail "047: $words refused for another reason: $out"
done
# A late filing with an unmoved date is known after every closure that could follow it: in 2020 the SEC was
# closed from Thursday December 24 to Sunday the 27th.
late047() { sql "INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no) VALUES (48, $1, '10-K', '$2', '$2 23:00+00', '{}', 1);
  INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
    SELECT 48, $1, concept_id, 'USD', '-infinity', '2024-12-31', 0, 1, 1, '$2', false, false FROM statement_concepts WHERE concept = 'Assets';
  SELECT to_char(known_at AT TIME ZONE 'America/New_York', 'YYYY-MM-DD HH24:MI') FROM statement_facts WHERE cik = 48 AND accession LIKE '%' || lpad('$1', 6, '0')"; }
n=0
for days in "2020-12-23 2020-12-30" "2025-07-03 2025-07-10" "2025-06-28 2025-07-05"; do
  n=$((n + 1))
  got="$(late047 "$n" "${days% *}")"
  [ "$got" = "${days#* } 09:30" ] || fail "047: accepted late on ${days% *}, known $got"
done
# A recent filing's acceptance time may be New York time marked as UTC: it counts from the later reading, or from
# when it had been read. An older one is UTC.
st047 "INSERT INTO statement_fetches (fetch_id, source, files, received_at) VALUES ('00000000-0000-8000-8000-000000000474', 'filer', '[]', '2026-03-02 22:00+00')" >/dev/null
clock047() { sql "SET timezone = 'UTC';
  INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no)
    SELECT 49, $1, '10-Q', '$2', '$3+00', '{}', fetch_no FROM statement_fetches WHERE fetch_id = '00000000-0000-8000-8000-000000000474';
  INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
    SELECT 49, $1, concept_id, 'USD', '-infinity', '2025-12-31', 0, fetch_no, 1, '$2', false, false FROM statement_concepts, statement_fetches
    WHERE concept = 'Assets' AND fetch_id = '00000000-0000-8000-8000-000000000474';
  SELECT to_char(known_at, 'YYYY-MM-DD HH24:MI') FROM statement_facts WHERE cik = 49 AND accession LIKE '%' || lpad('$1', 6, '0')"; }
n=0
while IFS='|' read -r filed accepted known; do
  n=$((n + 1))
  got="$(clock047 "$n" "$filed" "$accepted" </dev/null)"
  [ "$got" = "$known" ] || fail "047: accepted $accepted, known $got, not $known"
done <<'CASES'
2026-03-02|2026-03-02 21:30|2026-03-02 22:00
2026-02-02|2026-02-02 16:30|2026-02-02 21:30
2026-02-03|2026-02-02 22:31|2026-02-03 14:30
2026-02-03|2026-02-02 18:00|2026-02-03 14:30
2025-10-01|2025-10-01 16:30|2025-10-01 16:30
2025-10-02|2025-10-01 18:00|2025-10-02 13:30
CASES
if out="$(st047 "INSERT INTO statement_fetch_counts (fetch_no, cik, whole, filings, declared, stored, unchanged, removed) VALUES (1, 47, true, 1, 5, 4, 0, 0)" 2>&1)"; then
  fail "047: a filer one fact short was taken as whole"
fi
[ "$(sql "SELECT has_column_privilege('pricereader', 'securities', 'cik', 'SELECT')::text || has_column_privilege('pricereader', 'securities', 'security_id', 'SELECT')
          || has_table_privilege('pricereader', 'statement_fetch_counts', 'SELECT') || has_table_privilege('pricereader', 'statement_fetch_counts', 'INSERT, UPDATE, DELETE')")" = truefalsetruefalse ] ||
  fail "047: pricereader's rights"
[ "$(sql "SELECT has_table_privilege('rig_reader', 'statement_facts', 'SELECT')::text || has_table_privilege('rig_reader', 'statement_values', 'SELECT')")" = truefalse ] ||
  fail "047: the rig reads something else than the view"
[ -z "$(sql "SELECT c.relname || '.' || a.attname FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid
             WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'v') AND c.relname LIKE 'statement\_%' AND a.attnum > 0 AND NOT a.attisdropped
             AND col_description(a.attrelid, a.attnum) IS NULL")" ] || fail "047: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '047_statement_values.sql'"
out="$(migrate 2>&1)" || fail "047 re-run: $out"
[ "$(sql "SELECT count(*) FROM statement_values WHERE cik = 47")" = 8 ] || fail "047 re-run changed the rows"

echo "== two reports stored under Entergy Arkansas go, and nothing else does (051)"
report051() { sql "INSERT INTO statement_submissions (cik, accession, form, filing_date, accepted_at, raw, first_fetch_no) VALUES ($1, $2, '10-Q', '2026-07-31', '2026-07-31 12:00+00', '{}', 1);
  INSERT INTO statement_values (cik, accession, concept_id, unit, period_start, period_end, seq, fetch_no, value, filed, revised, removed)
    SELECT $1, $2, concept_id, 'USD', '-infinity', d::date, 0, 1, $3, '2026-07-31', false, false FROM statement_concepts, unnest(ARRAY['2025-06-30', '2026-06-30']) d WHERE concept = 'Assets';
  INSERT INTO statement_filing_counts (fetch_no, cik, accession, facts, stored, unchanged, removed) VALUES (1, $1, $2, 2, 2, 0, 0)" >/dev/null; }
again051() {
  sql "DELETE FROM migrations.schema_migrations WHERE name = '051_entergy_arkansas_reports.sql'" >/dev/null
  migrate 2>&1
}
rows051() { sql "SELECT (SELECT count(*) FROM statement_values WHERE cik = $1) || ' ' || (SELECT count(*) FROM statement_submissions WHERE cik = $1)
  || ' ' || (SELECT count(*) FROM statement_filing_counts WHERE cik = $1) || ' ' || (SELECT count(*) FROM statement_fetch_counts WHERE cik = $1)"; }
all051="$(sql "SELECT count(*) FROM statement_values")"
report051 7323 6598426000283 5
report051 7323 6598426000325 6
report051 65984 6598426000283 5
sql "INSERT INTO statement_fetch_counts (fetch_no, cik, whole, filings, declared, stored, unchanged, removed) VALUES (1, 7323, true, 2, 4, 4, 0, 0)"
if out="$(again051)"; then fail "051: deleted a report its owner does not hold"; fi
grep -q 'does not hold 2 of the 4 values' <<<"$out" || fail "051: $out"
report051 65984 6598426000325 7
if out="$(again051)"; then fail "051: deleted a report whose values its owner does not hold"; fi
sql "UPDATE statement_values SET value = 6 WHERE cik = 65984 AND accession = 6598426000325"
# The parent's copy withdrawn later, then one that was another value first: neither is what a reader had.
sql "INSERT INTO statement_values SELECT cik, accession, concept_id, unit, period_start, period_end, seq, 2, NULL, fy, fp, form, filed, frame, true, true FROM statement_values WHERE cik = 65984 AND accession = 6598426000325"
if out="$(again051)"; then fail "051: deleted a report its owner no longer holds"; fi
sql "UPDATE statement_values SET value = 9 WHERE cik = 65984 AND accession = 6598426000325 AND fetch_no = 1;
     UPDATE statement_values SET value = 6, removed = false WHERE cik = 65984 AND accession = 6598426000325 AND fetch_no = 2"
if out="$(again051)"; then fail "051: deleted a report its owner first held with other values"; fi
sql "DELETE FROM statement_values WHERE cik = 65984 AND accession = 6598426000325 AND fetch_no = 2; UPDATE statement_values SET value = 6 WHERE cik = 65984 AND accession = 6598426000325"
report051 7323 732326000001 1
if out="$(again051)"; then fail "051: deleted beside a report of the company's own"; fi
grep -q 'holds other reports than the two' <<<"$out" || fail "051: $out"
[ "$(rows051 7323)" = "6 3 3 1" ] || fail "051: a refused run changed rows: $(rows051 7323)"
sql "DELETE FROM statement_values WHERE accession = 732326000001; DELETE FROM statement_submissions WHERE accession = 732326000001; DELETE FROM statement_filing_counts WHERE accession = 732326000001"
sql "SELECT compress_chunk(c, if_not_compressed => true) FROM show_chunks('public.statement_values') c" >/dev/null
for run in first second; do
  out="$(again051)" || fail "051, $run run: $out"
  [ "$(rows051 7323)" = "0 0 0 0" ] && [ "$(rows051 65984)" = "4 2 2 0" ] && [ "$(sql "SELECT count(*) FROM statement_values")" = "$((all051 + 4))" ] ||
    fail "051, $run run: the subsidiary has $(rows051 7323), the parent $(rows051 65984)"
done

echo "== the report stored under Blackstone's feeder goes, and nothing else does (053)"
again053() {
  sql "DELETE FROM migrations.schema_migrations WHERE name = '053_blackstone_infrastructure_report.sql'" >/dev/null
  migrate 2>&1
}
all053="$(sql "SELECT count(*) FROM statement_values")"
report051 2050229 203077226000017 5
report051 2030772 203077226000008 4
sql "INSERT INTO statement_fetch_counts (fetch_no, cik, whole, filings, declared, stored, unchanged, removed) VALUES (1, 2050229, true, 1, 2, 2, 0, 0)"
if out="$(again053)"; then fail "053: deleted a report its owner does not hold"; fi
grep -q 'does not hold 2 of the 2 values' <<<"$out" || fail "053: $out"
report051 2030772 203077226000017 5
sql "DELETE FROM statement_submissions WHERE cik = 2030772 AND accession = 203077226000017"
if out="$(again053)"; then fail "053: deleted the only copy with an acceptance time"; fi
grep -q 'without an acceptance time' <<<"$out" || fail "053: $out"
sql "INSERT INTO statement_submissions SELECT 2030772, s.accession, s.form, s.filing_date, s.report_date, s.accepted_at, s.raw, s.first_fetch_no FROM statement_submissions s WHERE s.cik = 2050229 AND s.accession = 203077226000017"
report051 2050229 205022926000001 1
if out="$(again053)"; then fail "053: deleted beside a report of the company's own"; fi
grep -q 'holds other reports than the one' <<<"$out" || fail "053: $out"
[ "$(rows051 2050229)" = "4 2 2 1" ] || fail "053: a refused run changed rows: $(rows051 2050229)"
sql "DELETE FROM statement_values WHERE accession = 205022926000001; DELETE FROM statement_submissions WHERE accession = 205022926000001; DELETE FROM statement_filing_counts WHERE accession = 205022926000001"
for run in first second; do
  out="$(again053)" || fail "053, $run run: $out"
  [ "$(rows051 2050229)" = "0 0 0 0" ] && [ "$(rows051 2030772)" = "4 2 2 0" ] && [ "$(sql "SELECT count(*) FROM statement_values")" = "$((all053 + 4))" ] ||
    fail "053, $run run: the feeder has $(rows051 2050229), the partnership $(rows051 2030772)"
done

echo "== the check's login reads who holds a report, and not the counts (054)"
[ "$(sql "SELECT has_column_privilege('pricereader', 'statement_filing_counts', 'cik', 'SELECT') AND has_column_privilege('pricereader', 'statement_filing_counts', 'accession', 'SELECT')
  AND NOT has_column_privilege('pricereader', 'statement_filing_counts', 'facts', 'SELECT') AND NOT has_table_privilege('pricereader', 'statement_filing_counts', 'INSERT, UPDATE, DELETE')")" = t ] ||
  fail "054: pricereader's rights on statement_filing_counts"

echo "== Kalshi order books: the store adds rows and changes none, a repeat adds nothing, also in a compressed chunk (060)"
st060() { sql "SET ROLE marketstore; $1"; }
book060() { st060 "INSERT INTO kalshi_books (market_ticker, observed_at, sweep_id, reason, yes_dollars, no_dollars, received_at)
  VALUES ('KXT-1', '2026-12-26 12:00+00', '00000000-0000-4000-8000-000000000601', '$1', '$2', '[]', now()) ON CONFLICT (market_ticker, observed_at) DO NOTHING"; }
sweep060() { st060 "INSERT INTO kalshi_book_sweeps (sweep_id, started_at, ended_at, asked, returned, saved, whole, received_at)
  VALUES (gen_random_uuid(), '2026-12-26 12:00+00', '2026-12-26 12:01+00', $1, now())"; }
book060 first '[["0.0100", "50.00"]]' >/dev/null || fail "060: the store cannot add a book"
sweep060 '3, 2, 1, false' >/dev/null || fail "060: the store cannot add a sweep"
[ "$(sql "SELECT yes_dollars #>> '{0,0}' FROM kalshi_books")" = 0.0100 ] || fail "060: a price lost its digits"
if out="$(book060 other '[]' 2>&1)"; then fail "060: took a reason it does not know"; fi
if out="$(sweep060 '3, 2, 1, true' 2>&1)"; then fail "060: a sweep with a market missing was taken as whole"; fi
if out="$(sweep060 '3, 4, 1, false' 2>&1)"; then fail "060: more books came back than were asked for"; fi
sql "SELECT compress_chunk(c) FROM show_chunks('public.kalshi_books') c" >/dev/null
book060 hourly '[]' >/dev/null || fail "060: a repeat into a compressed chunk is an error"
[ "$(sql "SELECT count(*) || ' ' || min(reason) FROM kalshi_books")" = "1 first" ] || fail "060: a repeat changed the rows"
for write in "UPDATE kalshi_books SET reason = 'hourly'" "DELETE FROM kalshi_books" "UPDATE kalshi_book_sweeps SET saved = 0" "DELETE FROM kalshi_book_sweeps"; do
  if out="$(st060 "$write" 2>&1)"; then fail "060: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "060: $write failed for another reason: $out"
done
for role in rig_reader pricereader grafana; do
  [ "$(sql "SELECT has_table_privilege('$role', 'kalshi_books', 'SELECT') OR has_table_privilege('$role', 'kalshi_book_sweeps', 'SELECT')")" = f ] || fail "060: $role reads Kalshi's books"
done
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid IN ('public.kalshi_books'::regclass, 'public.kalshi_book_sweeps'::regclass)
             AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "060: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '060_kalshi_books.sql'"
out="$(migrate 2>&1)" || fail "060 re-run over a compressed chunk: $out"
[ "$(sql "SELECT count(*) FROM kalshi_books")" = 1 ] || fail "060 re-run changed the rows"
sql "DELETE FROM migrations.schema_migrations WHERE name = '060_kalshi_books.sql'; ALTER TABLE kalshi_book_sweeps DROP CONSTRAINT kalshi_book_sweeps_pkey"
if out="$(migrate 2>&1)"; then fail "060: adopted a sweeps table without its key"; fi
grep -q 'kalshi_book_sweeps without PRIMARY KEY' <<<"$out" || fail "060: refused a sweeps table without its key for another reason: $out"
sql "ALTER TABLE kalshi_book_sweeps ADD PRIMARY KEY (sweep_id)"
out="$(migrate 2>&1)" || fail "060 run again with the key back: $out"

echo "== quotes of every listed stock: the store adds rows and changes none, a repeat adds nothing, also in a compressed chunk (063)"
st063() { sql "SET ROLE marketstore; $1"; }
quote063() { st063 "INSERT INTO universe_quotes (symbol, pass_at, started_at, bid, received_at, source)
  VALUES ('TST', '2026-12-28 14:31+00', '2026-12-28 14:31+00', $1, now(), 'r') ON CONFLICT (symbol, pass_at, started_at) DO NOTHING"; }
pass063() { st063 "INSERT INTO universe_quote_passes (pass_at, source, started_at, ended_at, asked, answered, published, requests, failed_requests, whole, stored_at)
  VALUES ('2026-12-28 14:31+00', 'r', '2026-12-28 14:31+00', '2026-12-28 14:32+00', $1, now()) ON CONFLICT (pass_at, started_at) DO NOTHING"; }
quote063 1.5 >/dev/null || fail "063: the store cannot add a quote"
for bad in '3, 4, 1, 2, 0, false' '3, 2, 3, 2, 0, false' '3, 2, 2, 2, 1, true' '3, 2, 1, 2, 0, true' '3, 2, 2, 1, 2, false'; do
  if out="$(pass063 "$bad" 2>&1)"; then fail "063: took a pass of $bad"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "063: a pass of $bad failed for another reason: $out"
done
pass063 '3, 2, 2, 2, 0, true' >/dev/null || fail "063: the store cannot add a pass"
sql "SELECT compress_chunk(c) FROM show_chunks('public.universe_quotes') c" >/dev/null
quote063 9 >/dev/null || fail "063: a repeat into a compressed chunk is an error"
[ "$(sql "SELECT count(*) || ' ' || min(bid) FROM universe_quotes")" = "1 1.5" ] || fail "063: a repeat changed the rows"
for write in "UPDATE universe_quotes SET bid = 2" "DELETE FROM universe_quotes" "UPDATE universe_quote_passes SET asked = 9" "DELETE FROM universe_quote_passes"; do
  if out="$(st063 "$write" 2>&1)"; then fail "063: the store may run: $write"; fi
  grep -q 'permission denied' <<<"$out" || fail "063: $write failed for another reason: $out"
done
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid IN ('public.universe_quotes'::regclass, 'public.universe_quote_passes'::regclass)
             AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "063: a column has no comment"
sql "DELETE FROM migrations.schema_migrations WHERE name = '063_universe_quotes.sql'"
out="$(migrate 2>&1)" || fail "063 re-run over a compressed chunk: $out"
[ "$(sql "SELECT count(*) FROM universe_quotes")" = 1 ] || fail "063 re-run changed the rows"

echo "== the main grafana counts events and reads no payload, in compressed chunks too (061)"
sql "INSERT INTO events (source, source_event_id, event_type, received_at, known_at, payload, content_hash)
     SELECT 'kalshi', 'KXT-061', 'market_price', t, t, '{\"yes_bid_dollars\": \"0.0100\"}', '\\x00'::bytea
       FROM unnest(ARRAY['2101-02-05', '2101-05-05']::timestamptz[]) t" >/dev/null || fail "061: the fixture rows"
sql "SELECT compress_chunk(c) FROM show_chunks('events', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
# Where the rows lie: the chunks, and the separate table a compressed chunk keeps its rows in.
store061="SELECT c FROM show_chunks('events') c
  UNION ALL SELECT s.compress_relid FROM show_chunks('events') c JOIN _timescaledb_catalog.compression_settings s ON s.relid = c WHERE s.compress_relid IS NOT NULL"
# What grafana reads whole, or the payload of.
reach061() { sql "SELECT count(*) FROM (SELECT 'events'::regclass AS r UNION ALL SELECT 'events_current'::regclass UNION ALL ($store061)) x
                  WHERE has_table_privilege('grafana', x.r, 'SELECT') OR EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid = x.r
                    AND a.attname = 'payload' AND NOT a.attisdropped AND has_column_privilege('grafana', x.r, a.attnum, 'SELECT'))"; }
chunks061="$(sql "SELECT count(*) FROM show_chunks('events')")" all061="$(sql "SELECT count(*) + 2 FROM ($store061) x")"
[ "$chunks061" -ge 2 ] && [ "$all061" -gt "$((chunks061 + 2))" ] || fail "061: not two chunks and a compressed one to check: $chunks061, $all061"
# As the live database had it: 020's grant, on chunks that exist.
sql "GRANT SELECT ON events, events_current TO grafana"
[ "$(reach061)" = "$all061" ] || fail "061: the grants to take away: $(reach061), not $all061"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '061'"
out="$(migrate 2>&1)" || fail "061 over existing chunks: $out"
[ "$(reach061)" = 0 ] || fail "061: grafana reads the payload of $(reach061) relations"
for t in events events_current; do
  [ "$(sql "SET ROLE grafana; SELECT source || ' ' || count(*) FROM $t WHERE source_event_id = 'KXT-061' AND received_at > '2101-01-01' GROUP BY source" | tail -n 1)" = "kalshi 2" ] ||
    fail "061: grafana cannot count the rows of $t"
  for read in "payload" "*" "e"; do
    if out="$(sql "SET ROLE grafana; SELECT $read FROM $t e" 2>&1)"; then fail "061: grafana reads $read of $t"; fi
    grep -q 'permission denied' <<<"$out" || fail "061: $read of $t failed for another reason: $out"
  done
done
sql "SELECT decompress_chunk(c) FROM show_chunks('events', newer_than => '2101-04-15'::timestamptz) c" >/dev/null
sql "DELETE FROM events WHERE source_event_id = 'KXT-061'"

echo "== a renamed stock keeps its id: pointers from lists read again, withdrawn when a fact changes, read as of any evening (064)"
[ "$(sql "SELECT count(*) FROM security_id_pointers")" = 0 ] || fail "064: a section before this one left pointers"
sql "SELECT alter_job(job_id, scheduled => false) FROM timescaledb_information.jobs WHERE proc_name IN ('assign_security_ids', 'point_security_ids')" >/dev/null
# replica: earlier sections' practice rankings and forward log still name securities, and nothing after this reads them.
sql "SET session_replication_role = replica; DELETE FROM security_symbols; DELETE FROM security_id_runs; DELETE FROM securities; DELETE FROM listing_snapshot_runs; DELETE FROM listing_snapshots; RESET session_replication_role"
sql "CREATE SCHEMA t064; CREATE TABLE t064.now (symbol text PRIMARY KEY, name text, class text, cik bigint)"
# One evening: the list as t064.now has it, read by today's job and then by the rule. The first row is the other exchange list's.
sql "CREATE FUNCTION t064.list(day date, done timestamptz DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS \$\$
DECLARE run uuid := gen_random_uuid();
BEGIN
  INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES (run, day, 'loading');
  INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, is_etf, is_test_issue, security_class, raw, received_at)
    SELECT run, day, CASE WHEN n.symbol = 'AAA' THEN 'otherlisted' ELSE 'nasdaqlisted' END, n.symbol, n.name, false, false, n.class, '{}', now() FROM t064.now n;
  INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, name, cik, security_class, raw, received_at)
    SELECT run, day, 'sec_company_tickers', replace(n.symbol, '.', '-'), n.name, n.cik, 'other', '{}', now() FROM t064.now n WHERE n.cik IS NOT NULL;
  IF done IS NOT NULL THEN   -- 014's trigger gives a completed run the time of now
    ALTER TABLE listing_snapshot_runs DISABLE TRIGGER listing_snapshot_runs_guard;
  END IF;
  INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
    SELECT run, day, (SELECT jsonb_object_agg(c.source, c.n) FROM (SELECT l.source, count(*) n FROM listing_snapshots l WHERE l.run_id = run GROUP BY 1) c), 'complete', coalesce(done, now());
  ALTER TABLE listing_snapshot_runs ENABLE TRIGGER listing_snapshot_runs_guard;
END \$\$"
day064() {
  sql "SELECT t064.list('$1'); SELECT assign_security_ids(NULL, '{\"first_min\": 1}')" >/dev/null
  sql "SELECT point_security_ids(NULL, ${2:-NULL})" >/dev/null
}
days064() { sql "SELECT to_char(d, 'YYYY-MM-DD') FROM generate_series(DATE '$1', DATE '$2', INTERVAL '1 day') d"; }
through064() {
  local d
  for d in $(days064 "$1" "$2"); do day064 "$d"; done
}
now064() { sql "SELECT clock_timestamp()"; }
# The security a ticker named on a day, by what was recorded at a moment (default now), as the first ticker published for it.
who064() {
  local at="now()"
  [ -z "${3:-}" ] || at="'$3'"
  sql "SELECT coalesce((SELECT y.symbol FROM security_symbols y WHERE y.security_id = l.security_id AND y.source = 'listing' ORDER BY y.valid_from LIMIT 1), 'none')
                  FROM security_listings_as_of($at) l WHERE l.symbol = '$1' AND l.valid_from <= '$2' AND (l.valid_to IS NULL OR l.valid_to >= '$2')" | paste -sd, -
}
is064() {
  local got
  got="$(who064 "$1" "$2" "${4:-}")"
  [ "$got" = "$3" ] || fail "064: $1 on $2 is ${got:-nothing}, not $3: $5"
}
change064() { sql "$1" >/dev/null; }
new064() { change064 "DELETE FROM t064.now WHERE symbol = '$1'; INSERT INTO t064.now VALUES ('$2', '$3', '$4', ${5:-NULL})"; } # OLD NEW name class number
change064 "INSERT INTO t064.now VALUES
  ('AAA', 'Quiet Inc', 'common', 1), ('LATE', 'Fulcrum Inc', 'common', 10), ('CORR', 'Mistaken Inc', 'common', 20), ('OTHR', 'Other Corp', 'common', 21),
  ('BRF', 'Target Inc', 'common', 25), ('BLNK', 'Blank Check Acquisition', 'common', 30), ('BLNKW', 'Blank Check Acquisition Warrants', 'warrant', NULL), ('BLNKZ', 'Blank Check Acquisition Series Z Warrants', 'warrant', 30),
  ('TWIC', 'First Name Inc', 'common', 40), ('AWAY', 'Away Inc', 'common', 50), ('RECD', 'Research Alliance Corp', 'common', 60), ('RECDU', 'Research Alliance Corp Units', 'unit', NULL), ('RECDW', 'Research Alliance Corp Warrants', 'warrant', NULL), ('RECDX', 'Quality Bond Fund', 'other', NULL), ('RECDAW', 'Recda Corp Warrants', 'warrant', NULL), ('OAKHA', 'Oakhurst Adams Corp', 'common', 91), ('RECDB', 'Recdb Corp', 'common', 92), ('RECDBW', 'Recdb Corp Warrants', 'warrant', NULL), ('REVK', 'Revoked Corp', 'common', 65), ('UNDT', 'Undated Corp', 'common', 66), ('TWCE', 'Twice Renamed Corp', 'common', 67), ('PREF', 'Preferred Payer Inc', 'common', 70), ('PREF\$A', 'Preferred Payer Inc Series A Preferred', 'preferred', NULL),
  ('SWPA', 'Falconara Inc', 'common', 80), ('SWPB', 'Lumenium Inc', 'common', 81)"
through064 2091-01-01 2091-01-03
[ "$(sql "SELECT count(*) FROM security_id_pointers")" = 0 ] || fail "064: a quiet market has pointers"

# January 4: names and tickers change on one day and the SEC has no number yet.
new064 LATE SLTE "Slate Medicines Inc" common
new064 CORR WRNG "Someone Else Inc" common
new064 BRF BUYR "Buyer Holdings Inc" common # the buyer, soon shown under its target's number for three lists
new064 BLNK MRGD "Merged Robotics Inc" common 30
new064 BLNKW MRGDW "Merged Robotics Inc Warrants" warrant 30 # the old warrant had no number, and another warrant that ended the same day has the company's
change064 "DELETE FROM t064.now WHERE symbol = 'BLNKZ'"
new064 TWIC TWO "Second Name Inc" common
change064 "DELETE FROM t064.now WHERE symbol = 'AWAY'"
new064 RECD OAKH "Oak Hill Bio Inc" common
new064 RECDU OAKHU "Oak Hill Bio Inc Units" unit
new064 RECDW OAKHW "Oak Hill Bio Inc Warrants" warrant      # soon given another company's number
new064 RECDAW OAKHAW "Oakhurst Adams Corp Warrants" warrant # OAKHA's, whose ticker only begins like OAKH
new064 RECDBW OAKHBW "Oak Hill Bio Inc B Warrants" warrant  # the old one was RECDB's
new064 RECDX OAKHX "Daily Oil Fund" other                   # two funds whose tickers end alike by chance
new064 REVK RVKD "Wrongly Linked Inc" common
new064 TWCE TWCF "Twice Second Inc" common # renamed again later, on a record without dates
new064 UNDT UNDN "Undated New Inc" common  # its record will not say which of two former names came first
new064 PREF PAYR "Payer Renamed Inc" common
new064 'PREF$A' 'PAYR$B' "Payer Renamed Inc Series B Preferred" preferred                                                                    # series A ends and series B begins: not the same security
change064 "UPDATE t064.now SET name = CASE symbol WHEN 'SWPA' THEN 'Lumenium Inc' ELSE 'Falconara Inc' END WHERE symbol IN ('SWPA', 'SWPB')" # the numbers follow two days later
through064 2091-01-04 2091-01-05
is064 SLTE 2091-01-04 SLTE "" "no number yet, so a stock of its own"
[ "$(sql "SELECT string_agg(cik::text, ',' ORDER BY cik) FROM sec_companies_to_read")" = "10,20,25,30,40,50,60,65,66,67,70" ] || fail "064: the companies to read are $(sql "SELECT string_agg(cik::text, ',' ORDER BY cik) FROM sec_companies_to_read")"
early="$(now064)"
change064 "UPDATE t064.now SET cik = CASE symbol WHEN 'SLTE' THEN 10 WHEN 'WRNG' THEN 20 WHEN 'BUYR' THEN 25 WHEN 'OAKHW' THEN 99 WHEN 'TWO' THEN 40 WHEN 'PAYR' THEN 70 WHEN 'SWPA' THEN 81 WHEN 'SWPB' THEN 80 END WHERE symbol IN ('SLTE', 'WRNG', 'BUYR', 'OAKHW', 'TWO', 'PAYR', 'SWPA', 'SWPB')"
through064 2091-01-06 2091-01-08
change064 "UPDATE t064.now SET cik = 26 WHERE symbol = 'BUYR'" # the SEC corrects it
day064 2091-01-09
is064 SLTE 2091-01-06 SLTE "" "its number has stood for four lists, not five"
between="$(now064)"
day064 2091-01-10
is064 SLTE 2091-01-04 LATE "" "the number stood for five lists: the same stock from its first day"
is064 SLTE 2091-01-10 LATE "" "and on every day after"
is064 LATE 2091-01-03 LATE "" "the old ticker as before"
is064 SLTE 2091-01-04 SLTE "$between" "asked as of the evening before the fifth list"
is064 SLTE 2091-01-04 SLTE "$early" "asked as of two days after the rename"
is064 WRNG 2091-01-04 CORR "" "joined by a number that will be corrected"
is064 BUYR 2091-01-04 BUYR "" "a number that stood for three lists joins nothing late"
[ "$(sql "SELECT count(*) FROM security_id_pointers WHERE symbol = 'BUYR'")" = 0 ] || fail "064: BUYR was joined by a number that stood for three lists"
is064 TWO 2091-01-04 TWIC "" "the first of two renames"
is064 'PAYR$B' 2091-01-04 'PAYR$B' "" "another series is another security"
is064 PAYR 2091-01-04 PREF "" "the company it belongs to"
is064 MRGD 2091-01-04 BLNK "" "a rename with its number at once"
is064 MRGDW 2091-01-04 BLNKW "" "the warrant with the same ending, though another retired one carries the number"
is064 SWPB 2091-01-04 SWPA "" "two companies swapped tickers"
is064 SWPA 2091-01-04 SWPB "" "two companies swapped tickers"
is064 SWPA 2091-01-03 SWPA "" "before the swap"
is064 OAKH 2091-01-10 OAKH "" "no number and no record read"

# The SEC's record of the old company, read on the 10th, has the new name after the old one; its number never comes. A former name without an end proves nothing and stops nothing.
sql "SET ROLE marketstore; INSERT INTO sec_company_names (cik, read_at, name, former_names) VALUES
       (60, '2091-01-10 22:00-05', 'OAK HILL BIO, INC. /DE/', '[{\"name\": \"RESEARCH ALLIANCE CORP\", \"from\": \"2088-01-01T05:00:00.000Z\", \"to\": \"2091-01-02T05:00:00.000Z\"}]'),
       (67, '2091-01-10 22:00-05', 'Twice Second Inc', '[{\"name\": \"Twice Renamed Corp\", \"to\": \"\"}]'),
       (66, '2091-01-10 22:00-05', 'Undated Third Inc', '[{\"name\": \"Undated Corp\", \"to\": \"\"}, {\"name\": \"Undated New Inc\", \"to\": \"2091-01-05\"}]'),
       (65, '2091-01-10 22:00-05', 'Wrongly Linked Inc', '[{\"name\": \"Revoked Corp\", \"from\": \"2088-01-01\", \"to\": \"2091-01-02\"}]'),
       (20, '2091-01-10 22:00-05', 'Mistaken Inc', '[{\"name\": \"Mistake Corp\", \"from\": \"\", \"to\": \"\"}, {\"name\": \"Mistook Corp\", \"from\": null, \"to\": null}]')"
unread="$(now064)"
sql "SELECT point_security_ids(NULL, NULL)" >/dev/null
is064 OAKH 2091-01-04 RECD "" "the company's own record says it was renamed"
is064 OAKH 2091-01-04 OAKH "$unread" "not known before the record was read"
is064 OAKHU 2091-01-04 RECDU "" "its units follow by the same ending"
is064 OAKHW 2091-01-04 OAKHW "" "a warrant with another company's number does not"
is064 OAKHAW 2091-01-04 OAKHAW "" "a warrant follows its own company, not a shorter ticker"
is064 OAKHBW 2091-01-04 OAKHBW "" "nor does it take the id of another company's old warrant"
is064 OAKHX 2091-01-04 OAKHX "" "a fund does not follow a company it has nothing to do with"
is064 RVKD 2091-01-04 REVK "" "joined by a record that the SEC will correct"
is064 UNDN 2091-01-04 UNDN "" "a former name without an end does not say that it came first"
[ "$(sql "SELECT listed_company_words('Preferred Bank Common Stock') || ',' || listed_company_words('Oak Hill, Inc. - Class A')")" = "preferred bank,oak hill inc" ] || fail "064: a company called Preferred"
[ "$(sql "SELECT because || ' ' || old_symbol || ' ' || old_cik || ' ' || in_force || ' ' || right(sec_page, 14) FROM security_id_joins WHERE new_symbol = 'OAKH'")" = "company_record RECD 60 true CIK=0000000060" ] ||
  fail "064: the readable row of OAKH: $(sql "SELECT * FROM security_id_joins WHERE new_symbol = 'OAKH'")"
if out="$(sql "SET ROLE marketstore; UPDATE sec_company_names SET name = 'x'" 2>&1)"; then fail "064: the store changed a company's record"; fi
for bad in '{}' 'null' '[null]' '[{}]' '[{"name": " ", "to": ""}]' '[{"name": "A", "to": "0000-01-01T00:00:00Z"}]' '[{"name": "A", "to": "infinity"}]' '[{"name": "A", "to": "soon"}]' '[{"name": "A", "to": "2090-02-30"}]'; do
  if out="$(sql "SET ROLE marketstore; INSERT INTO sec_company_names (cik, read_at, name, former_names) VALUES (99, '2091-01-10 22:00-05', 'Bad Corp', '$bad')" 2>&1)"; then fail "064: a record the rule cannot read was stored: $bad"; fi
done
if out="$(sql "DELETE FROM security_id_pointers" 2>&1)"; then fail "064: a pointer was deleted"; fi
grep -q "rows are added and never changed" <<<"$out" || fail "064: wrong refusal of a deleted pointer: $out"

# The SEC corrects WRNG's number: the pointer is withdrawn, and a reader of the evening between still gets it. TWO is renamed again.
joined="$(now064)"
sql "SET ROLE marketstore; INSERT INTO sec_company_names (cik, read_at, name, former_names) VALUES (65, '2091-01-11 22:00-05', 'Revoked Corp', '[]'),
  (67, '2091-01-11 23:00-05', 'Twice Third Inc', '[{\"name\": \"Twice Second Inc\", \"to\": \"2091-01-11\"}, {\"name\": \"Twice Renamed Corp\", \"to\": \"2091-01-11\"}]'),
  (67, '2091-01-11 22:00-05', 'Twice Third Inc', '[{\"name\": \"Twice Second Inc\", \"to\": \"2091-01-11\"}, {\"name\": \"Twice Renamed Corp\", \"to\": \"\"}]')" # the former name is gone
change064 "UPDATE t064.now SET cik = 22 WHERE symbol = 'WRNG'"
new064 TWO THRE "Third Name Inc" common
through064 2091-01-11 2091-01-13
change064 "UPDATE t064.now SET cik = 40 WHERE symbol = 'THRE'"
through064 2091-01-14 2091-01-19
is064 WRNG 2091-01-04 WRNG "" "the number it was joined by was wrong"
is064 WRNG 2091-01-19 WRNG "" "and is on every day after"
is064 WRNG 2091-01-04 CORR "$joined" "what was published in between stays readable"
is064 WRNG 2091-01-04 WRNG "$early" "and what was before it"
[ "$(sql "SELECT string_agg(because, ',' ORDER BY pointer_id) FROM security_id_pointers WHERE symbol = 'WRNG'")" = "late_number,withdrawn" ] || fail "064: WRNG's rows"
is064 THRE 2091-01-11 TWIC "" "renamed twice in eight days: one stock"
is064 TWO 2091-01-05 TWIC "" "the first rename stands after the second"
is064 OAKH 2091-01-19 RECD "" "a join by the record stands while no number has come"
is064 RVKD 2091-01-04 RVKD "" "the SEC's record no longer has the former name"
is064 RVKD 2091-01-04 REVK "$joined" "and did when it was joined"
is064 TWCF 2091-01-04 TWCE "" "a later record that leaves the order open takes nothing back"
[ "$(sql "SELECT count(*) FROM security_id_pointers q WHERE q.security_id <> q.means_id AND EXISTS (SELECT 1 FROM security_id_pointers z WHERE z.security_id = q.means_id AND z.from_day <= q.from_day AND z.means_id <> z.security_id) AND q.symbol NOT IN ('SWPA', 'SWPB')")" = 0 ] ||
  fail "064: a pointer leads to an id that itself points on"

# Nothing new: nothing is written, also when the rule reads everything again.
rows064() { sql "SELECT count(*) || ' ' || (SELECT count(*) FROM security_rule_runs) FROM security_id_pointers"; }
was="$(rows064)"
sql "SELECT point_security_ids(NULL, NULL)" >/dev/null
[ "$(rows064)" = "$was" ] || fail "064: a second reading wrote something: $was, then $(rows064)"
sql "SELECT point_security_ids(NULL, '{\"again\": true}')" >/dev/null
[ "$(rows064 | cut -d' ' -f1)" = "${was% *}" ] || fail "064: reading it all again added pointers"
if out="$(sql "SELECT point_security_ids(NULL, '{\"stnad\": 3}')" 2>&1)"; then fail "064: a mistyped option was taken"; fi
if out="$(sql "SELECT point_security_ids(NULL, '{\"stand\": 1}')" 2>&1)"; then fail "064: a run by hand under another rule was taken"; fi
# More pointers at once than allowed is a broken file: none is written.
new064 AAA AAB "Quiet Renamed Inc" common
new064 OTHR OTHS "Other Renamed Corp" common
change064 "INSERT INTO t064.now VALUES ('AAA', 'Stand In Inc', 'common', 2)"
day064 2091-01-20
change064 "UPDATE t064.now SET cik = CASE symbol WHEN 'AAB' THEN 1 WHEN 'OTHS' THEN 21 END WHERE symbol IN ('AAB', 'OTHS')"
through064 2091-01-21 2091-01-24
sql "SELECT t064.list('2091-01-25'); SELECT assign_security_ids(NULL, NULL)" >/dev/null
was="$(rows064)"
if out="$(sql "SELECT point_security_ids(NULL, '{\"allow\": 1}')" 2>&1)"; then fail "064: two pointers were written where one is allowed"; fi
grep -q "2 pointer rows" <<<"$out" || fail "064: wrong refusal of two pointers: $out"
[ "$(rows064)" = "$was" ] || fail "064: a refused run left something"
sql "SELECT point_security_ids(NULL, NULL)" >/dev/null
is064 AAB 2091-01-20 AAA "" "the old ticker is another company's from that very day"
is064 OTHS 2091-01-20 OTHR "" "the rest of the refused run"

# A ticker comes back after 100 days under its old name and number, long after its last list was settled.
for d in 2091-02-10 2091-03-01 2091-03-20 2091-04-10; do day064 "$d"; done
change064 "INSERT INTO t064.now VALUES ('AWAY', 'Away Inc', 'common', 50)"
through064 2091-04-14 2091-04-15
is064 AWAY 2091-04-14 AWAY "" "back after 100 days"
[ "$(sql "SELECT count(DISTINCT security_id) FROM security_symbols WHERE symbol = 'AWAY' AND source = 'listing'")" = 1 ] || fail "064: AWAY has two published ids"
[ "$(sql "SELECT count(*) FROM security_id_pointers WHERE symbol = 'AWAY'")" = 0 ] || fail "064: AWAY has a pointer"
# Its second stretch is settled a month later: the rule itself gave it the security it had.
through064 2091-05-20 2091-05-21
[ "$(sql "SELECT count(*) || ' ' || count(DISTINCT rule_id) FROM security_rule_symbols WHERE symbol = 'AWAY'")" = "2 1" ] || fail "064: the rule's own AWAY: $(sql "SELECT * FROM security_rule_symbols WHERE symbol = 'AWAY'")"
# The rule's state made again from the first list says the same.
was="$(rows064 | cut -d' ' -f1) $(sql "SELECT md5(string_agg(y.symbol || y.from_no || coalesce(y.to_no, 0) || i.name, ',' ORDER BY y.symbol, y.from_no)) FROM security_rule_symbols y JOIN security_rule_ids i USING (rule_id)")"
sql "DELETE FROM security_rule_symbols; DELETE FROM security_rule_ids; DELETE FROM security_rule_facts; DELETE FROM security_rule_lists; SELECT point_security_ids(NULL, '{\"again\": true}')" >/dev/null
[ "$(rows064 | cut -d' ' -f1) $(sql "SELECT md5(string_agg(y.symbol || y.from_no || coalesce(y.to_no, 0) || i.name, ',' ORDER BY y.symbol, y.from_no)) FROM security_rule_symbols y JOIN security_rule_ids i USING (rule_id)")" = "$was" ] || fail "064: the state made again differs"
is064 SLTE 2091-04-15 LATE "" "a join made months ago"
is064 OAKH 2091-04-15 RECD "" "a join by the record, its number never given"
is064 WRNG 2091-01-05 CORR "$joined" "what was published in January, asked in April"
[ "$(sql "SELECT security_id_meant(p.security_id, '2091-04-15') = p.means_id AND security_id_meant(p.security_id, '2091-01-03') = p.security_id FROM security_id_pointers p WHERE p.symbol = 'SLTE'")" = t ] || fail "064: security_id_meant on SLTE"

# Who may read and write what.
sql "SET ROLE rig_reader; SELECT count(*) FROM security_listings_as_of(); SELECT security_id_meant(1, CURRENT_DATE)" >/dev/null || fail "064: rig_reader cannot follow a pointer"
sql "SET ROLE pricereader; SELECT count(*) FROM sec_companies_to_read" >/dev/null || fail "064: the feed's login cannot read which companies to ask for"
for t in security_id_pointers security_rule_facts security_rule_lists security_rule_ids security_rule_symbols security_rule_runs; do
  [ "$(sql "SELECT has_table_privilege('marketstore', 'public.$t', 'INSERT, UPDATE, DELETE') OR has_table_privilege('pricereader', 'public.$t', 'SELECT')")" = f ] || fail "064: a login has more on $t than it needs"
done
for f in "point_security_ids(integer, jsonb)" "security_rule_day(integer)" "security_rule_numbers(integer, date, integer)"; do
  [ "$(sql "SELECT has_function_privilege('marketstore', 'public.$f', 'EXECUTE')")" = f ] || fail "064: the store can run $f"
done

# On these few tickers a run is a fraction of a second; seconds would be a plan or a compiler that the live lists pay for 400 times over.
echo "   a run of the rule: $(sql "SELECT count(*) || ' runs, ' || to_char(avg(took), 'SS.MS') || ' s on average, ' || to_char(max(took), 'SS.MS') || ' s at most' FROM security_rule_runs")"
[ "$(sql "SELECT max(took) < INTERVAL '5 seconds' FROM security_rule_runs")" = t ] || fail "064: a run of the rule takes seconds on thirty tickers"

# The exporter's query for SecurityIdsNotRead, as it runs. The dates above are not of the last week, so nothing waits until one is.
jobs_query="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["security_id_jobs"]["query"])')"
jobs064() { sql "SELECT string_agg(database_job || ' ' || (waiting_seconds > 7200), ',' ORDER BY database_job) FROM security_id_jobs"; }
sql "SET ROLE pg_monitor; $jobs_query" >/dev/null || fail "064: the query as exported"
[ "$(jobs064)" = "assign_security_ids false,point_security_ids false" ] || fail "064: the jobs wait for something: $(jobs064)"
# A list of today completed three hours ago: no job reads a date before the last it read, so it waits for the first, and once that has it, for the second.
today="$(sql "SELECT (now() AT TIME ZONE 'America/New_York')::date")"
sql "SELECT t064.list('$today', now() - INTERVAL '3 hours')" >/dev/null
[ "$(jobs064)" = "assign_security_ids true,point_security_ids false" ] || fail "064: a list assign_security_ids never read: $(jobs064)"
sql "INSERT INTO security_id_runs (snapshot_date, run_id, listed, minted, renamed, returned, gone, new_number, handed_over, ambiguous, processed_at)
       SELECT c.snapshot_date, c.run_id, 0, 0, 0, 0, 0, 0, 0, 0, now() - INTERVAL '3 hours' FROM listing_snapshot_complete_runs c WHERE c.snapshot_date = '$today'"
[ "$(jobs064)" = "assign_security_ids false,point_security_ids true" ] || fail "064: a list point_security_ids never read: $(jobs064)"
sql "UPDATE security_id_runs SET processed_at = now() WHERE snapshot_date = '$today'; INSERT INTO sec_company_names (cik, read_at, name, former_names, recorded_at) VALUES (98, now() - INTERVAL '3 hours', 'Unread Corp', '[]', now() - INTERVAL '3 hours')"
sql "UPDATE security_rule_runs SET names_read_at = now() - INTERVAL '4 hours'; INSERT INTO security_rule_lists SELECT max(list_no) + 1, '$today', gen_random_uuid() FROM security_rule_lists"
[ "$(jobs064)" = "assign_security_ids false,point_security_ids true" ] || fail "064: a company's record that no run saw: $(jobs064)"
# The purge as the migration's header gives it: no ticker, name or class of the lists stays in this migration's tables.
purge="$(sed -n '/^-- transaction and with this job paused/,/^-- What stays says/p' "$chart/migrations/064_security_id_pointers.sql" | sed '1d;$d;s/^-- *//')"
[ "$(sql "BEGIN; $purge SELECT (SELECT count(*) FROM security_rule_symbols) + (SELECT count(*) FROM security_rule_ids) + (SELECT count(*) FROM security_rule_facts)
          + (SELECT count(*) FROM security_id_pointers WHERE symbol <> '' OR means_symbol IS NOT NULL) || ' ' || (SELECT count(*) > 0 FROM security_id_pointers); ROLLBACK" | grep ' ')" = "0 true" ] || fail "064: the purge leaves something"
if out="$(sql "BEGIN; $purge SELECT point_security_ids(NULL, NULL); COMMIT" 2>&1)"; then fail "064: the job went on after a purge"; fi
grep -q 'the lists were purged' <<<"$out" || fail "064: after a purge: $out"
sql "DROP SCHEMA t064 CASCADE"

echo "== annual reports' wording: the store adds rows and changes none, and a row has a value or a reason (065)"
w065() { sql "SET ROLE marketstore; INSERT INTO annual_report_wording (cik, accession, company_name, form, fiscal_year_end, filed_on, words, exhibit_13, year_before, changed, blank, code_version)
  VALUES (7, '$1', 'TST INC', '$2', '2004-12-31', '$3', 5000, false, $4, 'c')"; }
w065 0000000007-05-000001 10-K 2005-03-01 "'0000000007-04-000001', 0.01, NULL" >/dev/null || fail "065: the store cannot add a row"
w065 0000000007-05-000002 10-K405 2019-12-31 "NULL, NULL, 'no_year_before'" >/dev/null || fail "065: the store cannot add a blank"
if out="$(w065 0000000007-05-000001 10-K 2005-03-01 "NULL, NULL, 'no_period'" 2>&1)"; then fail "065: took the same filing twice"; fi
while IFS='|' read -r acc form filed rest; do
  if out="$(w065 "$acc" "$form" "$filed" "$rest" 2>&1)"; then fail "065: took $acc $form $filed $rest"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "065: refused for another reason: $out"
done <<'ROWS'
0000000007-05-000003|10-K|2005-03-01|'0000000007-04-000001', NULL, NULL
0000000007-05-000003|10-K|2005-03-01|'0000000007-04-000001', 0.01, 'too_short'
0000000007-05-000003|10-K|2005-03-01|'0000000007-04-000001', 1.01, NULL
0000000007-05-000003|10-K|2005-03-01|NULL, 0.01, NULL
0000000007-05-000003|10-K|2005-03-01|NULL, NULL, 'other'
0000000007-05-000003|10-K/A|2005-03-01|NULL, NULL, 'no_period'
0000000007-05-000003|10-K|2020-01-01|NULL, NULL, 'no_period'
000000000705000003|10-K|2005-03-01|NULL, NULL, 'no_period'
ROWS
for change in "DELETE FROM annual_report_wording" "TRUNCATE annual_report_wording"; do
  if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "065: the store ran $change"; fi
done
[ "$(sql "SELECT has_any_column_privilege('marketstore', 'annual_report_wording', 'UPDATE')")" = f ] || fail "065: the store may change a column"
[ "$(sql "SET ROLE rig_reader; SELECT string_agg(coalesce(w.changed::text, w.blank), ' ' ORDER BY w.accession) || ' ' || count(w.*) FROM annual_report_wording w")" = "0.01 no_year_before 2" ] ||
  fail "065: rig_reader cannot read it"
# A table of the same name without the key, without a check, or with another in its place, is not taken for this one.
for less in "DROP CONSTRAINT annual_report_wording_pkey" "DROP CONSTRAINT annual_report_wording_words_check" \
  "DROP CONSTRAINT annual_report_wording_check, ADD CONSTRAINT annual_report_wording_check CHECK (words < 100000000)"; do
  if out="$( (
    echo "BEGIN; ALTER TABLE public.annual_report_wording $less;"
    cat "$chart/migrations/065_annual_report_wording.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "065: adopted a table after $less"; fi
  grep -qE 'refusing to adopt public.annual_report_wording: without (PRIMARY KEY|CHECK)' <<<"$out" || fail "065: after $less: $out"
done
sql "DELETE FROM annual_report_wording"

echo "== annual reports' industry codes: the store adds rows and changes none, and a row has a code or a reason (070)"
w070() { sql "SET ROLE marketstore; INSERT INTO annual_report_industry (cik, accession, filed_on, sic, blank, code_version) VALUES (7, '$1', '$2', $3, 'c')"; }
w070 0000000007-05-000001 2005-03-01 "2835, NULL" >/dev/null || fail "070: the store cannot add a row"
w070 0000000007-05-000002 2019-12-31 "NULL, 'no_code'" >/dev/null || fail "070: the store cannot add a blank"
if out="$(w070 0000000007-05-000001 2005-03-01 "2836, NULL" 2>&1)"; then fail "070: took the same filing twice"; fi
while IFS='|' read -r acc filed rest; do
  if out="$(w070 "$acc" "$filed" "$rest" 2>&1)"; then fail "070: took $acc $filed $rest"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "070: refused for another reason: $out"
done <<'ROWS'
0000000007-05-000003|2005-03-01|NULL, NULL
0000000007-05-000003|2005-03-01|2835, 'no_code'
0000000007-05-000003|2005-03-01|0, NULL
0000000007-05-000003|2005-03-01|10000, NULL
0000000007-05-000003|2005-03-01|NULL, 'other'
0000000007-05-000003|2020-01-01|2835, NULL
000000000705000003|2005-03-01|2835, NULL
ROWS
for change in "DELETE FROM annual_report_industry" "TRUNCATE annual_report_industry"; do
  if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "070: the store ran $change"; fi
done
[ "$(sql "SELECT has_any_column_privilege('marketstore', 'annual_report_industry', 'UPDATE')")" = f ] || fail "070: the store may change a column"
[ "$(sql "SET ROLE rig_reader; SELECT string_agg(coalesce(i.sic::text, i.blank), ' ' ORDER BY i.accession) || ' ' || count(i.*) FROM annual_report_industry i")" = "2835 no_code 2" ] ||
  fail "070: rig_reader cannot read it"
# A table of the same name without the key, without a check, or with another in its place, is not taken for this one.
for less in "DROP CONSTRAINT annual_report_industry_pkey" "DROP CONSTRAINT annual_report_industry_sic_check" \
  "DROP CONSTRAINT annual_report_industry_check, ADD CONSTRAINT annual_report_industry_check CHECK (sic < 100000000)"; do
  if out="$( (
    echo "BEGIN; ALTER TABLE public.annual_report_industry $less;"
    cat "$chart/migrations/070_annual_report_industry.sql"
    echo "ROLLBACK;"
  ) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "070: adopted a table after $less"; fi
  grep -qE 'refusing to adopt public.annual_report_industry: without (PRIMARY KEY|CHECK)' <<<"$out" || fail "070: after $less: $out"
done
again070() { (
  echo "BEGIN; $1"
  cat "$chart/migrations/070_annual_report_industry.sql"
  echo "${2:-}"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -tA -d "$db" 2>&1; }
for other in "ALTER COLUMN filed_on DROP NOT NULL" "ALTER COLUMN recorded_at DROP DEFAULT" "ALTER COLUMN cik TYPE integer" "ADD COLUMN more text"; do
  if out="$(again070 "ALTER TABLE public.annual_report_industry $other;")"; then fail "070: adopted a table after $other"; fi
  grep -q 'refusing to adopt public.annual_report_industry: its columns are' <<<"$out" || fail "070: after $other: $out"
done
# Run again it changes no value of any row, and takes back what the two logins had beyond this file's grants.
rows070="$(sql "SELECT count(*) || ' ' || md5(string_agg(i::text, ' ' ORDER BY i.cik, i.accession)) FROM annual_report_industry i")"
out="$(again070 "GRANT TRUNCATE, UPDATE ON public.annual_report_industry TO marketstore, rig_reader;" \
  "SELECT 'has ' || (SELECT count(*) || ' ' || md5(string_agg(i::text, ' ' ORDER BY i.cik, i.accession)) FROM public.annual_report_industry i) || ' ' || string_agg(grantee || ':' || privilege_type, ' ' ORDER BY grantee, privilege_type) FROM information_schema.role_table_grants WHERE table_name = 'annual_report_industry' AND grantee IN ('marketstore', 'rig_reader');")" ||
  fail "070: did not run again: $out"
grep -qx "has $rows070 marketstore:INSERT marketstore:SELECT rig_reader:SELECT" <<<"$out" || fail "070: run again it gives: $out"
sql "DELETE FROM annual_report_industry"

echo "== the FINRA tables become compressed hypertables with every row, right and comment; the old copy stays locked away (071, 072)"
# A new policy's first job starts at once and locks chunks while these sections write, count locks and compress: the two
# can deadlock. This database runs no job by itself until the last of them (079) is done.
[ "$(sql "SELECT _timescaledb_functions.stop_background_workers()")" = t ] || fail "071: the job scheduler did not stop"
hyper071() { sql "SELECT count(*) FROM timescaledb_information.hypertables WHERE hypertable_schema = 'public' AND hypertable_name = '$1'"; }
rights071() { sql "SELECT string_agg(a.grantee::regrole || ':' || a.privilege_type || ':' || a.is_grantable, ' ' ORDER BY a.grantee::regrole::text COLLATE \"C\", a.privilege_type)
  FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = '$1'::regclass AND a.grantee <> c.relowner"; }
comments071() { sql "SELECT md5(coalesce(obj_description('$1'::regclass, 'pg_class'), '-') || string_agg(attname || coalesce(col_description(attrelid, attnum), '-') || format_type(atttypid, atttypmod) || attnotnull, '|' ORDER BY attnum))
  FROM pg_attribute WHERE attrelid = '$1'::regclass AND attnum > 0 AND NOT attisdropped"; }
sum071() { sql "SELECT count(*) || ' ' || sum(hashtextextended(x::text, 0)::numeric) FROM $1 x"; }
hash071() { case "$1" in finra_short_interest) echo "md5($2) || md5($2)" ;; *) echo "sha256(($2)::bytea)" ;; esac; }
for spec in "071 finra_short_interest settlement_date 30 current_short_position" "072 finra_short_volume trade_report_date 7 short_volume"; do
  read -r n t d after amount <<<"$spec"
  [ "$(hyper071 "$t")" = 1 ] || fail "$n: $t is no hypertable on a new database"
  [ "$(sql "SELECT to_regclass('migrations.${t}_before_$n') IS NULL")" = t ] || fail "$n: an empty old table was kept"
  [ "$(policy "$t")" = "$after days" ] || fail "$n: the policy is $(policy "$t")"
  [ "$(segmentby "$t")" = "" ] && [ "$(orderby "$t")" = "$d:true,symbol:true" ] || fail "$n: segmentby $(segmentby "$t"), orderby $(orderby "$t")"
  # Written out, not read from the table this file made: what 013, 020, 024, 030 and 058 give it and 077 leaves.
  case "$t" in
    finra_short_interest)
      want_rights="grafana:SELECT:false marketstore:INSERT:false marketstore:SELECT:false rig_reader:SELECT:false"
      about="Used for: short-interest inputs"
      ;;
    *)
      want_rights="grafana:SELECT:false marketstore:INSERT:false marketstore:SELECT:false"
      about="FINRA Reg SHO daily short-sale volume"
      ;;
  esac
  [ "$(rights071 "$t")" = "$want_rights" ] || fail "$n: rights on a new database: $(rights071 "$t")"
  [[ "$(sql "SELECT obj_description('public.$t'::regclass, 'pg_class')")" == "$about"* ]] || fail "$n: the table's comment was lost"
  [ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.$t'::regclass AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" = 0 ] ||
    fail "$n: a column's comment was lost"
  want_view="$(rights071 "${t}_latest")" want_comments="$(comments071 "$t")"
  # The live shape before the file: a plain table with rows of many dates, revisions among them, its rights and comments.
  row071() { echo "INSERT INTO public.$t ($d, symbol, $amount, row_hash, received_at, source) VALUES ('$1', '$2', $3, $(hash071 "$t" "'$1$2$3'"), '$4', 's') ON CONFLICT ($d, symbol, row_hash) DO NOTHING"; }
  plain071() {
    sql "SELECT remove_compression_policy('public.$t')" >/dev/null
    sql "BEGIN; CREATE TABLE public.plain071 (LIKE public.$t INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING COMMENTS);
      DO \$\$ DECLARE g record; BEGIN
        EXECUTE format('COMMENT ON TABLE public.plain071 IS %L', obj_description('public.$t'::regclass, 'pg_class'));
        FOR g IN SELECT DISTINCT a.grantee::regrole AS r FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.plain071'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('REVOKE ALL ON public.plain071 FROM %s', g.r); END LOOP;
        FOR g IN SELECT a.grantee::regrole AS r, a.privilege_type AS p FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.$t'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('GRANT %s ON public.plain071 TO %s', g.p, g.r); END LOOP;
      END \$\$;
      ALTER TABLE public.$t RENAME TO gone071; ALTER TABLE public.gone071 RENAME CONSTRAINT ${t}_pkey TO gone071_pkey;
      ALTER TABLE public.plain071 RENAME TO $t; ALTER TABLE public.$t ADD CONSTRAINT ${t}_pkey PRIMARY KEY ($d, symbol, row_hash);
      CREATE OR REPLACE VIEW public.${t}_latest AS $(sed -n "/CREATE OR REPLACE VIEW public.${t}_latest AS/,/;/p" "$chart"/migrations/"$n"_*.sql | sed 1d)
      DROP TABLE public.gone071; COMMIT"
    [ "$(hyper071 "$t")" = 0 ] || fail "$n fixture: still a hypertable"
    sql "INSERT INTO public.$t ($d, symbol, $amount, row_hash, received_at, source)
      SELECT day, 'S' || s, s * v, $(hash071 "$t" "day || ' ' || s || ' ' || v"), day + v * interval '1 day 1 microsecond', 's'
        FROM generate_series(date '2025-01-15', date '2026-12-15', interval '15 days') g(x) CROSS JOIN LATERAL (SELECT x::date AS day) y, generate_series(1, 40) s, generate_series(1, 2) v
      UNION ALL SELECT current_date, 'NEW', NULL, $(hash071 "$t" "'new'"), now(), 's'"
    sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'"
  }
  plain071
  [ "$(rights071 "$t")" = "$want_rights" ] && [ "$(comments071 "$t")" = "$want_comments" ] || fail "$n fixture: rights or comments differ"
  before="$(sum071 "$t")" latest="$(sum071 "${t}_latest")"
  # A trigger or a second view is not carried over, so the file refuses it and leaves the table as it was.
  sql "CREATE VIEW public.other071 AS SELECT symbol FROM public.$t"
  if out="$(migrate 2>&1)"; then fail "$n: left a second view on the old table"; fi
  grep -q "more than its view hangs on it: .*other071" <<<"$out" || fail "$n: refused a second view for another reason: $out"
  [ "$(hyper071 "$t")" = 0 ] && [ "$(sum071 "$t")" = "$before" ] || fail "$n: a refused run changed the table"
  sql "DROP VIEW public.other071; CREATE TRIGGER t071 BEFORE INSERT ON public.$t FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()"
  if out="$(migrate 2>&1)"; then fail "$n: lost a trigger"; fi
  grep -q "it has the trigger t071" <<<"$out" || fail "$n: refused a trigger for another reason: $out"
  sql "DROP TRIGGER t071 ON public.$t"
  sql "CREATE INDEX i071 ON public.$t (symbol); ALTER TABLE public.$t ENABLE ROW LEVEL SECURITY"
  if out="$(migrate 2>&1)"; then fail "$n: lost an index and row security"; fi
  grep -q "row security" <<<"$out" && grep -q "the index i071" <<<"$out" || fail "$n: refused an index and row security for another reason: $out"
  sql "DROP INDEX i071; ALTER TABLE public.$t DISABLE ROW LEVEL SECURITY"
  sql "GRANT SELECT ON public.$t TO rig_reader WITH GRANT OPTION; SET ROLE rig_reader; GRANT SELECT ON public.$t TO papertrader"
  if out="$(migrate 2>&1)"; then fail "$n: took a right one login gave another"; fi
  grep -q "a right given by rig_reader" <<<"$out" || fail "$n: refused a passed-on right for another reason: $out"
  sql "REVOKE GRANT OPTION FOR SELECT ON public.$t FROM rig_reader CASCADE"
  [ "$n" = 071 ] || sql "REVOKE SELECT ON public.$t FROM rig_reader"
  [ "$(rights071 "$t")" = "$want_rights" ] || fail "$n fixture: rights $(rights071 "$t")"
  # While it runs: a transaction with an older snapshot (072: one begun that has read nothing yet) reads the table only later, and a writer queues behind the copy.
  # The first must still find the rows, and the second's row must land in the new table.
  rm -f "$work/fifo071"
  mkfifo "$work/fifo071"
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <"$work/fifo071" >"$work/old071" 2>&1 &
  older=$!
  exec 9>"$work/fifo071"
  echo "BEGIN ISOLATION LEVEL REPEATABLE READ;" >&9
  [ "$n" = 072 ] || echo "SELECT count(*) FROM pg_class;" >&9
  printf '%s\n' '\echo begun' >&9
  for _ in $(seq 50); do
    grep -q begun "$work/old071" && break
    sleep 0.2
  done
  grep -q begun "$work/old071" || fail "$n: the older transaction did not begin: $(cat "$work/old071")"
  sleep 6 # the file waits for a transaction open for 5 seconds
  migrate >"$work/mig071" 2>&1 &
  moving=$!
  for _ in $(seq 100); do
    [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND mode = 'ShareRowExclusiveLock' AND granted")" = 1 ] && break
    sleep 0.1
  done
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "SET ROLE marketstore; $(row071 2026-01-10 QUEUED 5 '2026-01-11')" >"$work/writer071" 2>&1 &
  writer=$!
  queued=""
  for _ in $(seq 50); do
    [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND NOT granted")" = 1 ] && queued=1 && break
    sleep 0.1
  done
  [ -n "$queued" ] || fail "$n: no writer was queued behind the copy, so the case was not tried"
  # The copy is done and the file waits for the older transaction, which only then reads the table and ends.
  waiting=""
  for _ in $(seq 150); do
    [ "$(sql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'public.$t'::regclass AND l.mode = 'ShareRowExclusiveLock' AND l.granted AND a.wait_event = 'PgSleep'")" = 1 ] && waiting=1 && break
    sleep 0.2
  done
  [ -n "$waiting" ] || fail "$n: the file did not wait for the older transaction: $(cat "$work/mig071")"
  sleep 2
  kill -0 "$moving" 2>/dev/null || fail "$n: the file ended with the older transaction still open: $(cat "$work/mig071")"
  echo "SELECT 'rows ' || count(*) FROM public.$t; COMMIT;" >&9
  exec 9>&-
  wait "$moving" || fail "$n over a table with rows: $(cat "$work/mig071")"
  wait "$writer" || fail "$n: the queued writer failed: $(cat "$work/writer071")"
  wait "$older" || fail "$n: the older transaction failed: $(cat "$work/old071")"
  grep -qx "rows ${before% *}" "$work/old071" || fail "$n: an older transaction read $(cat "$work/old071"), not ${before% *} rows"
  [ "$(sql "SELECT count(*) FROM $t WHERE symbol = 'QUEUED'")" = 1 ] || fail "$n: the queued writer's row is not in the new table"
  sql "DELETE FROM $t WHERE symbol = 'QUEUED'"
  out="$(cat "$work/mig071")"
  grep -q "copied and compared, rows and hash $before" <<<"$out" || fail "$n: did not say what it copied: $out"
  [ "$(hyper071 "$t")" = 1 ] && [ "$(sum071 "$t")" = "$before" ] && [ "$(sum071 "${t}_latest")" = "$latest" ] || fail "$n: the rows differ after the change"
  [ "$(sum071 "migrations.${t}_before_$n")" = "$before" ] || fail "$n: the old copy differs"
  [ -z "$(rights071 "migrations.${t}_before_$n")" ] || fail "$n: the old copy can be read: $(rights071 "migrations.${t}_before_$n")"
  [ "$(rights071 "$t")" = "$want_rights" ] || fail "$n: rights $(rights071 "$t"), not $want_rights"
  [ "$(rights071 "${t}_latest")" = "$want_view" ] || fail "$n: the view's rights $(rights071 "${t}_latest"), not $want_view"
  [ "$(comments071 "$t")" = "$want_comments" ] || fail "$n: comments, types or NOT NULLs differ"
  [ "$(sql "SELECT count(*) FROM pg_proc WHERE pronamespace = 'migrations'::regnamespace AND proname LIKE '%\\_$n'")" = 0 ] || fail "$n: a wrapper was left behind"
  # Compressed: the same rows; as the store, a repeat adds nothing, a late revision of an old date and a new date are kept.
  sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
  [ "$(sum071 "$t")" = "$before" ] || fail "$n: compressing changed the rows"
  sql "SET ROLE marketstore; INSERT INTO public.$t SELECT * FROM public.$t WHERE $d = '2025-01-15' ON CONFLICT ($d, symbol, row_hash) DO NOTHING" || fail "$n: a repeat into a compressed chunk is an error"
  [ "$(sum071 "$t")" = "$before" ] || fail "$n: a repeat into a compressed chunk changed the rows"
  sql "SET ROLE marketstore; $(row071 2025-01-15 S1 777 '2027-01-01'); $(row071 2027-06-01 S1 5 '2027-06-02')" || fail "$n: a revision or a new date is refused"
  [ "$(sql "SELECT count(*) FROM $t")" = "$((${before% *} + 2))" ] || fail "$n: a revision or a new date is not stored"
  [ "$(sql "SELECT $amount FROM ${t}_latest WHERE $d = '2025-01-15' AND symbol = 'S1'")" = 777 ] || fail "$n: the view does not show a late revision"
  # Run again: nothing is copied, the policy is there once.
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'"
  out="$(migrate 2>&1)" || fail "$n run again: $out"
  [ "$(sql "SELECT count(*) FROM $t")" = "$((${before% *} + 2))" ] && [ "$(policy "$t")" = "$after days" ] || fail "$n run again changed something"
  # Another policy under the same name is not taken for this file's.
  sql "SELECT remove_compression_policy('public.$t'); SELECT add_compression_policy('public.$t', INTERVAL '99 days'); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'" >/dev/null
  if out="$(migrate 2>&1)"; then fail "$n: took a table with another policy for its own"; fi
  grep -q "not the one this file makes: its policy" <<<"$out" || fail "$n: refused another policy for another reason: $out"
  sql "SELECT remove_compression_policy('public.$t')" >/dev/null
  out="$(migrate 2>&1)" || fail "$n: did not put its policy back: $out"
  # Nor is another way of compressing.
  sql "ALTER TABLE public.$t SET (timescaledb.compress_segmentby = 'symbol', timescaledb.compress_orderby = '$d'); DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '$n'"
  if out="$(migrate 2>&1)"; then fail "$n: took a table compressed by symbol for its own"; fi
  grep -q "not the one this file makes: its compression" <<<"$out" || fail "$n: refused another compression for another reason: $out"
  sql "ALTER TABLE public.$t SET (timescaledb.compress_segmentby = '', timescaledb.compress_orderby = '$d, symbol')"
  out="$(migrate 2>&1)" || fail "$n: refused its own table: $out"
  # A purge under FINRA's terms is still one DELETE, here on compressed chunks too.
  sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
  sql "DELETE FROM public.$t; DROP TABLE migrations.${t}_before_$n"
  [ "$(sql "SELECT count(*) FROM $t")" = 0 ] || fail "$n: a purge left rows"
done

echo "== the store adds to eleven tables and changes no row, through a view neither; the older of the newest earnings and the newest sales forecast (077)"
option077="INSERT INTO option_snapshots (snapshot_at, received_at, symbol, expiry, strike, type, trigger, source) VALUES (TIMESTAMPTZ '2098-03-02 20:45+00', now(), 'T077', '2098-04-17', 10, 'C', 'close', 't') ON CONFLICT DO NOTHING"
event077() { echo "INSERT INTO events (received_at, symbol, event_type, source, source_event_id, known_at, payload, content_hash) VALUES ($1, 'T077', 'earnings_scheduled', 'finnhub', '$2', $1, '$3', '\\x00')"; }
sql "SET ROLE marketstore; $option077; $(event077 "TIMESTAMPTZ '2098-03-02 12:00+00'" earnings:T077:2098Q1 '{}')" >/dev/null || fail "077: the store cannot add a row"
# Still so in a compressed chunk, the repeat of a row included.
for t in option_snapshots events; do
  sql "SELECT compress_chunk(c) FROM show_chunks('$t', newer_than => TIMESTAMPTZ '2098-01-01', older_than => TIMESTAMPTZ '2098-12-31') c" >/dev/null || fail "077: could not compress $t"
done
sql "SET ROLE marketstore; $option077; $(event077 "TIMESTAMPTZ '2098-03-02 13:00+00'" earnings:T077:2098Q2 '{}')" >/dev/null || fail "077: the store cannot add to a compressed chunk"
[ "$(sql "SELECT (SELECT count(*) FROM option_snapshots WHERE symbol = 'T077') || ' ' || (SELECT count(*) FROM events WHERE symbol = 'T077')")" = "1 2" ] || fail "077: other rows than were added"
for t in events option_snapshots quotes movers finra_short_interest listing_snapshots listing_snapshot_runs account_snapshots \
  position_snapshots order_status_history account_message_rejects events_current listing_snapshot_complete_runs; do
  column="$(sql "SELECT attname FROM pg_attribute WHERE attrelid = '$t'::regclass AND attnum > 0 AND NOT attisdropped AND attidentity = '' AND attgenerated = '' ORDER BY attname <> 'symbol', attnum LIMIT 1")"
  for change in "UPDATE $t SET $column = $column" "DELETE FROM $t"; do
    if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "077: the store ran $change"; fi
    grep -q "permission denied for" <<<"$out" || fail "077: $change was refused for another reason: $out"
  done
done
# No UPDATE reaches this view, a DISTINCT ON, whatever the rights are: so the rights themselves.
[ "$(sql "SELECT has_any_column_privilege('marketstore', 'finra_short_interest_latest', 'INSERT, UPDATE') OR has_table_privilege('marketstore', 'finra_short_interest_latest', 'DELETE')")" = f ] ||
  fail "077: the store has a write on finra_short_interest_latest"
# The chunks too, those made since the migration ran among them.
[ "$(sql "SELECT count(*) > 3 AND bool_and(NOT has_table_privilege('marketstore', i.inhrelid, 'UPDATE, DELETE')) FROM pg_inherits i
          WHERE i.inhparent IN ('events'::regclass, 'option_snapshots'::regclass, 'quotes'::regclass, 'movers'::regclass, 'position_snapshots'::regclass)")" = t ] || fail "077: the store may change a chunk"
# Run again over the rights as they were, and TRUNCATE, with a compressed chunk there: all of them go, from its storage too.
again077() { (
  echo "BEGIN; $1"
  cat "$chart/migrations/077_store_only_adds.sql"
  echo "${2:-}"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -tA -d "$db" 2>&1; }
tables077="public.events, public.option_snapshots, public.quotes, public.movers, public.finra_short_interest, public.listing_snapshots, public.listing_snapshot_runs, public.account_snapshots, public.position_snapshots, public.order_status_history, public.account_message_rejects"
storage077="$(sql "SELECT s.compress_relid::regclass FROM _timescaledb_catalog.compression_settings s JOIN pg_inherits i ON i.inhrelid = s.relid WHERE i.inhparent = 'events'::regclass AND s.compress_relid IS NOT NULL LIMIT 1")"
[ -n "$storage077" ] || fail "077: no compressed storage to look at"
had077="SELECT 'storage ' || has_table_privilege('marketstore', '$storage077', 'UPDATE');"
left077="SELECT 'left ' || count(*) FILTER (WHERE has_table_privilege('marketstore', r.t, 'UPDATE, DELETE, TRUNCATE')) || ' of ' || (count(*) > 12) FROM (SELECT unnest(string_to_array('$tables077', ', ')::regclass[]) AS t UNION ALL SELECT i.inhrelid::regclass FROM pg_inherits i WHERE i.inhparent = ANY (string_to_array('$tables077', ', ')::regclass[]) UNION ALL SELECT '$storage077'::regclass) r;"
out="$(again077 "GRANT UPDATE, DELETE, TRUNCATE ON $tables077 TO marketstore; $had077" "$left077")" || fail "077: did not run again: $out"
grep -qx 'left 0 of true' <<<"$out" || fail "077: run again it leaves: $out"
grep -qx 'storage true' <<<"$out" || fail "077: the storage had no right to take away: $out"
# It refuses to finish while the login has the right by another way: through a role, by becoming one, or on the storage alone.
chunk077="$(sql "SELECT i.inhrelid::regclass FROM pg_inherits i WHERE i.inhparent = 'events'::regclass LIMIT 1")"
rights077=("DELETE ON movers" "TRUNCATE ON movers" "UPDATE (symbol) ON movers" "TRUNCATE ON $storage077" "UPDATE ON $chunk077")
for t in ${tables077//,/} events_current finra_short_interest_latest listing_snapshot_complete_runs; do rights077+=("UPDATE ON $t"); done
for how in "" "WITH INHERIT FALSE"; do for right in "${rights077[@]}"; do
  if out="$(again077 "CREATE ROLE rt077 NOLOGIN; GRANT $right TO rt077; GRANT rt077 TO marketstore $how;")"; then fail "077: finished with $right left through a role $how"; fi
  grep -q '077: marketstore still changes rows of' <<<"$out" || fail "077: with a role that has $right $how: $out"
done; done
# A role it belongs to and can neither use nor become is no way.
out="$(again077 "CREATE ROLE rt077 NOLOGIN; GRANT UPDATE ON movers TO rt077; GRANT rt077 TO marketstore WITH INHERIT FALSE, SET FALSE;")" || fail "077: stopped at a role the login cannot use: $out"
sql "SELECT decompress_chunk(c, true) FROM show_chunks('option_snapshots', newer_than => TIMESTAMPTZ '2098-01-01') c; SELECT decompress_chunk(c, true) FROM show_chunks('events', newer_than => TIMESTAMPTZ '2098-01-01') c" >/dev/null
sql "DELETE FROM option_snapshots WHERE symbol = 'T077'; DELETE FROM events WHERE symbol = 'T077'"
if out="$( (
  echo "BEGIN; ALTER VIEW public.earnings_forecast_age OWNER TO pg_monitor;"
  cat "$chart/migrations/077_store_only_adds.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "077: took over another role's view"; fi
grep -q '077: public.earnings_forecast_age belongs to another role' <<<"$out" || fail "077: with another role's view: $out"
# The age, in days: of the older of the two forecasts, 14 when one of them has not come in 14 days.
age077() { # rows to add
  sql "BEGIN; DELETE FROM events WHERE source = 'finnhub' AND source_event_id LIKE 'earnings:%'; $1; SET ROLE pg_monitor; SELECT 'age ' || round(age_seconds::numeric / 86400, 2) FROM ($query077) q; ROLLBACK" | grep '^age '
}
query077="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["earnings_forecast"]["query"])')"
row077() { event077 "now() - INTERVAL '$1 days'" "earnings:T077:2098Q$1" "$2"; } # days ago, payload
is077() {                                                                        # the age, what the case is, the rows
  local got
  got="$(age077 "$3")"
  [ "$got" = "age $1" ] || fail "077: $2: $got"
}
both='{"epsEstimate": 1.5, "revenueEstimate": 7}'
is077 14.00 "no row at all" "SELECT 1"
is077 14.00 "the last forecasts 20 days ago" "$(row077 20 "$both")"
is077 14.00 "no sales forecast in 14 days" "$(row077 1 '{"epsEstimate": 1.5}')"
is077 14.00 "no earnings forecast in 14 days" "$(row077 1 '{"revenueEstimate": 7}')"
is077 2.00 "a row without a forecast after one with both" "$(row077 2 "$both"); $(row077 1 '{"epsEstimate": null, "revenueEstimate": null}')"
is077 5.00 "the sales forecast became a text" "$(row077 5 "$both"); $(row077 1 '{"epsEstimate": 1.5, "revenueEstimate": "7"}')"
is077 5.00 "the earnings forecast became a text" "$(row077 5 "$both"); $(row077 1 '{"epsEstimate": "1.5", "revenueEstimate": 7}')"
is077 1.00 "a loss and no sales are forecasts too" "$(row077 5 "$both"); $(row077 1 '{"epsEstimate": -1.5, "revenueEstimate": 0}')"
other077="$(row077 1 "$both")"
is077 5.00 "another source's row" "$(row077 5 "$both"); ${other077/finnhub/t077}"
is077 5.00 "another type of row" "$(row077 5 "$both"); ${other077/earnings_scheduled/t077}"
is077 5.00 "a row that is none of the calendar's" "$(row077 5 "$both"); ${other077/earnings:T077/t077:T077}"
is077 5.00 "a row whose id comes before the calendar's" "$(row077 5 "$both"); ${other077/earnings:T077/a:T077}"
got="$(sql "BEGIN; DELETE FROM events WHERE source = 'finnhub' AND source_event_id LIKE 'earnings:%'; $(row077 5 '{"epsEstimate": 1.5}'); $(row077 3 '{"revenueEstimate": 7}'); $(row077 1 '{}');
  SELECT 'days ' || concat_ws(' ', now()::date - earnings_at::date, now()::date - sales_at::date, now()::date - row_at::date) FROM earnings_forecast_age; ROLLBACK" | grep '^days ')"
[ "$got" = "days 5 3 1" ] || fail "077: the newest of each: $got"

echo "== the symbols a price load did not get: added and never changed, open until prices come or the stock leaves the lists, told twice (078)"
# gap078 RUN SYMBOL MISSED-AGO [SOURCE] [STORED-AGO]
gap078() { echo "INSERT INTO price_gaps (run_id, source, symbol, outcome, last_date, recorded_at, stored_at) VALUES ('00000000-0000-0000-0000-0000000780$1', '${4:-schwab}', '$2', 'no_history', NULL, now() - INTERVAL '$3', now() - INTERVAL '${5:-$3}')"; }
sql "SET ROLE marketstore; SET ROLE price_writer; $(gap078 01 KEPT '1 hour')" >/dev/null || fail "078: the store cannot add a gap as price_writer"
for change in "UPDATE price_gaps SET outcome = 'x'" "DELETE FROM price_gaps"; do
  if out="$(sql "SET ROLE marketstore; $change" 2>&1)"; then fail "078: the store's own login ran $change"; fi
  grep -q 'permission denied for' <<<"$out" || fail "078: $change was refused for another reason: $out"
done
for change in "UPDATE price_gaps SET outcome = 'x'" "DELETE FROM price_gaps"; do
  if out="$(sql "SET ROLE price_writer; $change" 2>&1)"; then fail "078: price_writer ran $change"; fi
  if out="$(sql "$change" 2>&1)"; then fail "078: the owner ran $change"; fi
  grep -q -e 'append-only' -e 'are not deleted' <<<"$out" || fail "078: the owner's $change was refused for another reason: $out"
done
for bad in "'', 'S', 'x'" "'schwab', '', 'x'" "'schwab', 'S', ''"; do
  if out="$(sql "INSERT INTO price_gaps (run_id, source, symbol, outcome, recorded_at) VALUES (gen_random_uuid(), $bad, now())" 2>&1)"; then fail "078: took a gap of $bad"; fi
  grep -q 'violates check constraint' <<<"$out" || fail "078: a gap of $bad failed for another reason: $out"
done
# Asked of the catalog: a view with a WITH refuses a write before its rights are looked at.
[ "$(sql "SELECT bool_or(has_table_privilege('marketstore', v, 'INSERT, UPDATE, DELETE')) FROM unnest(ARRAY['price_gaps_open', 'price_gaps_told', 'price_series_stopped']) v")" = f ] || fail "078: the store may write a view"
[ "$(sql "SELECT has_table_privilege('pricereader', 'price_gaps', 'SELECT') AND NOT has_table_privilege('pricereader', 'price_gaps', 'INSERT, UPDATE, DELETE')")" = t ] || fail "078: pricereader's rights"
sql "SET price.allow_delete = on; DELETE FROM price_gaps" >/dev/null
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid = 'public.price_gaps'::regclass AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] ||
  fail "078: a column has no comment"
# What a reader sees of a list and fetches made here, rolled back. replica: the rows need none of the guards' loading first.
# fetch078 SYMBOL KIND STATUS ROWS COMPLETED-AGO LAST-DATE [SOURCE]
fetch078() { echo "INSERT INTO price_fetches (fetch_id, source, symbol, kind, base_fetch_id, first_date, last_date, row_count, status, started_at, completed_at)
  VALUES (gen_random_uuid(), '${7:-schwab}', '$1', '$2', CASE '$2' WHEN 'append' THEN gen_random_uuid() END, $6, $6, $4, '$3', now() - INTERVAL '$5', CASE '$3' WHEN 'complete' THEN now() - INTERVAL '$5' END)"; }
list078() { # day, source, class, etf, symbols
  echo "INSERT INTO listing_snapshots (run_id, snapshot_date, source, symbol, security_class, is_etf, is_test_issue, raw, received_at)
    SELECT '00000000-0000-0000-0000-00000078000$1', DATE '2100-01-0$1', '$2', s, '$3', $4, false, '{}', now() FROM unnest(string_to_array('$5', ' ')) s"
}
done078() { echo "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at) VALUES ('00000000-0000-0000-0000-00000078000$1', '2100-01-0$1', '{}', 'complete', now())"; }
see078() { # rows, query, role
  sql "BEGIN; SET LOCAL session_replication_role = replica; DELETE FROM listing_snapshots; DELETE FROM listing_snapshot_runs; DELETE FROM price_fetches;
    $1; SET LOCAL session_replication_role = origin; SET LOCAL ROLE ${3:-pricereader}; SELECT 'got ' || coalesce(($2), ''); ROLLBACK" | sed -n 's/^got //p'
}
open078="SELECT string_agg(symbol || ' ' || round(extract(epoch FROM now() - first_missed_at) / 3600) || ' ' || round(extract(epoch FROM now() - last_missed_at) / 3600) || ' ' || runs, ', ' ORDER BY symbol COLLATE \"C\") FROM price_gaps_open"
lists078="$(list078 1 nasdaqlisted common false 'LEFT'); $(done078 1); $(list078 2 nasdaqlisted common false 'AGAIN CLOSED EMPTY FAILS NEW OTHER TWICE'); $(list078 2 otherlisted other true FUND)
  ; $(list078 2 sec_company_tickers other NULL 'SECONLY'); $(done078 2)
  ; $(list078 3 nasdaqlisted common false 'LEFT'); $(list078 3 sec_company_tickers other NULL 'SECONLY'); $(done078 3)" # 3 lacks an exchange: 2 stays the list
rows078="$lists078
  ; $(gap078 02 NEW '1 hour'); $(gap078 02 FUND '1 hour'); $(gap078 02 LEFT '1 hour'); $(gap078 02 SECONLY '1 hour')
  ; $(gap078 03 TWICE '200 hours'); $(gap078 04 TWICE '30 hours')
  ; $(gap078 05 CLOSED '50 hours'); $(fetch078 CLOSED append complete 3 '49 hours' "DATE '2026-12-31'")
  ; $(gap078 05 AGAIN '50 hours'); $(fetch078 AGAIN full complete 3 '40 hours' "DATE '2026-12-31'"); $(gap078 06 AGAIN '20 hours')
  ; $(gap078 05 EMPTY '50 hours'); $(fetch078 EMPTY full complete 0 '49 hours' NULL)
  ; $(gap078 05 FAILS '50 hours'); $(fetch078 FAILS full failed 3 '49 hours' "DATE '2026-12-31'")
  ; $(gap078 05 OTHER '50 hours'); $(fetch078 OTHER full complete 3 '49 hours' "DATE '2026-12-31'" t078)"
got="$(see078 "$rows078" "$open078")"
[ "$got" = "AGAIN 20 20 1, EMPTY 50 50 1, FAILS 50 50 1, FUND 1 1 1, NEW 1 1 1, OTHER 50 50 1, TWICE 200 30 2" ] || fail "078: the open gaps: $got"
# The exporter's query, as it runs: one row a run, three hours long, and again a week later.
told078="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["price_gaps"]["query"])')"
is078() { # what is told, what the case is, the gaps
  local got
  got="$(see078 "$(list078 2 nasdaqlisted common false "A B C $(seq -f 'N%02g' -s ' ' 1 23)"); $(list078 2 otherlisted other true ETF); $(done078 2); $3" "SELECT string_agg(stage || ':' || symbols || ':' || gaps, ' | ' ORDER BY stage, symbols) FROM ($told078) q" pg_monitor)"
  [ "$got" = "$1" ] || fail "078: $2: $got"
}
is078 "opened::0 | week::0" "no gap" "SELECT 1"
is078 "opened:A, B:2 | week::0" "two gaps of one run" "$(gap078 02 B '1 hour'); $(gap078 02 A '1 hour')"
is078 "opened:A:1 | opened:B:1 | week::0" "the gaps of two runs" "$(gap078 02 A '1 hour'); $(gap078 03 B '2 hours')"
is078 "opened::0 | week::0" "a gap older than three hours, missed again" "$(gap078 02 A '181 minutes'); $(gap078 03 A '1 hour')"
is078 "opened:A:1 | week::0" "a gap the store took a day late" "$(gap078 02 A '25 hours' schwab '1 hour')"
[ "$(sql "BEGIN; INSERT INTO price_gaps (run_id, source, symbol, outcome, recorded_at) VALUES (gen_random_uuid(), 'schwab', 'S', 'x', now() - INTERVAL '1 day'); SELECT stored_at = now() FROM price_gaps; ROLLBACK" | grep -x -e t -e f)" = t ] || fail "078: a gap is not dated by when it was stored"
is078 "opened::0 | week::0" "a gap just under a week old" "$(gap078 02 A '167 hours')"
is078 "opened::0 | week:A:1" "a gap a week old, and one that has closed since" "$(gap078 02 A '169 hours'); $(gap078 02 B '169 hours'); $(fetch078 B full complete 3 '100 hours' "DATE '2026-12-31'")"
is078 "opened::0 | week::0" "a week and three hours" "$(gap078 02 A '171 hours 1 minute')"
many078=""
for n in $(seq -f 'N%02g' 1 23); do many078+="$(gap078 02 "$n" '1 hour'); "; done
is078 "opened:$(seq -f 'N%02g' -s ', ' 1 20) and 3 more:23 | week::0" "23 gaps of one run" "$many078 SELECT 1"
# Stocks whose prices ended: ten sessions before most others, by the NYSE's calendar; not a gap, a fund or one without prices.
stop078="$(list078 2 nasdaqlisted common false 'S1 S2 S3 S4 TEN NINE GAP NONE'); $(list078 2 otherlisted other true ETF); $(done078 2)"
for s in S1 S2 S3 S4; do stop078+="; $(fetch078 $s full complete 3 '9 days' "DATE '2026-12-01'"); $(fetch078 $s append complete 3 '1 day' "DATE '2026-12-31'")"; done
stop078+="; $(fetch078 TEN full complete 3 '1 day' "DATE '2026-12-16'"); $(fetch078 NINE full complete 3 '1 day' "DATE '2026-12-17'")
  ; $(fetch078 GAP full complete 3 '9 days' "DATE '2026-11-02'"); $(gap078 02 GAP '1 hour'); $(fetch078 ETF full complete 3 '1 day' "DATE '2026-11-02'")"
got="$(see078 "$stop078" "SELECT string_agg(symbol || ' ' || last_date || ' ' || others_last_date || ' ' || sessions_missing, ', ' ORDER BY symbol) FROM price_series_stopped")"
[ "$got" = "TEN 2026-12-16 2026-12-31 10" ] || fail "078: the stocks whose prices ended: $got"
sql "DELETE FROM migrations.schema_migrations WHERE name = '078_price_gaps.sql'; $(gap078 01 KEPT '1 hour')"
out="$(migrate 2>&1)" || fail "078 does not run again: $out"
[ "$(sql "SELECT count(*) FROM price_gaps")" = 1 ] || fail "078: run again it changed the rows"
if out="$( (
  echo "BEGIN; ALTER VIEW public.price_gaps_told OWNER TO pg_monitor;"
  cat "$chart/migrations/078_price_gaps.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "078: took over another role's view"; fi
grep -q '078: price_gaps_told belongs to another role' <<<"$out" || fail "078: with another role's view: $out"
sql "SET price.allow_delete = on; DELETE FROM price_gaps" >/dev/null

echo "== listing_snapshots becomes a compressed hypertable: rows, rights, triggers and view as before, and a batch of the store that holds the runs does not stop it (079)"
t=listing_snapshots
shape079() {
  [ "$(hyper071 $t)" = 1 ] && [ "$(policy $t)" = "7 days" ] && [ "$(segmentby $t)" = "run_id,source" ] && [ "$(orderby $t)" = "symbol:true,snapshot_date:true" ] ||
    fail "079, $1: hypertable $(hyper071 $t), policy $(policy $t), segmentby $(segmentby $t), orderby $(orderby $t)"
  [ "$(sql "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'p'")" = "PRIMARY KEY (run_id, source, symbol, snapshot_date)" ] || fail "079, $1: the key"
  [ "$(sql "SELECT count(*) FROM pg_index WHERE indrelid = 'public.$t'::regclass")" = 1 ] || fail "079, $1: an index beside the key"
  [ "$(sql "SELECT string_agg(column_name || ' ' || time_interval, ',') FROM timescaledb_information.dimensions WHERE hypertable_name = '$t'")" = "snapshot_date 7 days" ] || fail "079, $1: the chunks"
  [ "$(rights071 $t)" = "$rights079" ] || fail "079, $1: rights $(rights071 $t)"
  [ "$(sql "SELECT string_agg(conname, ' ' ORDER BY conname) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'c' AND convalidated")" \
    = "listing_snapshots_k1_status_check listing_snapshots_security_class_check listing_snapshots_source_check" ] || fail "079, $1: the checks"
}
again079() {
  sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '079'"
  migrate 2>&1
}
rights079="grafana:SELECT:false marketstore:INSERT:false marketstore:SELECT:false picks_check:SELECT:false pricereader:SELECT:false rig_reader:SELECT:false"
shape079 "on a new database"
[ "$(sql "SELECT to_regclass('migrations.${t}_before_079') IS NULL")" = t ] || fail "079: an empty old table was kept"
comments079="$(comments071 $t)" view079="$(rights071 ${t}_latest)" viewcomments079="$(comments071 ${t}_latest)"
# The views that read the table itself: its own, and 078's two.
readers079() { sql "SELECT string_agg(DISTINCT r.ev_class::regclass::text, ' ' ORDER BY r.ev_class::regclass::text) FROM pg_depend d
  JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid WHERE d.refobjid = '$1'::regclass AND d.deptype = 'n'"; }
views079="${t}_latest price_gaps_open price_series_stopped"
gaps079() { for v in price_gaps_open price_series_stopped; do echo "$(rights071 $v) $(comments071 $v) $(sql "SELECT md5(pg_get_viewdef('public.$v'::regclass))")"; done; }
gapviews079="$(gaps079)"
[ "$(readers079 "public.$t")" = "$views079" ] || fail "079, on a new database: read by $(readers079 "public.$t")"
checks079="$(sql "SELECT md5(string_agg(conname || pg_get_constraintdef(oid), ' ' ORDER BY conname)) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'c'")"
# The live shape before the file: a plain table under the old key, with its index, triggers, rights, comments and the view.
sql "SET session_replication_role = replica; DELETE FROM listing_snapshot_runs; DELETE FROM $t"
sql "SELECT remove_compression_policy('public.$t')" >/dev/null
sql "BEGIN; CREATE TABLE public.plain079 (LIKE public.$t INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING COMMENTS);
  DO \$\$ DECLARE g record; BEGIN
    EXECUTE format('COMMENT ON TABLE public.plain079 IS %L', obj_description('public.$t'::regclass, 'pg_class'));
    FOR g IN SELECT DISTINCT a.grantee::regrole AS r FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.plain079'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('REVOKE ALL ON public.plain079 FROM %s', g.r); END LOOP;
    FOR g IN SELECT a.grantee::regrole AS r, a.privilege_type AS p FROM pg_class c, aclexplode(c.relacl) a WHERE c.oid = 'public.$t'::regclass AND a.grantee <> c.relowner LOOP EXECUTE format('GRANT %s ON public.plain079 TO %s', g.p, g.r); END LOOP;
  END \$\$;
  ALTER TABLE public.$t RENAME TO gone079; ALTER TABLE public.gone079 RENAME CONSTRAINT ${t}_pkey TO gone079_pkey;
  ALTER TABLE public.plain079 RENAME TO $t; ALTER TABLE public.$t ADD CONSTRAINT ${t}_pkey PRIMARY KEY (run_id, source, symbol);
  CREATE INDEX ${t}_by_date ON public.$t (snapshot_date, source, symbol);
  CREATE TRIGGER ${t}_guard BEFORE INSERT ON public.$t FOR EACH ROW EXECUTE FUNCTION public.${t}_guard();
  CREATE TRIGGER ${t}_no_update BEFORE UPDATE ON public.$t FOR EACH ROW EXECUTE FUNCTION public.${t}_no_update();
  CREATE OR REPLACE VIEW public.${t}_latest AS $(sed -n "/CREATE OR REPLACE VIEW public.${t}_latest AS/,/;/p" "$chart"/migrations/045_*.sql | sed 1d)
  $(for v in price_gaps_open price_series_stopped; do sed -n "/^CREATE OR REPLACE VIEW public.$v AS/,/;/p" "$chart"/migrations/078_*.sql; done)
  DROP TABLE public.gone079; COMMIT"
[ "$(hyper071 $t)" = 0 ] && [ "$(rights071 $t)" = "$rights079" ] && [ "$(comments071 $t)" = "$comments079" ] && [ "$(readers079 "public.$t")" = "$views079" ] && [ "$(gaps079)" = "$gapviews079" ] || fail "079 fixture: not the plain table with its rights and comments"
run079() { echo "00000000-0000-0000-0079-$(printf '%012d' "$1")"; }
rows079() { # run number, date, rows: both sources, a whole run
  echo "INSERT INTO $t (run_id, snapshot_date, source, symbol, name, is_etf, cik, security_class, raw, received_at)
          SELECT '$(run079 "$1")', '$2', s, 'S' || n, 'Name ' || n, n % 2 = 0, n, 'common', jsonb_build_object('n', n, 's', s), '$2 21:01:00.123456-05'
            FROM unnest(ARRAY['nasdaqlisted', 'sec_company_tickers']) s, generate_series(1, $3) n"
}
done079() { echo "INSERT INTO listing_snapshot_runs (run_id, snapshot_date, row_counts, status, completed_at)
          VALUES ('$(run079 "$1")', '$2', '{\"nasdaqlisted\": $3, \"sec_company_tickers\": $3}', 'complete', now())"; }
for i in $(seq 1 12); do
  day="$(sql "SELECT date '2095-01-01' + 5 * $i")"
  sql "$(rows079 "$i" "$day" 30); $(done079 "$i" "$day" 30)"
done
sql "$(rows079 13 2095-01-06 7)" # an attempt that never completed is kept too, here with the only row of the third source
sql "INSERT INTO $t (run_id, snapshot_date, source, symbol, security_class, raw, received_at) VALUES ('$(run079 13)', '2095-01-06', 'otherlisted', 'OTHER', 'common', '{}', now())"
day="$(sql "SELECT date '2095-01-01' + 60")" # a second whole run on the last date: the view takes the later one
sql "$(rows079 15 "$day" 20); $(done079 15 "$day" 20)"
newest079() { sql "SELECT string_agg(DISTINCT run_id::text, ',') FROM ${t}_latest WHERE snapshot_date = '$day'"; }
before="$(sum071 $t)" latest="$(sum071 ${t}_latest)"
[ "${before% *}" = 775 ] && [ "${latest% *}" = 700 ] && [ "$(newest079)" = "$(run079 15)" ] || fail "079 fixture: $before rows, $latest in the view"
# Refused, and the table left as it was: a trigger of another name, one of its own that is off, a view it does not know.
refused079() { # what, the words of the refusal
  if out="$(again079)"; then fail "079: took $1"; fi
  grep -q "$2" <<<"$out" || fail "079: refused $1 for another reason: $out"
  [ "$(hyper071 $t)" = 0 ] && [ "$(sum071 $t)" = "$before" ] || fail "079: a refused run changed the table"
}
sql "CREATE TRIGGER t079 BEFORE INSERT ON $t FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()"
refused079 "a trigger of another name" "it has the trigger t079"
sql "DROP TRIGGER t079 ON $t; ALTER TABLE $t DISABLE TRIGGER ${t}_guard"
refused079 "a guard that is off" "it has the trigger ${t}_guard"
sql "ALTER TABLE $t ENABLE TRIGGER ${t}_guard; CREATE VIEW public.other079 AS SELECT symbol FROM $t"
refused079 "a view it does not know" "more than its views hangs on it: .*other079"
sql "DROP VIEW public.other079; ALTER VIEW price_gaps_open SET (security_invoker = true)"
refused079 "a view with an option, which making it again would clear" "the options of price_gaps_open"
sql "ALTER VIEW price_gaps_open RESET (security_invoker); CREATE RULE rule079 AS ON INSERT TO price_gaps_open DO INSTEAD SELECT 1 FROM $t"
refused079 "another rule of a view it knows" "more than its views hangs on it: rule rule079"
sql "DROP RULE rule079 ON price_gaps_open"
# What the file waits for, asked of its own function: of two transactions under 5 seconds old and idle, the one that keeps its snapshot.
sql "$(sed -n '/^CREATE FUNCTION migrations.waits_for_079/,/^\$f\$;/p' "$chart"/migrations/079_*.sql)"
young079() { # isolation level: what the file says of such a transaction, and whether it was still young
  rm -f "$work/fifo079" "$work/young079"
  mkfifo "$work/fifo079"
  psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <"$work/fifo079" >"$work/young079" 2>&1 &
  local reader=$!
  exec 9>"$work/fifo079"
  echo "SET application_name = 'young079'; BEGIN ISOLATION LEVEL $1; SELECT count(*) FROM listing_snapshot_complete_runs;" >&9
  printf '%s\n' '\echo begun' >&9
  for _ in $(seq 50); do
    grep -q begun "$work/young079" && break
    sleep 0.1
  done
  sql "SELECT coalesce(migrations.waits_for_079(pg_current_wal_lsn()), 'nothing') || ', ' ||
         (SELECT state || ' ' || (clock_timestamp() - xact_start < interval '5 seconds') FROM pg_stat_activity WHERE application_name = 'young079')"
  echo "COMMIT;" >&9
  exec 9>&-
  wait "$reader"
}
said="$(young079 'REPEATABLE READ')"
[ "$said" = "a transaction that began before the change is still open, idle in transaction true" ] || fail "079: of a young reader that keeps its snapshot the file says: $said"
said="$(young079 'READ COMMITTED')"
[ "$said" = "nothing, idle in transaction true" ] || fail "079: of a young reader that keeps none the file says: $said"
sql "DROP FUNCTION migrations.waits_for_079(pg_lsn)"
# While the file waits for an older transaction, its copy made, a batch of the store comes: it reads the run's status,
# writes the run and then its rows, in one transaction, so it holds the runs while it queues for the table. The file must
# still get its change of names, and the batch must land in the new table.
rm -f "$work/fifo079"
mkfifo "$work/fifo079"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <"$work/fifo079" >"$work/old079" 2>&1 &
older=$!
exec 9>"$work/fifo079"
echo "BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM listing_snapshot_complete_runs;" >&9
printf '%s\n' '\echo begun' >&9
for _ in $(seq 50); do
  grep -q begun "$work/old079" && break
  sleep 0.2
done
grep -q begun "$work/old079" || fail "079: the older transaction did not begin: $(cat "$work/old079")"
sleep 6 # the file waits for a transaction open for 5 seconds
# A writer that has the table when the file starts: the file tries again and again, and never queues for it.
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "BEGIN; INSERT INTO $t (run_id, snapshot_date, source, symbol, security_class, raw, received_at) VALUES ('$(run079 13)', '2095-01-06', 'nasdaqlisted', 'HELD', 'common', '{}', now()); SELECT pg_sleep(8); COMMIT" >"$work/first079" 2>&1 &
first=$!
for _ in $(seq 50); do
  [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND mode = 'RowExclusiveLock' AND granted")" = 1 ] && break
  sleep 0.1
done
again079 >"$work/mig079" 2>&1 &
moving=$!
tried=""
for _ in $(seq 60); do
  [ "$(sql "SELECT count(*) FROM pg_locks WHERE relation = 'public.$t'::regclass AND NOT granted")" = 0 ] || fail "079: the file queued for the table behind a writer"
  [ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event = 'PgSleep'")" = 2 ] && tried=1 && break
  sleep 0.1
done
[ -n "$tried" ] || fail "079: the file did not wait for the writer that had the table: $(cat "$work/mig079")"
wait "$first" || fail "079: the writer that had the table failed: $(cat "$work/first079")"
waiting=""
for _ in $(seq 150); do
  [ "$(sql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE l.relation = 'public.$t'::regclass AND l.mode = 'ShareRowExclusiveLock' AND l.granted AND a.wait_event = 'PgSleep'")" = 1 ] && waiting=1 && break
  sleep 0.2
done
[ -n "$waiting" ] || fail "079: the file did not wait with its copy made: $(cat "$work/mig079")"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/store079" 2>&1 <<SQL &
SET ROLE marketstore;
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('$(run079 14)', 0));
SELECT status FROM listing_snapshot_runs WHERE run_id = '$(run079 14)';
INSERT INTO listing_snapshot_runs (run_id, snapshot_date, status) VALUES ('$(run079 14)', '2095-03-10', 'loading');
$(rows079 14 2095-03-10 3);
COMMIT;
SQL
store=$!
queued=""
for _ in $(seq 50); do
  [ "$(sql "SELECT count(*) FROM pg_locks w JOIN pg_locks r USING (pid) WHERE w.relation = 'public.$t'::regclass AND NOT w.granted AND r.relation = 'public.listing_snapshot_runs'::regclass AND r.mode = 'RowExclusiveLock' AND r.granted")" = 1 ] && queued=1 && break
  sleep 0.1
done
[ -n "$queued" ] || fail "079: no batch that holds the runs was queued for the table, so the case was not tried: $(cat "$work/store079")"
# And a second batch of that run, which waits for the first one's advisory lock, not for the file, and is soon 5 seconds old.
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" >"$work/second079" 2>&1 <<SQL &
SET ROLE marketstore;
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('$(run079 14)', 0));
$(rows079 14 2095-03-10 3) ON CONFLICT DO NOTHING;
COMMIT;
SQL
second=$!
sleep 6
[ "$(sql "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted")" = 1 ] || fail "079: no second batch waits for the first: $(cat "$work/second079")"
# Readers go on meanwhile, whatever else waits; a try for the change of names holds them up for half a second.
[ "$(sql "SET ROLE rig_reader; SET lock_timeout = '3s'; SELECT count(*) FROM $t WHERE run_id = '$(run079 1)'")" = 60 ] && [ "$(sql "SET ROLE pricereader; SET lock_timeout = '3s'; SELECT count(*) FROM ${t}_latest")" = "${latest% *}" ] &&
  [ "$(sql "SET ROLE pricereader; SET lock_timeout = '3s'; SELECT count(*) FROM price_gaps_open")" = 0 ] ||
  fail "079: a reader is held up while the file waits"
echo "SELECT 'rows ' || count(*) FROM ${t}_latest; COMMIT;" >&9
exec 9>&-
wait "$older" || fail "079: the older transaction failed: $(cat "$work/old079")"
grep -qx "rows ${latest% *}" "$work/old079" || fail "079: the older transaction read $(cat "$work/old079")"
wait "$moving" || fail "079 with a batch of the store queued: $(cat "$work/mig079")"
wait "$store" || fail "079: the queued batch failed: $(cat "$work/store079")"
wait "$second" || fail "079: the second batch failed: $(cat "$work/second079")"
[ "$(sql "SELECT count(*) FROM $t WHERE run_id = '$(run079 14)'")" = 6 ] || fail "079: the queued batch is not in the new table"
before="$(sum071 "migrations.${t}_before_079")"
[ "${before% *}" = 776 ] || fail "079: the old table holds $before, not the 775 rows and the first writer's"
[ "$(newest079)" = "$(run079 15)" ] || fail "079: the view takes another run of a date with two: $(newest079)"
grep -q "copied and compared, rows and hash $before" "$work/mig079" || fail "079: did not say what it copied: $(cat "$work/mig079")"
shape079 "over a table with rows"
[ "$(sum071 "(SELECT * FROM $t WHERE run_id <> '$(run079 14)')")" = "$before" ] && [ "$(sum071 ${t}_latest)" = "$latest" ] || fail "079: the rows differ after the change"
before="$(sum071 $t)" # with the queued batch, for what follows
[ "$(readers079 "public.$t")" = "$views079" ] && [ -z "$(readers079 "migrations.${t}_before_079")" ] || fail "079: the new table is read by $(readers079 "public.$t"), the old one by $(readers079 "migrations.${t}_before_079")"
[ "$(gaps079)" = "$gapviews079" ] || fail "079: 078's views differ after the change"
[ -z "$(rights071 "migrations.${t}_before_079")" ] || fail "079: the old copy can be read"
[ "$(rights071 ${t}_latest)" = "$view079" ] && [ "$(comments071 ${t}_latest)" = "$viewcomments079" ] && [ "$(comments071 $t)" = "$comments079" ] || fail "079: the view's rights, or a comment, differ"
[ "$(sql "SELECT md5(string_agg(conname || pg_get_constraintdef(oid), ' ' ORDER BY conname)) FROM pg_constraint WHERE conrelid = 'public.$t'::regclass AND contype = 'c'")" = "$checks079" ] || fail "079: a check differs"
[ "$(sql "SELECT count(*) FROM pg_proc WHERE pronamespace = 'migrations'::regnamespace AND proname LIKE '%\\_079'")" = 0 ] || fail "079: a wrapper was left behind"
# The same rules hold on it, on compressed chunks too.
sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
[ "$(sum071 $t)" = "$before" ] && [ "$(sum071 ${t}_latest)" = "$latest" ] || fail "079: compressing changed the rows"
ruled079() {
  if out="$(sql "$1" 2>&1)"; then fail "079: took $2"; fi
  grep -q "$3" <<<"$out" || fail "079: refused $2 for another reason: $out"
}
# A symbol the run does not hold: one it holds is refused by the key before the trigger is asked.
ruled079 "INSERT INTO $t (run_id, snapshot_date, source, symbol, security_class, raw, received_at) VALUES ('$(run079 1)', '2095-01-06', 'nasdaqlisted', 'NEW', 'common', '{}', now())" "a row of a complete run" "no row may join it"
ruled079 "$(rows079 14 2095-03-11 1)" "a row dated otherwise than its run" "a row is dated"
ruled079 "UPDATE $t SET name = 'x' WHERE run_id = '$(run079 2)'" "a change of a row" "append-only"
sql "SET ROLE marketstore; $(rows079 14 2095-03-10 3) ON CONFLICT DO NOTHING" || fail "079: a repeat into a compressed chunk is an error"
[ "$(sum071 $t)" = "$before" ] || fail "079: a repeat into a compressed chunk changed the rows"
sql "SET ROLE marketstore; $(rows079 14 2095-03-10 5) ON CONFLICT DO NOTHING; $(done079 14 2095-03-10 5)" || fail "079: a run does not complete over compressed rows"
[ "$(sql "SELECT count(*) FROM ${t}_latest WHERE snapshot_date = '2095-03-10'")" = 10 ] || fail "079: the view does not show the run completed after the change"
# The files before it run again on the compressed table, as after a lost ledger: 014 makes its index again, this one takes it away.
before="$(sum071 $t)"
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) IN ('014', '036', '041', '045', '077', '078')"
out="$(again079)" || fail "014, 036, 041, 045, 077, 078 and 079 on the compressed table: $out"
[ "$(sum071 $t)" = "$before" ] || fail "079 run again changed the rows"
shape079 "run again"
sql "SELECT remove_compression_policy('public.$t'); SELECT add_compression_policy('public.$t', INTERVAL '99 days')" >/dev/null
if out="$(again079)"; then fail "079: took a table with another policy for its own"; fi
grep -q "not the one this file makes: its policy" <<<"$out" || fail "079: refused another policy for another reason: $out"
sql "SELECT remove_compression_policy('public.$t')" >/dev/null
out="$(migrate 2>&1)" || fail "079: did not put its policy back: $out"
# A purge under Nasdaq's terms is one DELETE on each table.
sec079() { sum071 "(SELECT * FROM $1 WHERE source = 'sec_company_tickers')"; }
for of in "$t" "migrations.${t}_before_079"; do
  [ "$(sql "SELECT string_agg(DISTINCT source, ' ' ORDER BY source) FROM $of")" = "nasdaqlisted otherlisted sec_company_tickers" ] || fail "079: $of does not hold every source, so the purge proves nothing"
done
kept="$(sec079 "$t") and $(sec079 "migrations.${t}_before_079")"
sql "SELECT compress_chunk(c, true) FROM show_chunks('public.$t') c" >/dev/null
sql "DELETE FROM $t WHERE source IN ('nasdaqlisted', 'otherlisted'); DELETE FROM migrations.${t}_before_079 WHERE source IN ('nasdaqlisted', 'otherlisted')"
[ "$(sum071 "$t") and $(sum071 "migrations.${t}_before_079")" = "$kept" ] || fail "079: a purge left rows, or took others"
sql "SET session_replication_role = replica; DELETE FROM listing_snapshot_runs; DELETE FROM $t; DROP TABLE migrations.${t}_before_079"
[ "$(sql "SELECT _timescaledb_functions.start_background_workers()")" = t ] || fail "079: the job scheduler did not start again"

echo "== a monthly plan is named by its hash, its rehearsals are kept as they ended, and nothing of either is changed (080)"
mp="monthly_plans monthly_rehearsal_results monthly_rehearsals"
[ "$(reads monthly_rehearsal_writer INSERT)" = "$mp" ] || fail "080: the rehearsal's login inserts into $(reads monthly_rehearsal_writer INSERT)"
[ "$(reads monthly_rehearsal_writer SELECT)" = "forward_log_entries forward_log_events forward_log_lines forward_log_message_lines forward_log_rankings $mp" ] ||
  fail "080: the rehearsal's login reads $(reads monthly_rehearsal_writer SELECT)"
[ "$(reads monthly_rehearsal_writer 'UPDATE, DELETE, TRUNCATE')" = "" ] || fail "080: the rehearsal's login can change something"
[ "$(sql "SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p') AND relname ~ '^(forward_log|operator_pick)' AND has_any_column_privilege('monthly_rehearsal_writer', oid, 'INSERT, UPDATE')")" = 0 ] ||
  fail "080: the rehearsal's login can write a column of the log"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'monthly_rehearsal_writer'")" = 0 ] || fail "080: the rehearsal's login is a member of a role"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('monthly_rehearsal_writer', oid, 'CREATE')")" = 0 ] || fail "080: the rehearsal's login can create in a schema"
[ "$(sql "SELECT string_agg(s, ' ' ORDER BY s) FROM pg_roles, unnest(rolconfig) s WHERE rolname = 'monthly_rehearsal_writer'")" = "idle_in_transaction_session_timeout=60s log_min_messages=panic statement_timeout=120s" ] ||
  fail "080: the rehearsal's login has other settings, or what it has refused would be logged"
if out="$(sql "SET SESSION AUTHORIZATION monthly_rehearsal_writer; SET log_min_messages = 'warning'" 2>&1)"; then fail "080: the rehearsal's login can turn its logging back on"; fi
# A right on one column counts too, and so do the server's own roles, the exporter's pg_monitor among them.
who080="$(sql "SELECT string_agg(r.rolname, ' ' ORDER BY r.rolname) FROM pg_roles r WHERE NOT r.rolsuper AND r.rolname NOT IN ('pg_read_all_data', 'pg_write_all_data')
  AND EXISTS (SELECT FROM unnest(ARRAY['monthly_plans', 'monthly_rehearsals', 'monthly_rehearsal_results']) t WHERE has_any_column_privilege(r.oid, t, 'SELECT, INSERT, UPDATE') OR has_table_privilege(r.oid, t, 'DELETE, TRUNCATE'))")"
[ "$who080" = "forward_log_writer monthly_rehearsal_writer" ] || fail "080: the plans and rehearsals are reached by $who080"
image080="rig@sha256:$(printf 'a%.0s' {1..64})"
# plan080 MARK: a plan's text; store080 TEXT [NAME] [FROM] [IMAGE]
plan080() { echo "{\"from\": \"2027-02\", \"image\": \"$image080\", \"kind\": \"monthly_plan\", \"mark\": \"$1\"}"; }
store080() {
  echo "INSERT INTO monthly_plans (plan_sha256, from_period, image, document)
    VALUES (coalesce(nullif('${2:-}', ''), encode(sha256(convert_to('$1', 'UTF8')), 'hex')), '${3:-2027-02}', '${4:-$image080}', '$1')"
}
as080() { sql "SET ROLE monthly_rehearsal_writer; $1"; }
bad080() { # what, error, statement
  local out
  if out="$(as080 "$3" 2>&1)"; then fail "080: took $1"; fi
  grep -q -e "$2" <<<"$out" || fail "080: $1 failed for another reason: $out"
}
as080 "$(store080 "$(plan080 one)")" >/dev/null || fail "080: the login cannot store a plan"
bad080 "a plan under another hash" monthly_plans_named_by_hash "$(store080 "$(plan080 two)" "$(printf '0%.0s' {1..64})")"
bad080 "a plan whose month is another" monthly_plans_as_written "$(store080 "$(plan080 two)" '' 2027-03)"
bad080 "a plan whose image is another" monthly_plans_as_written "$(store080 "$(plan080 two)" '' '' "rig@sha256:$(printf 'b%.0s' {1..64})")"
bad080 "a text that is no plan" monthly_plans_as_written "$(store080 '{"from": "2027-02"}')"
bad080 "a text of another kind" monthly_plans_as_written "$(
  other="$(plan080 two)"
  store080 "${other/monthly_plan/weekly_plan}"
)"
bad080 "an image by its tag" monthly_plans_image_check "$(
  tagged="$(plan080 two)"
  store080 "${tagged/"$image080"/rig:v0.27.0}" '' '' rig:v0.27.0
)"
bad080 "a plan stored at another time" "its transaction's own time" "INSERT INTO monthly_plans (plan_sha256, from_period, image, document, stored_at)
  SELECT encode(sha256(convert_to(d, 'UTF8')), 'hex'), '2027-02', '$image080', d, now() - interval '1 day' FROM (VALUES ('$(plan080 two)')) v(d)"
one080="$(sql "SELECT plan_sha256 FROM monthly_plans")"
bad080 "a rehearsal on another image than the plan's" monthly_rehearsals_of_plan "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role)
  VALUES (gen_random_uuid(), '$one080', 'rig@sha256:$(printf 'b%.0s' {1..64})', 'live')"
[ "$(sql "SELECT count(*) FROM monthly_plan_state")" = 0 ] || fail "080: a state before any live rehearsal"
entry080='{"entries": [{"book": "contribution", "id": "m"}]}'
# ran080 N BEGAN-AGO ROLE [OUTCOME]: a rehearsal that began then and, with an outcome, ended 30 minutes later. replica: the guard of the times is off.
ran080() {
  echo "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role, began_at) VALUES ('00000000-0000-0000-0000-00000000080$1', '$one080', '$image080', '$3', now() - interval '$2')"
  [ -z "${4:-}" ] || echo "; INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document, ended_at)
    VALUES ('00000000-0000-0000-0000-00000000080$1', '$4', '2026-12-31', now(), '$entry080', now() - interval '$2' + interval '30 minutes')"
}
# What the exporter runs, as the login it runs as.
exported080() {
  RENDER="$work/render.yaml" QUERY="$1" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])[os.environ["QUERY"]]["query"])'
}
query080="$(exported080 monthly_plan)"
open080="$(exported080 monthly_open)"
state080() { # rows: "passed-hours-ago stopped", rolled back
  sql "BEGIN; SET LOCAL session_replication_role = replica; $1; SET LOCAL session_replication_role = origin; SET LOCAL ROLE pg_monitor;
    SELECT 'got ' || CASE passed_at WHEN 0 THEN 'never' ELSE round(((extract(epoch FROM now()) - passed_at) / 3600)::numeric, 1)::text END || ' ' || stopped::boolean FROM ($query080) q; ROLLBACK" | sed -n 's/^got //p'
}
is080() {
  local got
  got="$(state080 "$3")"
  [ "$got" = "$1" ] || fail "080: $2: $got"
}
is080 "" "a candidate's rehearsal is not the live plan's" "$(ran080 1 '5 hours' candidate passed)"
is080 "never false" "a bad night alone" "$(ran080 1 '5 hours' live night)"
is080 "4.5 false" "a pass" "$(ran080 1 '5 hours' live passed)"
is080 "28.5 false" "a bad night after a pass" "$(ran080 1 '29 hours' live passed); $(ran080 2 '5 hours' live night)"
is080 "28.5 true" "a fault of the plan after a pass" "$(ran080 1 '29 hours' live passed); $(ran080 2 '5 hours' live plan); $(ran080 3 '3 hours' live night)"
is080 "2.5 false" "a pass after it" "$(ran080 1 '5 hours' live plan); $(ran080 2 '3 hours' live passed)"
# ended080 N AGO OUTCOME: run N, which ran080 began without an end, ended then.
ended080() { echo "INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document, ended_at) VALUES ('00000000-0000-0000-0000-00000000080$1', '$3', '2026-12-31', now(), '$entry080', now() - interval '$2')"; }
is080 "3.0 false" "a pass that began first and ended last" "$(ran080 1 '6 hours' live); $(ran080 2 '5 hours' live plan); $(ended080 1 '3 hours' passed)"
is080 "4.5 true" "a fault that began first and ended last" "$(ran080 1 '6 hours' live); $(ran080 2 '5 hours' live passed); $(ended080 1 '3 hours' plan)"
is080 "4.0 true" "a fault and a pass that ended at the same moment" "$(ran080 1 '6 hours' live); $(ran080 2 '5 hours' live); $(ended080 1 '4 hours' plan); $(ended080 2 '4 hours' passed)"
is080 "28.5 false" "a run that may still be running" "$(ran080 1 '29 hours' live passed); $(ran080 2 '1 hour' live)"
is080 "28.5 true" "a run that was killed" "$(ran080 1 '29 hours' live passed); $(ran080 2 '3 hours' live)"
[ "$(sql "BEGIN; $(ran080 1 '0 hours' live); SELECT 'got ' || (first_open = forward_log_first_open(coming_period)) || ' ' || (first_open = (SELECT min(o) FROM generate_series(0, 2) k,
  forward_log_first_open(to_char(now() AT TIME ZONE 'America/New_York' + make_interval(months => k), 'YYYY-MM')) o WHERE o > now())) FROM monthly_plan_state; ROLLBACK" | sed -n 's/^got //p')" = "true true" ] ||
  fail "080: the coming month's first open"
# The plan that the newest live run is of: another plan, rehearsed later, takes the first one's place, its own state with it.
later080="$(plan080 other)"
as080 "$(store080 "${later080/2027-02/2099-12}" '' 2099-12)" >/dev/null
other080="$(sql "SELECT plan_sha256 FROM monthly_plans WHERE plan_sha256 <> '$one080'")"
second080="$(ran080 2 '3 hours' live)"
is080 "never true" "a second live plan, killed in its first run" "$(ran080 1 '5 hours' live passed); ${second080/"$one080"/$other080}"
# A plan for a month far ahead, one for a month long past and one for the coming month itself: both answers of `holds`, and its edge, on any day.
coming="$(sql "SELECT period FROM ($open080) o")"
now080="$(plan080 now)"
as080 "$(store080 "${now080/2027-02/$coming}" '' "$coming")" >/dev/null
now080="$(sql "SELECT plan_sha256 FROM monthly_plans WHERE document LIKE '%\"mark\": \"now\"%'")"
past080="$(plan080 past)"
as080 "$(store080 "${past080/2027-02/2026-01}" '' 2026-01)" >/dev/null
past080="$(sql "SELECT plan_sha256 FROM monthly_plans WHERE from_period = '2026-01'")"
for asked in "$other080 2099-12 0" "$past080 2026-01 1" "$now080 $coming 1"; do
  read -r sha from holds <<<"$asked"
  got="$(sql "BEGIN; SET LOCAL session_replication_role = replica; $(ran080 1 '5 hours' live passed); ${second080/"$one080"/$sha}; SET LOCAL session_replication_role = origin; SET LOCAL ROLE pg_monitor;
  SELECT 'got ' || q.plan || ' ' || q.from_period || ' ' || (q.coming_period = v.coming_period) || ' ' || q.holds || ' ' || (o.period = v.coming_period AND o.first_open = extract(epoch FROM v.first_open)) FROM ($query080) q, ($open080) o, monthly_plan_state v; ROLLBACK" | sed -n 's/^got //p')"
  [ "$got" = "${sha:0:12} $from true $holds true" ] || fail "080: the exporter's row of the plan from $from: $got"
done
for entries in '{}' '{"entries": []}' '{"entries": [{}]}' '{"entries": [null]}' '{"entries": [{"book": "contribution"}]}' '{"entries": {"book": "contribution", "id": "m"}}' '{"entries": [[{"book": "contribution", "id": "m"}]]}'; do
  bad080 "a pass that names no entry, $entries" monthly_rehearsal_results_ranked "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role) VALUES ('00000000-0000-0000-0000-000000000809', '$one080', '$image080', 'live');
    INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document) VALUES ('00000000-0000-0000-0000-000000000809', 'passed', '2026-12-31', now(), '$entries')"
done
for lacks in "NULL, now()" "'2026-12-31', NULL"; do
  bad080 "a pass without its session or its moment" monthly_rehearsal_results_ranked "INSERT INTO monthly_rehearsals (run_id, plan_sha256, image, role) VALUES ('00000000-0000-0000-0000-000000000809', '$one080', '$image080', 'live');
    INSERT INTO monthly_rehearsal_results (run_id, outcome, session, as_of, document) VALUES ('00000000-0000-0000-0000-000000000809', 'passed', $lacks, '$entry080')"
done
# The coming month on both sides of a first open: the view's own text, with a time in place of now().
view080="$(sql "SELECT pg_get_viewdef('public.monthly_plan_state'::regclass)")"
grep -q 'now()' <<<"$view080" || fail "080: the view does not read the time"
coming080() { # the time, SQL
  local at="($1)"
  sql "BEGIN; $(ran080 1 '0 hours' live); SELECT 'got ' || coming_period FROM (${view080//now()/$at}) v; ROLLBACK" | sed -n 's/^got //p'
}
view080="${view080%;}"
# The month that is recorded next is known with no plan at all, and is the view's.
open_at080() { sql "BEGIN; SET LOCAL ROLE pg_monitor; SELECT 'got ' || period || ' ' || (first_open = extract(epoch FROM forward_log_first_open(period))) FROM (${open080//now()/($1)}) o; ROLLBACK" | sed -n 's/^got //p'; }
[ "$(open_at080 "forward_log_first_open('2027-01') - interval '1 minute'") $(open_at080 "forward_log_first_open('2027-01')") $(open_at080 "timestamptz '2027-01-31 23:30 America/New_York'")" = "2027-01 true 2027-02 true 2027-02 true" ] ||
  fail "080: the exporter's coming month"
[ "$(coming080 "forward_log_first_open('2027-01') - interval '1 minute'") $(coming080 "forward_log_first_open('2027-01')") $(coming080 "timestamptz '2027-01-31 23:30 America/New_York'")" = "2027-01 2027-02 2027-02" ] ||
  fail "080: the coming month around a first open and a month's last evening"
for change in "UPDATE monthly_plans SET from_period = '2027-03'" "DELETE FROM monthly_rehearsals" "TRUNCATE monthly_rehearsal_results"; do
  bad080 "$change" 'permission denied for' "$change"
  if out="$(sql "$change" 2>&1)"; then fail "080: the owner ran $change"; fi
  grep -q 'append-only\|insert-only\|never' <<<"$out" || fail "080: the owner's $change was refused for another reason: $out"
done
[ -z "$(sql "SELECT attrelid::regclass || '.' || attname FROM pg_attribute WHERE attrelid IN ('public.monthly_plans'::regclass, 'public.monthly_rehearsals'::regclass, 'public.monthly_rehearsal_results'::regclass)
  AND attnum > 0 AND NOT attisdropped AND col_description(attrelid, attnum) IS NULL")" ] || fail "080: a column has no comment"
# A second run of the file changes nothing it holds, and no right.
as080 "$(ran080 1 '0 hours' live passed | sed "s/ + interval '30 minutes'//")" >/dev/null || fail "080: the login cannot store a rehearsal"
held080() {
  sql "SELECT md5(concat((SELECT string_agg(p::text, '|' ORDER BY plan_sha256) FROM monthly_plans p), (SELECT string_agg(r::text, '|' ORDER BY run_id) FROM monthly_rehearsals r),
    (SELECT string_agg(x::text, '|' ORDER BY run_id) FROM monthly_rehearsal_results x), (SELECT string_agg(c.relacl::text, '|' ORDER BY c.relname) FROM pg_class c WHERE c.relname ~ '^monthly_(plans|plan_state|rehearsals|rehearsal_results)$')))"
}
before080="$(held080)"
sql "DELETE FROM migrations.schema_migrations WHERE name = '080_monthly_plans.sql'"
out="$(migrate 2>&1)" || fail "080 re-run: $out"
[ "$(held080)" = "$before080" ] || fail "080 re-run changed the rows or the rights"
[ "$(sql "SELECT (SELECT count(*) FROM monthly_plans) || ' ' || (SELECT count(*) FROM monthly_rehearsal_results)")" = "4 1" ] || fail "080: the rows are not there"

echo "== the check of a month's picks: reads what it needs, adds checks and changes nothing, and two words of the second source (081)"
reads081="$(sql "SELECT string_agg(n.nspname || '.' || c.relname, ' ' ORDER BY n.nspname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^_?timescaledb'
    AND has_any_column_privilege('picks_check', c.oid, 'SELECT')")"
[ "$reads081" = "derived.pick_checks derived.pick_headline_answers picks_check.events picks_check.forward_log_entries picks_check.forward_log_lines picks_check.forward_log_rankings picks_check.security_symbols public.corporate_actions public.listing_snapshots public.price_daily public.price_fetches public.universe_quotes" ] ||
  fail "081: picks_check reads $reads081"
[ "$(sql "SELECT string_agg(c.oid::regclass::text || ':' || p, ' ') FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  CROSS JOIN (VALUES ('INSERT'), ('UPDATE')) v(p) WHERE c.relkind IN ('r', 'p', 'v', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^_?timescaledb' AND has_any_column_privilege('picks_check', c.oid, p)")" = "derived.pick_checks:INSERT" ] || fail "081: picks_check writes elsewhere"
[ "$(sql "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p', 'v', 'f') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname !~ '^_?timescaledb' AND (has_table_privilege('picks_check', c.oid, 'DELETE') OR has_table_privilege('picks_check', c.oid, 'TRUNCATE'))")" = 0 ] || fail "081: picks_check can delete"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE has_schema_privilege('picks_check', oid, 'CREATE')")" = 0 ] || fail "081: picks_check can create in a schema"
[ "$(sql "SELECT count(*) FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member WHERE r.rolname = 'picks_check'")" = 0 ] || fail "081: picks_check is a member of a role"
row081() { # symbol second_source still_open [period]
  echo "SET ROLE picks_check; INSERT INTO derived.pick_checks (run_id, period, ranked_on, ranking_read_at, symbol, second_source, being_bought, found, still_open, headlines_unread, answers_known, code_version)
    VALUES ('00000000-0000-0000-0000-000000000081', '${4:-2027-02}', '2027-01-29', '2027-01-30 02:00+00', '$1', $2, false, '{}', '$3', 0, 0, 'unknown')"
}
bad081() { # what, constraint or message, statement
  if out="$(sql "$3" 2>&1)"; then fail "081: took $1"; fi
  grep -q "$2" <<<"$out" || fail "081: $1 refused for another reason: $out"
}
sql "$(row081 AAA "'agrees'" '{}')"
sql "$(row081 BBB NULL '{Last price not compared with a second source}')"
[ "$(sql "SELECT count(*) || ' ' || bool_and(checked_at > now() - INTERVAL '1 minute') FROM derived.pick_checks")" = "2 true" ] || fail "081: the rows as stored"
bad081 "another word of the second source" "pick_checks_second" "$(row081 CCC "'20.50'" '{}')"
bad081 "a stock without a word as checked" "pick_checks_no_word" "$(row081 CCC NULL '{}')"
bad081 "a stock twice in one check" "pick_checks_pkey" "$(row081 AAA "'differs'" '{}')"
bad081 "no month" "pick_checks_period" "$(row081 CCC "'agrees'" '{}' 2027-13)"
bad081 "a time of its own" "permission denied" "SET ROLE picks_check; INSERT INTO derived.pick_checks (run_id, checked_at) VALUES (gen_random_uuid(), now())"
bad081 "a change of a check" "permission denied" "SET ROLE picks_check; UPDATE derived.pick_checks SET being_bought = true"
bad081 "a deletion of a check" "permission denied" "SET ROLE picks_check; DELETE FROM derived.pick_checks"
bad081 "a change of the ranking" "permission denied" "SET ROLE picks_check; UPDATE public.forward_log_rankings SET rank = 1"
bad081 "a row in the ranking" "permission denied" "SET ROLE picks_check; INSERT INTO public.forward_log_rankings DEFAULT VALUES"
bad081 "an answer of its own" "permission denied" "SET ROLE picks_check; INSERT INTO derived.pick_headline_answers (symbol, headlines, kind, words, answered_by) VALUES ('AAA', '1-00000000', 'nothing', 'x', 'x')"
bad081 "a read of an account table" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.orders"
bad081 "a read of every entry" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.forward_log_entries"
bad081 "a read of every symbol" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.security_symbols"
[ "$(sql "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'picks_check' AND c.reloptions @> ARRAY['security_barrier=true']")" = 5 ] ||
  fail "081: a view of picks_check is no barrier"
# A list made of licensed data is there, and the login finds nothing of it; the other entries are all there.
[ "$(sql "BEGIN; SET ROLE forward_log_writer; $(dentry); $dline; $drank; SET CONSTRAINTS ALL IMMEDIATE; RESET ROLE;
      SELECT (SELECT count(*) FROM public.forward_log_entries) - (SELECT count(*) FROM picks_check.forward_log_entries),
        (SELECT count(*) FROM public.forward_log_lines WHERE entry_id = '$E5'), (SELECT count(*) FROM public.forward_log_rankings WHERE entry_id = '$E5');
      SET ROLE picks_check;
      SELECT (SELECT count(*) FROM picks_check.forward_log_entries WHERE entry_id = '$E5'), (SELECT count(*) FROM picks_check.forward_log_lines WHERE entry_id = '$E5'),
        (SELECT count(*) FROM picks_check.forward_log_rankings WHERE entry_id = '$E5');
      ROLLBACK" | paste -sd ' ' -)" = "1|1|2 0|0|0" ] || fail "081: an entry that is not free is shown, or a free one is not"
[ "$(sql "BEGIN; SET ROLE forward_log_writer; $(entry "$E5" 2099-05 contribution "'m9'" 12 NULL "$(hx 99)" "$(hx ab)"); $(line "$E5" 1 AAA 5 "$r0"); $(ranking "$E5" AAA 1);
      SET ROLE picks_check;
      SELECT (SELECT count(*) FROM picks_check.forward_log_entries WHERE entry_id = '$E5'), (SELECT count(*) FROM picks_check.forward_log_lines WHERE entry_id = '$E5'),
        (SELECT string_agg(symbol || rank, ' ') FROM picks_check.forward_log_rankings WHERE entry_id = '$E5');
      ROLLBACK")" = "1|1|AAA1" ] || fail "081: a free entry is not shown whole"
[ "$(sql "BEGIN; WITH i AS (INSERT INTO securities (name, security_class, first_seen, first_run_id, minted_for)
        VALUES ('PICKS', 'common', '2090-01-01', gen_random_uuid(), 'new_symbol') RETURNING security_id)
      INSERT INTO security_symbols (security_id, source, symbol, valid_from) SELECT i.security_id, x, 'PICKS', '2090-01-01' FROM i, unnest(ARRAY['listing', 'schwab', 'sec']) x;
      SET ROLE picks_check; SELECT string_agg(source, ' ') FROM picks_check.security_symbols WHERE symbol = 'PICKS'; ROLLBACK")" = "listing" ] || fail "081: a symbol that is not an exchange's own is shown"
[ "$(sql "SELECT string_agg(t || ':' || p || ':' || cols, ' ' ORDER BY t, p) FROM (SELECT table_name AS t, privilege_type AS p, string_agg(column_name, ',' ORDER BY column_name) AS cols
      FROM information_schema.column_privileges WHERE grantee = 'picks_check' AND table_schema = 'derived' GROUP BY 1, 2) x")" = "pick_checks:INSERT:answers_known,being_bought,code_version,found,headlines_unread,period,ranked_on,ranking_read_at,run_id,second_source,still_open,symbol pick_checks:SELECT:answers_known,checked_at,period,ranking_read_at pick_headline_answers:SELECT:answered_at,headlines,kind,symbol,words" ] ||
  fail "081: the columns picks_check reads and writes"
bad081 "a read of every event" "permission denied" "SET ROLE picks_check; SELECT count(*) FROM public.events"
# As the login itself, since SET ROLE takes no role settings: an unqualified `events` is headlines alone, and what check.py asks for can be read.
sql "INSERT INTO public.events (received_at, symbol, event_type, source, source_event_id, published_at, known_at, payload, content_hash)
  SELECT now(), 'PICKA', t, 'test081', t, now(), now(), '{\"headline\": \"PICKA to merge\"}', '\\x00' FROM unnest(ARRAY['headline', 'filing']) t"
sql "ALTER ROLE picks_check LOGIN PASSWORD 'picks-test'"
as081() { PGPASSWORD=picks-test psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -h "${PGHOST:-localhost}" -U picks_check -d "$db" -c "$1"; }
[ "$(as081 "SELECT string_agg(event_type, ' ') FROM events WHERE symbol = 'PICKA'")" = "headline" ] || fail "081: what picks_check finds under events"
as081 "SELECT count(*) FROM price_series('PICKA', now())" >/dev/null || fail "081: the price series"
as081 "SELECT count(*) FROM forward_log_entries e WHERE forward_log_tags_free(e.vendor_tags, e.subscription_ids)" >/dev/null || fail "081: the ranking"
as081 "SELECT string_agg(DISTINCT security_id::text, ' ') FROM security_symbols WHERE source = 'listing' AND valid_from <= now() AND coalesce(valid_to, now()) >= now()" >/dev/null || fail "081: the company ids"
[ "$(as081 "SELECT count(*) FROM derived.pick_checks WHERE period = '2027-02' AND checked_at IS NOT NULL")" = 2 ] || fail "081: whether a month is checked"
[ "$(as081 "BEGIN; SELECT pg_try_advisory_lock(hashtext('picks-check')) AND pg_current_wal_insert_lsn() IS NOT NULL; SELECT answers_known FROM derived.pick_checks WHERE period = '2027-02' ORDER BY checked_at DESC LIMIT 1; SELECT count(*) FROM derived.pick_headline_answers; COMMIT" | tr -d '\n')" = t00 ] || fail "081: what a check knew of the answers, under its lock"
[ "$(as081 "SHOW log_min_messages")" = "panic" ] || fail "081: what picks_check has refused would be logged"
sql "ALTER ROLE picks_check NOLOGIN PASSWORD NULL; DELETE FROM public.events WHERE source = 'test081'"
# A lost ledger runs 081 again over its own rows; another role's table is refused.
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '081'"
out="$(migrate 2>&1)" || fail "081 re-run: $out"
[ "$(sql "SELECT count(*) FROM derived.pick_checks")" = 2 ] || fail "081 re-run changed the rows"
if out="$( (
  echo "BEGIN; ALTER TABLE derived.pick_checks OWNER TO pg_monitor;"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "081: took over another role's table"; fi
grep -q 'derived.pick_checks belongs to another role' <<<"$out" || fail "081: with another role's table: $out"
sql "DELETE FROM derived.pick_checks"
# Rules that have only the names are set right again.
out="$( (
  echo "BEGIN; ALTER TABLE derived.pick_checks DROP CONSTRAINT pick_checks_second, DROP CONSTRAINT pick_checks_no_word,
    ADD CONSTRAINT pick_checks_second CHECK (second_source <> ''), ADD CONSTRAINT pick_checks_no_word CHECK (true);"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "SELECT 'def ' || pg_get_constraintdef(oid) FROM pg_constraint WHERE conname IN ('pick_checks_second', 'pick_checks_no_word') ORDER BY conname; ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" 2>&1)" || fail "081: over rules of the same names: $out"
[[ "$(grep '^def ' <<<"$out" | paste -sd ' ' -)" = *cardinality*agrees*differs* ]] || fail "081: rules that have only the names were kept: $out"
if out="$( (
  echo "BEGIN; DROP TABLE derived.pick_checks CASCADE; GRANT SELECT ON public.orders TO picks_check;"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "081: took a role that could read already"; fi
grep -q 'rights that are not this file' <<<"$out" || fail "081: with a role that could read already: $out"
if out="$( (
  echo "BEGIN; GRANT pg_monitor TO picks_check;"
  cat "$chart/migrations/081_pick_checks.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "081: took a role with rights of its own"; fi
grep -q 'rights that are not this file' <<<"$out" || fail "081: with a role that has rights of its own: $out"

echo "== the monthly page shows the newest check of each month and what is open, and the alerts its counts (082)"
check082() { # run's last digits, period, checked_at, symbol, second_source, being_bought, found, still_open
  sql "INSERT INTO derived.pick_checks (run_id, period, ranked_on, ranking_read_at, symbol, second_source, being_bought, found, still_open, headlines_unread, answers_known, code_version, checked_at)
    VALUES ('00000000-0000-0000-0000-0000000000$1', '$2', '2027-01-29', '2027-01-30 02:00+00', '$4', $5, $6, '$7', '$8', 0, 0, 'unknown', '$3')"
}
check082 01 2027-02 '2027-01-30 03:00+00' AAA "'differs'" false '{old}' '{}'
check082 01 2027-02 '2027-01-30 03:00+00' GONE "'agrees'" false '{}' '{}'
check082 02 2027-02 '2027-01-30 04:00+00' AAA "'agrees'" false '{}' '{}'
check082 02 2027-02 '2027-01-30 04:00+00' BBB NULL true '{one,two}' '{not compared,three}'
check082 03 2027-01 '2027-01-31 04:00+00' AAA "'agrees'" false '{late}' '{}'
[ "$(sql "SET ROLE grafana_schwab_ddowell; SELECT string_agg(concat_ws('/', period, symbol, checked, taken_over, coalesce(found, '-'), coalesce(still_open, '-')), ' | ' ORDER BY period, symbol) FROM public.pick_checks_v")" = \
  "2027-01/AAA/t/f/late/- | 2027-02/AAA/t/f/-/- | 2027-02/BBB/f/t/one; two/not compared; three" ] || fail "082: what the page is shown"
if sql "SET ROLE grafana_schwab_ddowell; SELECT 1 FROM derived.pick_checks" >/dev/null 2>&1; then fail "082: the page's login reads every check"; fi
for r in marketstore grafana; do
  [ "$(sql "SELECT bool_or(has_any_column_privilege('$r', v, 'SELECT, INSERT, UPDATE') OR has_table_privilege('$r', v, 'DELETE, TRUNCATE')) FROM unnest(ARRAY['public.pick_checks_v', 'public.pick_checks_now']) v")" = f ] || fail "082: $r reads or writes the check"
done
# The exporter's counts, as it runs them: the chart's query, as pg_monitor. The newest check alone, and one row with no check too.
query082="$(RENDER="$work/render.yaml" python3 -I -c '
import os, yaml
cm = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d and d["kind"] == "ConfigMap" and d["metadata"]["name"] == "timescaledb-metrics"][0]
print(yaml.safe_load(cm["data"]["queries"])["pick_checks"]["query"])')"
now082="SET ROLE pg_monitor; SELECT concat_ws('/', period = to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM'), period_number = to_char(now() AT TIME ZONE 'America/New_York', 'YYYYMM')::int, first_open = extract(epoch FROM public.forward_log_first_open(period))::float, stocks, differing) FROM ($query082) q"
sql "DELETE FROM derived.pick_checks"
[ "$(sql "$now082")" = "t/t/t/0/0" ] || fail "082: the counts of a month with no check: $(sql "$now082")"
month082="$(sql "SELECT to_char(now() AT TIME ZONE 'America/New_York', 'YYYY-MM')")"
for s in AAA BBB CCC DDD; do check082 04 "$month082" '2027-01-30 03:00+00' "$s" "'differs'" false '{x}' '{}'; done
[ "$(sql "$now082")" = "t/t/t/4/4" ] || fail "082: the counts of a check: $(sql "$now082")"
check082 05 "$month082" '2027-01-30 04:00+00' AAA "'differs'" false '{x}' '{}'
check082 05 "$month082" '2027-01-30 04:00+00' BBB "'agrees'" false '{}' '{}'
check082 05 "$month082" '2027-01-30 04:00+00' CCC NULL false '{}' '{not compared}'
check082 06 2020-01 '2027-01-30 05:00+00' AAA "'differs'" false '{x}' '{}'
[ "$(sql "$now082")" = "t/t/t/3/1" ] || fail "082: the counts are not the newest check's of this month: $(sql "$now082")"
if sql "SET ROLE pg_monitor; SELECT 1 FROM public.pick_checks_v" >/dev/null 2>&1; then fail "082: the exporter reads the stocks"; fi
sql "DELETE FROM derived.pick_checks; DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '082'"
out="$(migrate 2>&1)" || fail "082 re-run: $out"
if out="$( (
  echo "BEGIN; ALTER VIEW public.pick_checks_v OWNER TO pg_monitor;"
  cat "$chart/migrations/082_pick_checks_page.sql"
  echo "ROLLBACK;"
) | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" 2>&1)"; then fail "082: took over another role's view"; fi
grep -q '082: refusing to adopt' <<<"$out" || fail "082: with another role's view: $out"

echo "== the statement contracts say of each column what the database says (047)"
for f in "$root"/data-contracts/timescaledb/statement_*.yaml; do
  table="$(basename "$f" .yaml)"
  while IFS=$'\t' read -r column want; do
    got="$(sql "SELECT col_description('public.$table'::regclass, attnum) FROM pg_attribute WHERE attrelid = 'public.$table'::regclass AND attname = '$column'")"
    [ "$got" = "$want" ] || fail "$f: $column is described as \"$want\", the database says \"$got\""
  done < <(sed -nE 's/^ +- \{ name: ([a-z_]+), .*description: "(.*)" \}$/\1'$'\t''\2/p' "$f")
done

echo "== the data register's catalog queries run on this database, with a planned job on no table and two tables with no chunk"
sql "CREATE PROCEDURE public.register_probe(job_id int, config jsonb) LANGUAGE sql AS 'SELECT 1'"
probe="$(sql "SELECT add_job('public.register_probe', INTERVAL '1 hour', initial_start => now() + INTERVAL '10 years')")"
[[ "$probe" =~ ^[0-9]+$ ]] || fail "add_job gave no job id: $probe"
# Two hypertables with no chunk: one with compression on, one without.
sql "CREATE TABLE public.register_on (at timestamptz NOT NULL); CREATE TABLE public.register_off (at timestamptz NOT NULL)"
sql "SELECT create_hypertable('public.register_on', 'at'), create_hypertable('public.register_off', 'at')" >/dev/null
sql "ALTER TABLE public.register_on SET (timescaledb.compress)"
register="$(cd "$(dirname "$0")/../data-register" && DATA_REGISTER_DB="$db" DATA_REGISTER_PROBE="$probe" go test -count=1 -v -run '^TestCatalogOnARealDatabase$' ./internal/collect 2>&1)" ||
  fail "the register's catalog queries: $register"
# A skipped test passes: only a run that says PASS is one.
grep -q -- '--- PASS: TestCatalogOnARealDatabase' <<<"$register" || fail "the register's catalog test did not run: $register"

echo "ok"
