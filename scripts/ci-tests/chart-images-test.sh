#!/usr/bin/env bash
# Tests scripts/chart-images/check.py against throwaway charts.
#
# Usage: scripts/ci-tests/chart-images-test.sh
# Needs: bash, helm, python3 with PyYAML. Set TMPDIR to a writable dir.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
CHECK="$ROOT/scripts/chart-images/check.py"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/chart-images-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
RELEASE='{{ .Values.image.registry }}/{{ .Values.image.repository }}:{{ .Values.image.tag }}'
VALUES='image:
  registry: gitea.example
  repository: chalupa-tech/svc
  tag: v2.0.0'

# chart <name> <values> <image of the main container> <image of a second one>
chart() {
  local dir="$WORK/$1"
  mkdir -p "$dir/templates"
  printf 'apiVersion: v2\nname: %s\nversion: 0.1.0\n' "$1" >"$dir/Chart.yaml"
  printf '%s\n' "$2" >"$dir/values.yaml"
  cat >"$dir/templates/cronjob.yaml" <<YAML
apiVersion: batch/v1
kind: CronJob
metadata:
  name: x
spec:
  schedule: "* * * * *"
  jobTemplate:
    spec:
      template:
        spec:
          initContainers:
            - name: init
              image: "$4"
          containers:
            - name: main
              image: "$3"
              command: ["/app/other"]
YAML
}

# expect <name> <exit code> <text in the output>
expect() {
  local rc=0
  python3 "$CHECK" "$WORK/$1" >"$WORK/out" 2>&1 || rc=$?
  if [[ $rc -eq $2 ]] && grep -qF -- "$3" "$WORK/out"; then
    PASS=$((PASS + 1))
    echo "ok   $1"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL $1 (exit $rc)"
    sed 's/^/       /' "$WORK/out"
  fi
}

chart same-image "$VALUES" "$RELEASE" "$RELEASE"
expect same-image 0 "ok "
chart third-party "$VALUES" "$RELEASE" "postgres:16-alpine"
expect third-party 0 "ok "
chart second-repository "$VALUES" "$RELEASE" "gitea.example/chalupa-tech/svc-watcher:v2.0.0"
expect second-repository 1 "still runs gitea.example/chalupa-tech/svc-watcher:v2.0.0"
chart pinned-tag "$VALUES" "$RELEASE" "gitea.example/chalupa-tech/svc:v1.0.0"
expect pinned-tag 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0"
chart pinned-to-current "$VALUES" "$RELEASE" "gitea.example/chalupa-tech/svc:v2.0.0"
expect pinned-to-current 1 "still runs gitea.example/chalupa-tech/svc:v2.0.0"
chart no-registry "$VALUES" "$RELEASE" "chalupa-tech/other:v1"
expect no-registry 1 "runs chalupa-tech/other:v1"
chart no-release-values "other: 1" "gitea.example/chalupa-tech/svc:v1" "postgres:16-alpine"
expect no-release-values 1 "does not set image.registry"
chart third-party-scalar-image "image: postgres" "postgres:16-alpine" "postgres:16-alpine"
expect third-party-scalar-image 0 "ok "
chart third-party-no-values "" "postgres:16-alpine" "postgres:16-alpine"
rm "$WORK/third-party-no-values/values.yaml"
expect third-party-no-values 0 "ok "
chart own-no-values "" "chalupa-tech/svc:v1" "postgres:16-alpine"
rm "$WORK/own-no-values/values.yaml"
expect own-no-values 1 "does not set image.registry"
chart deeper-indent 'image:
    registry: gitea.example
    repository: chalupa-tech/svc
    tag: v2.0.0' "$RELEASE" "postgres:16-alpine"
expect deeper-indent 1 "does not move image.tag"
chart version-gated "$VALUES" "$RELEASE" \
  '{{ if semverCompare ">=1.0.0" .Values.image.tag }}gitea.example/chalupa-tech/svc:v2.0.0{{ else }}postgres:16{{ end }}'
expect version-gated 1 "still runs gitea.example/chalupa-tech/svc:v2.0.0"
chart operator-image "$VALUES" "$RELEASE" "postgres:16-alpine"
printf 'apiVersion: postgresql.cnpg.io/v1\nkind: Cluster\nmetadata:\n  name: db\nspec:\n  imageName: gitea.example/chalupa-tech/db:v1\n' \
  >"$WORK/operator-image/templates/cluster.yaml"
expect operator-image 1 "still runs gitea.example/chalupa-tech/db:v1"
DIGEST=sha256:3158c227ab91654bdb9470473ca79901090cb5cd01036993cd88f01dbf34cac5
chart base-image-pinned "other: 1" "gitea.example/chalupa-tech/cnpg-timescaledb:16.16-ts2.32.3-bookworm@$DIGEST" "postgres:16-alpine"
expect base-image-pinned 0 "ok "
chart base-image-beside-release "$VALUES" "$RELEASE" "gitea.example/chalupa-tech/cnpg-timescaledb:16.16-ts2.32.3-bookworm@$DIGEST"
expect base-image-beside-release 0 "ok "
chart base-image-unpinned "other: 1" "gitea.example/chalupa-tech/cnpg-timescaledb:16.16-ts2.32.3-bookworm" "postgres:16-alpine"
expect base-image-unpinned 1 "must be pinned by digest"
chart not-base-pinned "$VALUES" "$RELEASE" "gitea.example/chalupa-tech/svc-watcher:v2.0.0@$DIGEST"
expect not-base-pinned 1 "still runs gitea.example/chalupa-tech/svc-watcher:v2.0.0@$DIGEST"
# The live ranking's CronJobs, and those alone, may stay on monthly.version (platform phase 208). The chart is
# known by its place, so these run a copy of the check in a tree of their own.
mkdir -p "$WORK/tree/scripts/chart-images" "$WORK/tree/base-images" "$WORK/tree/k8s/apps"
cp "$CHECK" "$WORK/tree/scripts/chart-images/check.py"
LIVE='gitea.example/chalupa-tech/svc:{{ .Values.monthly.version }}'
HELD_VALUES="$VALUES
monthly:
  version: v1.0.0
  plan: 0123456789abcdef
imageFetch:
  nodes: [dpi1]"
# held <case> <chart's folder under k8s/apps> <CronJob name> <image> <exit code> <text in the output>
held() {
  local dir="tree/k8s/apps/$2"
  rm -rf "${WORK:?}/$dir"
  chart "$dir" "$HELD_VALUES" "$4" "postgres:16-alpine"
  sed -i.bak "s/^name: .*/name: ranking-rig/" "$WORK/$dir/Chart.yaml"
  sed -i.bak "s/^  name: x$/  name: $3/" "$WORK/$dir/templates/cronjob.yaml"
  rm "$WORK/$dir/templates/cronjob.yaml.bak"
  echo "case $1"
  CHECK="$WORK/tree/scripts/chart-images/check.py" expect "$dir" "$5" "$6"
}
held live-ranking ranking-rig rig-monthly "$LIVE" 0 "ok "
held live-fetch ranking-rig rig-image-fetch-dpi1 "$LIVE" 0 "ok "
held fetch-on-no-node ranking-rig rig-image-fetch-dpi9 "$LIVE" 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0"
held live-rehearsal ranking-rig rig-rehearse-0123456789ab "$LIVE" 0 "ok "
held another-plans-rehearsal ranking-rig rig-rehearse-ba9876543210 "$LIVE" 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0"
held live-pinned-unasked ranking-rig rig-monthly "$LIVE@$DIGEST" 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0@$DIGEST"
held other-job ranking-rig rig-task "$LIVE" 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0"
held same-name-elsewhere copy rig-monthly "$LIVE" 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0"
held other-version ranking-rig rig-monthly "gitea.example/chalupa-tech/svc:v0.9.0" 1 "still runs gitea.example/chalupa-tech/svc:v0.9.0"
# With monthly.digest set, that image and no other: a tag can be moved after the rehearsal (data-estate phase 30).
HELD_VALUES="${HELD_VALUES/version: v1.0.0/version: v1.0.0
  digest: $DIGEST}"
held live-pinned ranking-rig rig-monthly "$LIVE@$DIGEST" 0 "ok "
held live-rehearsal-pinned ranking-rig rig-rehearse-0123456789ab "$LIVE@$DIGEST" 0 "ok "
held live-not-pinned ranking-rig rig-monthly "$LIVE" 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0"
held other-job-pinned ranking-rig rig-task "$LIVE@$DIGEST" 1 "still runs gitea.example/chalupa-tech/svc:v1.0.0@$DIGEST"
chart broken "$VALUES" '{{ required "boom" .Values.absent }}' "$RELEASE"
expect broken 1 "helm template failed"

echo "passed=$PASS failed=$FAIL"
[[ $FAIL -eq 0 ]]
