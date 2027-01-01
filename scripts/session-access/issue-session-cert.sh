#!/usr/bin/env bash
# Issue the claude-session client certificate through the CSR API and write
# a kubeconfig holding it and nothing else (data-estate phase 3e, L1). Run
# with the ADMIN kubeconfig: approving a CSR is an admin act. Re-run before
# expiry; the old certificate keeps working until it expires.
#
#   scripts/session-access/issue-session-cert.sh <output-kubeconfig> [days]
#
# The default context uses the admin context's server, with its
# tls-server-name when it has one. Beside it goes one
# context per control-plane server (chalupa-dpi2, ...), for when the default
# address does not answer (platform phase 158).
#
# The output is built new in a 0600 temporary file beside it, checked (one
# user, the expected contexts, the API answering to it as claude-session), and moved
# into place in one rename, so a failed run leaves the old file as it was
# and no earlier user or context survives in it. The output may not be a
# kubeconfig this script runs with: that would put admin credentials in
# the sessions' file.
set -euo pipefail

out=${1:?usage: issue-session-cert.sh <output-kubeconfig> [days]}
days=${2:-180}
user=claude-session
# The control-plane servers: k3s_servers, k3s_ha_servers and k3s_oci_servers
# in ansible/inventory/hosts.yml.
servers=(dpi2 dpi3 oracle1)
k() { kubectl --request-timeout=20s "$@"; }

out_dir=$(cd "$(dirname "$out")" && pwd -P)
out_real="$out_dir/$(basename "$out")"
IFS=: read -r -a inputs <<<"${KUBECONFIG:-$HOME/.kube/config}"
for in_cfg in "${inputs[@]}"; do
  [ -e "$in_cfg" ] || continue
  in_real="$(cd "$(dirname "$in_cfg")" && pwd -P)/$(basename "$in_cfg")"
  if [ "$in_real" = "$out_real" ] || { [ -e "$out" ] && [ "$in_cfg" -ef "$out" ]; }; then
    echo "refusing: $out is a kubeconfig this script runs with" >&2
    exit 2
  fi
done

# A directory, or a name kubectl would read as a list of files, is refused.
[ ! -d "$out" ] || {
  echo "refusing: $out is a directory" >&2; exit 2
}
case "$(basename "$out")" in *:*)
  echo "refusing: a ':' in the file name" >&2; exit 2
  ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/session-cert.XXXXXX")
tmp_out=$(mktemp "$out_dir/.$(basename "$out").XXXXXX")
chmod 600 "$tmp_out"
csr_name=""
cleanup() {
  # Only the request this run created, by the name the API gave it.
  [ -z "$csr_name" ] || k delete csr "$csr_name" --ignore-not-found >/dev/null 2>&1 || true
  rm -rf "$work" "$tmp_out"
}
trap cleanup EXIT

# The admin context's server and CA, flattened so a CA kept in a file is
# inlined, read and checked before any CSR exists.
server=$(kubectl config view --minify --flatten -o jsonpath='{.clusters[0].cluster.server}')
# The name to check the server's certificate against, when it is not the
# server's own (k8s.chalupatech.com needs one); empty otherwise.
tls_name=$(kubectl config view --minify --flatten -o jsonpath='{.clusters[0].cluster.tls-server-name}')
kubectl config view --minify --flatten --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' |
  base64 -d >"$work/ca.pem"
# A server URL carrying user:password@ would copy that credential into
# the sessions' file.
# Only https://host[:port][/path], with no user:password@ anywhere (a
# server without a scheme gets one from client-go and keeps its userinfo).
case "$server" in
  *@*)
    echo "refusing: the server URL holds credentials" >&2; exit 1
    ;;
  https://?*) ;;
  *)
    echo "refusing: the server URL is not https://" >&2; exit 1
    ;;
esac
# Only the CA certificates, parsed and written anew: anything else in the
# admin file's bundle (a private key above all) never reaches the output.
openssl crl2pkcs7 -nocrl -certfile "$work/ca.pem" 2>/dev/null | openssl pkcs7 -print_certs 2>/dev/null |
  grep -v -e '^subject=' -e '^issuer=' -e '^$' >"$work/ca-certs.pem" || true
if [ -z "$server" ] || ! openssl x509 -in "$work/ca-certs.pem" -noout 2>/dev/null ||
  grep -q 'PRIVATE KEY' "$work/ca-certs.pem"; then
  echo "could not read the cluster's server and CA from the current kubeconfig" >&2
  exit 1
fi

openssl ecparam -name prime256v1 -genkey -noout -out "$work/key.pem"
# No O= field: an organisation would become a group, and the identity
# must be in none but system:authenticated.
openssl req -new -key "$work/key.pem" -subj "/CN=$user" -out "$work/csr.pem"

# generateName: the API picks a unique name, so a concurrent run's request
# is never this run's to approve or delete.
csr_name=$(k create -o jsonpath='{.metadata.name}' -f - <<YAML
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  generateName: $user-
spec:
  request: $(base64 <"$work/csr.pem" | tr -d '\n')
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: $((days * 86400))
  usages: [client auth]
YAML
)
[ -n "$csr_name" ] || {
  echo "could not create the CSR" >&2; exit 1
}
k certificate approve "$csr_name" >/dev/null
cert=""
deadline=$((SECONDS + 60))
while [ -z "$cert" ] && [ "$SECONDS" -lt "$deadline" ]; do
  cert=$(k get csr "$csr_name" -o jsonpath='{.status.certificate}')
  [ -n "$cert" ] || sleep 1
done
[ -n "$cert" ] || {
  echo "CSR $csr_name was not signed within 60s" >&2; exit 1
}
printf '%s' "$cert" | base64 -d >"$work/cert.pem"

# The subject in RFC 2253 form, one fixed spelling: exactly CN=claude-session,
# no organisation (group) or other attribute.
subject=$(openssl x509 -in "$work/cert.pem" -noout -subject -nameopt RFC2253)
subject=${subject#subject=}
subject=${subject# }
[ "$subject" = "CN=$user" ] || {
  echo "unexpected subject: $subject" >&2; exit 1
}

kubectl --kubeconfig="$tmp_out" config set-cluster chalupa --server="$server" \
  ${tls_name:+--tls-server-name="$tls_name"} \
  --certificate-authority="$work/ca-certs.pem" --embed-certs=true >/dev/null
kubectl --kubeconfig="$tmp_out" config set-credentials "$user" \
  --client-certificate="$work/cert.pem" --client-key="$work/key.pem" --embed-certs=true >/dev/null
kubectl --kubeconfig="$tmp_out" config set-context "$user" --cluster=chalupa --user="$user" >/dev/null
want_contexts=$user
for s in "${servers[@]}"; do
  kubectl --kubeconfig="$tmp_out" config set-cluster "chalupa-$s" --server="https://$s.tailbecff0.ts.net:6443" \
    --certificate-authority="$work/ca-certs.pem" --embed-certs=true >/dev/null
  kubectl --kubeconfig="$tmp_out" config set-context "chalupa-$s" --cluster="chalupa-$s" --user="$user" >/dev/null
  want_contexts+=$'\n'"chalupa-$s"
done
kubectl --kubeconfig="$tmp_out" config use-context "$user" >/dev/null

# One user, only the contexts above, and the API answers to it as claude-session,
# before it replaces anything.
users=$(kubectl --kubeconfig="$tmp_out" config view -o jsonpath='{range .users[*]}{.name}{"\n"}{end}')
contexts=$(kubectl --kubeconfig="$tmp_out" config view -o jsonpath='{range .contexts[*]}{.name}{"\n"}{end}')
[ "$users" = "$user" ] && [ "$(sort <<<"$contexts")" = "$(sort <<<"$want_contexts")" ] ||
  {
    echo "the new kubeconfig holds other users or contexts" >&2; exit 1
  }
who=$(kubectl --kubeconfig="$tmp_out" --request-timeout=20s auth whoami -o jsonpath='{.status.userInfo.username}')
[ "$who" = "$user" ] || {
  echo "the API does not see the new certificate as $user ($who)" >&2; exit 1
}

mv -f -- "$tmp_out" "$out"
echo "wrote $out: $subject, $(openssl x509 -in "$work/cert.pem" -noout -enddate)"
