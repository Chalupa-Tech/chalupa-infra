#!/usr/bin/env bash
# Rehearses an OpenBao upgrade on a throwaway copy restored from a Raft
# snapshot, never on the live cluster (chalupa-brain platform phase-135 and
# workstreams/platform/briefs/2026-12-openbao-2-7-upgrade.md).
#
# One phase per run, in this order; README.md is the checklist around them.
#
#   up                  namespace openbao-rehearsal and a three-member
#                       OpenBao on FROM_TAG (default 2.3.1), uninitialized,
#                       from the same chart and version as production.
#   restore             a Job in namespace openbao, as the snapshot
#                       CronJob's service account, fetches the newest
#                       snapshot from MinIO (SOURCE=minio, the default; or
#                       SNAPSHOT=<object name>), or takes a fresh one from the
#                       live cluster (SOURCE=live); initialises openbao-rh-0
#                       with throwaway keys that never leave the Job's pod,
#                       and force-restores the snapshot into it. The copy is
#                       then sealed with production's keys: the operator
#                       unseals it with the unseal playbook (README.md).
#   checks [TARGET]     the client paths, against TARGET: "service" (the
#                       load-balanced Service, the default) or a member name
#                       (openbao-rh-1): a login and write as go-schwab-auth,
#                       a login and read as the namespace's default account,
#                       an ExternalSecret synced through a SecretStore, and
#                       the OIDC provider's discovery and keys.
#   roll MEMBER TAG     sets the StatefulSet's image to TAG and deletes
#                       MEMBER (OnDelete), standbys first: it refuses the
#                       active member while a standby is on another image,
#                       and any member while one is sealed. The operator
#                       unseals the new pod.
#   status              image, version, sealed and active for each member.
#   down                deletes everything the other phases made.
#
# Nothing here reads or prints a production unseal key or token. Each phase
# that writes to the cluster is the operator's to run.
#
# Usage: [FROM_TAG=2.3.1] [SOURCE=minio|live] [SNAPSHOT=<name>] \
#          scripts/openbao-rehearsal/rehearse.sh <phase> [args]
# Needs kubectl on the cluster, helm, and python3.
set -euo pipefail

NS=openbao-rehearsal
RELEASE=openbao-rh
LIVE_NS=openbao
CHECK_NS=schwab-ddowell
CHART_REPO=https://openbao.github.io/openbao-helm
CHART_VERSION=0.4.0
IMAGE_REPO=quay.io/openbao/openbao
FROM_TAG="${FROM_TAG:-2.3.1}"
CLIENT_TAG="${CLIENT_TAG:-2.3.1}"
CURL_IMAGE=curlimages/curl:8.11.1
SOURCE="${SOURCE:-minio}"
SNAPSHOT="${SNAPSHOT:-}"
HERE=$(cd "$(dirname "$0")" && pwd)
LABEL=app.kubernetes.io/part-of=openbao-rehearsal
MEMBERS=("$RELEASE-0" "$RELEASE-1" "$RELEASE-2")

die() { echo "rehearse: $*" >&2; exit 2; }

# A tag is a version, optionally pinned: 2.7.3 or 2.7.3@sha256:<64 hex>.
tag_ok() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(@sha256:[0-9a-f]{64})?$ ]]; }

member_ok() {
  local m
  for m in "${MEMBERS[@]}"; do [[ "$1" == "$m" ]] && return 0; done
  return 1
}

addr_for() {
  case "$1" in
    service) echo "http://$RELEASE.$NS.svc.cluster.local:8200" ;;
    *) member_ok "$1" || die "unknown target $1 (service, ${MEMBERS[*]})"
       echo "http://$1.$RELEASE-internal.$NS.svc.cluster.local:8200" ;;
  esac
}

# One line per member: name, image, then version, initialized and sealed
# from bao status (or "unreachable"), and active from the openbao-active
# label that service registration keeps on each pod.
member_states() {
  local m img st act
  for m in "${MEMBERS[@]}"; do
    img=$(kubectl -n "$NS" get pod "$m" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null || echo none)
    act=$(kubectl -n "$NS" get pod "$m" -o jsonpath='{.metadata.labels.openbao-active}' 2>/dev/null || true)
    st=$(kubectl -n "$NS" exec "$m" -c openbao -- bao status -format=json 2>/dev/null || true)
    printf '%s %s ' "$m" "$img"
    python3 -c '
import json, sys
try:
    s = json.loads(sys.argv[1])
except ValueError:
    print("unreachable active=%s" % (sys.argv[2] == "true")); sys.exit()
print("version=%s initialized=%s sealed=%s active=%s" % (
    s.get("version"), s.get("initialized"), s.get("sealed"), sys.argv[2] == "true"))
' "$st" "$act"
  done
}

phase_up() {
  tag_ok "$FROM_TAG" || die "FROM_TAG must look like 2.3.1 or 2.3.1@sha256:<digest>"
  kubectl get namespace "$NS" >/dev/null 2>&1 && die "namespace $NS exists: run down first"
  local out
  out=$(mktemp "${TMPDIR:-/tmp}/openbao-rh.XXXXXX")
  helm template "$RELEASE" openbao --repo "$CHART_REPO" --version "$CHART_VERSION" \
    -n "$NS" --skip-tests -f "$HERE/values.yaml" \
    --set-string "server.image.tag=$FROM_TAG" > "$out"
  kubectl create namespace "$NS"
  kubectl label namespace "$NS" "$LABEL"
  kubectl apply -n "$NS" -f "$out"
  rm -f "$out"
  # Sealed members are never Ready, so wait for Running, not for the rollout.
  local i
  for i in $(seq 1 60); do
    [[ $(kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE,component=server" \
          --field-selector=status.phase=Running -o name | wc -l) -eq 3 ]] && break
    sleep 5
  done
  member_states
  echo "up: three members on $FROM_TAG, uninitialized and sealed (not Ready, by design)."
  echo "Next: restore."
}

phase_restore() {
  [[ "$SOURCE" == minio || "$SOURCE" == live ]] || die "SOURCE must be minio or live"
  [[ -z "$SNAPSHOT" || "$SNAPSHOT" =~ ^openbao-[0-9]{8}T[0-9]{6}Z\.snap$ ]] \
    || die "SNAPSHOT must be an object name like openbao-20261216T033000Z.snap"
  local job st
  job="$RELEASE-restore-$(date -u +%Y%m%d%H%M%S)"
  st=$(kubectl -n "$NS" exec "$RELEASE-0" -c openbao -- bao status -format=json 2>/dev/null || true)
  [[ "$st" == *'"initialized": false'* ]] || die "$RELEASE-0 is not an uninitialized member: run down, then up"
  kubectl apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  namespace: $LIVE_NS
  labels:
    app.kubernetes.io/part-of: openbao-rehearsal
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: openbao-rehearsal
    spec:
      serviceAccountName: openbao-snapshot
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      initContainers:
        - name: login
          image: "$IMAGE_REPO:$CLIENT_TAG"
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -eu
              export BAO_ADDR=http://openbao-active.$LIVE_NS.svc:8200
              BAO_TOKEN=\$(bao write -field=token auth/kubernetes/login \
                role=openbao-snapshot-role \
                jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)
              export BAO_TOKEN
              umask 077
              if [ "$SOURCE" = live ]; then
                bao operator raft snapshot save /work/openbao.snap
                echo "fresh snapshot from the live cluster"
              else
                ak=\$(bao kv get -mount=secret -field=access_key platform/openbao-snapshot/minio)
                sk=\$(bao kv get -mount=secret -field=secret_key platform/openbao-snapshot/minio)
                printf 'user = "%s:%s"\n' "\$ak" "\$sk" > /creds/curlrc
              fi
          env:
            - name: HOME
              value: /tmp
          securityContext: &restricted
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources: &small
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              cpu: 200m
              memory: 128Mi
          volumeMounts: &mounts
            - name: work
              mountPath: /work
            - name: creds
              mountPath: /creds
            - name: tmp
              mountPath: /tmp
        - name: fetch
          image: "$CURL_IMAGE"
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -eu
              [ "$SOURCE" = live ] && { echo "fetch: skipped (SOURCE=live)"; exit 0; }
              base=http://192.168.2.51:9000/openbao-snapshots
              s3() { curl --fail-with-body -sS --aws-sigv4 "aws:amz:us-east-1:s3" \
                       -K /creds/curlrc -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" "\$@"; }
              name="$SNAPSHOT"
              if [ -z "\$name" ]; then
                name=\$(s3 "\$base?list-type=2&prefix=openbao-" \
                  | grep -o '<Key>openbao-[0-9TZ]*\.snap</Key>' \
                  | sed 's/<[^>]*>//g' | sort | tail -n 1)
              fi
              [ -n "\$name" ] || { echo "fetch: no snapshot found; set SNAPSHOT or SOURCE=live" >&2; exit 1; }
              s3 -o /work/openbao.snap "\$base/\$name"
              echo "fetched \$name: \$(wc -c < /work/openbao.snap) bytes"
          securityContext: *restricted
          resources: *small
          volumeMounts: *mounts
      containers:
        - name: restore
          image: "$IMAGE_REPO:$FROM_TAG"
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -eu
              tar -tzf /work/openbao.snap > /dev/null
              export BAO_ADDR=http://$RELEASE-0.$RELEASE-internal.$NS.svc:8200
              umask 077
              # Throwaway keys: they live in this pod's memory and /tmp only,
              # and are worthless once the snapshot replaces the keyring.
              bao operator init -key-shares=1 -key-threshold=1 > /tmp/init
              key=\$(sed -n 's/^Unseal Key 1: //p' /tmp/init)
              root=\$(sed -n 's/^Initial Root Token: //p' /tmp/init)
              rm -f /tmp/init
              [ -n "\$key" ] && [ -n "\$root" ] || { echo "restore: could not read the init output" >&2; exit 1; }
              bao operator unseal "\$key" > /dev/null
              i=0
              until bao status 2>/dev/null | grep -q 'HA Mode *active'; do
                i=\$((i + 1)); [ "\$i" -le 60 ] || { echo "restore: $RELEASE-0 never became active" >&2; exit 1; }
                sleep 2
              done
              BAO_TOKEN="\$root" bao operator raft snapshot restore -force /work/openbao.snap
              echo "restored into $RELEASE-0"
              bao status || true
          env:
            - name: HOME
              value: /tmp
          securityContext: *restricted
          resources: *small
          volumeMounts:
            - name: work
              mountPath: /work
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: work
          emptyDir:
            sizeLimit: 256Mi
        - name: creds
          emptyDir:
            medium: Memory
            sizeLimit: 1Mi
        - name: tmp
          emptyDir:
            medium: Memory
            sizeLimit: 1Mi
YAML
  local rc=0
  kubectl -n "$LIVE_NS" wait --for=condition=complete "job/$job" --timeout=900s || rc=$?
  local c
  for c in login fetch restore; do
    echo "--- $c"
    kubectl -n "$LIVE_NS" logs "job/$job" -c "$c" 2>&1 || true
  done
  [[ $rc -eq 0 ]] || { echo "restore: FAILED (job $LIVE_NS/$job)"; exit 1; }
  echo "restore: done. Next: the operator unseals the copy with production's key (README.md, step 3)."
}

# checks: the client paths against one address. Job names carry a run id so
# every run's results stay readable until down.
phase_checks() {
  local target="${1:-service}" addr run marker rc=0
  addr=$(addr_for "$target")
  run=$(date -u +%H%M%S)
  marker="rehearsal-$target-$(date -u +%Y%m%dT%H%M%SZ)"
  kubectl apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: openbao-rh-write-$run
  namespace: $CHECK_NS
  labels:
    app.kubernetes.io/part-of: openbao-rehearsal
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 300
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: openbao-rehearsal
    spec:
      serviceAccountName: go-schwab-auth
      restartPolicy: Never
      securityContext: &pod
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: write
          image: "$IMAGE_REPO:$CLIENT_TAG"
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -eu
              export BAO_ADDR=$addr
              BAO_TOKEN=\$(bao write -field=token auth/kubernetes/login \
                role=$CHECK_NS-auth-role jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)
              export BAO_TOKEN
              v=\$(bao kv metadata get -mount=secret -field=current_version $CHECK_NS/tokens/individual)
              echo "refresh-token record: version \$v"
              bao kv put -mount=secret $CHECK_NS/rehearsal-check marker=$marker > /dev/null
              got=\$(bao kv get -mount=secret -field=marker $CHECK_NS/rehearsal-check)
              [ "\$got" = "$marker" ] || { echo "write: read back \$got" >&2; exit 1; }
              echo "write ok: $marker"
          env:
            - name: HOME
              value: /tmp
          securityContext: &ctr
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources: &small
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              cpu: 200m
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 1Mi
YAML
  kubectl -n "$CHECK_NS" wait --for=condition=complete "job/openbao-rh-write-$run" --timeout=300s || rc=1
  echo "--- write ($target)"
  kubectl -n "$CHECK_NS" logs "job/openbao-rh-write-$run" 2>&1 || true

  kubectl apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: openbao-rh-read-$run
  namespace: $CHECK_NS
  labels:
    app.kubernetes.io/part-of: openbao-rehearsal
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 300
  template:
    metadata:
      labels:
        app.kubernetes.io/part-of: openbao-rehearsal
    spec:
      serviceAccountName: default
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: read
          image: "$IMAGE_REPO:$CLIENT_TAG"
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -eu
              export BAO_ADDR=$addr
              BAO_TOKEN=\$(bao write -field=token auth/kubernetes/login \
                role=$CHECK_NS-role jwt=@/var/run/secrets/kubernetes.io/serviceaccount/token)
              export BAO_TOKEN
              got=\$(bao kv get -mount=secret -field=marker $CHECK_NS/rehearsal-check)
              [ "\$got" = "$marker" ] || { echo "read: got \$got" >&2; exit 1; }
              bao kv get -mount=secret $CHECK_NS/schwab > /dev/null
              echo "read ok: the marker, and the app's own secret path"
          env:
            - name: HOME
              value: /tmp
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              cpu: 200m
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 1Mi
---
apiVersion: external-secrets.io/v1beta1
kind: SecretStore
metadata:
  name: openbao-rehearsal
  namespace: $CHECK_NS
  labels:
    app.kubernetes.io/part-of: openbao-rehearsal
spec:
  provider:
    vault:
      server: $addr
      path: secret
      version: v2
      auth:
        kubernetes:
          mountPath: kubernetes
          role: $CHECK_NS-role
          serviceAccountRef:
            name: default
---
apiVersion: external-secrets.io/v1beta1
kind: ExternalSecret
metadata:
  name: openbao-rehearsal-check
  namespace: $CHECK_NS
  labels:
    app.kubernetes.io/part-of: openbao-rehearsal
  annotations:
    openbao-rehearsal/marker: $marker
spec:
  refreshInterval: 15s
  secretStoreRef:
    kind: SecretStore
    name: openbao-rehearsal
  target:
    name: openbao-rehearsal-check
    creationPolicy: Owner
  data:
    - secretKey: marker
      remoteRef:
        key: secret/data/$CHECK_NS/rehearsal-check
        property: marker
---
apiVersion: batch/v1
kind: Job
metadata:
  name: openbao-rh-oidc-$run
  namespace: $NS
  labels:
    app.kubernetes.io/part-of: openbao-rehearsal
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 120
  template:
    spec:
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: oidc
          image: "$CURL_IMAGE"
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -eu
              p=$addr/v1/identity/oidc/provider/default
              curl --fail-with-body -sS "\$p/.well-known/openid-configuration" | grep -q '"issuer":"[^"]*/v1/identity/oidc/provider/default"'
              curl --fail-with-body -sS "\$p/.well-known/keys" | grep -q '"keys":\[{'
              echo "oidc ok: discovery and keys"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              cpu: 100m
              memory: 64Mi
YAML
  kubectl -n "$CHECK_NS" wait --for=condition=complete "job/openbao-rh-read-$run" --timeout=300s || rc=1
  echo "--- read ($target)"
  kubectl -n "$CHECK_NS" logs "job/openbao-rh-read-$run" 2>&1 || true
  kubectl -n "$NS" wait --for=condition=complete "job/openbao-rh-oidc-$run" --timeout=120s || rc=1
  echo "--- oidc ($target)"
  kubectl -n "$NS" logs "job/openbao-rh-oidc-$run" 2>&1 || true

  # The ExternalSecret: the synced Secret holds this run's marker.
  local got="" i
  for i in $(seq 1 30); do
    got=$(kubectl -n "$CHECK_NS" get secret openbao-rehearsal-check -o jsonpath='{.data.marker}' 2>/dev/null | base64 -d 2>/dev/null || true)
    [[ "$got" == "$marker" ]] && break
    sleep 4
  done
  echo "--- external-secrets ($target)"
  if [[ "$got" == "$marker" ]]; then
    echo "external-secrets ok: $marker"
  else
    echo "external-secrets FAILED: synced value '$got', wanted '$marker'"
    kubectl -n "$CHECK_NS" get secretstore openbao-rehearsal externalsecret openbao-rehearsal-check 2>&1 || true
    rc=1
  fi
  echo "--- members"
  member_states
  if [[ $rc -eq 0 ]]; then echo "checks ($target): PASS"; else echo "checks ($target): FAIL"; exit 1; fi
}

phase_roll() {
  local member="${1:-}" tag="${2:-}" m line
  member_ok "$member" || die "usage: roll <${MEMBERS[*]// /|}> <tag>"
  tag_ok "$tag" || die "the tag must look like 2.7.3 or 2.7.3@sha256:<digest>"
  local want="$IMAGE_REPO:$tag" states
  states=$(member_states)
  echo "$states"
  if grep -q -E 'sealed=True|unreachable' <<<"$states"; then
    die "a member is sealed or unreachable: unseal it before rolling another"
  fi
  if grep -q "^$member .*active=True" <<<"$states"; then
    while read -r m line; do
      [[ "$m" == "$member" ]] && continue
      [[ "$line" == "$want "* ]] || die "$member is active and $m is not on $want yet: roll the standbys first"
    done <<<"$states"
  fi
  kubectl -n "$NS" set image "statefulset/$RELEASE" "openbao=$want"
  kubectl -n "$NS" delete pod "$member" --wait=true
  kubectl -n "$NS" wait --for=jsonpath='{.status.phase}'=Running "pod/$member" --timeout=300s
  echo "roll: $member restarted on $want and is sealed. Next: the operator unseals it (README.md)."
}

phase_down() {
  kubectl -n "$CHECK_NS" delete externalsecret,secretstore,job -l "$LABEL" --ignore-not-found
  kubectl -n "$CHECK_NS" delete secret openbao-rehearsal-check --ignore-not-found
  kubectl -n "$LIVE_NS" delete job -l "$LABEL" --ignore-not-found
  kubectl delete clusterrolebinding "$RELEASE-server-binding" --ignore-not-found
  if kubectl get namespace "$NS" >/dev/null 2>&1; then
    [[ "$(kubectl get namespace "$NS" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/part-of}')" == openbao-rehearsal ]] \
      || die "namespace $NS was not made by this script: not deleting it"
    kubectl delete namespace "$NS" --wait=true
  fi
  echo "down: done."
}

case "${1:-}" in
  up) phase_up ;;
  restore) phase_restore ;;
  checks) phase_checks "${2:-service}" ;;
  roll) phase_roll "${2:-}" "${3:-}" ;;
  status) member_states ;;
  down) phase_down ;;
  *) die "usage: rehearse.sh up|restore|checks [service|member]|roll <member> <tag>|status|down" ;;
esac
