# shellcheck shell=bash disable=SC2034,SC2154
# Tests: none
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
