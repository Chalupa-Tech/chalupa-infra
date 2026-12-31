#!/usr/bin/env bash
# The encrypted backup of the Sharadar database (data-estate phase 15), in the database's own image
# with rclone copied in.
#
#   db-backup.sh backup          dump $PGDATABASE to daily/<time>/, read it back, then write its record;
#                                the month's first good dump is also copied to monthly/<time>/
#   db-backup.sh restore [DIR]   restore the newest daily dump that has a record (or DIR, such as
#                                monthly/2027-01-02T124500Z) into a new database, and compare it with
#                                what the record says
#
# The record is written last, and nothing without one is ever restored: a dump cut short has none.
# It holds a count and a hash of every table, and of the columns, indexes, constraints, triggers,
# functions, views, policies, grants and chunks (not how far a sequence has counted), all read in the very snapshot the dump is made from. So a restore can be checked on any
# later day, whatever the live database holds by then.
#
# rclone's crypt remote encrypts the content here, before it leaves the pod: Sharadar's written yes is
# for encrypted backups on our own servers. The names say only when a dump was made. MinIO deletes by
# age, daily/ and monthly/ apart (ansible/roles/minio_server); this login cannot delete.
#
# Prints names of tables, counts and times. A PostgreSQL error could quote a row: no session reads
# this namespace's logs, and they are not shipped.
set -euo pipefail

self=${BASH_SOURCE[0]}
mode=${1:?backup or restore}
creds=${CREDS_DIR:-/creds}
store=${BACKUP_STORE:?the bucket, as minio:<bucket>}
: "${PGDATABASE:?the database}"

export RCLONE_CONFIG_MINIO_TYPE=s3 RCLONE_CONFIG_MINIO_PROVIDER=Minio RCLONE_CONFIG_MINIO_NO_CHECK_BUCKET=true
# A stream has no known size, and S3 takes 10,000 parts: 16 MiB each leaves room for 156 GiB.
export RCLONE_S3_CHUNK_SIZE=16Mi
RCLONE_CONFIG_MINIO_ACCESS_KEY_ID=$(cat "$creds/access_key")
RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY=$(cat "$creds/secret_key")
export RCLONE_CONFIG_MINIO_ACCESS_KEY_ID RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY
export RCLONE_CONFIG_DUMPS_TYPE=crypt RCLONE_CONFIG_DUMPS_REMOTE="$store"
export RCLONE_CONFIG_DUMPS_FILENAME_ENCRYPTION=off RCLONE_CONFIG_DUMPS_DIRECTORY_NAME_ENCRYPTION=false RCLONE_CONFIG_DUMPS_SUFFIX=.bin

die() { echo "FAIL: $*" >&2; exit 1; }
for f in crypt_password crypt_salt; do
  [ -s "$creds/$f" ] || die "$f is empty"
done
RCLONE_CONFIG_DUMPS_PASSWORD=$(rclone obscure - <"$creds/crypt_password")
RCLONE_CONFIG_DUMPS_PASSWORD2=$(rclone obscure - <"$creds/crypt_salt")
export RCLONE_CONFIG_DUMPS_PASSWORD RCLONE_CONFIG_DUMPS_PASSWORD2

query() { psql --no-psqlrc -w -v ON_ERROR_STOP=1 -Atq "$@"; }
hash_of() { rclone cat "$1" | sha256sum | cut -c1-64; }
field() { awk -F '\t' -v name="$1" '$1 == name { print $2 }' "$2"; }

# The one dump, from the snapshot the caller holds open. Run by psql, below.
if [ "$mode" = stream ]; then
  exec </dev/null
  mkfifo "$WORK/copy"
  sha256sum <"$WORK/copy" >"$WORK/sum" &
  summing=$!
  # A pg_dump that dies still ends the stream, and rclone stores what came: the pipeline fails, `dumped`
  # is not written, and the half dump gets no record.
  pg_dump -w --format=custom --compress=zstd:3 --lock-wait-timeout=600000 --snapshot="${SNAPSHOT:?}" |
    tee "$WORK/copy" | rclone rcat "dumps:$DIR/dump"
  wait "$summing"
  cut -c1-64 "$WORK/sum" >"$WORK/dumped"
  exit 0
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/db-backup.XXXXXX")
trap 'rm -rf "$work"' EXIT

# What the database holds, one line each: `table`, `objects` or `grant`, tab-separated.
cat >"$work/facts.sql" <<'SQL'
SET LOCAL search_path = pg_catalog;
SET LOCAL timezone = 'UTC';
SET LOCAL datestyle = 'ISO, YMD';
SET LOCAL intervalstyle = 'postgres';
SET LOCAL extra_float_digits = 1;
SET LOCAL bytea_output = 'hex';
SET LOCAL max_parallel_workers_per_gather = 0;
-- Every schema of ours: not PostgreSQL's, not TimescaleDB's.
SELECT format('SELECT %L, %L, count(*), coalesce(sum(hashtextextended(t::text, 0)::numeric), 0) FROM %I.%I t',
              'table', n.nspname || '.' || c.relname, n.nspname, c.relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname !~ '^(pg_|_timescaledb|timescaledb_|information_schema$)'
ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C" \gexec
WITH ours AS (
  SELECT oid, nspname, nspowner, nspacl FROM pg_namespace WHERE nspname !~ '^(pg_|_timescaledb|timescaledb_|information_schema$)'
), own_functions AS (
  -- Not an extension's: those come with its version.
  SELECT p.* FROM pg_proc p JOIN ours ON ours.oid = p.pronamespace
  WHERE NOT EXISTS (SELECT FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e')
), acls AS (
  SELECT 'schema ' || nspname AS what, coalesce(nspacl, acldefault('n', nspowner)) AS acl FROM ours
  UNION ALL
  SELECT 'relation ' || c.oid::regclass, coalesce(c.relacl, acldefault((CASE c.relkind WHEN 'S' THEN 's' ELSE 'r' END)::"char", c.relowner))
  FROM pg_class c JOIN ours ON ours.oid = c.relnamespace WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S')
  UNION ALL
  SELECT 'function ' || oid::regprocedure, coalesce(proacl, acldefault('f', proowner)) FROM own_functions
  UNION ALL     -- the large-object functions the chart closes to everyone
  SELECT 'function ' || oid::regprocedure, coalesce(proacl, acldefault('f', proowner))
  FROM pg_proc WHERE pronamespace = 'pg_catalog'::regnamespace AND proname ~ '^lo_'
  UNION ALL
  SELECT format('default %s %s %s', defaclrole::regrole, coalesce(defaclnamespace::regnamespace::text, '-'), defaclobjtype), defaclacl
  FROM pg_default_acl
), lines AS (
  SELECT 'columns' AS kind, concat_ws(' ', c.oid::regclass, a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull, a.attidentity,
                                      pg_get_expr(d.adbin, d.adrelid)) AS line
  FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN ours ON ours.oid = c.relnamespace
  LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
  WHERE a.attnum > 0 AND NOT a.attisdropped AND c.relkind IN ('r', 'p', 'v', 'm')
  UNION ALL
  SELECT 'relations', concat_ws(' ', c.oid::regclass, c.relkind, c.relpersistence, c.relrowsecurity, c.relforcerowsecurity, c.relowner::regrole)
  FROM pg_class c JOIN ours ON ours.oid = c.relnamespace
  UNION ALL
  SELECT 'policies', concat_ws(' ', o.polrelid::regclass, o.polname, o.polcmd, o.polpermissive, o.polroles::regrole[],
                               pg_get_expr(o.polqual, o.polrelid), pg_get_expr(o.polwithcheck, o.polrelid))
  FROM pg_policy o JOIN pg_class c ON c.oid = o.polrelid JOIN ours ON ours.oid = c.relnamespace
  UNION ALL
  SELECT 'views', concat_ws(' ', c.oid::regclass, pg_get_viewdef(c.oid))
  FROM pg_class c JOIN ours ON ours.oid = c.relnamespace WHERE c.relkind IN ('v', 'm')
  UNION ALL
  SELECT 'indexes', pg_get_indexdef(i.indexrelid) FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid JOIN ours ON ours.oid = c.relnamespace
  UNION ALL
  SELECT 'constraints', concat_ws(' ', k.conrelid::regclass, k.conname, k.convalidated, pg_get_constraintdef(k.oid))
  FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid JOIN ours ON ours.oid = c.relnamespace
  UNION ALL
  SELECT 'triggers', concat_ws(' ', t.tgenabled, pg_get_triggerdef(t.oid))
  FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN ours ON ours.oid = c.relnamespace WHERE NOT t.tgisinternal
  UNION ALL
  SELECT 'functions', concat_ws(' ', proowner::regrole, pg_get_functiondef(oid)) FROM own_functions WHERE prokind IN ('f', 'p')
  UNION ALL
  SELECT 'grants', concat_ws(' ', what, CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE x.grantee::regrole::text END, x.privilege_type, x.is_grantable)
  FROM acls CROSS JOIN LATERAL aclexplode(acls.acl) x
  UNION ALL
  SELECT 'hypertables', concat_ws(' ', hypertable_schema, hypertable_name, column_name, time_interval)
  FROM timescaledb_information.dimensions
  UNION ALL
  SELECT 'chunks', concat_ws(' ', hypertable_schema, hypertable_name, chunk_schema, chunk_name, range_start, range_end, is_compressed)
  FROM timescaledb_information.chunks
  UNION ALL
  SELECT 'compression', concat_ws(' ', chunk, segmentby, orderby) FROM timescaledb_information.chunk_compression_settings
)
SELECT 'objects', kind, count(*), md5(string_agg(line, E'\n' ORDER BY line COLLATE "C")) FROM lines GROUP BY kind ORDER BY kind COLLATE "C";
-- pg_dump leaves the database's own grants out: a restore makes them from these lines.
SELECT 'grant', privilege, role FROM (
  SELECT x.privilege_type AS privilege, CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE x.grantee::regrole::text END AS role
  FROM pg_database d CROSS JOIN LATERAL aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) x
  WHERE d.datname = current_database() AND x.grantee <> d.datdba
) g ORDER BY role COLLATE "C", privilege COLLATE "C";
SQL

backup() {
  local stamp month dumped stored bytes start
  stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
  month=${stamp:0:7}
  export WORK="$work" DIR="daily/$stamp"
  # Nothing here may write, the dump included.
  export PGOPTIONS="${PGOPTIONS:-} -c default_transaction_read_only=on"
  {
    printf 'format\t1\ntaken\t%s\n' "$stamp"
    query -F $'\t' -c "SELECT 'postgres', current_setting('server_version')" \
      -c "SELECT 'timescaledb', extversion FROM pg_extension WHERE extname = 'timescaledb'"
  } >"$work/record"
  [ -n "$(field timescaledb "$work/record")" ] || die "the database has no TimescaleDB"
  # An empty database, made anew after a loss, must not become the newest dump or the month's.
  [ "$(query -c 'SELECT count(*) > 0 FROM sharadar.pulls WHERE verified_at IS NOT NULL')" = t ] || die "the database holds no verified pull: not dumped"
  # \gset and \! hold one transaction open round both readings.
  cat >"$work/backup.sql" <<'SQL'
SELECT string_agg(format('%I.%I', n.nspname, c.relname), ', ' ORDER BY n.nspname, c.relname) AS tables
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname !~ '^(pg_|_timescaledb|timescaledb_|information_schema$)' \gset
BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;
-- Before the snapshot, on every chunk too, and held to the end: a load started by hand could otherwise
-- compress a chunk between the two readings, and an older snapshot then finds that chunk empty.
SET LOCAL lock_timeout = '10min';
LOCK TABLE :tables IN ACCESS SHARE MODE;
SELECT pg_export_snapshot() AS snapshot \gset
\setenv SNAPSHOT :snapshot
\setenv SELF :self
\! bash "$SELF" stream >&2
\i :facts
COMMIT;
SQL
  start=$SECONDS
  query -F $'\t' -v self="$self" -v facts="$work/facts.sql" -f "$work/backup.sql" >"$work/facts"
  # psql goes on after a failed \!, so the dump's own last act is what counts.
  [ -s "$work/dumped" ] || die "the dump did not finish; what it left has no record and goes by its age"
  dumped=$(cat "$work/dumped")
  grep -q '^table' "$work/facts" || die "the database holds no table"
  echo "dumped and counted in $((SECONDS - start)) s"

  start=$SECONDS
  # rclone's crypt format starts with this; a file stored as it was would not.
  [ "$(rclone cat --head 6 "$store/$DIR/dump.bin")" = RCLONE ] || die "what is stored is not encrypted"
  stored=$(hash_of "dumps:$DIR/dump")
  [ "$stored" = "$dumped" ] || die "what is stored is not what was dumped"
  bytes=$(rclone lsf --format s "dumps:$DIR/dump")
  [[ $bytes =~ ^[1-9][0-9]*$ ]] || die "the stored dump's size could not be read"
  printf 'sha256\t%s\nbytes\t%s\n' "$dumped" "$bytes" >>"$work/record"
  cat "$work/facts" >>"$work/record"
  put_record "$DIR"
  echo "$DIR: $(field bytes "$work/record") bytes, $(grep -c '^table' "$work/record") tables, read back and equal in $((SECONDS - start)) s"

  rclone lsf -R --files-only dumps: >"$work/held"
  if grep -q "^monthly/$month-[^/]*/record$" "$work/held"; then
    echo "$month has its monthly dump"
    return
  fi
  # The stored object as it is, so MinIO copies it within itself; then read back like the first.
  rclone copyto "$store/$DIR/dump.bin" "$store/monthly/$stamp/dump.bin"
  [ "$(hash_of "dumps:monthly/$stamp/dump")" = "$dumped" ] || die "the monthly copy is not what was dumped"
  put_record "monthly/$stamp"
  echo "monthly/$stamp: the dump kept for $month"
}

put_record() {
  rclone copyto "$work/record" "dumps:$1/record"
  rclone cat "dumps:$1/record" | cmp - "$work/record" || die "$1: the record was not stored as written"
}

restore() {
  local dir=${1:-} into="${RESTORE_DB:-${PGDATABASE}_restored}" version privilege role start
  rclone lsf -R --files-only dumps: >"$work/held"
  if [ -z "$dir" ]; then
    dir=$(sed -n 's|^\(daily/[^/]*\)/record$|\1|p' "$work/held" | sort | tail -n 1)
    [ -n "$dir" ] || die "no daily dump has a record"
  fi
  grep -qxF "$dir/record" "$work/held" || die "$dir has no record: it is not a whole dump"
  rclone cat "dumps:$dir/record" >"$work/record" || die "$dir: the record could not be read"
  [ "$(field format "$work/record")" = 1 ] || die "$dir: not a record this script can read"
  version=$(field timescaledb "$work/record")
  echo "$dir: PostgreSQL $(field postgres "$work/record"), TimescaleDB $version, $(field bytes "$work/record") bytes"
  [ "$(query -d postgres -v v="$version" <<<"SELECT count(*) FROM pg_available_extension_versions WHERE name = 'timescaledb' AND version = :'v'")" = 1 ] ||
    die "this server has no TimescaleDB $version, and the dump restores into no other version"
  # Never into a database that is there: this may run beside the live one.
  [ "$(query -d postgres -v db="$into" <<<"SELECT count(*) FROM pg_database WHERE datname = :'db'")" = 0 ] ||
    die "the database $into exists: remove it first"

  start=$SECONDS
  query -d postgres -v db="$into" <<<'CREATE DATABASE :"db" TEMPLATE template0;'
  query -d postgres -v db="$into" <<<'REVOKE ALL ON DATABASE :"db" FROM PUBLIC;'
  query -d "$into" -v v="$version" <<<"SET client_min_messages = error; CREATE EXTENSION timescaledb VERSION :'v';"
  query -d "$into" -c 'SELECT timescaledb_pre_restore()' >/dev/null
  mkfifo "$work/copy"
  sha256sum <"$work/copy" >"$work/sum" &
  local summing=$!
  # One core: TimescaleDB's catalogs do not restore correctly with --jobs.
  rclone cat "dumps:$dir/dump" | tee "$work/copy" | pg_restore -w --exit-on-error -d "$into"
  wait "$summing"
  [ "$(cut -c1-64 "$work/sum")" = "$(field sha256 "$work/record")" ] || die "the dump read is not the one recorded"
  query -d "$into" -c 'SELECT timescaledb_post_restore()' >/dev/null
  while IFS=$'\t' read -r _ privilege role; do
    [ "$role" = PUBLIC ] || role="\"$role\""
    query -d postgres -v db="$into" <<<"GRANT $privilege ON DATABASE :\"db\" TO $role;"
  done < <(grep '^grant' "$work/record")
  query -d "$into" -c ANALYZE
  echo "restored into $into in $((SECONDS - start)) s"
  compare "$into"
}

# The restored database against the record: every line of both, so a table too many counts as well.
compare() {
  local start=$SECONDS
  { echo 'BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;'; cat "$work/facts.sql"; echo 'COMMIT;'; } >"$work/compare.sql"
  query -F $'\t' -d "$1" -f "$work/compare.sql" >"$work/facts"
  grep -E '^(table|objects|grant)' "$work/record" >"$work/want" || die "the record names no table"
  if ! diff "$work/want" "$work/facts" >"$work/differ"; then
    # Names and counts; the hashes say nothing to a reader.
    sed -n 's/^</dumped  /p; s/^>/restored/p' "$work/differ" | cut -f 1-3
    die "the restored database is not the one dumped"
  fi
  grep '^table' "$work/facts" | cut -f 2,3
  echo "$(grep -c '^table' "$work/facts") tables, and the objects and grants the record lists, are the ones dumped; compared in $((SECONDS - start)) s"
}

case $mode in
  backup) backup ;;
  restore) restore "${2:-}" ;;
  compare)      # a database restored earlier, again
    rclone cat "dumps:${2:?the dump it came from}/record" >"$work/record"
    compare "$PGDATABASE"
    ;;
  *) die "usage: db-backup.sh backup | restore [DIR] | compare DIR" ;;
esac
echo "$mode: OK"
