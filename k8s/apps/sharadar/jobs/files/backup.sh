#!/bin/sh
# The encrypted backup of the Sharadar files (platform phase 98b), in the rclone image.
#
#   backup.sh backup DIR    copy every finished pull and every diff in DIR to the bucket
#   backup.sh restore DIR   check that every stored object is encrypted, then fetch all of it into DIR
#
# rclone's crypt remote encrypts names and contents here, before they leave the pod, so neither
# MinIO nor the NAS under it holds anything readable. Sharadar's written yes covers encrypted
# backups on our own servers, so this bucket is not in the off-site copy.
#
# No lock is taken. A finished pull is never written again and a diff is named by its own hash,
# so a file that differs from its backup is damage: --immutable fails on it and leaves the backup
# as it was. An unfinished pull is skipped until its manifest says complete.
# Nothing here deletes, and the MinIO user cannot.
set -eu

mode=${1:?backup or restore}
dir=${2:?directory}
creds=${CREDS_DIR:-/creds}
store=${BACKUP_STORE:?the bucket, as minio:<bucket>}

export RCLONE_CONFIG_MINIO_TYPE=s3 RCLONE_CONFIG_MINIO_PROVIDER=Minio RCLONE_CONFIG_MINIO_NO_CHECK_BUCKET=true
RCLONE_CONFIG_MINIO_ACCESS_KEY_ID=$(cat "$creds/access_key")
RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY=$(cat "$creds/secret_key")
export RCLONE_CONFIG_MINIO_ACCESS_KEY_ID RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY
export RCLONE_CONFIG_BACKUP_TYPE=crypt RCLONE_CONFIG_BACKUP_REMOTE="$store"
for f in crypt_password crypt_salt; do
  [ -s "$creds/$f" ] || { echo "FAIL: $f is empty"; exit 1; }
done
RCLONE_CONFIG_BACKUP_PASSWORD=$(rclone obscure - < "$creds/crypt_password")
RCLONE_CONFIG_BACKUP_PASSWORD2=$(rclone obscure - < "$creds/crypt_salt")
export RCLONE_CONFIG_BACKUP_PASSWORD RCLONE_CONFIG_BACKUP_PASSWORD2

bad=0
fail() { echo "FAIL: $*"; bad=1; }

copy() { # a directory under DIR; the names left out are files still being written
  set -- "$1" --exclude '*.tmp' --exclude '*.part' --exclude '*.writing'
  sub=$1; shift
  rclone copy "$dir/$sub" "backup:$sub" --immutable --transfers 2 --stats-one-line -v "$@" ||
    { fail "$sub: not copied whole, or a file differs from its backup"; return 0; }
  rclone check "$dir/$sub" "backup:$sub" --one-way --size-only "$@" || fail "$sub: the backup lacks a file"
}

case $mode in
  backup)
    held=$(rclone lsf -R --dirs-only --max-depth 2 backup:)
    finished=" "
    for manifest in "$dir"/pulls/*/manifest.json; do
      [ -f "$manifest" ] || continue
      pull=$(basename "$(dirname "$manifest")")
      if grep -Eq '"complete": *true' "$manifest"; then
        copy "pulls/$pull"
        finished="$finished$pull "
      else
        echo "skipped: pull $pull is not finished"
      fi
    done
    [ "$finished" != " " ] || fail "no finished pull in $dir"
    for pull in $(printf '%s\n' "$held" | sed -n 's#^pulls/\([^/]*\)/$#\1#p'); do
      case $finished in
        *" $pull "*) ;;
        *) fail "pull $pull is in the backup, but the volume has no finished copy of it" ;;
      esac
    done
    [ ! -d "$dir/diffs" ] || copy diffs
    ;;
  restore)
    list=$(rclone lsf -R --files-only "$store")
    [ -n "$list" ] || { echo "FAIL: $store is empty"; exit 1; }
    n=0
    while IFS= read -r object; do
      # rclone's crypt format starts with this; a file stored as it was would not.
      [ "$(rclone cat --head 6 "$store/$object")" = RCLONE ] || fail "$object is not encrypted"
      n=$((n + 1))
    done <<LIST
$list
LIST
    echo "$n stored objects read; all encrypted unless named above"
    # --ignore-times: put back over a damaged file, one of the same size and date is fetched too.
    rclone copy backup: "$dir" --ignore-times --transfers 2 --stats-one-line -v || fail "the restore did not finish"
    ;;
  *) echo "usage: backup.sh backup|restore DIR"; exit 2 ;;
esac

[ "$bad" = 0 ] && echo "$mode: OK"
exit "$bad"
