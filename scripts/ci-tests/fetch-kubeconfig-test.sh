#!/bin/bash
# Tests for scripts/raspberrypi-k3s/local/kube-config/fetch-kubeconfig.sh, in a
# made-up home with a stand-in ssh. Needs kubectl, and reaches no cluster.
set -euo pipefail
cd "$(dirname "$0")/../.."
SCRIPT=$PWD/scripts/raspberrypi-k3s/local/kube-config/fetch-kubeconfig.sh
W=$(mktemp -d "${TMPDIR:-/tmp}/fetch-kubeconfig-test.XXXXXX")
trap 'rm -rf "$W"' EXIT
command -v kubectl >/dev/null || {
  echo "FAIL kubectl is not installed"; exit 1
}

config() { # name, extra field of the cluster
  cat <<EOF
apiVersion: v1
kind: Config
current-context: $1
clusters: [{name: $1, cluster: {server: "https://127.0.0.1:6443"${2:-}}}]
users: [{name: $1, user: {token: token-of-$1}}]
contexts: [{name: $1, context: {cluster: $1, user: $1}}]
EOF
}
mkdir "$W/bin" "$W/tmp"
config default >"$W/k3s.yaml"
printf '#!/bin/sh\ncat "%s"\n' "$W/k3s.yaml" >"$W/bin/ssh"
chmod +x "$W/bin/ssh"

fetch() { # the home to use
  (
    umask 022
    HOME=$1 TMPDIR=$W/tmp PATH=$W/bin:$PATH bash "$SCRIPT" someone >"$W/out" 2>&1
  )
}
contexts() { KUBECONFIG=$1/.kube/config kubectl config get-contexts -o name; }
fail=0
check() { # name, command...
  local name=$1
  shift
  if "$@"; then echo "ok   $name"; else
    echo "FAIL $name"
    sed 's/^/     /' "$W/out"
    fail=1
  fi
}
readable() { find "$1" -type f \( -perm -040 -o -perm -004 \); } # by another user
private() {
  local found
  found=$(readable "$1") && [ -n "$(ls "$1")" ] && [ -z "$found" ]
}
has() { contexts "$1" | grep -x "$2" >/dev/null; }

H=$W/had
mkdir -p "$H/.kube"
config mine | tee "$W/mine" >"$H/.kube/config"
chmod 644 "$H/.kube/config"
check "it runs beside an existing config" fetch "$H"
check "the context that was there is kept" has "$H" mine
check "the shared context is added" has "$H" chalupa-k3s
check "a context per server is added" has "$H" chalupa-k3s-dpi2
check "the backup is the config that was there" eval 'cmp -s "$W/mine" "$H"/.kube/config.bak.*'
check "no other user can read a file it wrote" private "$H/.kube"
left=$(ls "$W/tmp")
check "nothing is left in the temporary folder" test -z "$left"
chmod 644 "$H/.kube/config"
check "a file others can read would be seen" eval '! private "$H/.kube"'
check "it runs again over its own result" fetch "$H"
check "and that result is private again" private "$H/.kube"

config mine >"$W/before0"
H=$W/none
mkdir "$H"
check "it runs with no config" fetch "$H"
check "the contexts are there" has "$H" chalupa-k3s

H=$W/stale
mkdir -p "$H/.kube"
config mine ', certificate-authority: /no/such/file' >"$H/.kube/config"
cp "$H/.kube/config" "$W/before"
check "a config kubectl cannot merge is an error" eval '! fetch "$H"'
check "and it is left as it was" cmp -s "$W/before" "$H/.kube/config"
check "with no half-written file" eval '! ls "$H"/.kube/config.new.*'

# A step that fails: no backup, or no replacement.
for tool in install mv; do
  H=$W/no-$tool
  mkdir -p "$H/.kube"
  config mine >"$H/.kube/config"
  printf '#!/bin/sh\nexit 1\n' >"$W/bin/$tool"
  chmod +x "$W/bin/$tool"
  check "a failed $tool is an error" eval '! fetch "$H"'
  check "and the config is as it was" cmp -s "$W/before0" "$H/.kube/config"
  rm "$W/bin/$tool"
done

: >"$W/k3s.yaml"
check "an empty answer from the server is an error" eval '! fetch "$W/had"'
check "and the config still has its context" has "$W/had" mine
exit $fail
