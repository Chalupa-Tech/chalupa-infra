#!/bin/sh
# Packs the annual reports' texts onto the NAS, in the rclone image (data-estate phase 5d).
#
#   pack.sh DIR STORE REPORTS LISTS     DIR: the volume, only read. STORE: the bucket, as minio:<bucket>.
#                                       REPORTS, LISTS: how many of each the volume holds, counted by another program.
#
# One tar for each year in the filing numbers, and one for the SEC's lists. For each: the hash of every original, the
# tar into the bucket, the tar read back from there and held against what was sent, and every file in it against its
# original's hash. Only then is the list of hashes stored, under the tar's name and with the tar's own hash as its last
# line: so a tar with a list is whole, one without was never finished and is packed again, and a run that stopped goes
# on from there. A tar with a list is never written again. Nothing is deleted here or there.
#
# No command whose failure matters stands before a pipe: sh takes the last one's word for the whole.
set -eu

dir=${1:?directory}
store=${2:?the bucket, as minio:<bucket>}
reports=${3:?how many reports}
lists=${4:?how many lists}
creds=${CREDS_DIR:-/creds}
here=$(cd "$(dirname "$0")" && pwd)

export RCLONE_CONFIG_MINIO_TYPE=s3 RCLONE_CONFIG_MINIO_PROVIDER=Minio RCLONE_CONFIG_MINIO_NO_CHECK_BUCKET=true
RCLONE_CONFIG_MINIO_ACCESS_KEY_ID=$(cat "$creds/access_key")
RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY=$(cat "$creds/secret_key")
export RCLONE_CONFIG_MINIO_ACCESS_KEY_ID RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY

die() { echo "FAIL: $*"; exit 1; }
count() { grep -c '' "$1" || true; }
hash_of() { sha256sum "$1" >"$work/one" || die "$1 could not be read"; cut -c1-64 "$work/one"; }
# An object by its own name. A name that is only a folder in the bucket arrives as a folder, and is refused.
get() { rm -rf "$2"; rclone copyto "$store/$1" "$2" && [ -f "$2" ] || die "$1 could not be read back"; }
put() { rclone copyto "$1" "$store/$2" || die "$2 was not stored"; get "$2" "$work/stored-now"; cmp -s "$1" "$work/stored-now" || die "$2 is not stored as it was written"; rm "$work/stored-now"; }
work=$(mktemp -d "${TMPDIR:-/tmp}/pack.XXXXXX")
trap 'rm -rf "$work"' EXIT
export LC_ALL=C

cd "$dir"
find . -type f >"$work/found" || die "$dir could not be read whole"
sed 's|^\./||' "$work/found" >"$work/plain"
sort "$work/plain" >"$work/all"
# The word counts can be made again from the texts. Any other file has to be known here, or it would be lost with the volume.
grep -v '^counts/' "$work/all" >"$work/keep" || die "nothing to pack in $dir"
sed -n 's|^www\.sec\.gov/Archives/edgar/data/[0-9]*/[0-9]*-\([0-9][0-9]\)-[0-9]*\.txt\.gz$|\1 &|p' "$work/keep" >"$work/texts"
grep -E '^(www\.sec\.gov/Archives/edgar/full-index/(199[6-9]|20[01][0-9])/QTR[1-4]/master\.gz\.gz|gone\.txt)$' "$work/keep" >"$work/indexes" || die "the SEC's lists are not there"
cut -c4- "$work/texts" >"$work/paths"
sort "$work/paths" "$work/indexes" >"$work/known"
comm -13 "$work/known" "$work/keep" >"$work/unknown"
# What a run left behind: the list of dropped connections and half-written files.
grep -vE '^lost\.log$|\.tmp$|\.part$' "$work/unknown" >"$work/strange" || true
[ ! -s "$work/strange" ] || { head -n 20 "$work/strange"; die "$(count "$work/strange") files are none this script knows (the first are above): nothing was packed"; }
[ "$(count "$work/texts") $(count "$work/indexes")" = "$reports $lists" ] ||
  die "$(count "$work/texts") reports and $(count "$work/indexes") lists were found, not the $reports and $lists that were counted: nothing was packed"
# The collection made one file of word counts for each report it read whole: they say which reports there are.
sed 's|.*/||; s|\.txt\.gz$||' "$work/paths" >"$work/a"
sed -n 's|^counts/.*/\([^/]*\)\.json\.gz$|\1|p' "$work/all" >"$work/b"
sort "$work/a" >"$work/have"
sort "$work/b" >"$work/want"
cmp -s "$work/have" "$work/want" || { comm -3 "$work/have" "$work/want" | head -n 20; die "the reports are not those that were counted (the first that differ are above): nothing was packed"; }
echo "$reports reports and $lists lists to pack; left out: $(grep -c '^counts/' "$work/all" || true) word counts, $(count "$work/unknown") leftovers"

rclone lsf --files-only "$store" >"$work/stored" || die "the bucket could not be read"
cut -c1-2 "$work/texts" >"$work/years"
sort -u "$work/years" >"$work/names"
echo indexes >>"$work/names"
while IFS= read -r name; do
  if [ "$name" = indexes ]; then cp "$work/indexes" "$work/files"; else sed -n "s/^$name //p" "$work/texts" >"$work/files"; fi
  tr '\n' '\0' <"$work/files" >"$work/files0"
  xargs -0 sha256sum <"$work/files0" >"$work/hashes" || die "$name: an original could not be read"
  [ "$(count "$work/hashes")" = "$(count "$work/files")" ] || die "$name: not every original has a hash"
  packed=
  if grep -qxF "$name.sha256" "$work/stored"; then
    get "$name.sha256" "$work/list"
    sed '$d' "$work/list" >"$work/originals"
    cmp -s "$work/originals" "$work/hashes" || die "$name.sha256 is stored and is not the volume's: look before anything is packed over it"
    tail -n 1 "$work/list" >"$work/last"
    [ "$(cut -c65- "$work/last")" = "  $name.tar" ] || die "$name.sha256 does not end with the hash of its tar"
    sent=$(cut -c1-64 "$work/last")
  else
    tar -cf "$work/new.tar" -T "$work/files" || die "$name could not be packed"
    sent=$(hash_of "$work/new.tar")
    rclone copyto "$work/new.tar" "$store/$name.tar" || die "$name.tar was not stored"
    rm "$work/new.tar"
    packed=yes
  fi
  # Read back in every run, also one packed before: what this prints at its end is true now.
  get "$name.tar" "$work/back.tar"
  [ "$(hash_of "$work/back.tar")" = "$sent" ] || die "$name.tar is not stored as it was sent"
  rm -rf "$work/back"; mkdir "$work/back"
  tar -xf "$work/back.tar" -C "$work/back" || die "$name.tar does not unpack"
  rm "$work/back.tar"
  (cd "$work/back" && sha256sum -c "$work/hashes") >"$work/checked" 2>&1 || { grep -v ': OK$' "$work/checked" | head -n 20; die "$name.tar holds a file that is not its original"; }
  (cd "$work/back" && find . -type f) >"$work/unpacked"
  [ "$(count "$work/unpacked")" = "$(count "$work/files")" ] || die "$name.tar holds $(count "$work/unpacked") files, not $(count "$work/files")"
  # Equal to its original is not enough: one that was cut short on the volume could be read nowhere.
  sed -n '/\.gz$/p' "$work/files" | tr '\n' '\0' >"$work/zipped"
  (cd "$work/back" && xargs -0 gunzip -t <"$work/zipped") >"$work/checked" 2>&1 || { head -n 20 "$work/checked"; die "$name: a file is no whole gzip"; }
  if [ -n "$packed" ]; then
    cp "$work/hashes" "$work/list"
    echo "$sent  $name.tar" >>"$work/list"
    put "$work/list" "$name.sha256"
  fi
  cat "$work/hashes" >>"$work/done"
  echo "$name: $(count "$work/files") files, read back and equal"
done <"$work/names"

[ "$(count "$work/done")" = "$((reports + lists))" ] || die "$(count "$work/done") files were packed, not $((reports + lists))"
put "$here/README.md" README.md
echo "all $(count "$work/done") files are in $store, read back and equal: OK"
