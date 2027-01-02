#!/bin/sh
# Stores the checked backup in MinIO, encrypted before it leaves the pod (app.ini holds secrets).
# The same crypt settings as k8s/apps/sharadar/jobs/files/db-backup.sh.
set -eu
creds=${CREDS_DIR:-/creds}
backup=${BACKUP_FILE:-/work/backup.tar}
store=${BACKUP_STORE:?the bucket, as minio:<bucket>}
die() {
  echo "FAIL: $*" >&2
  exit 1
}
for f in access_key secret_key crypt_password crypt_salt; do
  [ -s "$creds/$f" ] || die "$f is empty"
done
export RCLONE_CONFIG_MINIO_TYPE=s3 RCLONE_CONFIG_MINIO_PROVIDER=Minio RCLONE_CONFIG_MINIO_NO_CHECK_BUCKET=true
RCLONE_CONFIG_MINIO_ACCESS_KEY_ID=$(cat "$creds/access_key")
RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY=$(cat "$creds/secret_key")
export RCLONE_CONFIG_MINIO_ACCESS_KEY_ID RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY
export RCLONE_CONFIG_BACKUPS_TYPE=crypt RCLONE_CONFIG_BACKUPS_REMOTE="$store"
export RCLONE_CONFIG_BACKUPS_FILENAME_ENCRYPTION=off RCLONE_CONFIG_BACKUPS_DIRECTORY_NAME_ENCRYPTION=false RCLONE_CONFIG_BACKUPS_SUFFIX=.bin
RCLONE_CONFIG_BACKUPS_PASSWORD=$(rclone obscure - <"$creds/crypt_password")
RCLONE_CONFIG_BACKUPS_PASSWORD2=$(rclone obscure - <"$creds/crypt_salt")
export RCLONE_CONFIG_BACKUPS_PASSWORD RCLONE_CONFIG_BACKUPS_PASSWORD2

name="daily/gitea-$(date -u +%Y-%m-%dT%H%M%SZ).tar"
rclone copyto "$backup" "backups:$name"
# rclone's crypt format starts with this; a file stored as it was would not.
[ "$(rclone cat --head 6 "$store/$name.bin")" = RCLONE ] || die "what is stored is not encrypted"
sent=$(sha256sum <"$backup" | cut -c1-64)
stored=$(rclone cat "backups:$name" | sha256sum | cut -c1-64)
[ "$stored" = "$sent" ] || die "what is stored is not what was fetched"
# Written last. This login cannot delete, so an upload that failed stays there: without this record it is no backup.
echo "$sent" | rclone rcat "backups:$name.ok"
[ "$(rclone cat "backups:$name.ok")" = "$sent" ] || die "the record was not stored"
echo "stored $name, read back and equal"
