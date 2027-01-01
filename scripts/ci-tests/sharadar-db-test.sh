#!/usr/bin/env bash
# The sharadar database (k8s/apps/sharadar/db) on a real TimescaleDB: the
# chart's bootstrap, its migrations, what each login can and cannot do, and
# the restricted-set grants check with a deliberate breach.
# Needs psql, python3 with PyYAML, helm (or RENDER, the chart already
# rendered), and a superuser connection to a disposable server in
# PGHOST/PGUSER/PGPASSWORD (CI: base-images/cnpg-timescaledb).
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
chart="$root/k8s/apps/sharadar/db"
market="$root/k8s/apps/schwab/timescaledb"
work="$(mktemp -d "${TMPDIR:-/tmp}/sharadar-db-test.XXXXXX")"
fail() { echo "FAIL: $*" >&2; exit 1; }
db="sharadartest_$$_$(date +%s)"
roles="sharadar_loader, sharadar_checks, sharadar_derived, sharadar_rig, sharadar_owner, sharadar_findings_owner, sharadar_figures, sharadar_figures_owner, st_outsider"
roles_made=0
cleanup() {
  psql --no-psqlrc -q -d postgres -c "DROP DATABASE IF EXISTS $db WITH (FORCE)" >/dev/null 2>&1 || true
  psql --no-psqlrc -q -d postgres -c "DROP DATABASE IF EXISTS ${db}_restored WITH (FORCE)" >/dev/null 2>&1 || true
  if [ "$roles_made" = 1 ]; then psql --no-psqlrc -q -d postgres -c "DROP ROLE IF EXISTS $roles" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
sql() { psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "$1"; }
as() { sql "SET ROLE $1; $2"; }
refused() {  # role, statement: fails for want of a privilege, and for no other reason
  local out
  if out="$(as "$1" "$2" 2>&1)"; then fail "$1 could: $2"; fi
  grep -Eq 'permission denied|must be owner' <<<"$out" || fail "$1: $2 failed for another reason: $out"
}

echo "== copies of the market database's files are identical"
cmp "$chart/files/migrate.sh" "$market/files/migrate.sh" || fail "files/migrate.sh differs from the market chart's"
fn() { sed -n '/^CREATE OR REPLACE FUNCTION migrations.create_restricted_schema/,$p' "$1"; }
for f in restricted-grants.sh restricted-grants.sql; do
  cmp "$chart/files/$f" "$market/checks/$f" || fail "files/$f differs from the market chart's"
done
[ -n "$(fn "$chart/migrations/001_restricted_schema_function.sql")" ] || fail "001 holds no function"
[ "$(fn "$chart/migrations/001_restricted_schema_function.sql")" = "$(fn "$market/migrations/021_restricted_schema_function.sql")" ] \
  || fail "001's function differs from the market database's 021"

if [ -n "${RENDER:-}" ]; then cp "$RENDER" "$work/render.yaml"; else helm template t "$chart" >"$work/render.yaml"; fi
RENDER="$work/render.yaml" CHART="$chart" MARKET="$market" OUT="$work" python3 -I - <<'PY' || fail "rendered chart"
import glob, os, shutil, subprocess, yaml
docs = [d for d in yaml.safe_load_all(open(os.environ["RENDER"])) if d]
chart, out = os.environ["CHART"], os.environ["OUT"]
cluster, = [d for d in docs if d["kind"] == "Cluster"]
spec = cluster["spec"]
market = yaml.safe_load(open(os.path.join(os.environ["MARKET"], "values.yaml")))
assert spec["imageName"] == market["image"]["name"], "the image is not the market database's"
# Not on dpi3, the market database's usual primary (platform phase 155).
def on(*nodes): return {"matchExpressions": [{"key": "kubernetes.io/hostname", "operator": "In", "values": list(nodes)}]}
assert spec["affinity"]["nodeAffinity"] == {
    "requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": [on("dpi2", "dpi1")]},
    "preferredDuringSchedulingIgnoredDuringExecution": [{"weight": 100, "preference": on("dpi2")}],
}, "the nodes it may run on, and the one it prefers"
assert "backup" not in spec, "no CloudNativePG backup: it is not encrypted before it leaves the pod (../jobs, db-backup)"
assert not [d for d in docs if d["kind"] in ("ScheduledBackup", "Service", "Ingress", "PodMonitor")]
assert all(not r.get("inRoles") for r in spec["managed"]["roles"])
made = {d["spec"]["target"]["name"] for d in docs if d["kind"] == "ExternalSecret"}
assert {r["passwordSecret"]["name"] for r in spec["managed"]["roles"]} == made, "a login's Secret is not the one made for it"
boot = spec["bootstrap"]["initdb"]
open(f"{out}/server.sql", "w").write(";\n".join(boot["postInitSQL"]) + ";\n")
open(f"{out}/boot.sql", "w").write(";\n".join(boot["postInitTemplateSQL"] + boot["postInitApplicationSQL"]) + ";\n")
cms = {d["metadata"]["name"]: d["data"] for d in docs if d["kind"] == "ConfigMap"}
want = {os.path.basename(f): open(f).read() for f in glob.glob(chart + "/migrations/*.sql")}
assert cms["sharadar-db-migrations"] == want, "Helm altered a migration"
assert cms["sharadar-db-migrate-script"] == {"migrate.sh": open(chart + "/files/migrate.sh").read()}
job, = [d for d in docs if d["kind"] == "Job" and d["metadata"]["name"] == "sharadar-db-migrate"]
# The grants check: what its pod mounts and runs, written out to run below.
import json
os.mkdir(f"{out}/grants")
gname, = [n for n in cms if n.startswith("sharadar-db-grants-check-")]
for name, text in cms[gname].items():
    open(f"{out}/grants/{name}", "w").write(text)
assert json.loads(cms[gname]["restricted-schemas.json"]) \
    == yaml.safe_load(open(chart + "/restricted-schemas.yaml")), "Helm altered the declaration"
cron, = [d for d in docs if d["kind"] == "CronJob"]
gpod = cron["spec"]["jobTemplate"]["spec"]["template"]["spec"]
gc, = gpod["containers"]
assert {m["name"]: m["mountPath"] for m in gc["volumeMounts"]} == {"check": "/check", "tmp": "/tmp"}
assert gpod["volumes"][0] == {"name": "check", "configMap": {"name": gname}}, "the pod does not mount this version of the files"
pw, = [e for e in gc["env"] if e["name"] == "PGPASSWORD"]
assert pw["valueFrom"]["secretKeyRef"] == {"name": "sharadar-db-superuser", "key": "password"}
assert gc["command"] == ["bash", "/check/restricted-grants.sh", "/check/restricted-schemas.json"]
genv = {e["name"]: e.get("value") for e in gc["env"]}
assert genv["PGDATABASE"] == genv["EXPECT_DB"] == "sharadar" and genv["PGHOST"] == "sharadar-db-rw"
assert gpod["securityContext"]["runAsNonRoot"] and gpod["securityContext"]["seccompProfile"]["type"] == "RuntimeDefault"
assert gc["securityContext"]["capabilities"] == {"drop": ["ALL"]} and gc["securityContext"]["allowPrivilegeEscalation"] is False
# Both states of grants.suspend: off, no Job runs by itself; on, the CronJob and a hook after the migrations.
def rendered(suspend):
    text = subprocess.run(["helm", "template", "t", chart, "--set", f"grants.suspend={suspend}"],
                          stdout=subprocess.PIPE, text=True, check=True).stdout
    ds = [d for d in yaml.safe_load_all(text) if d]
    cj, = [d for d in ds if d["kind"] == "CronJob"]
    return ds, cj, {d["metadata"]["name"]: d for d in ds if d["kind"] == "Job"}
ds, cj, jobs = rendered("true")
assert cj["spec"]["suspend"] is True and set(jobs) == {"sharadar-db-migrate"}
ds, cj, jobs = rendered("false")
assert cj["spec"]["suspend"] is False and set(jobs) == {"sharadar-db-migrate", "sharadar-db-grants-after-migrate"}
hook = jobs["sharadar-db-grants-after-migrate"]
notes = hook["metadata"]["annotations"]
assert notes["argocd.argoproj.io/hook"] == "PostSync" and notes["argocd.argoproj.io/sync-wave"] == "1", "not after the migrations"
assert "BeforeHookCreation" in notes["argocd.argoproj.io/hook-delete-policy"]
assert hook["spec"]["template"]["spec"] == cj["spec"]["jobTemplate"]["spec"]["template"]["spec"], "the hook runs another pod"
assert gname in {d["metadata"]["name"] for d in ds if d["kind"] == "ConfigMap"}
# The ConfigMap is immutable, so a changed file must give it a new name.
changed = f"{out}/changed-chart"
shutil.copytree(chart, changed)
with open(f"{changed}/files/restricted-grants.sql", "a") as f:
    f.write("-- changed\n")
other = subprocess.run(["helm", "template", "t", changed], stdout=subprocess.PIPE, text=True, check=True).stdout
onames = [d["metadata"]["name"] for d in yaml.safe_load_all(other) if d and d["kind"] == "ConfigMap"]
assert gname not in onames and sum(n.startswith("sharadar-db-grants-check-") for n in onames) == 1, "a changed file keeps the name"
quoted = subprocess.run(["helm", "template", "t", chart, "--set-string", "grants.suspend=false"], capture_output=True, text=True)
assert quoted.returncode != 0 and "grants.suspend must be" in quoted.stderr, "a quoted false renders"
# CloudNativePG makes a service account of the cluster's name and gives it an API token: never the one OpenBao trusts.
trusted = {d["spec"]["provider"]["vault"]["auth"]["kubernetes"]["serviceAccountRef"]["name"] for d in docs if d["kind"] == "SecretStore"}
assert trusted == {"sharadar"} and cluster["metadata"]["name"] not in trusted, "the database would run as OpenBao's service account"
# The Job applies exactly these files: its own list of hashes, run below against a partial set.
c, = job["spec"]["template"]["spec"]["containers"]
assert c["command"] == ["bash", "-euc"]
env = {e["name"]: e.get("value") for e in c["env"]}
open(f"{out}/job.sh", "w").write(c["args"][0])
open(f"{out}/sums", "w").write(env["MIGRATIONS_SHA256"])
# Namespace sharadar enforces Pod Security `restricted`.
pod = job["spec"]["template"]["spec"]
assert pod["securityContext"]["runAsNonRoot"] and pod["securityContext"]["seccompProfile"]["type"] == "RuntimeDefault"
assert pod["containers"][0]["securityContext"] == {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}}
PY

[ "$(psql --no-psqlrc -Atq -d postgres -c "SELECT count(*) FROM pg_roles WHERE rolname = ANY (string_to_array('$roles', ', '))")" = 0 ] \
  || fail "this server already has the sharadar roles; use a disposable instance"
roles_made=1
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d postgres -c "CREATE DATABASE $db TEMPLATE template0"
psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d postgres -f "$work/server.sql" || fail "server bootstrap"
sed "s/ON DATABASE sharadar /ON DATABASE $db /" "$work/boot.sql" | psql --no-psqlrc -v ON_ERROR_STOP=1 -q -d "$db" -f - >/dev/null || fail "bootstrap"

echo "== the migration Job refuses a partial, changed or larger set"
mkdir "$work/m"; cp "$chart"/migrations/*.sql "$work/m/"
cp "$chart/files/migrate.sh" "$work/migrate.sh"
sed -i.bak "s#/scripts/migrate.sh#$work/migrate.sh#" "$work/job.sh"; grep -q "$work/migrate.sh" "$work/job.sh" || fail "the Job does not use the mounted script"
# The Job's own script, the runner included, against this test's database. Refused before it connects.
job() { MIGRATIONS_DIR="$work/m" MIGRATIONS_SHA256="$(cat "$work/sums")" PGDATABASE="$db" CONNECT_WAIT=30 bash -euc "$(cat "$work/job.sh")" 2>&1; }
echo "# other" >>"$work/migrate.sh"; if job >/dev/null; then fail "a changed runner passed"; fi
cp "$chart/files/migrate.sh" "$work/migrate.sh"
mv "$work/m/002_sharadar_tables.sql" "$work/away"; if job >/dev/null; then fail "a missing file passed"; fi
echo "-- other" | cat "$work/away" - >"$work/m/002_sharadar_tables.sql"; if job >/dev/null; then fail "a changed file passed"; fi
cp "$work/away" "$work/m/002_sharadar_tables.sql"; touch "$work/m/003_more.sql"; if job >/dev/null; then fail "an unlisted file passed"; fi
rm "$work/m/003_more.sql"
[ "$(sql "SELECT count(*) FROM pg_namespace WHERE nspname = 'migrations'")" = 0 ] || fail "a refused set reached the database"

echo "== the migrations apply, and a second run skips them"
n="$(ls "$chart"/migrations/*.sql | wc -l | tr -d ' ')"
out="$(job)" || fail "first run: $out"
[ "$(grep -c '^applied$' <<<"$out")" = "$n" ] || fail "expected $n applied: $out"
out="$(job)" || fail "second run: $out"
[ "$(grep -c 'already applied' <<<"$out")" = "$n" ] || fail "expected $n skips: $out"

echo "== the set: 14 tables, the hypertables compress as designed"
[ "$(sql "SELECT count(*) FROM pg_tables WHERE schemaname = 'sharadar' AND tablename NOT LIKE '%\_retired'
          AND tablename NOT IN ('pulls', 'pull_tables', 'group_digests', 'tickers_moving')")" = 14 ] || fail "not 14 tables"
[ "$(sql "SELECT count(*) FROM information_schema.columns WHERE table_schema = 'sharadar' AND column_name = 'closeadj'")" = 0 ] || fail "closeadj is stored"
got="$(sql "SELECT string_agg(hypertable_name || ':' || coalesce(seg, '-'), ' ' ORDER BY hypertable_name) FROM
  (SELECT hypertable_name, string_agg(attname, ',') FILTER (WHERE segmentby_column_index IS NOT NULL) AS seg
   FROM timescaledb_information.compression_settings WHERE hypertable_schema = 'sharadar' GROUP BY 1) s")"
[ "$got" = "daily:sec_id fundamentals:- funds:sec_id holdings:sec_id insiders:sec_id metrics:- stocks:sec_id" ] || fail "compression: $got"

echo "== the loader writes and compresses; it changes and removes nothing"
as sharadar_loader "INSERT INTO sharadar.pulls VALUES (1, 'p1', now(), 'p1', 'x', 'x', '{\"stocks\": \"x\", \"funds\": \"x\"}');
  INSERT INTO sharadar.stocks (sec_id, permaticker, ticker, date, close, received_at, first_pull)
    SELECT s, s, 'T' || s, d::date, 1.50, now(), 1 FROM generate_series(1, 3) s, generate_series('2020-01-02'::date, '2023-01-02', '7 days') d"
[ "$(as sharadar_loader "SELECT sharadar.compress_before('stocks', 'infinity')")" -ge 3 ] || fail "nothing was compressed"
[ "$(as sharadar_loader "SELECT sharadar.compress_before('stocks', 'infinity')")" = 0 ] || fail "compressed twice"
as sharadar_loader "INSERT INTO sharadar.stocks (sec_id, permaticker, ticker, date, close, received_at, first_pull) VALUES (1, 1, 'T1', '2020-01-02', 2, now(), 2)"
[ "$(as sharadar_loader "SELECT sharadar.compress_before('stocks', 'infinity')")" = 1 ] || fail "the one partial chunk was not recompressed"
if sql "INSERT INTO sharadar.stocks (sec_id, permaticker, ticker, date, received_at, first_pull) VALUES (2, 1, 'T1', '2020-01-02', now(), 1)" 2>/dev/null; then
  fail "a sec_id that is not its permaticker was stored"
fi
for t in stocks stocks_retired pull_tables tickers_moving; do
  refused sharadar_loader "DELETE FROM sharadar.$t"
done
refused sharadar_loader "UPDATE sharadar.stocks SET close = 1"
refused sharadar_loader "UPDATE sharadar.pulls SET received_at = now()"
refused sharadar_loader "UPDATE sharadar.pulls SET verified_at = NULL"
closed() { if as sharadar_loader "$1" >/dev/null 2>"$work/err"; then fail "a closed pull was changed: $1"; fi; grep -q "$2" "$work/err" || fail "another reason: $(cat "$work/err")"; }
load() { echo "INSERT INTO sharadar.pull_tables VALUES ($1, '$2', '${3:-x}', 1, 1, 0, 0)"; }
pull() { echo "INSERT INTO sharadar.pulls VALUES ($1, 'p$1', now(), 'p$1', 'x', 'x', '{\"stocks\": \"x\", \"funds\": \"x\"}'${2:-})"; }
as sharadar_loader "$(load 1 stocks)"
closed "$(load 1 daily)" "does not record this file"
closed "$(load 1 funds other)" "does not record this file"
closed "SELECT sharadar.verify_pull(1)" "the pull is not complete"
closed "$(pull 2)" "the last pull is not verified"
# A table being loaded holds the pull open: closing it waits for that commit.
mkfifo "$work/hold"
psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" <"$work/hold" >"$work/held" 2>&1 & holder=$!
exec 7>"$work/hold"
echo "BEGIN; SET ROLE sharadar_loader; $(load 1 funds); SELECT 'loading';" >&7
for _ in $(seq 1 50); do grep -q loading "$work/held" && break; sleep 0.2; done
grep -q loading "$work/held" || fail "the open load did not start: $(cat "$work/held")"
closed "SET lock_timeout = '500ms'; SELECT sharadar.verify_pull(1)" "lock timeout"
echo "COMMIT;" >&7; exec 7>&-; wait "$holder" || fail "the open load: $(cat "$work/held")"
as sharadar_loader "SELECT sharadar.verify_pull(1); SELECT sharadar.verify_pull(1)" >/dev/null
[ "$(sql "SELECT count(verified_at) FROM sharadar.pulls")" = 1 ] || fail "the pull was not marked"
closed "$(load 1 funds)" "the pull is closed"
closed "$(pull 3)" "not the next pull"
closed "$(pull 2 ", now()")" "not the next pull"
for s in "$(pull 2)" "$(load 1 funds)" "SELECT sharadar.verify_pull(1)"; do
  closed "BEGIN ISOLATION LEVEL REPEATABLE READ; $s" "READ COMMITTED only"
done
as sharadar_loader "$(pull 2)"
# A pull with no table loaded can be taken out, and its number used again; a verified one cannot.
closed "SELECT sharadar.drop_unloaded_pull('p1')" "no unloaded pull of that name"
as sharadar_loader "SELECT sharadar.drop_unloaded_pull('p2')" >/dev/null
[ "$(sql "SELECT string_agg(pull, ',') FROM sharadar.pulls")" = p1 ] || fail "p2 was not taken out, or more was"
as sharadar_loader "$(pull 2)"
# Every function that runs with its owner's rights is the loader's and its owner's to call: no reader, not PUBLIC.
[ "$(sql "SELECT count(*) FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
          WHERE p.pronamespace = 'sharadar'::regnamespace AND p.prosecdef AND a.grantee NOT IN (p.proowner, 'sharadar_loader'::regrole)")" = 0 ] \
  || fail "a security definer function is open to more than the loader"
# A table a later migration adds is append-only too.
sql "BEGIN; SET LOCAL ROLE sharadar_owner; CREATE TABLE sharadar.later (x int); COMMIT"
as sharadar_loader "INSERT INTO sharadar.later VALUES (1)"
refused sharadar_loader "UPDATE sharadar.later SET x = 2"
refused sharadar_loader "DELETE FROM sharadar.later"
sql "DROP TABLE sharadar.later"
refused sharadar_loader "TRUNCATE sharadar.stocks"
refused sharadar_loader "DROP TABLE sharadar.stocks"
refused sharadar_loader "CREATE TABLE public.copy (x int)"

echo "== each login opens a session of its own, and a reader's cannot write"
login() { PGUSER="$1" PGPASSWORD=st_test psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$db" -c "$2"; }
for r in sharadar_loader sharadar_checks sharadar_derived sharadar_rig; do
  sql "ALTER ROLE $r LOGIN PASSWORD 'st_test'"
  [ "$(login "$r" "SELECT session_user || ' ' || (SELECT count(*) > 100 FROM sharadar.stocks WHERE sec_id = 1)")" = "$r true" ] || fail "$r cannot log in and read"
done
if out="$(login sharadar_rig "DELETE FROM sharadar.stocks" 2>&1)"; then fail "sharadar_rig deleted rows"; fi
grep -q 'permission denied' <<<"$out" || fail "sharadar_rig's delete failed for another reason: $out"

echo "== the readers read; nobody else does"
for r in sharadar_checks sharadar_derived sharadar_rig; do
  [ "$(as "$r" "SELECT count(*) FROM sharadar.stocks WHERE sec_id = 1")" -gt 100 ] || fail "$r cannot read"
  refused "$r" "$(pull 3)"
  refused "$r" "SELECT sharadar.drop_unloaded_pull('p2')"
  refused "$r" "SELECT lo_create(0)"
  for other in postgres template1; do
    [ "$(sql "SELECT has_database_privilege('$r', '$other', 'CONNECT') OR has_database_privilege('$r', '$other', 'TEMPORARY')")" = f ] || fail "$r reaches $other"
  done
  refused "$r" "SELECT sharadar.compress_before('stocks', 'infinity')"
  refused "$r" "CREATE TEMPORARY TABLE c AS SELECT * FROM sharadar.stocks"
done
# A table a later migration adds reaches the login 005 added, and stays append-only for the loader.
sql "BEGIN; SET LOCAL ROLE sharadar_owner; CREATE TABLE sharadar.later (x int); COMMIT"
[ "$(as sharadar_rig "SELECT count(*) FROM sharadar.later")" = 0 ] || fail "sharadar_rig cannot read a later table"
refused sharadar_rig "INSERT INTO sharadar.later VALUES (1)"
refused sharadar_loader "DELETE FROM sharadar.later"
sql "DROP TABLE sharadar.later"
sql "CREATE ROLE st_outsider LOGIN"
refused st_outsider "SELECT * FROM sharadar.stocks"
[ "$(sql "SELECT has_database_privilege('st_outsider', current_database(), 'CONNECT')")" = f ] || fail "PUBLIC can connect"

echo "== 004 compresses again what was compressed by security, and changes no row"
sql "DROP INDEX sharadar.actions_sec_id_date_idx; DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '004';
  ALTER TABLE sharadar.metrics SET (timescaledb.compress, timescaledb.compress_segmentby = 'sec_id', timescaledb.compress_orderby = 'date')"
as sharadar_loader "INSERT INTO sharadar.metrics (sec_id, permaticker, ticker, date, price, received_at, first_pull)
  SELECT s, s, 'T' || s, '2022-01-03'::date + 365 * (s % 3), s, now(), 1 FROM generate_series(1, 3000) s"
[ "$(as sharadar_loader "SELECT sharadar.compress_before('metrics', 'infinity')" 2>/dev/null)" = 3 ] || fail "the rows were not compressed the old way first"
as sharadar_loader "INSERT INTO sharadar.metrics (sec_id, permaticker, ticker, date, received_at, first_pull)
  SELECT s, s, 'T' || s, '2020-01-03'::date + s % 9, now(), 1 FROM generate_series(1, 90) s;
  INSERT INTO sharadar.metrics (sec_id, permaticker, ticker, date, received_at, first_pull) VALUES (5000, 5000, 'T5000', '2022-01-03', now(), 1)"
states() { sql "SELECT string_agg(c.status::text, ',' ORDER BY c.status) FROM _timescaledb_catalog.chunk c
  JOIN _timescaledb_catalog.hypertable h ON h.id = c.hypertable_id WHERE h.schema_name = 'sharadar' AND h.table_name = 'metrics'"; }
[ "$(states)" = "0,1,1,9" ] || fail "not one plain, two compressed and one partly compressed chunk: $(states)"
rows() { sql "SELECT count(*), sum(hashtextextended(m::text, 0)::numeric) FROM sharadar.metrics m"; }
size() { sql "SELECT hypertable_size('sharadar.metrics')"; }
before="$(rows)"; big="$(size)"
out="$(job)" || fail "004 over compressed rows: $out"
[ "$(grep -c '^applied$' <<<"$out")" = 1 ] || fail "004 was not run again: $out"
[ "$(rows)" = "$before" ] || fail "004 changed the rows of metrics"
[ "$(size)" -lt "$((big / 2))" ] || fail "metrics did not shrink: $big to $(size)"
got="$(sql "SELECT count(*), string_agg(DISTINCT coalesce(nullif(s.segmentby, ''), '-') || ':' || s.orderby, ' ') FROM timescaledb_information.chunks c
  LEFT JOIN timescaledb_information.chunk_compression_settings s ON s.chunk = format('%I.%I', c.chunk_schema, c.chunk_name)::regclass
  WHERE c.hypertable_name = 'metrics' AND c.is_compressed")"
[ "$got" = "4|-:sec_id,date" ] || fail "metrics chunks compressed, and how: $got"
[ "$(states)" = "1,1,1,1" ] || fail "004 left a chunk plain or partly compressed: $(states)"
as sharadar_loader "INSERT INTO sharadar.metrics (sec_id, permaticker, ticker, date, received_at, first_pull) VALUES (1, 1, 'T1', '2022-01-03', now(), 2)"
[ "$(as sharadar_loader "SELECT sharadar.compress_before('metrics', 'infinity')")" = 1 ] || fail "the loader cannot compress metrics after 004"
[ "$(sql "SELECT count(*) FROM pg_indexes WHERE schemaname = 'sharadar' AND tablename = 'actions' AND indexdef LIKE '%USING btree (sec_id, date)'")" = 1 ] || fail "no index on actions by security, then date"

echo "== the checks add findings, change none, and nobody else sees them"
finding="INSERT INTO sharadar_findings.check_findings (run_id, check_name, finding, symbol, details) VALUES (gen_random_uuid(), 'types', 'x', 'T1', '{}')"
as sharadar_checks "$finding"
[ "$(as sharadar_checks "SELECT count(*) FROM sharadar_findings.check_findings")" = 1 ] || fail "sharadar_checks cannot read its findings"
for s in "UPDATE sharadar_findings.check_findings SET symbol = 'T2'" "DELETE FROM sharadar_findings.check_findings" \
         "TRUNCATE sharadar_findings.check_findings" "CREATE TABLE sharadar_findings.copy (x int)" \
         "INSERT INTO sharadar.tickers SELECT * FROM sharadar.tickers"; do
  refused sharadar_checks "$s"
done
for r in sharadar_loader sharadar_derived sharadar_rig st_outsider; do
  refused "$r" "SELECT * FROM sharadar_findings.check_findings"
  refused "$r" "$finding"
done

sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '003'"
out="$(job)" || fail "003 run again over its own table: $out"
[ "$(grep -c '^applied$' <<<"$out")" = 1 ] || fail "003 was not run again: $out"
[ "$(as sharadar_checks "SELECT count(*) FROM sharadar_findings.check_findings")" = 1 ] || fail "003 run again changed the findings"
refused sharadar_checks "UPDATE sharadar_findings.check_findings SET symbol = 'T2'"
refused sharadar_checks "DELETE FROM sharadar_findings.check_findings"

echo "== the kept figures: one login adds and deletes sets, changes none, and reads nothing else"
[ "$(as sharadar_figures "INSERT INTO sharadar_figures.sets (kind, content_sha256) VALUES ('figures', repeat('a', 64)), ('figures', repeat('b', 64)) RETURNING set_no" | xargs)" = "1 2" ] || fail "sharadar_figures cannot add a set"
as sharadar_figures "INSERT INTO sharadar_figures.lookups (kind, lookup_sha256, set_no, body) VALUES ('figures', repeat('c', 64), 1, '{}'), ('figures', repeat('d', 64), 2, '{}')"
for t in raw_month_levels raw_month_dollar_volume raw_delistings month_returns month_features; do
  as sharadar_figures "INSERT INTO sharadar_figures.$t (set_no, row_no) VALUES (1, 0), (2, 0)"
  refused sharadar_figures "UPDATE sharadar_figures.$t SET row_no = 1"
  refused sharadar_figures "TRUNCATE sharadar_figures.$t"
  for r in sharadar_loader sharadar_checks sharadar_derived sharadar_rig st_outsider; do refused "$r" "SELECT * FROM sharadar_figures.$t"; done
done
as sharadar_figures "DELETE FROM sharadar_figures.sets WHERE set_no = 2"
# Every table there is but `sets`, so one that a later migration adds and the trigger forgets is found too.
for t in $(sql "SELECT relname FROM pg_class WHERE relnamespace = 'sharadar_figures'::regnamespace AND relkind = 'r' AND relname <> 'sets'"); do
  [ "$(as sharadar_figures "SELECT string_agg(DISTINCT set_no::text, ',') FROM sharadar_figures.$t")" = 1 ] || fail "$t does not hold set 1 alone once set 2 is deleted"
done
[ "$(sql "SELECT count(*) FROM pg_class WHERE relnamespace = 'sharadar_figures'::regnamespace AND relkind = 'r' AND relpersistence <> 'u'")" = 0 ] || fail "one table of the kept figures is logged: a crash would empty the others alone"
for s in "UPDATE sharadar_figures.sets SET kind = 'endings'" "UPDATE sharadar_figures.lookups SET body = '{}'" "CREATE TABLE sharadar_figures.copy (x int)" "CREATE TEMPORARY TABLE c (x int)" \
         "SELECT * FROM sharadar.stocks" "SELECT * FROM sharadar_findings.check_findings" "SELECT lo_create(0)" "SELECT sharadar.drop_unloaded_pull('p2')"; do
  refused sharadar_figures "$s"
done
for other in postgres template1; do
  [ "$(sql "SELECT has_database_privilege('sharadar_figures', '$other', 'CONNECT')")" = f ] || fail "sharadar_figures reaches $other"
done
sql "DELETE FROM migrations.schema_migrations WHERE left(name, 3) = '007'"
out="$(job)" || fail "007 run again over its own tables: $out"
[ "$(grep -c '^applied$' <<<"$out")" = 1 ] || fail "007 was not run again: $out"
[ "$(as sharadar_figures "SELECT count(*) FROM sharadar_figures.sets")" = 1 ] || fail "007 run again changed the sets"
refused sharadar_figures "UPDATE sharadar_figures.lookups SET body = '{}'"

echo "== the grants check passes, and finds a breach"
check() { PGDATABASE="$db" EXPECT_DB="$db" "$market/checks/restricted-grants.sh" "$chart/restricted-schemas.yaml" 2>&1; }
out="$(check)" || fail "the grants check: $out"
sql "GRANT USAGE ON SCHEMA sharadar TO st_outsider; GRANT SELECT ON sharadar.stocks TO st_outsider"
if out="$(check)"; then fail "the grants check missed an undeclared reader"; fi
grep -q "st_outsider holds SELECT" <<<"$out" || fail "wrong finding: $out"
sql "REVOKE SELECT ON sharadar.stocks FROM st_outsider; REVOKE USAGE ON SCHEMA sharadar FROM st_outsider"
sql "GRANT USAGE ON SCHEMA sharadar_findings TO st_outsider; GRANT SELECT ON sharadar_findings.check_findings TO st_outsider"
if out="$(check)"; then fail "the grants check does not watch the findings"; fi
grep -q "sharadar_findings.check_findings.*st_outsider holds SELECT" <<<"$out" || fail "wrong finding: $out"
echo "== the Job's own files do the same, with no PyYAML (the database image has none)"
mkdir "$work/bin"
printf '#!/bin/sh\nexec %s -S "$@"\n' "$(command -v python3)" >"$work/bin/python3"
chmod +x "$work/bin/python3"
if PATH="$work/bin:$PATH" python3 -I -c 'import yaml' 2>/dev/null; then fail "the stand-in python3 still has PyYAML"; fi
incluster() { PATH="$work/bin:$PATH" PGDATABASE="$db" EXPECT_DB="$db" bash "$work/grants/restricted-grants.sh" "$work/grants/restricted-schemas.json" 2>&1; }
if out="$(incluster)"; then fail "the Job's check missed an undeclared reader"; fi
grep -q "st_outsider holds SELECT" <<<"$out" || fail "wrong finding: $out"
sql "REVOKE SELECT ON sharadar_findings.check_findings FROM st_outsider; REVOKE USAGE ON SCHEMA sharadar_findings FROM st_outsider"
out="$(incluster)" || fail "the Job's check: $out"
# It runs as the superuser, so its transaction must be one that cannot write.
printf '#!/bin/sh\ncat >%s\necho "restricted-grants-complete | %s | "\n' "$work/sent.sql" "$db" >"$work/bin/record"
chmod +x "$work/bin/record"
out="$(PSQL="$work/bin/record" incluster)" || fail "the recorded run: $out"
[ "$(head -n 1 "$work/sent.sql")" = "BEGIN READ ONLY;" ] && [ "$(tail -n 1 "$work/sent.sql")" = "ROLLBACK;" ] \
  || fail "the check is not run read-only and rolled back"
if out="$(PSQL=false incluster)"; then fail "the Job's check passed without a database"; fi
# A write after the check's own SQL must be refused: nothing in that SQL may have left the transaction.
cp -R "$work/grants" "$work/probe"
printf '\nCREATE TABLE public.grants_probe (x int);\n' >>"$work/probe/restricted-grants.sql"
if out="$(PGDATABASE="$db" EXPECT_DB="$db" PATH="$work/bin:$PATH" bash "$work/probe/restricted-grants.sh" "$work/probe/restricted-schemas.json" 2>&1)"; then
  fail "a write ran inside the check"
fi
grep -q "read-only transaction" <<<"$out" || fail "the write failed for another reason: $out"
[ "$(sql "SELECT to_regclass('public.grants_probe') IS NULL")" = t ] || fail "the check left a table behind"
echo "== the encrypted dump, and its restore"
"$root/scripts/ci-tests/sharadar-db-backup-test.sh" "$db"
echo "sharadar db: ok"
