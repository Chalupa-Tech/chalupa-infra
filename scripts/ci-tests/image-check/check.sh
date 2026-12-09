#!/bin/sh
# Runs inside the fixture image (see Dockerfile beside it), the way
# image-check-reusable.yml runs a test command.
set -eu
fail() { echo "image-check fixture: $*" >&2; exit 1; }
[ "$(cat /check-value)" = "from-the-caller" ] || fail "the build argument did not reach the build"
[ "$(id -u)" = 65534 ] || fail "not the image's user"
if touch /written 2>/dev/null; then fail "the root filesystem is writable"; fi
touch /tmp/written || fail "/tmp is not writable"
if wget -q -T 3 -O /dev/null http://1.1.1.1/ 2>/dev/null; then fail "the network is reachable"; fi
echo "image-check fixture: ok"
