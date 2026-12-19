#!/usr/bin/env bash
# Tests for scripts/session-access/issue-session-cert.sh: the kubeconfig it
# writes keeps the admin context's server as its default and has one context
# per control-plane server in ansible/inventory/hosts.yml, all for the one
# user claude-session.
# The API is faked: a `kubectl` on PATH runs `config` with the real kubectl
# and signs the CSR with a throwaway CA. Needs kubectl, openssl and python3
# with PyYAML. No network.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
D=$(mktemp -d "${TMPDIR:-/tmp}/cert-test.XXXXXX")
trap 'rm -rf "$D"' EXIT
REAL_KUBECTL=$(command -v kubectl)
export D REAL_KUBECTL
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }

openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=test-ca -days 1 -keyout "$D/ca.key" -out "$D/ca.pem" 2>/dev/null
mkdir "$D/bin"
cat > "$D/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
case " $* " in
  *" config "*) exec "$REAL_KUBECTL" "$@" ;;
  *" create "*) sed -n 's/^  request: //p' | base64 -d > "$D/csr.pem"; printf 'claude-session-abc' ;;
  *" certificate approve "*) ;;
  *" get csr "*)
    openssl x509 -req -in "$D/csr.pem" -CA "$D/ca.pem" -CAkey "$D/ca.key" -set_serial 1 -days 1 2>/dev/null | base64 | tr -d '\n' ;;
  *" auth whoami "*) printf 'claude-session' ;;
  *" delete csr "*) ;;
  *) echo "fake kubectl: unexpected: $*" >&2; exit 9 ;;
esac
FAKE
chmod +x "$D/bin/kubectl"

default=https://k8s.chalupatech.com:6443
tls_name=chalupa-k3s.tailbecff0.ts.net
admin() { "$REAL_KUBECTL" --kubeconfig="$D/admin" config "$@" >/dev/null; }
admin set-cluster c --server="$default" --tls-server-name="$tls_name" --certificate-authority="$D/ca.pem" --embed-certs=true
admin set-credentials admin --token=admin-secret
admin set-context admin --cluster=c --user=admin
admin use-context admin

KUBECONFIG="$D/admin" PATH="$D/bin:$PATH" "$REPO/scripts/session-access/issue-session-cert.sh" "$D/out" 1 >/dev/null
view() { "$REAL_KUBECTL" --kubeconfig="$D/out" config view -o jsonpath="$1" "${@:2}"; }

want=$(python3 - "$REPO/ansible/inventory/hosts.yml" <<'PY'
import sys, yaml
groups = yaml.safe_load(open(sys.argv[1]))["all"]["children"]
for g in ("k3s_servers", "k3s_ha_servers", "k3s_oci_servers"):
    for name, v in groups[g]["hosts"].items():
        print(f"chalupa-{name} https://{v['ansible_host']}:6443")
PY
)
got=$(view '{range .contexts[*]}{.name}{"\n"}{end}' | grep -v '^claude-session$' | while read -r c; do
  echo "$c $(view '{.clusters[0].cluster.server}' --minify --context="$c")"; done)
check "one context per server in the inventory" "$(sort <<< "$got")" "$(sort <<< "$want")"
check "the default context" "$(view '{.current-context}')" claude-session
check "the default server is the admin context's" "$(view '{.clusters[0].cluster.server}' --minify)" "$default"
check "the default cluster keeps the admin context's tls-server-name" \
  "$(view '{.clusters[0].cluster.tls-server-name}' --minify)" "$tls_name"
check "a server's own context has no tls-server-name" \
  "$(view '{.clusters[0].cluster.tls-server-name}' --minify --context=chalupa-dpi2)" ""
check "every context uses the one user" "$(view '{range .contexts[*]}{.context.user}{"\n"}{end}' | sort -u)" claude-session
check "no admin credential in the output" "$(grep -c admin-secret "$D/out" || true)" 0

if [ $fail -ne 0 ]; then echo "FAIL: issue-session-cert"; exit 1; fi
echo "PASS: issue-session-cert"
