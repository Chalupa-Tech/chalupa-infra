#!/usr/bin/env bash
# Issue the claude-session client certificate through the CSR API and write
# a kubeconfig for it (data-estate phase 3e, L1). Run with the ADMIN
# kubeconfig: approving a CSR is an admin act. Re-run before expiry; the
# old certificate keeps working until it expires.
#
#   scripts/session-access/issue-session-cert.sh <output-kubeconfig> [days]
#
# The key never leaves the output file; the CSR object is deleted once the
# certificate is read back.
set -euo pipefail

out=${1:?usage: issue-session-cert.sh <output-kubeconfig> [days]}
days=${2:-180}
user=claude-session
csr_name="$user-$(date +%Y%m%d%H%M%S)"
work=$(mktemp -d "${TMPDIR:-/tmp}/session-cert.XXXXXX")
trap 'rm -rf "$work"' EXIT

openssl ecparam -name prime256v1 -genkey -noout -out "$work/key.pem"
# No O= field: an organisation would become a group, and the identity
# must be in none but system:authenticated.
openssl req -new -key "$work/key.pem" -subj "/CN=$user" -out "$work/csr.pem"

kubectl apply -f - <<YAML
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: $csr_name
spec:
  request: $(base64 < "$work/csr.pem" | tr -d '\n')
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: $((days * 86400))
  usages: [client auth]
YAML
kubectl certificate approve "$csr_name" >/dev/null
for _ in $(seq 1 30); do
  cert=$(kubectl get csr "$csr_name" -o jsonpath='{.status.certificate}')
  [ -n "$cert" ] && break
  sleep 1
done
[ -n "$cert" ] || { echo "CSR $csr_name was not signed" >&2; exit 1; }
printf '%s' "$cert" | base64 -d > "$work/cert.pem"
kubectl delete csr "$csr_name" >/dev/null

subject=$(openssl x509 -in "$work/cert.pem" -noout -subject)
case "$subject" in
  *"CN=$user"*) ;;
  *) echo "unexpected subject: $subject" >&2; exit 1 ;;
esac

server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
  | base64 -d > "$work/ca.pem"

umask 077
KUBECONFIG="$out" kubectl config set-cluster chalupa --server="$server" \
  --certificate-authority="$work/ca.pem" --embed-certs=true >/dev/null
KUBECONFIG="$out" kubectl config set-credentials "$user" \
  --client-certificate="$work/cert.pem" --client-key="$work/key.pem" --embed-certs=true >/dev/null
KUBECONFIG="$out" kubectl config set-context "$user" --cluster=chalupa --user="$user" >/dev/null
KUBECONFIG="$out" kubectl config use-context "$user" >/dev/null

echo "wrote $out: $subject, $(openssl x509 -in "$work/cert.pem" -noout -enddate)"
