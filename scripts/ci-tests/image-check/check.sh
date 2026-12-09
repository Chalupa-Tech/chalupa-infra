#!/bin/sh
# Runs inside the fixture image (see Dockerfile beside it), the way
# image-check-reusable.yml runs a test command.
set -eu
fail() { echo "image-check fixture: $*" >&2; exit 1; }
[ "$(cat /check-value)" = "from-the-caller" ] || fail "the build argument did not reach the build"
[ "$(id -u)" = 65534 ] || fail "not the image's user"
# /owned is the user's own directory: a write fails only on a read-only filesystem.
if touch /owned/written 2>/dev/null; then fail "the root filesystem is writable"; fi
touch /tmp/written || fail "/tmp is not writable"
# No network: the only interface is loopback.
[ "$(ls /sys/class/net)" = "lo" ] || fail "interfaces other than loopback: $(ls /sys/class/net | tr '\n' ' ')"
# The secret is in no file of the image.
if grep -rqs "image-check-dummy-secret" /bin /etc /check-value /owned 2>/dev/null; then fail "the secret is in the image"; fi
[ ! -e /run/secrets/gh_pat ] || fail "the secret is mounted at run time"
echo "image-check fixture: ok"
