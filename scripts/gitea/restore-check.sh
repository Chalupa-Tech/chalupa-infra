#!/usr/bin/env bash
# restore-check.sh BACKUP.tar: prove that a decrypted Gitea backup restores (docs/runbooks/gitea-backup.md).
# Checks the manifest, restores the database into a throwaway PostgreSQL container with no network,
# compares the row counts with the manifest, and removes what it made.
# Needs Docker, tar and sha256sum. Changes nothing outside its own container and temporary folder.
set -euo pipefail
umask 077

root="$(cd "$(dirname "$0")/../.." && pwd)"
image=postgres:16-alpine

fail() {
  echo "FAIL: $*" >&2
  exit 1
}
[ "$#" -eq 1 ] || fail "usage: restore-check.sh BACKUP.tar"
command -v docker >/dev/null || fail "docker not found"

work=$(mktemp -d "${TMPDIR:-/tmp}/gitea-restore.XXXXXX")
container="gitea-restore-check-$$-$RANDOM"
cleanup() {
  docker rm -f -v "$container" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

start=$SECONDS
sh "$root/k8s/platform/gitea-backup/files/check-backup.sh" "$1" "$work/parts"
manifest=$work/parts/manifest
echo "taken $(awk -F '\t' '$1 == "taken" { print $2 }' "$manifest"), Gitea $(awk -F '\t' '$1 == "gitea_version" { print $2 }' "$manifest")"

docker run -d --name "$container" --network none \
  -e POSTGRES_USER=gitea -e POSTGRES_DB=gitea -e POSTGRES_HOST_AUTH_METHOD=trust \
  "$image" >/dev/null
# Over TCP: the server the image starts first, to set itself up, listens on the socket only.
ready=
for _ in $(seq 60); do
  if docker exec "$container" pg_isready -q -h 127.0.0.1 -U gitea -d gitea; then
    ready=1
    break
  fi
  sleep 1
done
[ -n "$ready" ] || fail "PostgreSQL did not start"

docker exec -i "$container" pg_restore -U gitea -d gitea --exit-on-error --no-owner <"$work/parts/db.dump" ||
  fail "pg_restore failed"

differ=
for table in user access_token package package_version package_file package_blob; do
  want=$(awk -F '\t' -v t="$table" '$1 == "rows" && $2 == t { print $3 }' "$manifest")
  got=$(docker exec "$container" psql -U gitea -d gitea --no-psqlrc -Atq -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM \"$table\"")
  echo "$table: $got restored, $want in the manifest"
  [ "$got" = "$want" ] || differ=1
done
[ -z "$differ" ] || fail "the restored row counts differ from the manifest"
echo "PASS: restored and compared in $((SECONDS - start)) s"
