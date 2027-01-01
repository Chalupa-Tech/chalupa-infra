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
# It holds a count and a hash of every table (but the kept figures, below), and of the columns, indexes, constraints, triggers,
# functions, views, policies, grants and chunks (of a sequence, only that its next number is new), all read in the very snapshot the dump is made from. So a restore can be checked on any
# later day, whatever the live database holds by then.
#
# The kept monthly figures (schema sharadar_figures, migration 007) are in no backup: they can be made
# again, and a copy would outlive a purge (data-estate phase 3zq). Their tables are dumped empty, the
# record says so, and a restore that holds a row of them does not match.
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

left_out=sharadar_figures   # the schema whose rows are not dumped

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
  pg_dump -w --format=custom --compress=zstd:3 --lock-wait-timeout=600000 --exclude-table-data="$left_out.*" --snapshot="${SNAPSHOT:?}" |
    tee "$WORK/copy" | rclone rcat "dumps:$DIR/dump"
  wait "$summing"
  cut -c1-64 "$WORK/sum" >"$WORK/dumped"
  exit 0
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/db-backup.XXXXXX")
unfinished=
# A database this run made and could not fill is dropped, so that the next try can start. One that was
# filled and differs stays, for a look at it, closed to every login but the superuser's.
clean() {
  [ -z "$unfinished" ] || query -d postgres -v db="$unfinished" <<<'DROP DATABASE IF EXISTS :"db" WITH (FORCE);' || true
  rm -rf "$work"
}
trap clean EXIT

# What the database holds, one line each: `table`, `objects` or `grant`, tab-separated.
cat >"$work/facts.sql" <<'SQL'
SET LOCAL search_path = pg_catalog;
SET LOCAL timezone = 'UTC';
SET LOCAL datestyle = 'ISO, YMD';
SET LOCAL intervalstyle = 'postgres';
SET LOCAL extra_float_digits = 1;
SET LOCAL bytea_output = 'hex';
SET LOCAL max_parallel_workers_per_gather = 0;
-- Every schema of ours: not PostgreSQL's, not TimescaleDB's. When dumping, the tables whose rows are left
-- out are recorded as empty; a restored database's are counted like the others.
SELECT CASE WHEN :'side' = 'dumped' AND n.nspname = :'left_out' THEN format('SELECT %L, %L, 0, 0', 'table', n.nspname || '.' || c.relname)
            ELSE format('SELECT %L, %L, count(*), coalesce(sum(hashtextextended(t::text, 0)::numeric), 0) FROM %I.%I t',
                        'table', n.nspname || '.' || c.relname, n.nspname, c.relname) END
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname !~ '^(pg_|_timescaledb|timescaledb_|information_schema$)'
ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C" \gexec
-- An identity column's next number must be a new one. Whether, not where: a sequence is in no snapshot.
-- Not of the tables left out: restored empty, they start again at 1.
SELECT format('SELECT %L, %L, 1, coalesce(max(%I), 0) < (SELECT last_value + CASE WHEN is_called THEN %s ELSE 0 END FROM %s) FROM %I.%I', 'objects',
              format('identity %s.%s.%s', n.nspname, c.relname, a.attname), a.attname,
              (SELECT seqincrement FROM pg_sequence WHERE seqrelid = pg_get_serial_sequence(format('%I.%I', n.nspname, c.relname), a.attname)::regclass),
              pg_get_serial_sequence(format('%I.%I', n.nspname, c.relname), a.attname), n.nspname, c.relname)
FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE a.attidentity <> '' AND c.relkind IN ('r', 'p') AND n.nspname !~ '^(pg_|_timescaledb|timescaledb_|information_schema$)'
  AND n.nspname <> :'left_out'
ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C", a.attnum \gexec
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
  SELECT format('column %s.%I', a.attrelid::regclass, a.attname), a.attacl
  FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN ours ON ours.oid = c.relnamespace
  WHERE a.attacl IS NOT NULL AND NOT a.attisdropped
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
  -- The status from the catalog's row, as the dump has it: chunk_status() reads the newest one.
  SELECT 'chunks', concat_ws(' ', v.hypertable_schema, v.hypertable_name, v.chunk_schema, v.chunk_name, v.range_start, v.range_end,
                             v.is_compressed, k.status)
  FROM timescaledb_information.chunks v
  LEFT JOIN _timescaledb_catalog.chunk k ON k.relid = format('%I.%I', v.chunk_schema, v.chunk_name)::regclass
  UNION ALL
  SELECT 'compression', concat_ws(' ', chunk, segmentby, orderby) FROM timescaledb_information.chunk_compression_settings
)
SELECT 'objects', kind, count(*), md5(string_agg(line, E'\n' ORDER BY line COLLATE "C")) FROM lines GROUP BY kind ORDER BY kind COLLATE "C";
-- pg_dump leaves the database's own grants out: a restore makes them from these lines.
SELECT 'grant', privilege, role, grantable FROM (
  SELECT x.privilege_type AS privilege, CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE x.grantee::regrole::text END AS role, x.is_grantable AS grantable
  FROM pg_database d CROSS JOIN LATERAL aclexplode(coalesce(d.datacl, acldefault('d', d.datdba))) x
  WHERE d.datname = current_database() AND x.grantee <> d.datdba
) g ORDER BY role COLLATE "C", privilege COLLATE "C";
SQL

backup() {
  local stamp month dumped stored bytes kept start
  # Its own folder for each try, so no other can write into it.
  stamp=$(date -u +%Y-%m-%dT%H%M%SZ)-$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')
  month=${stamp:0:7}
  export WORK="$work" DIR="daily/$stamp"
  # Nothing here may write, the dump included.
  export PGOPTIONS="${PGOPTIONS:-} -c default_transaction_read_only=on"
  # What a dump and its record rest on beside the rows, read in the snapshot and again after both are made.
  # Compressing a chunk gives it another file, which an older snapshot finds empty; and pg_dump and the
  # pg_get_ functions read the newest definitions, not the snapshot's. One comparison covers them all.
  cat >"$work/catalog.sql" <<'SQL'
WITH rel AS (
  SELECT c.* FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname !~ '^pg_'
), lines AS (
  SELECT concat_ws(' ', 'class', oid, relname, relnamespace, relkind, relfilenode, relowner, relacl, relrowsecurity, relforcerowsecurity, reloptions) AS line FROM rel
  UNION ALL SELECT concat_ws(' ', 'column', a.attrelid, a.attnum, a.attname, a.atttypid, a.atttypmod, a.attnotnull, a.attisdropped, a.attacl)
            FROM pg_catalog.pg_attribute a JOIN rel ON rel.oid = a.attrelid WHERE a.attnum > 0
  UNION ALL SELECT 'default ' || d::text FROM pg_catalog.pg_attrdef d JOIN rel ON rel.oid = d.adrelid
  UNION ALL SELECT 'index ' || i::text FROM pg_catalog.pg_index i JOIN rel ON rel.oid = i.indrelid
  UNION ALL SELECT 'constraint ' || k::text FROM pg_catalog.pg_constraint k JOIN rel ON rel.oid = k.conrelid
  UNION ALL SELECT 'trigger ' || t::text FROM pg_catalog.pg_trigger t JOIN rel ON rel.oid = t.tgrelid
  UNION ALL SELECT 'rule ' || w::text FROM pg_catalog.pg_rewrite w JOIN rel ON rel.oid = w.ev_class
  UNION ALL SELECT 'policy ' || o::text FROM pg_catalog.pg_policy o
  UNION ALL SELECT 'sequence ' || q::text FROM pg_catalog.pg_sequence q JOIN rel ON rel.oid = q.seqrelid
  UNION ALL SELECT 'function ' || p::text FROM pg_catalog.pg_proc p
  UNION ALL SELECT 'schema ' || n::text FROM pg_catalog.pg_namespace n WHERE n.nspname !~ '^pg_(toast_)?temp'
  UNION ALL SELECT 'acl ' || f::text FROM pg_catalog.pg_default_acl f
  UNION ALL SELECT concat_ws(' ', 'role', oid, rolname) FROM pg_catalog.pg_roles
  UNION ALL SELECT concat_ws(' ', 'database', datdba, datacl) FROM pg_catalog.pg_database WHERE datname = current_database()
  UNION ALL SELECT concat_ws(' ', 'extension', extname, extversion) FROM pg_catalog.pg_extension
  UNION ALL SELECT concat_ws(' ', 'chunk', id, relid::oid, hypertable_id, status) FROM _timescaledb_catalog.chunk
)
SELECT md5(string_agg(line, E'\n' ORDER BY line COLLATE "C")) AS seen FROM lines \gset :prefix
SQL
  # \gset and \! hold one transaction open round both readings.
  cat >"$work/backup.sql" <<'SQL'
SELECT string_agg(format('%I.%I', n.nspname, c.relname), ', ' ORDER BY n.nspname, c.relname) AS tables
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname !~ '^(pg_|_timescaledb|timescaledb_|information_schema$)' \gset
BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;
-- Held to the end, so that a load started by hand waits before it compresses what is being read.
SET LOCAL lock_timeout = '10min';
LOCK TABLE :tables IN ACCESS SHARE MODE;
SELECT pg_export_snapshot() AS snapshot \gset
\set prefix then_
\i :catalog
-- An empty database, made anew after a loss, must not become the newest dump or the month's.
SELECT count(*) = 0 AS empty FROM sharadar.pulls WHERE verified_at IS NOT NULL \gset
\if :empty
  SELECT 'stop', 'the database holds no verified pull: not dumped';
  \quit
\endif
SELECT 'postgres', current_setting('server_version');
SELECT 'timescaledb', extversion FROM pg_extension WHERE extname = 'timescaledb';
\setenv SNAPSHOT :snapshot
\setenv SELF :self
\! bash "$SELF" stream >&2
\i :facts
COMMIT;
\set prefix now_
\i :catalog
SELECT :'then_seen' <> :'now_seen' AS changed \gset
\if :changed
  SELECT 'stop', 'the tables, their files or their definitions changed during the dump: it gets no record';
\endif
SQL
  start=$SECONDS
  query -F $'\t' -v self="$self" -v side=dumped -v left_out="$left_out" -v facts="$work/facts.sql" -v catalog="$work/catalog.sql" -f "$work/backup.sql" >"$work/facts"
  [ -z "$(field stop "$work/facts")" ] || die "$(field stop "$work/facts")"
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
  {
    printf 'format\t1\ntaken\t%s\nsha256\t%s\nbytes\t%s\n' "$stamp" "$dumped" "$bytes"
    cat "$work/facts"
  } >"$work/record"
  [ -n "$(field timescaledb "$work/record")" ] || die "the database has no TimescaleDB"
  # Such a dump is kept, since it may be the only one, but as `rejected`: no restore takes it unless it is
  # named. The Job fails, so that somebody repairs the database.
  if grep -E $'^objects\tidentity .*\tf$' "$work/facts" | cut -f 2; then
    put_record "$DIR" rejected
    die "$DIR is kept as rejected: this identity column's next number is already taken in the live database"
  fi
  put_record "$DIR"
  echo "$DIR: $(field bytes "$work/record") bytes, $(grep -c '^table' "$work/record") tables, read back and equal in $((SECONDS - start)) s"

  rclone lsf -R --files-only dumps: >"$work/held"
  # The month is covered by a record these keys can read and the dump it describes, read whole again.
  while read -r kept; do
    if rclone cat "dumps:$kept/record" >"$work/kept" 2>/dev/null </dev/null && [ -n "$(field sha256 "$work/kept")" ] &&
      stored=$(hash_of "dumps:$kept/dump" 2>/dev/null </dev/null) && [ "$stored" = "$(field sha256 "$work/kept")" ]; then
      echo "$month has its monthly dump"
      return
    fi
    echo "$kept is not a whole dump: another is kept for $month"
  done < <(sed -n "s|^\(monthly/$month-[^/]*\)/record\$|\1|p" "$work/held")
  # The stored object as it is, still encrypted, through this pod; then read back like the first. Not
  # `rclone copyto`: our MinIO fails to copy an object this large within itself (IncompleteBody, 2027-01-01).
  rclone cat "$store/$DIR/dump.bin" | rclone rcat "$store/monthly/$stamp/dump.bin"
  stored=$(hash_of "dumps:monthly/$stamp/dump")
  [ "$stored" = "$dumped" ] || die "the monthly copy is not what was dumped"
  put_record "monthly/$stamp"
  echo "monthly/$stamp: the dump kept for $month"
}

put_record() {
  rclone copyto "$work/record" "dumps:$1/${2:-record}"
  rclone cat "dumps:$1/${2:-record}" | cmp - "$work/record" || die "$1: the record was not stored as written"
}

restore() {
  local dir=${1:-} into="${RESTORE_DB:-${PGDATABASE}_restored}" version privilege role option start record=record
  [[ -z $dir || $dir =~ ^(daily|monthly)/[0-9A-Za-z-]+$ ]] || die "not a dump's folder: $dir"
  rclone lsf -R --files-only dumps: >"$work/held"
  if [ -z "$dir" ]; then
    dir=$(sed -n 's|^\(daily/[^/]*\)/record$|\1|p' "$work/held" | sort | tail -n 1)
    [ -n "$dir" ] || die "no daily dump has a record"
  fi
  if grep -qxF "$dir/rejected" "$work/held"; then record=rejected; fi
  grep -qxF "$dir/$record" "$work/held" || die "$dir has no record: it is not a whole dump"
  rclone cat "dumps:$dir/$record" >"$work/record" || die "$dir: the record could not be read"
  [ "$(field format "$work/record")" = 1 ] || die "$dir: not a record this script can read"
  version=$(field timescaledb "$work/record")
  echo "$dir: PostgreSQL $(field postgres "$work/record"), TimescaleDB $version, $(field bytes "$work/record") bytes"
  [ "$(query -d postgres -v v="$version" <<<"SELECT count(*) FROM pg_available_extension_versions WHERE name = 'timescaledb' AND version = :'v'")" = 1 ] ||
    die "this server has no TimescaleDB $version, and the dump restores into no other version"
  # Never into a database that is there: this may run beside the live one.
  [ "$(query -d postgres -v db="$into" <<<"SELECT count(*) FROM pg_database WHERE datname = :'db'")" = 0 ] ||
    die "the database $into exists: remove it first"

  start=$SECONDS
  query -d postgres -v db="$into" <<<'CREATE DATABASE :"db" TEMPLATE template0 CONNECTION LIMIT 0;'
  unfinished=$into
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
  while IFS=$'\t' read -r _ privilege role option; do
    [ "$role" = PUBLIC ] || role="\"$role\""
    query -d postgres -v db="$into" <<<"GRANT $privilege ON DATABASE :\"db\" TO $role$([ "$option" = f ] || echo " WITH GRANT OPTION");"
  done < <(grep '^grant' "$work/record")
  query -d "$into" -c ANALYZE
  echo "restored into $into in $((SECONDS - start)) s"
  unfinished=
  compare "$into"
  query -d postgres -v db="$into" <<<'ALTER DATABASE :"db" CONNECTION LIMIT -1;'
}

# The restored database against the record: every line of both, so a table too many counts as well.
compare() {
  local start=$SECONDS
  { echo 'BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;'; cat "$work/facts.sql"; echo 'COMMIT;'; } >"$work/compare.sql"
  query -F $'\t' -d "$1" -v side=restored -v left_out="$left_out" -f "$work/compare.sql" >"$work/facts"
  grep -E '^(table|objects|grant)' "$work/record" >"$work/want" || die "the record names no table"
  if ! diff "$work/want" "$work/facts" >"$work/differ"; then
    # Names and counts; the hashes say nothing to a reader.
    sed -n 's/^</dumped  /p; s/^>/restored/p' "$work/differ" | cut -f 1-3
    die "the restored database is not the one dumped"
  fi
  # The same in both is not enough here: the next row would be refused.
  if grep -E $'^objects\tidentity .*\tf$' "$work/facts" | cut -f 2; then die "an identity column's next number is already taken, in the dump as well"; fi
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
