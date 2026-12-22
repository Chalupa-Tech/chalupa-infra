#!/usr/bin/env bash
# Tests for scripts/kubeconfig-api-address.sh, with the API faked: a
# `kubectl` on PATH runs `config` with the real one and answers /readyz
# unless the context's server is listed in $DOWN. No network.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
D=$(mktemp -d "${TMPDIR:-/tmp}/api-test.XXXXXX")
trap 'rm -rf "$D"' EXIT
REAL_KUBECTL=$(command -v kubectl)
export REAL_KUBECTL DOWN=""
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=test-ca -days 1 -keyout "$D/ca.key" -out "$D/ca.pem" 2>/dev/null
mkdir "$D/bin"
cat > "$D/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
case " $* " in
  *" get --raw /readyz "*)
    server=$("$REAL_KUBECTL" "$1" config view --minify --context="$3" -o jsonpath='{.clusters[0].cluster.server}')
    case " $DOWN " in *" $server "*) exit 1 ;; esac
    [ -z "${EDIT:-}" ] || echo '# edited' >> "$EDIT"
    printf ok ;;
  *) exec "$REAL_KUBECTL" "$@" ;;
esac
FAKE
chmod +x "$D/bin/kubectl"
C="$D/config"; touch "$C"; chmod 644 "$C"
kc() { "$REAL_KUBECTL" --kubeconfig="$C" config "$@"; }
kc set-cluster main --server=https://dpi2.tailbecff0.ts.net:6443 --certificate-authority="$D/ca.pem" --embed-certs=true >/dev/null
kc set-credentials me --token=secret >/dev/null
kc set-context me@main --cluster=main --user=me >/dev/null
kc use-context me@main >/dev/null
server() { kc view --minify ${1:+--context="$1"} -o jsonpath='{.clusters[0].cluster.server} {.clusters[0].cluster.tls-server-name}'; }
run() { PATH="$D/bin:$PATH" "$REPO/scripts/kubeconfig-api-address.sh" "$@" > "$D/out" 2>&1; }
NEW="https://k8s.chalupatech.com:6443 chalupa-k3s.tailbecff0.ts.net"

cp "$C" "$D/fresh"
DOWN="https://oracle1.tailbecff0.ts.net:6443" run add "$C"
check "add leaves the default" "$(kc current-context) $(server)" "me@main https://dpi2.tailbecff0.ts.net:6443 "
check "add writes the contexts" "$(kc get-contexts -o name | sort | tr '\n' ' ')" "chalupa-dpi2 chalupa-dpi3 chalupa-k8s chalupa-oracle1 me@main "
check "the name's context" "$(server chalupa-k8s)" "$NEW"
check "a server's context" "$(server chalupa-dpi3)" "https://dpi3.tailbecff0.ts.net:6443 "
check "one user for all" "$(kc view -o jsonpath='{range .contexts[*]}{.context.user}{"\n"}{end}' | sort -u)" me
check "a server that is down is only a warning" "$(grep -c '^WARN  chalupa-oracle1' "$D/out")" 1
check "a backup is kept" "$(find "$D" -name 'config.bak-*' | wc -l | tr -d ' ')" 1
mode() { python3 -c 'import os,sys; print(*(oct(os.stat(p).st_mode & 0o777) for p in sys.argv[1:]))' "$@"; }
check "the file and its backup are private" "$(mode "$C" "$D"/config.bak-*)" "0o600 0o600"

cp "$C" "$D/was"
if DOWN="https://k8s.chalupatech.com:6443" run switch "$C"; then r=0; else r=$?; fi
check "switch stops when the name does not answer" "$r $(cmp "$C" "$D/was" && echo same)" "1 same"
run switch "$C"
check "switch moves the default" "$(kc current-context) $(server)" "me@main $NEW"
check "switch keeps the servers' contexts" "$(kc get-contexts -o name | sort | tr '\n' ' ')" "chalupa-dpi2 chalupa-dpi3 chalupa-k8s chalupa-oracle1 me@main "
cp "$D/fresh" "$D/f2"
run switch "$D/f2"
check "switch alone writes the contexts too" "$("$REAL_KUBECTL" --kubeconfig="$D/f2" config get-contexts -o name | sort | tr '\n' ' ')" "chalupa-dpi2 chalupa-dpi3 chalupa-k8s chalupa-oracle1 me@main "
kc set-context chalupa-dpi3 --user=someone >/dev/null; cp "$C" "$D/was"
if run add "$C"; then r=0; else r=$?; fi
check "another user's context is not overwritten" "$r $(cmp "$C" "$D/was" && echo same)" "1 same"
kc set-context chalupa-dpi3 --user=me >/dev/null
# A refused or stopped run leaves the file as it was.
kc use-context chalupa-dpi2 >/dev/null; cp "$C" "$D/was"
for m in add switch; do
  if run "$m" "$C"; then r=0; else r=$?; fi
  check "$m is refused on a context it writes" "$r $(cmp "$C" "$D/was" && echo same)" "1 same"
done
kc use-context me@main >/dev/null
if EDIT="$C" run add "$C"; then r=0; else r=$?; fi
check "a file changed meanwhile is not replaced" "$r $(grep -q '# edited' "$C" && echo kept)" "1 kept"
kc set-cluster main --server=https://user:hunter2@other.example:6443 >/dev/null; cp "$C" "$D/was"
if run switch "$C"; then r=0; else r=$?; fi
check "another cluster is refused" "$r $(cmp "$C" "$D/was" && echo same)" "1 same"
check "its address is not printed" "$(grep -c hunter2 "$D/out" || true)" 0
check "no temporary file is left" "$(find "$D" -name 'config.*' ! -name 'config.bak-*' | wc -l | tr -d ' ')" 0
if [ $fail -ne 0 ]; then echo "FAIL: kubeconfig-api-address"; exit 1; fi
echo "PASS: kubeconfig-api-address"
