#!/bin/sh
# check-backup.sh TAR DIR: unpack a Gitea backup into DIR and refuse one that is not whole.
# The only reader of the format ansible/roles/gitea_setup/files/gitea-backup-stream writes:
# the CronJob runs it before it uploads, scripts/gitea/restore-check.sh before it restores.
set -eu
die() {
  echo "FAIL: $*" >&2
  exit 1
}
[ "$#" = 2 ] || die "usage: check-backup.sh TAR DIR"
archive=$1
dir=$2
[ -s "$archive" ] || die "the backup is empty"
names=$(tar -tf "$archive") || die "not a whole tar archive"
want='db.dump
opt-gitea.tar
data-ssh.tar
manifest'
[ "$names" = "$want" ] || die "the archive does not hold db.dump, opt-gitea.tar, data-ssh.tar and the manifest"
mkdir -p "$dir"
tar -xf "$archive" -C "$dir" || die "the archive could not be unpacked"
for f in db.dump opt-gitea.tar data-ssh.tar manifest; do
  { [ -f "$dir/$f" ] && [ ! -L "$dir/$f" ]; } || die "$f is not a file"
done
manifest=$dir/manifest
[ "$(head -n 1 "$manifest")" = "$(printf 'format\t1')" ] || die "not a manifest this script reads"
[ "$(tail -n 1 "$manifest")" = end ] || die "the manifest is cut short"
for part in db.dump opt-gitea.tar data-ssh.tar; do
  said=$(awk -F '\t' -v p="$part" '$1 == "part" && $2 == p { print $3 " " $4 }' "$manifest")
  sum=$(sha256sum <"$dir/$part" | cut -c1-64)
  size=$(wc -c <"$dir/$part" | tr -d ' ')
  [ "$said" = "$sum $size" ] || die "$part is not the file the manifest describes"
done
for table in user access_token package package_version package_file package_blob; do
  count=$(awk -F '\t' -v t="$table" '$1 == "rows" && $2 == t { print $3 }' "$manifest")
  case $count in
    '' | *[!0-9]*) die "the manifest has no row count for $table" ;;
  esac
done
[ "$(head -c 5 "$dir/db.dump")" = PGDMP ] || die "db.dump is not a pg_dump custom-format file"
tar -tf "$dir/opt-gitea.tar" >/dev/null || die "opt-gitea.tar cannot be read"
keys=$(tar -tf "$dir/data-ssh.tar") || die "data-ssh.tar cannot be read"
# By content: a link or an empty file has the right name and nothing in it.
holds() { [ "$(tar -xOf "$dir/$1" "$2" 2>/dev/null | wc -c)" -gt 0 ]; }
holds opt-gitea.tar ./data/conf/app.ini || die "app.ini is not in the backup"
found=
for key in $(echo "$keys" | grep '^ssh/ssh_host_[a-z0-9_]*_key$'); do
  holds data-ssh.tar "$key" && found=1
done
[ -n "$found" ] || die "no SSH host key is in the backup"
echo "backup: whole"
