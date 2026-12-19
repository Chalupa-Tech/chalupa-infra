#!/usr/bin/env bash
# How a kubeconfig on an operator's machine reaches the Kubernetes API
# (platform phase 158).
#
#   kubeconfig-api-address.sh add    [kubeconfig]   extra contexts, default unchanged
#   kubeconfig-api-address.sh switch [kubeconfig]   the default becomes k8s.chalupatech.com
#
# `add` writes a context per control-plane server (chalupa-dpi2, ...) and
# chalupa-k8s, the Cloudflare name with both home servers behind it, all for
# the user of the current context. `switch` points the current context's
# cluster at that name and drops chalupa-k8s.
# The change is made on a copy and checked against the API first; the old
# file is kept beside it as <kubeconfig>.bak-<time>.
set -euo pipefail
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
mode=${1:-}
cfg=${2:-$HOME/.kube/config}
case "$mode" in add|switch) ;; *) echo "usage: $0 add|switch [kubeconfig]" >&2; exit 2 ;; esac
case "$cfg" in /*) ;; *) cfg=$PWD/$cfg ;; esac
[ -f "$cfg" ] && [ ! -L "$cfg" ] || { echo "refusing: $cfg is not a regular file" >&2; exit 2; }
cd /  # under sudo the caller's folder may be unreadable

name=k8s.chalupatech.com
tls_name=chalupa-k3s.tailbecff0.ts.net  # in every server's certificate; $name is not
servers=(dpi2 dpi3 oracle1)

umask 077
tmp=$(mktemp "$cfg.XXXXXX")
ca=$(mktemp "${TMPDIR:-/tmp}/ca.XXXXXX")
trap 'rm -f "$tmp" "$ca"' EXIT
cat "$cfg" > "$tmp"
unset KUBECONFIG
k() { kubectl --kubeconfig="$tmp" "$@"; }
# The current context's cluster field $1.
current() { k config view --minify --flatten --raw -o jsonpath="{.clusters[0]$1}"; }
answers() { [ "$(k --context "$1" --request-timeout=35s get --raw /readyz 2>/dev/null)" = ok ]; }

context=$(k config current-context)
cluster=$(current .name)
user=$(k config view --minify -o jsonpath='{.contexts[0].context.user}')
before=$(current .cluster.server)
case "$before" in
  "https://$name:6443"|https://chalupa-k3s.tailbecff0.ts.net:6443) ;;
  https://dpi2.tailbecff0.ts.net:6443|https://dpi3.tailbecff0.ts.net:6443|https://oracle1.tailbecff0.ts.net:6443) ;;
  *) echo "refusing: the current context's server is $before, not this cluster's" >&2; exit 1 ;;
esac
current .cluster.certificate-authority-data | base64 -d > "$ca"
[ -s "$ca" ] || { echo "refusing: the current cluster has no CA" >&2; exit 1; }

put() { # context, host, [tls-server-name]
  k config set-cluster "$1" --server="https://$2:6443" ${3:+--tls-server-name="$3"} \
    --certificate-authority="$ca" --embed-certs=true >/dev/null
  k config set-context "$1" --cluster="$1" --user="$user" >/dev/null
}

if [ "$mode" = add ]; then
  for s in "${servers[@]}"; do put "chalupa-$s" "$s.tailbecff0.ts.net"; done
  put chalupa-k8s "$name" "$tls_name"
  for c in chalupa-k8s "${servers[@]/#/chalupa-}"; do
    if answers "$c"; then echo "ok    $c"; else echo "WARN  $c does not answer now"; fi
  done
else
  k config set-cluster "$cluster" --server="https://$name:6443" --tls-server-name="$tls_name" >/dev/null
  if k config get-contexts chalupa-k8s >/dev/null 2>&1; then
    k config delete-context chalupa-k8s >/dev/null 2>&1
    k config delete-cluster chalupa-k8s >/dev/null 2>&1
  fi
fi
[ "$(k config current-context)" = "$context" ] || { echo "stopped: the current context changed; nothing was written" >&2; exit 1; }
answers "$context" || { echo "stopped: $context does not answer through $(current .cluster.server); nothing was written" >&2; exit 1; }

backup="$cfg.bak-$(date +%Y%m%d-%H%M%S)"
cp -p "$cfg" "$backup"
after=$(current .cluster.server)
mv -f "$tmp" "$cfg"
echo "$cfg: default $context, server before: $before"
echo "$cfg: default $context, server now:    $after"
echo "backup: $backup"
