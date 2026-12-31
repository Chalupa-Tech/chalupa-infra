#!/bin/sh
# Packs the annual reports' texts onto the NAS, in the rclone image (data-estate phase 5d).
#
#   pack.sh DIR STORE     DIR: the volume, only read. STORE: the bucket, as minio:<bucket>.
#
# One tar for each year in the filing numbers, and one for the SEC's lists. For each: the hash of every original, the
# tar straight into the bucket, the tar read back from there, and every file in it held against its original's hash.
# Only then is the list of hashes stored, under the tar's name: so a tar with its list is whole, and a run that stopped
# goes on after the last such one, once that list is still the volume's. Nothing is deleted here or there.
set -eu

dir=${1:?directory}
store=${2:?the bucket, as minio:<bucket>}
creds=${CREDS_DIR:-/creds}
here=$(cd "$(dirname "$0")" && pwd)

export RCLONE_CONFIG_MINIO_TYPE=s3 RCLONE_CONFIG_MINIO_PROVIDER=Minio RCLONE_CONFIG_MINIO_NO_CHECK_BUCKET=true
RCLONE_CONFIG_MINIO_ACCESS_KEY_ID=$(cat "$creds/access_key")
RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY=$(cat "$creds/secret_key")
export RCLONE_CONFIG_MINIO_ACCESS_KEY_ID RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY

die() { echo "FAIL: $*"; exit 1; }
count() { grep -c '' "$1" || true; }
work=$(mktemp -d "${TMPDIR:-/tmp}/pack.XXXXXX")
trap 'rm -rf "$work"' EXIT

cd "$dir"
find . -type f | sed 's|^\./||' | LC_ALL=C sort >"$work/all"
# The word counts can be made again from the texts. Any other file has to be known here, or it would be lost with the volume.
grep -v '^counts/' "$work/all" >"$work/keep" || die "nothing to pack in $dir"
sed -n 's|^www\.sec\.gov/Archives/edgar/data/[0-9]*/[0-9]*-\([0-9][0-9]\)-[0-9]*\.txt\.gz$|\1 &|p' "$work/keep" >"$work/texts"
grep -E '^(www\.sec\.gov/Archives/edgar/full-index/[0-9]{4}/QTR[1-4]/[^/]*|gone\.txt)$' "$work/keep" >"$work/indexes" || die "the SEC's lists are not there"
cut -c4- "$work/texts" | cat - "$work/indexes" | LC_ALL=C sort >"$work/known"
LC_ALL=C comm -13 "$work/known" "$work/keep" >"$work/unknown"
# What a run left behind: the list of dropped connections and half-written files.
grep -vE '^lost\.log$|\.tmp$|\.part$' "$work/unknown" >"$work/strange" || true
[ ! -s "$work/strange" ] || { head -n 20 "$work/strange"; die "$(count "$work/strange") files are none this script knows (the first are above): nothing was packed"; }
[ -s "$work/texts" ] || die "no report was found"
echo "$(count "$work/texts") reports and $(count "$work/indexes") lists to pack; left out: $(grep -c '^counts/' "$work/all" || true) word counts, $(count "$work/unknown") leftovers"

rclone lsf --files-only "$store" >"$work/stored" || die "the bucket could not be read"
cut -c1-2 "$work/texts" | sort -u >"$work/names"
echo indexes >>"$work/names"
while IFS= read -r name; do
  if [ "$name" = indexes ]; then cp "$work/indexes" "$work/files"; else sed -n "s/^$name //p" "$work/texts" >"$work/files"; fi
  tr '\n' '\0' <"$work/files" | xargs -0 sha256sum >"$work/hashes" || die "$name: an original could not be read"
  [ "$(count "$work/hashes")" = "$(count "$work/files")" ] || die "$name: not every original has a hash"
  if grep -qxF "$name.sha256" "$work/stored"; then
    rclone cat "$store/$name.sha256" | cmp -s - "$work/hashes" || die "$name.sha256 is stored and is not the volume's: look before anything is packed over it"
  else
    tar -cf - -T "$work/files" | rclone rcat "$store/$name.tar" || die "$name.tar was not stored"
  fi
  # Read back in every run, also one packed before: what this prints at its end is true now.
  rm -rf "$work/back"; mkdir "$work/back"
  # Cut short on the way, it lacks files, and the two checks below say so.
  rclone cat "$store/$name.tar" | tar -xf - -C "$work/back" || die "$name.tar does not unpack"
  (cd "$work/back" && sha256sum -c "$work/hashes") >"$work/checked" 2>&1 || { grep -v ': OK$' "$work/checked" | head -n 20; die "$name.tar holds a file that is not its original"; }
  (cd "$work/back" && find . -type f) >"$work/found"
  [ "$(count "$work/found")" = "$(count "$work/files")" ] || die "$name.tar holds $(count "$work/found") files, not $(count "$work/files")"
  rclone copyto "$work/hashes" "$store/$name.sha256" || die "$name.sha256 was not stored"
  rclone cat "$store/$name.sha256" | cmp -s - "$work/hashes" || die "$name.sha256 is not stored as it was written"
  cat "$work/hashes" >>"$work/done"
  echo "$name: $(count "$work/files") files, read back and equal"
done <"$work/names"

[ "$(count "$work/done")" = "$(count "$work/known")" ] || die "$(count "$work/done") files were packed, not $(count "$work/known")"
rclone copyto "$here/README.md" "$store/README.md" || die "the README was not stored"
rclone cat "$store/README.md" | cmp -s - "$here/README.md" || die "the README is not stored as it was written"
echo "all $(count "$work/done") files are in $store, read back and equal: OK"
