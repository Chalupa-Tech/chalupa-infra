#!/bin/sh
# The encrypted backup of the Sharadar files (platform phase 98b), in the rclone image.
#
#   backup.sh backup DIR LIST   copy the files LIST names from DIR to the bucket, read them back from
#                               it and compare every byte, then store LIST beside them
#   backup.sh restore DIR       check that every stored object is encrypted, then fetch into DIR the
#                               lists and every file they name: what a stopped upload left is in no list
#
# LIST is what check_files.py wrote after reading every file against its recorded hash, so nothing
# damaged is copied, and a file a load adds meanwhile waits for the next night.
#
# rclone's crypt remote encrypts names and contents here, before they leave the pod, so neither
# MinIO nor the NAS under it holds anything readable. Sharadar's written yes covers encrypted
# backups on our own servers, so this bucket is not in the off-site copy.
#
# A listed file never changes, so one that differs from its backup is damage: --immutable fails on it
# and leaves the backup as it was. Nothing here deletes, and the MinIO user cannot.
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

die() { echo "FAIL: $*"; exit 1; }
count() { grep -c '' "$1" || true; }
work=$(mktemp -d "${TMPDIR:-/tmp}/backup.XXXXXX")
trap 'rm -rf "$work"' EXIT

# rclone passes over a name it cannot decrypt and still exits 0, so objects written with another
# password would be missing without a word. Every stored object must have a name we can read.
readable() {
  rclone lsf -R --files-only "$store" >"$work/stored"
  rclone lsf -R --files-only backup: >"$work/held" 2>/dev/null
  [ "$(count "$work/stored")" = "$(count "$work/held")" ] ||
    die "$(count "$work/stored") objects are stored and $(count "$work/held") can be decrypted: this is not the password they were written with"
}

# Every list, read back whole: a restore reads them all, and each is named by its own hash.
lists() {
  : >"$work/listed"
  sed -n 's|^lists/||p' "$work/held" >"$work/lists"
  while IFS= read -r each; do
    rclone cat "backup:lists/$each" >"$work/one" || die "lists/$each could not be read"
    [ "$(sha256sum "$work/one" | cut -c1-64).sha256" = "$each" ] || die "lists/$each does not match its name"
    cut -c67- "$work/one" >>"$work/listed"
    echo "lists/$each" >>"$work/listed"
    echo "list $each names $(count "$work/one") files"
  done <"$work/lists"
}

readable
case $mode in
  backup)
    list=${3:?the list check_files.py wrote}
    [ -s "$list" ] || die "$list names no file"
    cut -c67- "$list" >"$work/names"      # after the hash and two spaces
    # Before anything is copied: what an earlier backup listed must still be on the volume. What a
    # stopped night left is in no list, so it cannot stop the nights after a restore.
    lists
    grep -v '^lists/' "$work/listed" | grep -vxF -f "$work/names" >"$work/gone" || true
    [ ! -s "$work/gone" ] || { cat "$work/gone"; die "the files above are in the backup and not on the volume"; }
    # --size-only: a database rebuild writes a diff again, the same bytes with a new date. Other bytes
    # of the same size are found below, by their hash.
    rclone copy "$dir" backup: --files-from-raw "$work/names" --immutable --size-only --transfers 2 --stats-one-line -v ||
      die "rclone's ERROR lines above say why: the store could not be written, or a file differs from its backup"
    # What is stored, against the hashes on the list: not against the volume, which could have changed
    # since they were read. rclone passes over a listed file that is not there; here its line is missing.
    rclone hashsum sha256 backup: --download --files-from-raw "$work/names" --checkers 2 | sort >"$work/one"
    sort "$list" | cmp - "$work/one" || die "what is stored is not what the list says"
    name=lists/$(sha256sum "$list" | cut -c1-64).sha256
    if ! grep -qxF "$name" "$work/held"; then
      rclone copyto "$list" "backup:$name" --immutable || die "the list was not stored"
    fi
    readable
    lists
    grep -qxF "$name" "$work/listed" || die "$name was stored and is not in the store"
    echo "$(count "$work/names") files are in the backup, read back and equal"
    ;;
  restore)
    [ -s "$work/stored" ] || die "$store is empty"
    while IFS= read -r object; do
      # rclone's crypt format starts with this; a file stored as it was would not.
      start=$(rclone cat --head 6 "$store/$object") || die "$object could not be read"
      [ "$start" = RCLONE ] || die "$object is not encrypted"
    done <"$work/stored"
    echo "$(count "$work/stored") stored objects are encrypted"
    lists
    [ -s "$work/listed" ] || die "the backup has no list of its files"
    sort -u "$work/listed" >"$work/names"
    grep -vxF -f "$work/held" "$work/names" >"$work/gone" || true
    [ ! -s "$work/gone" ] || { cat "$work/gone"; die "the files above were backed up and are not in the store"; }
    rclone copy backup: "$dir" --files-from-raw "$work/names" --inplace --transfers 2 --stats-one-line -v ||
      die "the restore did not finish (on a full disk, raise backup.restoreSize in values.yaml)"
    ;;
  *) echo "usage: backup.sh backup DIR LIST | restore DIR"; exit 2 ;;
esac
echo "$mode: OK"
