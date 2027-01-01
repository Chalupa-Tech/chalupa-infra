#!/usr/bin/env bash
# The encrypted dump of the Sharadar database and its restore (data-estate phase 15), on a real
# TimescaleDB: k8s/apps/sharadar/jobs/files/db-backup.sh against a local directory in place of MinIO.
#
#   sharadar-db-backup-test.sh DATABASE     called by sharadar-db-test.sh, whose migrated database
#                                           with made-up rows this dumps, and restores as DATABASE_restored
#
# Needs that test's connection, rclone, and pg_dump and pg_restore of the server's major version. With
# DB_IMAGE set it runs all of itself in that image, with the chart's own rclone: what the Job has.
set -euo pipefail

export PGDATABASE="${1:?the database to dump}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$root/k8s/apps/sharadar/jobs/files/db-backup.sh"
back="${PGDATABASE}_restored"
work="$(mktemp -d "${TMPDIR:-/tmp}/sharadar-dump.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; [ ! -f "$work/out" ] || cat "$work/out" >&2; exit 1; }
sql() { psql --no-psqlrc -v ON_ERROR_STOP=1 -Atq -d "$1" -c "$2"; }

if [ -n "${DB_IMAGE:-}" ]; then
  image="$(helm template j "$root/k8s/apps/sharadar/jobs" | sed -n 's/^ *image: "*\(rclone\/rclone:[^"]*\)"*$/\1/p' | sort -u)"
  id="$(docker create "$image")"
  docker cp "$id:/usr/local/bin/rclone" "$work/rclone"
  docker rm "$id" >/dev/null
  chmod 755 "$work" "$work/rclone"
  docker run --rm --network host --entrypoint bash -e PGHOST -e PGUSER -e PGPASSWORD -e HOME=/tmp \
    -v "$root:/repo:ro" -v "$work/rclone:/usr/local/bin/rclone:ro" "$DB_IMAGE" \
    /repo/scripts/ci-tests/sharadar-db-backup-test.sh "$PGDATABASE"
  exit 0
fi

mkdir "$work/creds" "$work/store" "$work/bin"
printf 'user' >"$work/creds/access_key"
printf 'secret' >"$work/creds/secret_key"
printf 'made-up password' >"$work/creds/crypt_password"
printf 'made-up salt' >"$work/creds/crypt_salt"
export CREDS_DIR="$work/creds" BACKUP_STORE="$work/store" RCLONE_CONFIG="$work/none.conf"
run() { bash "$script" "$@" >"$work/out" 2>&1; }
refuse() { # text, then the arguments
  local text=$1; shift
  if run "$@"; then fail "passed, but should say: $text"; fi
  grep -qF -- "$text" "$work/out" || fail "did not say: $text"
}
drop() { psql --no-psqlrc -q -d postgres -c "DROP DATABASE IF EXISTS $back WITH (FORCE)" >/dev/null 2>&1; }
dumps() { (cd "$work/store" && find "$1" -name "$2" 2>/dev/null | sort); }
newest() { dumps daily record.bin | tail -n 1 | xargs dirname; }

# Rows whose text needs care, a bare name to look for in the store, and a chunk that is only partly compressed.
sql "$PGDATABASE" "INSERT INTO sharadar_findings.check_findings (run_id, check_name, finding, symbol, details)
  VALUES (gen_random_uuid(), 'types', 'PLAINROWMARK', E'tab\\there \\\\N', '{\"a\": [1.50, null]}')"

# An identity column whose rows are dumped: the only one of the real tables is in the schema left out.
sql "$PGDATABASE" "CREATE TABLE sharadar_findings.numbered (no bigint GENERATED ALWAYS AS IDENTITY, x int); INSERT INTO sharadar_findings.numbered (x) VALUES (1), (2)"
# The kept figures must be there, or their absence from the dump would show nothing.
figures="$(sql "$PGDATABASE" "SELECT string_agg(relname, ' ' ORDER BY relname) FROM pg_class WHERE relnamespace = 'sharadar_figures'::regnamespace AND relkind = 'r'")"
[ "$(wc -w <<<"$figures" | xargs)" -ge 7 ] || fail "not all tables of the kept figures are there: $figures"
sql "$PGDATABASE" "UPDATE sharadar_figures.raw_month_levels SET symbol = 'FIGUREROWMARK'"
for t in $figures; do
  [ "$(sql "$PGDATABASE" "SELECT count(*) FROM sharadar_figures.$t")" -gt 0 ] || fail "sharadar_figures.$t is empty before the dump"
done

# A row written while the dump runs belongs to neither the dump nor its record: both read one snapshot.
real="$(command -v pg_dump)"
cat >"$work/bin/pg_dump" <<SH
#!/usr/bin/env bash
PGOPTIONS= psql --no-psqlrc -q -d "$PGDATABASE" -c "INSERT INTO sharadar_findings.check_findings (run_id, check_name, finding, symbol, details) VALUES (gen_random_uuid(), 'types', 'late', 'T9', '{}')" || exit 1
exec "$real" "\$@"
SH
# Our MinIO fails to copy a dump within itself (IncompleteBody at 3.8 GB, 2027-01-01), which a directory does not.
cat >"$work/bin/rclone" <<SH
#!/usr/bin/env bash
case "\$*" in "copyto $BACKUP_STORE/"*" $BACKUP_STORE/"*) echo "IncompleteBody" >&2; exit 1 ;; esac
exec "$(command -v rclone)" "\$@"
SH
chmod +x "$work/bin/pg_dump" "$work/bin/rclone"
before="$(sql "$PGDATABASE" "SELECT count(*) FROM sharadar_findings.check_findings")"
PATH="$work/bin:$PATH" run backup || fail "the first backup"
[ "$(sql "$PGDATABASE" "SELECT count(*) FROM sharadar_findings.check_findings")" = "$((before + 1))" ] || fail "the row was not written during the dump"
[ "$(dumps daily dump.bin | wc -l | xargs) $(dumps monthly dump.bin | wc -l | xargs)" = "1 1" ] || fail "not one daily and one monthly dump: $(find "$work/store")"
if grep -rqa "PLAINROWMARK\|check_findings\|made-up" "$work/store"; then fail "something readable is in the store"; fi
while read -r f; do
  [ "$(head -c 6 "$f")" = RCLONE ] || fail "$f is not encrypted"
done < <(find "$work/store" -type f)

# The kept figures are in no backup (phase 3zq): their tables are in the dump, and no row or number of theirs.
obscured() { rclone obscure - <"$work/creds/$1"; }
RCLONE_CONFIG_PLAIN_TYPE=crypt RCLONE_CONFIG_PLAIN_REMOTE="$work/store" RCLONE_CONFIG_PLAIN_FILENAME_ENCRYPTION=off \
  RCLONE_CONFIG_PLAIN_DIRECTORY_NAME_ENCRYPTION=false RCLONE_CONFIG_PLAIN_SUFFIX=.bin RCLONE_CONFIG_PLAIN_PASSWORD="$(obscured crypt_password)" \
  RCLONE_CONFIG_PLAIN_PASSWORD2="$(obscured crypt_salt)" rclone cat "plain:$(newest)/dump" >"$work/plain"
pg_restore -f "$work/plain.sql" "$work/plain"
rm "$work/plain"
grep -q PLAINROWMARK "$work/plain.sql" || fail "the dump was not read: a finding's row is not in it"
grep -q "CREATE UNLOGGED TABLE sharadar_figures.raw_month_levels" "$work/plain.sql" || fail "the kept figures' tables are not in the dump"
if grep -qE "FIGUREROWMARK|^COPY sharadar_figures\.|setval\('sharadar_figures\." "$work/plain.sql"; then fail "the dump holds kept figures"; fi
rm "$work/plain.sql"

run restore || fail "the restore"
for t in $figures; do
  [ "$(sql "$back" "SELECT count(*) FROM sharadar_figures.$t")" = 0 ] || fail "sharadar_figures.$t came back with rows"
done
grep -q "are the ones dumped" "$work/out" || fail "the restore compared nothing"
[ "$(sql "$back" "SELECT count(*) FROM sharadar_findings.check_findings")" = "$before" ] || fail "the restore does not hold the rows of the snapshot"
[ "$(sql "$back" "SELECT count(*) FROM timescaledb_information.chunks WHERE is_compressed")" -gt 0 ] || fail "nothing is compressed in the restored database"
refuse "exists: remove it first" restore
refuse "not a dump's folder" restore ../daily
limit() { sql postgres "SELECT datconnlimit FROM pg_database WHERE datname = '$back'"; }
[ "$(limit)" = -1 ] || fail "a database that passed is still closed to its logins"

# The restored database works: the loader writes and compresses, and may do no more than before.
as() { sql "$back" "SET ROLE $1; $2"; }
as sharadar_loader "INSERT INTO sharadar.metrics (sec_id, permaticker, ticker, date, received_at, first_pull) VALUES (2, 2, 'T2', '2022-01-03', now(), 2)"
[ "$(as sharadar_loader "SELECT sharadar.compress_before('metrics', 'infinity')")" -ge 1 ] || fail "the restored database does not compress"
if as sharadar_loader "DELETE FROM sharadar.stocks" 2>/dev/null; then fail "the loader deletes rows in the restored database"; fi
for r in sharadar_loader sharadar_rig st_outsider; do
  want="$(sql "$PGDATABASE" "SELECT has_database_privilege('$r', current_database(), 'CONNECT') || ' ' || has_database_privilege('$r', current_database(), 'TEMPORARY')")"
  [ "$(sql "$back" "SELECT has_database_privilege('$r', current_database(), 'CONNECT') || ' ' || has_database_privilege('$r', current_database(), 'TEMPORARY')")" = "$want" ] || fail "$r's rights on the database are not $want"
done

# The comparison sees one changed value, a lost index and a grant too many.
dir="$(newest)"
drop; run restore || fail "the restore again"
again() { PGDATABASE="$back" run compare "$dir"; }
again || fail "an untouched restore does not compare"
differs() { # what it must name, the change, what undoes it
  sql "$back" "$2"
  if again; then fail "missed: $2"; fi
  grep -q "$1" "$work/out" || fail "did not name $1"
  sql "$back" "$3"
  again || fail "still different after: $3"
}
differs "sharadar.sp500" "INSERT INTO sharadar.sp500 (date, action, sec_id, ticker, received_at, first_pull) VALUES ('2020-01-02', 'added', -1, 'X', now(), 1)" "DELETE FROM sharadar.sp500 WHERE sec_id = -1"
differs "sharadar_findings.check_findings" "UPDATE sharadar_findings.check_findings SET finding = 'PLAINROWMARL' WHERE finding = 'PLAINROWMARK'" "UPDATE sharadar_findings.check_findings SET finding = 'PLAINROWMARK' WHERE finding = 'PLAINROWMARL'"
differs "indexes" "DROP INDEX sharadar.actions_sec_id_date_idx" "CREATE INDEX actions_sec_id_date_idx ON sharadar.actions (sec_id, date)"
differs "grants" "GRANT SELECT ON sharadar.stocks TO st_outsider" "REVOKE SELECT ON sharadar.stocks FROM st_outsider"
differs "relations" "ALTER TABLE sharadar.pulls ENABLE ROW LEVEL SECURITY" "ALTER TABLE sharadar.pulls DISABLE ROW LEVEL SECURITY"
differs "grants" "GRANT UPDATE (ticker) ON sharadar.stocks TO st_outsider" "REVOKE UPDATE (ticker) ON sharadar.stocks FROM st_outsider"
differs "grant" "GRANT CONNECT ON DATABASE $back TO sharadar_loader WITH GRANT OPTION" "REVOKE GRANT OPTION FOR CONNECT ON DATABASE $back FROM sharadar_loader"
differs "identity sharadar_findings.numbered.no" "ALTER TABLE sharadar_findings.numbered ALTER COLUMN no RESTART WITH 1" "SELECT setval(pg_get_serial_sequence('sharadar_findings.numbered', 'no'), 2)"
differs "sharadar_figures.raw_delistings" "INSERT INTO sharadar_figures.raw_delistings (set_no, row_no) VALUES (1, 0)" "DELETE FROM sharadar_figures.raw_delistings"
differs "triggers" "ALTER TABLE sharadar.pulls DISABLE TRIGGER pull_is_next" "ALTER TABLE sharadar.pulls ENABLE TRIGGER pull_is_next"

# The month has its dump: a second backup adds a daily one only. The monthly one restores by name.
sleep 1
run backup || fail "the second backup"
[ "$(dumps daily record.bin | wc -l | xargs) $(dumps monthly record.bin | wc -l | xargs)" = "2 1" ] || fail "not two daily dumps and one monthly"
monthly="$(dumps monthly record.bin | xargs dirname)"
drop; run restore "$monthly" || fail "the monthly dump does not restore"

# A pg_dump that dies halfway: the backup fails, and no restore takes what it left.
printf '#!/usr/bin/env bash\n"%s" "$@" | head -c 20000\nexit 1\n' "$real" >"$work/bin/pg_dump"
sleep 1
if PATH="$work/bin:$PATH" run backup; then fail "a dump cut short passed"; fi
grep -qF "the dump did not finish" "$work/out" || fail "a dump cut short failed for another reason"
[ "$(dumps daily record.bin | wc -l | xargs)" = 2 ] || fail "a dump cut short has a record"
half="$(comm -13 <(dumps daily record.bin | xargs -n1 dirname) <(dumps daily dump.bin | xargs -n1 dirname))"
[ -n "$half" ] || fail "the cut dump left nothing in the store, so its refusal was not tried"
refuse "has no record" restore "$half"
drop; run restore || fail "what a cut dump left stopped the restore of the one before it"

# A database with no verified pull, as one made anew after a loss, is not dumped.
drop; psql --no-psqlrc -q -d postgres -c "CREATE DATABASE $back TEMPLATE template0"
sql "$back" "CREATE EXTENSION timescaledb; CREATE SCHEMA sharadar; CREATE TABLE sharadar.pulls (verified_at timestamptz)" 2>/dev/null
PGDATABASE="$back" refuse "holds no verified pull" backup
[ "$(dumps daily dump.bin | wc -l | xargs)" = 3 ] || fail "an empty database left a dump"

# A chunk made after the first lock and compressed after the snapshot: its rows would be missing.
cat >"$work/make.sql" <<'SQL'
INSERT INTO sharadar.metrics (sec_id, permaticker, ticker, date, received_at, first_pull) VALUES (2, 2, 'T2', '2001-01-03', now(), 2);
SQL
cat >"$work/compress.sql" <<'SQL'
SET lock_timeout = '20s';
SELECT compress_chunk(c) FROM show_chunks('sharadar.metrics', older_than => '2002-01-01'::date) c;
SQL
raced="$work/raced.sh"
awk -v w="$work" -v db="$PGDATABASE" '
  function hook(f) { print "\\! PGOPTIONS= psql --no-psqlrc -q -v ON_ERROR_STOP=1 -d " db " -f " w "/" f " >&2 && touch " w "/" f ".ran" }
  /^SELECT pg_export_snapshot/ { hook("make.sql"); print; hook("compress.sql"); next } { print }' "$script" >"$raced"
if bash "$raced" backup >"$work/out" 2>&1; then fail "a chunk compressed under the snapshot was not seen"; fi
[ -e "$work/make.sql.ran" ] && [ -e "$work/compress.sql.ran" ] || fail "the chunk was not made and compressed"
grep -qF "changed during the dump" "$work/out" || fail "failed for another reason than the chunk"

# A chunk that takes a late row and is compressed again right after the snapshot keeps its file; its status changes.
sql "$PGDATABASE" "SELECT compress_chunk(c, true) FROM show_chunks('sharadar.metrics', older_than => '2002-01-01'::date) c" >/dev/null
sed 's/2001-01-03/2001-01-04/' "$work/make.sql" >"$work/late.sql"
psql --no-psqlrc -q -v ON_ERROR_STOP=1 -f "$work/late.sql"
status() { sql "$1" "SELECT string_agg(k.status::text, ',') FROM _timescaledb_catalog.chunk k JOIN show_chunks('sharadar.metrics', older_than => '2002-01-01'::date) c ON c = k.relid"; }
partial="$(status "$PGDATABASE")"
rm "$work"/*.ran
awk -v w="$work" -v db="$PGDATABASE" '{ print } /^SELECT pg_export_snapshot/ {
  print "\\! PGOPTIONS= psql --no-psqlrc -q -v ON_ERROR_STOP=1 -d " db " -f " w "/compress.sql >&2 && touch " w "/compress.sql.ran" }' "$script" >"$raced"
sleep 1
if bash "$raced" backup >"$work/out" 2>&1; then fail "a chunk compressed again under the snapshot was not seen"; fi
grep -qF "changed during the dump" "$work/out" || fail "a chunk compressed again stopped the backup for another reason"
[ "$(status "$PGDATABASE")" != "$partial" ] || fail "the chunk's status did not change"
[ -e "$work/compress.sql.ran" ] || fail "the chunk was not compressed again"

# One changed byte of the monthly dump, its size the same: it no longer covers its month, and the next backup keeps another.
size="$(wc -c <"$work/store/$monthly/dump.bin")"
printf 'XXXX' | dd of="$work/store/$monthly/dump.bin" bs=1 seek="$((size / 2))" conv=notrunc 2>/dev/null
sleep 1
run backup || fail "the backup after the monthly dump was damaged"
[ "$(dumps monthly record.bin | wc -l | xargs)" = 2 ] || fail "a damaged monthly dump still covers its month"

# The month's dump cannot be read to its end, though every byte came: it does not cover the month either.
real_rclone="$(command -v rclone)"
printf '#!/usr/bin/env bash\n"%s" "$@" || exit\ncase "$*" in "cat dumps:monthly/"*/dump) exit 1 ;; esac\n' "$real_rclone" >"$work/bin/rclone"
chmod +x "$work/bin/rclone"
rm "$work/bin/pg_dump"
sleep 1
if PATH="$work/bin:$PATH" run backup; then fail "a read of the monthly dump that failed was taken as good"; fi
grep -q "is not a whole dump: another is kept" "$work/out" || fail "a monthly dump that cannot be read still covers its month"

# An identity that would hand out a taken number: the dump is kept, and the Job says so and fails.
sql "$PGDATABASE" "ALTER TABLE sharadar_findings.numbered ALTER COLUMN no RESTART WITH 1"
records="$(dumps daily record.bin | wc -l | xargs)"
rm -r "$work/store/monthly"
sleep 1
refuse "next number is already taken in the live database" backup
[ "$(dumps daily rejected.bin | wc -l | xargs) $(dumps daily record.bin | wc -l | xargs)" = "1 $records" ] || fail "the dump was not kept as rejected"
drop; run restore || fail "a rejected dump stopped the restore of the good one before it"
drop; refuse "next number is already taken, in the dump as well" restore "$(dumps daily rejected.bin | xargs dirname)"
[ -z "$(dumps monthly dump.bin)" ] || fail "a dump that no restore takes became the month's"
sql "$PGDATABASE" "SELECT setval(pg_get_serial_sequence('sharadar_findings.numbered', 'no'), 2)" >/dev/null
sleep 1
run backup || fail "the backup after the identity was put right"
[ "$(dumps monthly record.bin | wc -l | xargs)" = 1 ] || fail "the month has no dump after the identity was put right"

# Damage in the store, and another password.
dir="$(newest)"
cp "$work/store/$dir/dump.bin" "$work/kept"
size="$(wc -c <"$work/kept")"
printf 'XXXX' | dd of="$work/store/$dir/dump.bin" bs=1 seek="$((size / 2))" conv=notrunc 2>/dev/null
drop; if run restore; then fail "a damaged dump restored"; fi
[ "$(sql postgres "SELECT count(*) FROM pg_database WHERE datname = '$back'")" = 0 ] || fail "a restore that failed left its database"
cp "$work/kept" "$work/store/$dir/dump.bin"
printf 'another password' >"$work/creds/crypt_password"
drop; refuse "the record could not be read" restore
drop
echo "sharadar database dump: ok"
