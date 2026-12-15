#!/bin/sh
# Run by the Dockerfile after the packages are installed; fails the build
# unless the image serves what it is for.
#   check.sh <base reference> <distro> <target version> <from version>
# - PostgreSQL is the minor the base's tag names (the version tag the workflow
#   publishes is read from that tag, so the two cannot disagree);
# - both TimescaleDB packages are the target version, built for this release;
# - the control file names the target, and its library and scripts are there;
# - when <from> is not the target: <from>'s libraries and install script, and
#   the update script from <from> to the target, so the image can start a
#   database still at <from> and update it.
set -eu
base="$1" distro="$2" target="$3" from="$4"
lib=/usr/lib/postgresql/16/lib
ext=/usr/share/postgresql/16/extension
fail() { echo "check.sh: $*" >&2; exit 1; }

tag="${base%@*}"
tag="${tag##*:}"
pg_minor="${tag%%-*}"
case "$tag" in *"-system-$distro") ;; *) fail "base tag $tag is not a system-$distro tag" ;; esac
got="$(postgres --version | sed -n 's/^postgres (PostgreSQL) \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
[ "$got" = "$pg_minor" ] || fail "postgres is $got; the base tag names $pg_minor"

case "$distro" in bookworm) deb=debian12 ;; trixie) deb=debian13 ;; *) fail "unknown distro $distro" ;; esac
for pkg in timescaledb-2-loader-postgresql-16 timescaledb-2-postgresql-16; do
  v="$(dpkg-query -W -f '${Version}' "$pkg")"
  case "$v" in "$target~$deb"-*) ;; *) fail "$pkg is $v, not $target for $deb" ;; esac
done

need() { for f in "$@"; do [ -f "$f" ] || fail "missing $f"; done; }
need "$lib/timescaledb.so" "$lib/timescaledb-$target.so" "$lib/timescaledb-tsl-$target.so" "$ext/timescaledb--$target.sql"
grep -qx "default_version = '$target'" "$ext/timescaledb.control" \
  || fail "timescaledb.control does not name $target: $(cat "$ext/timescaledb.control")"
if [ "$from" != "$target" ]; then
  need "$lib/timescaledb-$from.so" "$lib/timescaledb-tsl-$from.so" "$ext/timescaledb--$from.sql" "$ext/timescaledb--$from--$target.sql"
fi
echo "check.sh: PostgreSQL $got, TimescaleDB $target on $distro; serves $from"
