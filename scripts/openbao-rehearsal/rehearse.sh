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
#   restore             a Job in namespace openbao fetches the newest
#                       snapshot from MinIO as the off-site copy's read-only
#                       account (SOURCE=minio, the default; or
#                       SNAPSHOT=<object name>), or takes a fresh one from the
#                       live cluster as the snapshot CronJob's account
#                       (SOURCE=live); initialises openbao-rh-0
#                       with throwaway keys that never leave the Job's pod,
#                       and force-restores the snapshot into it. The copy is
#                       then sealed with production's keys: the operator
#                       unseals it with the unseal phase.
#   checks [TARGET]     the client paths, against TARGET: "service" (the
#                       load-balanced Service, the default) or a member name
#                       (openbao-rh-1): a login and write as go-schwab-auth,
#                       a login and read as the namespace's default account,
#                       an ExternalSecret synced through a SecretStore, and
#                       the OIDC provider's discovery and keys.
#   roll MEMBER TAG     sets the StatefulSet's image to TAG (a version pinned
#                       by digest) and deletes MEMBER (OnDelete), standbys
#                       first: it refuses unless every member is read as
#                       initialized and unsealed with exactly one active, and
#                       refuses the active member until every standby reports
#                       TAG's version on TAG's image. The operator then
#                       runs unseal.
#   unseal              reads production's unseal key once, hidden, and
#                       unseals each sealed member through its own API over
#                       a port-forward; members not yet in the Raft cluster
#                       join first. Fails unless all three end unsealed.
#   status              image, version, sealed and active for each member.
#   down                deletes everything the other phases made.
#
# The script stands alone: it needs kubectl on the cluster, helm, curl and
# python3, and no checkout. Only unseal handles a production secret, the
# unseal key: from the terminal, hidden, to each member's /v1/sys/unseal
# on stdin; it is on no command line, in no file and never printed. Each
# phase that writes to the cluster is the operator's to run.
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
LABEL=app.kubernetes.io/part-of=openbao-rehearsal
MEMBERS=("$RELEASE-0" "$RELEASE-1" "$RELEASE-2")

die() {
  echo "rehearse: $*" >&2; exit 2
}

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
    *)
      member_ok "$1" || die "unknown target $1 (service, ${MEMBERS[*]})"
      echo "http://$1.$RELEASE-internal.$NS.svc.cluster.local:8200"
      ;;
  esac
}

# kget <kubectl get args...>: the output, empty when the object does not
# exist. Any other failure (Forbidden, a timeout) stops the script: an
# unread object is never taken as an absent one. Call it only as a plain
# assignment, x=$(kget ...), so set -e sees the failure.
kget() {
  kubectl get "$@" --ignore-not-found || die "could not read: kubectl get $*"
}

# wait_job <namespace> <job> <seconds>: 0 once the Job has succeeded, 1 as
# soon as it has failed or the time is up. It polls instead of watching, and
# a status it cannot read counts as not done yet, never as success.
wait_job() {
  local ns="$1" job="$2" limit="$3" st
  for _ in $(seq 1 $(((limit + 4) / 5))); do
    st=$(kubectl -n "$ns" get job "$job" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || true)
    case "$st" in
      [1-9]*/*) return 0 ;;
      */[1-9]*)
        echo "job $ns/$job failed"; return 1
        ;;
    esac
    sleep 5
  done
  echo "job $ns/$job not done after ${limit}s"; return 1
}

# The running image's digest, from the container named openbao.
running_digest() {
  local id
  id=$(kubectl -n "$NS" get pod "$1" -o jsonpath='{.status.containerStatuses[?(@.name=="openbao")].imageID}' 2>/dev/null || true)
  [[ "$id" =~ @(sha256:[0-9a-f]{64})$ ]] && echo "${BASH_REMATCH[1]}" || echo none
}

# status_json <member>: bao status as JSON, printed only when the command
# exited 0 (unsealed) or 2 (sealed) and the JSON holds initialized and sealed
# as booleans; otherwise nothing is printed and it returns 1. Every member
# read goes through it, so a failed read is never interpreted.
status_json() {
  local st rc=0
  st=$(kubectl -n "$NS" exec "$1" -c openbao -- bao status -format=json 2>/dev/null) || rc=$?
  [[ $rc -eq 0 || $rc -eq 2 ]] || return 1
  python3 -c '
import json, sys
try:
    s = json.loads(sys.argv[1])
except ValueError:
    sys.exit(1)
ok = isinstance(s, dict) and isinstance(s.get("initialized"), bool) and isinstance(s.get("sealed"), bool)
sys.exit(0 if ok else 1)
' "$st" || return 1
  printf '%s\n' "$st"
}

# One member line read in full: an image, a running digest, a version,
# initialized and unsealed, active or standby.
FULL_LINE='^quay\.io/openbao/openbao:[^ ]+ digest=sha256:[0-9a-f]{64} version=[0-9]+\.[0-9]+\.[0-9]+[^ ]* initialized=True sealed=False active=(True|False)$'

# members_healthy <member_states output>: 0 when every member is read in
# full and exactly one is active; otherwise prints why and returns 1.
members_healthy() {
  local states="$1" m line actives n=0
  while read -r m line; do
    n=$((n + 1))
    [[ "$line" =~ $FULL_LINE ]] ||
      {
        echo "$m is not read in full as initialized, unsealed, and active or standby"; return 1
      }
  done <<<"$states"
  [[ $n -eq ${#MEMBERS[@]} ]] || {
    echo "$n members read, not ${#MEMBERS[@]}"; return 1
  }
  actives=$(grep -c 'active=True$' <<<"$states" || true)
  [[ $actives -eq 1 ]] || {
    echo "$actives members are active, not one"; return 1
  }
}

# One line per member: name, the image asked for, the digest running, then
# version, initialized and sealed from bao status (or "unreachable"), and
# active from the openbao-active label that service registration keeps on
# each pod. Anything unread prints as none or unknown, never as a value.
member_states() {
  local m img st act
  for m in "${MEMBERS[@]}"; do
    img=$(kubectl -n "$NS" get pod "$m" -o jsonpath='{.spec.containers[?(@.name=="openbao")].image}' 2>/dev/null || true)
    act=$(kubectl -n "$NS" get pod "$m" -o jsonpath='{.metadata.labels.openbao-active}' 2>/dev/null || true)
    st=$(status_json "$m" || true)
    printf '%s %s digest=%s ' "$m" "${img:-none}" "$(running_digest "$m")"
    python3 -c '
import json, sys
active = {"true": "True", "false": "False"}.get(sys.argv[2], "unknown")
try:
    s = json.loads(sys.argv[1])
except ValueError:
    print("unreachable active=%s" % active); sys.exit()
# roll parses this line by its spaces, so a field can hold none.
field = lambda v: "".join(c if c.isalnum() or c in ".-+" else "_" for c in str(v))
print("version=%s initialized=%s sealed=%s active=%s" % (
    field(s.get("version")), field(s.get("initialized")), field(s.get("sealed")), active))
' "$st" "$act"
  done
}

# Every address the phases use is a name inside $NS, so the namespace must be
# the one up made: it carries this script's label.
require_own_ns() {
  local lab
  lab=$(kget namespace "$NS" -o jsonpath='{.metadata.labels.app\.kubernetes\.io/part-of}')
  [[ "$lab" == openbao-rehearsal ]] || die "namespace $NS is missing or was not made by this script"
}

# The chart values, kept in this file so it needs no checkout.
values_yaml() {
  cat <<'VALUES'
# Values for the throwaway OpenBao that rehearses an upgrade (rehearse.sh).
# Rendered from the same upstream chart and version as k8s/platform/openbao,
# under the release name openbao-rh in namespace openbao-rehearsal, so no
# object, cluster-scoped ones included, shares a name with production.
# The server config mirrors production's (k8s/platform/openbao/values.yaml)
# with the addresses renamed; keep the two in step.
# No ingress, no UI, no agent injector: nothing outside the cluster reaches
# it, and it registers no webhook.
injector:
  enabled: false
server:
  ha:
    enabled: true
    raft:
      enabled: true
      setNodeId: true
      config: |
        ui = false
        api_addr = "http://HOSTNAME.openbao-rh-internal:8200"
        cluster_addr = "http://HOSTNAME.openbao-rh-internal:8201"
        listener "tcp" {
          tls_disable = 1
          address = "[::]:8200"
          cluster_address = "[::]:8201"
        }
        storage "raft" {
          path = "/openbao/data"
          retry_join {
            leader_api_addr = "http://openbao-rh-0.openbao-rh-internal:8200"
          }
          retry_join {
            leader_api_addr = "http://openbao-rh-1.openbao-rh-internal:8200"
          }
          retry_join {
            leader_api_addr = "http://openbao-rh-2.openbao-rh-internal:8200"
          }
        }
        service_registration "kubernetes" {}
    replicas: 3
  affinity: |
    podAntiAffinity:
      preferredDuringSchedulingIgnoredDuringExecution:
        - weight: 100
          podAffinityTerm:
            labelSelector:
              matchLabels:
                app.kubernetes.io/instance: openbao-rh
                component: server
            topologyKey: kubernetes.io/hostname
  dataStorage:
    enabled: true
    size: 1Gi
  resources:
    requests:
      cpu: 50m
      memory: 128Mi
    limits:
      cpu: 500m
      memory: 512Mi
  image:
    tag: "2.3.1"
ui:
  enabled: false
VALUES
}

phase_up() {
  local found
  found=$(kget namespace "$NS" -o name)
  [[ -z "$found" ]] || die "namespace $NS exists: run down first"
  # The chart's one cluster-scoped object; the chart does not label it, so
  # any existing one is someone else's.
  found=$(kget clusterrolebinding "$RELEASE-server-binding" -o name)
  [[ -z "$found" ]] || die "clusterrolebinding $RELEASE-server-binding exists: run down first, or remove it by hand"
  local out
  local vals
  out=$(mktemp "${TMPDIR:-/tmp}/openbao-rh.XXXXXX")
  vals=$(mktemp "${TMPDIR:-/tmp}/openbao-rh-values.XXXXXX")
  # The paths are fixed now: the trap runs after this function's locals are gone.
  # shellcheck disable=SC2064
  trap "rm -f '$out' '$vals'" EXIT
  values_yaml >"$vals"
  helm template "$RELEASE" openbao --repo "$CHART_REPO" --version "$CHART_VERSION" \
    -n "$NS" --skip-tests -f "$vals" \
    --set-string "server.image.tag=$FROM_TAG" >"$out"
  kubectl create namespace "$NS"
  kubectl label namespace "$NS" "$LABEL"
  kubectl create -n "$NS" -f "$out"
  rm -f "$out"
  # Sealed members are never Ready, so wait for Running, not for the rollout.
  local running=0
  for _ in $(seq 1 60); do
    running=$(kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$RELEASE,component=server" \
      --field-selector=status.phase=Running -o name | wc -l)
    [[ $running -eq 3 ]] && break
    sleep 5
  done
  member_states
  [[ $running -eq 3 ]] || {
    echo "up: FAILED: $running of 3 members Running after 5 minutes"; exit 1
  }
  echo "up: three members Running on $FROM_TAG; restore checks openbao-rh-0 is uninitialized."
  echo "Next: restore."
}

phase_restore() {
  require_own_ns
  local job st account=offsite-copy
  [[ "$SOURCE" == live ]] && account=openbao-snapshot
  job="$RELEASE-restore-$(date -u +%Y%m%d%H%M%S)"
  st=$(seal_state "$RELEASE-0")
  [[ "$st" == "initialized=False sealed=True" ]] || die "$RELEASE-0 is not an uninitialized member ($st): run down, then up"
  kubectl create -f - <<YAML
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
      serviceAccountName: $account
      # No container gets the token by default; login mounts it below.
      automountServiceAccountToken: false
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
              umask 077
              if [ "$SOURCE" = live ]; then
                BAO_TOKEN=\$(bao write -field=token auth/kubernetes/login \
                  role=openbao-snapshot-role \
                  jwt=@/var/run/secrets/openbao-login/token)
                export BAO_TOKEN
                bao operator raft snapshot save /work/openbao.snap
                echo "fresh snapshot from the live cluster"
              else
                # The off-site copy's MinIO key lists and reads the backup
                # buckets and writes nothing; the snapshot CronJob's key can
                # only upload. Only its two MinIO fields are read.
                BAO_TOKEN=\$(bao write -field=token auth/kubernetes/login \
                  role=offsite-copy-role \
                  jwt=@/var/run/secrets/openbao-login/token)
                export BAO_TOKEN
                ak=\$(bao kv get -mount=secret -field=minio_access_key platform/offsite-copy)
                sk=\$(bao kv get -mount=secret -field=minio_secret_key platform/offsite-copy)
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
          volumeMounts:
            - name: work
              mountPath: /work
            - name: creds
              mountPath: /creds
            - name: tmp
              mountPath: /tmp
            # The only container that holds the account's token.
            - name: sa-token
              mountPath: /var/run/secrets/openbao-login
              readOnly: true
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
                # The whole listing first: a failed request stops here, and
                # a listing cut at one page is refused, not read as complete.
                s3 "\$base?list-type=2&prefix=openbao-" > /work/listing.xml
                grep -q '<IsTruncated>false</IsTruncated>' /work/listing.xml \
                  || { echo "fetch: the listing is incomplete; set SNAPSHOT to an object name" >&2; exit 1; }
                name=\$(grep -o '<Key>openbao-[0-9TZ]*\.snap</Key>' /work/listing.xml \
                  | sed 's/<[^>]*>//g' | sort | tail -n 1)
              fi
              [ -n "\$name" ] || { echo "fetch: no snapshot found; set SNAPSHOT or SOURCE=live" >&2; exit 1; }
              s3 -o /work/openbao.snap "\$base/\$name"
              echo "fetched \$name: \$(wc -c < /work/openbao.snap) bytes"
          securityContext: *restricted
          resources: *small
          volumeMounts:
            - name: work
              mountPath: /work
            - name: creds
              mountPath: /creds
              readOnly: true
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
              until bao status > /tmp/status 2>&1 && grep -q 'HA Mode *active' /tmp/status; do
                i=\$((i + 1)); [ "\$i" -le 60 ] || { echo "restore: $RELEASE-0 never became active" >&2; exit 1; }
                sleep 2
              done
              BAO_TOKEN="\$root" bao operator raft snapshot restore -force /work/openbao.snap
              # The restore is applied after the request returns. It has
              # happened when $RELEASE-0 itself refuses the throwaway root
              # token, gone with the store it lived in: an answer from the
              # server (403, or 503 once sealed with the snapshot's keys),
              # never a failure to reach it.
              i=0
              while :; do
                out=\$(BAO_TOKEN="\$root" bao token lookup 2>&1) && out=valid || true
                case "\$out" in *"Code: 403"*|*"Code: 503"*) break ;; esac
                i=\$((i + 1)); [ "\$i" -le 60 ] || { echo "restore: no sign the snapshot replaced the store" >&2; exit 1; }
                sleep 2
              done
              # Sealed (503): by the snapshot's keyring, or by a restore that
              # failed, which seals the node on its own keyring. Only the
              # first refuses the throwaway key, with HTTP 400.
              case "\$out" in *"Code: 503"*)
                if u=\$(bao operator unseal "\$key" 2>&1); then
                  echo "restore: the throwaway key still unseals $RELEASE-0: the restore failed" >&2; exit 1
                fi
                case "\$u" in *"Code: 400"*) ;; *) echo "restore: could not test the keyring: \$u" >&2; exit 1 ;; esac
                # An uninitialized node also answers 400: this one must
                # still read initialized and sealed (bao status exits 2).
                rc=0; bao status > /tmp/status 2>&1 || rc=\$?
                [ "\$rc" -eq 2 ] && grep -q '^Initialized *true' /tmp/status \
                  || { echo "restore: $RELEASE-0 is not initialized and sealed after the restore" >&2; exit 1; } ;;
              esac
              echo "restored into $RELEASE-0: the throwaway root token is gone"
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
        - name: sa-token
          projected:
            sources:
              - serviceAccountToken:
                  path: token
                  expirationSeconds: 600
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
  wait_job "$LIVE_NS" "$job" 900 || rc=$?
  local c
  for c in login fetch restore; do
    echo "--- $c"
    kubectl -n "$LIVE_NS" logs "job/$job" -c "$c" 2>&1 || true
  done
  [[ $rc -eq 0 ]] || {
    echo "restore: FAILED (job $LIVE_NS/$job)"; exit 1
  }
  echo "restore: done. Next: the operator runs unseal with production's key;"
  echo "that the production key unseals it, and checks pass, confirms the snapshot is production's."
}

# checks: the client paths against one address. Job names carry a run id so
# every run's results stay readable until down.
phase_checks() {
  local target="${1:-service}" addr run marker rc=0
  addr=$(addr_for "$target")
  require_own_ns
  # The probes say nothing about a member they do not reach, so the copy must
  # be whole before any object is made, and still whole before PASS.
  local states why
  states=$(member_states)
  why=$(members_healthy "$states") || {
    echo "$states"
    die "checks: $why: run unseal, or wait for the election, first"
  }
  # Every object this run makes has a name of its own and is created, never
  # applied: a name already taken fails the run instead of being reused, and
  # an earlier run's SecretStore cannot deliver this run's marker.
  run=$(date -u +%m%d%H%M%S)
  marker="rehearsal-$target-$(date -u +%Y%m%dT%H%M%SZ)"
  kubectl create -f - <<YAML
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
              v=\$(bao read -field=current_version secret/metadata/$CHECK_NS/tokens/individual)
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
  wait_job "$CHECK_NS" "openbao-rh-write-$run" 300 || rc=1
  echo "--- write ($target)"
  kubectl -n "$CHECK_NS" logs "job/openbao-rh-write-$run" 2>&1 || true

  kubectl create -f - <<YAML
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
  name: openbao-rh-check-$run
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
  name: openbao-rh-check-$run
  namespace: $CHECK_NS
  labels:
    app.kubernetes.io/part-of: openbao-rehearsal
  annotations:
    openbao-rehearsal/marker: $marker
spec:
  refreshInterval: 15s
  secretStoreRef:
    kind: SecretStore
    name: openbao-rh-check-$run
  target:
    name: openbao-rh-check-$run
    creationPolicy: Owner
    template:
      metadata:
        labels:
          app.kubernetes.io/part-of: openbao-rehearsal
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
      # The probe reads public documents and needs no token.
      automountServiceAccountToken: false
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
              # Each response whole, and only from a successful request.
              d=\$(curl --fail-with-body -sS "\$p/.well-known/openid-configuration")
              k=\$(curl --fail-with-body -sS "\$p/.well-known/keys")
              printf '%s' "\$d" | grep -q '"issuer":"[^"]*/v1/identity/oidc/provider/default"'
              printf '%s' "\$d" | grep -q '"jwks_uri":"[^"]*/v1/identity/oidc/provider/default/.well-known/keys"'
              printf '%s' "\$k" | grep -q '"keys":\[{'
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
  wait_job "$CHECK_NS" "openbao-rh-read-$run" 300 || rc=1
  echo "--- read ($target)"
  kubectl -n "$CHECK_NS" logs "job/openbao-rh-read-$run" 2>&1 || true
  wait_job "$NS" "openbao-rh-oidc-$run" 120 || rc=1
  echo "--- oidc ($target)"
  kubectl -n "$NS" logs "job/openbao-rh-oidc-$run" 2>&1 || true

  # The ExternalSecret: the synced Secret holds this run's marker.
  local got="" enc dec
  for _ in $(seq 1 30); do
    # Only a read and a decode that both succeed count.
    got=""
    if enc=$(kubectl -n "$CHECK_NS" get secret "openbao-rh-check-$run" -o jsonpath='{.data.marker}' 2>/dev/null) &&
      [[ -n "$enc" ]] && dec=$(printf '%s' "$enc" | base64 -d 2>/dev/null); then
      got="$dec"
    fi
    [[ "$got" == "$marker" ]] && break
    sleep 4
  done
  echo "--- external-secrets ($target)"
  if [[ "$got" == "$marker" ]]; then
    echo "external-secrets ok: $marker"
  else
    echo "external-secrets FAILED: synced value '$got', wanted '$marker'"
    kubectl -n "$CHECK_NS" get secretstore,externalsecret "openbao-rh-check-$run" 2>&1 || true
    rc=1
  fi
  echo "--- members"
  states=$(member_states)
  echo "$states"
  why=$(members_healthy "$states") || {
    echo "members FAILED: $why"
    rc=1
  }
  if [[ $rc -eq 0 ]]; then echo "checks ($target): PASS"; else
    echo "checks ($target): FAIL"; exit 1
  fi
}

phase_roll() {
  local member="${1:-}" tag="${2:-}" m line
  member_ok "$member" || die "usage: roll <${MEMBERS[*]// /|}> <version@sha256:digest>"
  [[ "$tag" == *@sha256:* ]] && tag_ok "$tag" ||
    die "the tag must be a version pinned by digest, like 2.7.3@sha256:<64 hex>"
  require_own_ns
  local want="$IMAGE_REPO:$tag" version="${tag%%@*}" digest="${tag#*@}" states actives
  states=$(member_states)
  echo "$states"
  # Every member must be read in full, with one active. Anything unread is a
  # reason to stop, never a standby.
  local why
  why=$(members_healthy "$states") || die "$why: fix it, or wait for the election, before rolling"
  if grep -q "^$member .*active=True$" <<<"$states"; then
    # Each standby must run the digest and report the version, not merely
    # have been asked for the image.
    while read -r m line; do
      [[ "$m" == "$member" ]] && continue
      [[ "$line" == "$want digest=$digest version=$version "* ]] ||
        die "$member is active and $m does not run $digest reporting $version yet: roll the standbys first"
    done <<<"$states"
  fi
  local prev uid now
  prev=$(kubectl -n "$NS" get "statefulset/$RELEASE" -o jsonpath='{.spec.template.spec.containers[?(@.name=="openbao")].image}')
  [[ -n "$prev" ]] || die "could not read the StatefulSet's image"
  uid=$(kubectl -n "$NS" get pod "$member" -o jsonpath='{.metadata.uid}')
  [[ -n "$uid" ]] || die "could not read $member's uid"
  kubectl -n "$NS" set image "statefulset/$RELEASE" "openbao=$want"
  # The delete is sent without waiting, so a failure here is about the
  # request. The template goes back only when the same pod is still there and
  # not being deleted: then nothing runs the new image yet.
  if ! kubectl -n "$NS" delete pod "$member" --wait=false; then
    now=$(kget pod "$member" -n "$NS" -o jsonpath='{.metadata.uid}/{.metadata.deletionTimestamp}')
    if [[ "$now" == "$uid/" ]]; then
      kubectl -n "$NS" set image "statefulset/$RELEASE" "openbao=$prev"
      echo "roll: FAILED: $member was not deleted; the StatefulSet is back on $prev"; exit 1
    fi
    echo "roll: FAILED: the delete of $member may have been accepted ($now, was $uid/)."
    echo "The StatefulSet stays on $want: run status before anything else."; exit 1
  fi
  # A new pod under the same name, Running.
  for _ in $(seq 1 60); do
    now=$(kget pod "$member" -n "$NS" -o jsonpath='{.metadata.uid}/{.status.phase}')
    [[ -n "$now" && "$now" != "$uid/"* && "$now" == */Running ]] && break
    sleep 5
  done
  [[ -n "$now" && "$now" != "$uid/"* && "$now" == */Running ]] ||
    {
      echo "roll: FAILED: no new $member Running after 5 minutes ($now)"; exit 1
    }
  now=$(running_digest "$member")
  [[ "$now" == "$digest" ]] || {
    echo "roll: FAILED: $member runs '$now', not $digest"; exit 1
  }
  echo "roll: $member restarted on $want; a restarted member starts sealed. Next: unseal."
}

# seal_state <member>: "initialized=<True|False> sealed=<True|False>" from
# bao status, whose exit is 0 unsealed or 2 sealed; anything else, or a
# status without both fields, prints "unread".
seal_state() {
  local st
  st=$(status_json "$1") || {
    echo unread; return
  }
  python3 -c '
import json, sys
s = json.loads(sys.argv[1])
print("initialized=%s sealed=%s" % (s["initialized"], s["sealed"]))
' "$st"
}

# unseal_member <member> <local port>: sends $UNSEAL_KEY to the member's own
# /v1/sys/unseal through a port-forward to that pod. The key goes on stdin
# (printf is a builtin, curl reads --data @-): on no command line.
unseal_member() {
  local m="$1" port="$2" pf ok=0
  # curl -q reads no ~/.curlrc, and --noproxy '*' keeps every request on
  # loopback whatever proxy the shell sets.
  curl -q -s --noproxy '*' -o /dev/null "http://127.0.0.1:$port/v1/sys/seal-status" &&
    die "local port $port already answers: stop whatever holds it"
  # IPv4 only: a forward that cannot bind 127.0.0.1 exits, instead of living
  # on ::1 while another process answers on the IPv4 port.
  kubectl -n "$NS" port-forward --address 127.0.0.1 "pod/$m" "$port:8200" >/dev/null 2>&1 &
  pf=$!
  for _ in $(seq 1 40); do
    kill -0 "$pf" 2>/dev/null || break
    curl -q -s --noproxy '*' -o /dev/null "http://127.0.0.1:$port/v1/sys/seal-status" && {
      ok=1; break
    }
    sleep 0.25
  done
  # The key goes only while this run's own port-forward is still alive.
  if [[ $ok -eq 1 ]] && kill -0 "$pf" 2>/dev/null; then
    printf '{"key":"%s"}' "$UNSEAL_KEY" |
      curl -q -sS --noproxy '*' -o /dev/null --fail-with-body --data @- "http://127.0.0.1:$port/v1/sys/unseal" || ok=0
  else
    ok=0
  fi
  kill "$pf" 2>/dev/null || true
  wait "$pf" 2>/dev/null || true
  [[ $ok -eq 1 ]] || die "could not unseal $m through 127.0.0.1:$port"
  echo "unseal: key sent to $m"
}

# unseal: as the unseal playbook does for production, without it. Sealed
# members that are initialized (openbao-rh-0 after restore, or a rolled
# member) first; then each uninitialized member joins an unsealed one and is
# unsealed. Every member must then read initialized and unsealed.
phase_unseal() {
  # Tracing would print the key: it stays off from here to the end.
  { set +x; } 2>/dev/null
  # Never exported, so no child (kubectl, curl, python3) sees it: cleared
  # before the first kubectl call, and allexport would export it on read.
  set +a
  unset UNSEAL_KEY
  declare +x UNSEAL_KEY
  require_own_ns
  local m st port=18210 leader="" all
  [[ -t 0 ]] && printf 'OpenBao unseal key (hidden): ' >&2
  IFS= read -r -s UNSEAL_KEY || true
  [[ -t 0 ]] && echo >&2
  [[ "$UNSEAL_KEY" =~ ^[A-Za-z0-9+/]+=*$ ]] || die "that is not an unseal key (base64)"
  for m in "${MEMBERS[@]}"; do
    st=$(seal_state "$m")
    case "$st" in
      "initialized=True sealed=True")
        unseal_member "$m" "$port"
        port=$((port + 1))
        ;;
      "initialized=True sealed=False") echo "unseal: $m is already unsealed" ;;
      "initialized=False sealed=True") ;;
      *) die "$m: status $st; fix it before unsealing" ;;
    esac
  done
  # A member to join: the first one that reads unsealed.
  for _ in $(seq 1 24); do
    for m in "${MEMBERS[@]}"; do
      [[ "$(seal_state "$m")" == "initialized=True sealed=False" ]] && {
        leader="$m"; break 2
      }
    done
    sleep 5
  done
  [[ -n "$leader" ]] || die "no member reads unsealed: was the key right?"
  # retry_join may already have joined a member, which then reads
  # initialized and sealed; one that has not joins the leader explicitly. A
  # refused join (already joining) is reported and the unseal goes ahead.
  for m in "${MEMBERS[@]}"; do
    st=$(seal_state "$m")
    case "$st" in
      "initialized=True sealed=False") continue ;;
      "initialized=False sealed=True")
        kubectl -n "$NS" exec "$m" -c openbao -- bao operator raft join "http://$leader.$RELEASE-internal:8200" ||
          echo "unseal: $m did not take the join to $leader; unsealing it anyway"
        ;;
      "initialized=True sealed=True") ;;
      *) die "$m: status $st; fix it before unsealing" ;;
    esac
    unseal_member "$m" "$port"
    port=$((port + 1))
  done
  UNSEAL_KEY=""
  # Joined members finish unsealing once their Raft state has caught up.
  for _ in $(seq 1 24); do
    all=1
    for m in "${MEMBERS[@]}"; do
      [[ "$(seal_state "$m")" == "initialized=True sealed=False" ]] || all=0
    done
    [[ $all -eq 1 ]] && break
    sleep 5
  done
  member_states
  [[ $all -eq 1 ]] || {
    echo "unseal: FAILED: not every member reads initialized and unsealed"; exit 1
  }
  echo "unseal: all three members unsealed."
}

phase_down() {
  # Every read before any delete, and a failed read stops it: nothing is
  # deleted if the namespace is someone else's or cannot be read.
  local owned=0 found subjects
  found=$(kget namespace "$NS" -o name)
  if [[ -n "$found" ]]; then
    require_own_ns
    owned=1
  fi
  subjects=$(kget clusterrolebinding "$RELEASE-server-binding" \
    -o jsonpath='{range .subjects[*]}{.kind}/{.namespace}/{.name};{end}')
  # Only objects carrying this script's label and named as it names them
  # (openbao-rh-...); each synced Secret goes with the ExternalSecret that
  # owns it. A labelled object of another name is reported, not deleted.
  local in_check in_live obj ns
  in_check=$(kget -n "$CHECK_NS" externalsecret,secretstore,job -l "$LABEL" -o name)
  in_live=$(kget -n "$LIVE_NS" job -l "$LABEL" -o name)
  for ns in "$CHECK_NS" "$LIVE_NS"; do
    while read -r obj; do
      [[ -n "$obj" ]] || continue
      if [[ "${obj#*/}" == "$RELEASE"-* ]]; then
        kubectl -n "$ns" delete "$obj" --ignore-not-found
      else
        echo "down: left $ns/$obj alone: it carries the label but not a name this script gives"
      fi
    done <<<"$([[ "$ns" == "$CHECK_NS" ]] && echo "$in_check" || echo "$in_live")"
  done
  # The chart's one cluster-scoped object, deleted only if its one subject is
  # this release's account in this namespace.
  if [[ "$subjects" == "ServiceAccount/$NS/$RELEASE;" ]]; then
    kubectl delete clusterrolebinding "$RELEASE-server-binding"
  elif [[ -n "$subjects" ]]; then
    echo "down: left clusterrolebinding $RELEASE-server-binding alone: it binds $subjects"
  fi
  if [[ $owned -eq 1 ]]; then kubectl delete namespace "$NS" --wait=true; fi
  echo "down: done."
}

# Every input that reaches a manifest is checked before any phase runs.
tag_ok "$FROM_TAG" || die "FROM_TAG must look like 2.3.1 or 2.3.1@sha256:<digest>"
tag_ok "$CLIENT_TAG" || die "CLIENT_TAG must look like 2.3.1 or 2.3.1@sha256:<digest>"
[[ "$SOURCE" == minio || "$SOURCE" == live ]] || die "SOURCE must be minio or live"
[[ -z "$SNAPSHOT" || "$SNAPSHOT" =~ ^openbao-[0-9]{8}T[0-9]{6}Z\.snap$ ]] ||
  die "SNAPSHOT must be an object name like openbao-20261216T033000Z.snap"

case "${1:-}" in
  up) phase_up ;;
  restore) phase_restore ;;
  checks) phase_checks "${2:-service}" ;;
  roll) phase_roll "${2:-}" "${3:-}" ;;
  unseal) phase_unseal ;;
  status)
    # Exits 0 only when every member is read in full and one is active.
    require_own_ns
    s=$(member_states)
    echo "$s"
    members_healthy "$s" || exit 1
    ;;
  down) phase_down ;;
  *) die "usage: rehearse.sh up|restore|unseal|checks [service|member]|roll <member> <tag>|status|down" ;;
esac
