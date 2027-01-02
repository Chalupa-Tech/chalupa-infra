{{/*
The pod every rig Job runs, from rig-task (each on-demand Job, through the
wrapper) or the monthly CronJob. The wrapper requires one container named
`rig`, and drops the persistentVolumeClaim volume and its mount for the tests
Job, which needs no storage.
*/}}
{{- define "ranking-rig.labels" -}}
app.kubernetes.io/name: ranking-rig
app.kubernetes.io/part-of: ranking-rig
{{- end }}

{{/* The chain in use. Empty and -2 are the closed counted chains' directories (values.yaml). */}}
{{- define "ranking-rig.chainSuffix" -}}
{{- $suffix := .Values.storage.chainSuffix | toString }}
{{- if not (regexMatch "^-([3-9]|[1-9][0-9]+)$" $suffix) }}
{{- fail (printf "storage.chainSuffix is -3, -4, ..., not %q: nothing else names a chain in use; no suffix and -2 are the closed counted chains" $suffix) }}
{{- end }}
{{- $suffix -}}
{{- end }}

{{/* The ledger's role. Another word would reach the rig, which refuses it in every Job. */}}
{{- define "ranking-rig.ledger" -}}
{{- $ledger := .Values.ledger | toString }}
{{- if not (has $ledger (list "counted" "uncounted")) }}
{{- fail (printf "ledger is counted or uncounted, not %q" $ledger) }}
{{- end }}
{{- $ledger -}}
{{- end }}

{{/* The rig's version that records the month (values.yaml, monthly.version). Left out, a release would
move the live ranking again without a word, so it is asked for. */}}
{{- define "ranking-rig.monthlyVersion" -}}
{{- $version := .Values.monthly.version | toString }}
{{- if not (regexMatch "^v[0-9]+\\.[0-9]+\\.[0-9]+$" $version) }}
{{- fail (printf "monthly.version is the release that records the month, vX.Y.Z, not %q" $version) }}
{{- end }}
{{- /* Raise it with each release that changes a coming month's models (books_from in the rig's production.yaml).
Asked for while rig-monthly is suspended too: a person starts the month's Job from it. */}}
{{- if semverCompare "<0.26.0-0" $version }}
{{- fail (printf "monthly.version %s has no list of models for February 2027 and would record the month with the old one: v0.26.0 or later" $version) }}
{{- end }}
{{- $version -}}
{{- end }}

{{/* The image that records the month: by its digest once a plan is approved, since a tag can be moved to another image
after its rehearsal. The rig compares this whole text with the one in the plan (RIG_IMAGE). */}}
{{- define "ranking-rig.monthlyImage" -}}
{{- $version := include "ranking-rig.monthlyVersion" . }}
{{- $plan := .Values.monthly.plan | default "" | toString }}
{{- $digest := .Values.monthly.digest | default "" | toString }}
{{- if or $plan $digest }}
{{- if not (and (regexMatch "^[0-9a-f]{64}$" $plan) (regexMatch "^sha256:[0-9a-f]{64}$" $digest)) }}
{{- fail (printf "monthly.plan (the plan's sha256, 64 characters) and monthly.digest (sha256:...) are set together, not %q and %q" $plan $digest) }}
{{- end }}
{{- if semverCompare "<0.29.0-0" $version }}
{{- fail (printf "monthly.plan needs rig v0.29.0 or later, the first that records by a plan, not %s: an older one would record by its own list and never say so" $version) }}
{{- end }}
{{- end }}
{{- printf "%s/%s:%s" .Values.image.registry .Values.image.repository $version }}{{ if $digest }}@{{ $digest }}{{ end }}
{{- end }}

{{/* The pod that works by the approved plan, to record (rig-monthly) or to rehearse (rig-rehearse): jobSpec on the
plan's image, told which plan. Both keep their storage in /tmp, so neither waits for the rig's volume, which another Job
may hold on another node. */}}
{{- define "ranking-rig.planSpec" -}}
{{- $spec := include "ranking-rig.jobSpec" (include "ranking-rig.monthlyContext" . | fromYaml) | fromYaml }}
{{- $pod := $spec.template.spec }}
{{- $rig := index $pod.containers 0 }}
{{- $image := include "ranking-rig.monthlyImage" . }}
{{- $_ := set $rig "image" $image }}
{{- $_ := set $rig "env" (concat $rig.env (list (dict "name" "RIG_PLAN" "value" .Values.monthly.plan) (dict "name" "RIG_IMAGE" "value" $image))) }}
{{- $mounts := list }}
{{- range $rig.volumeMounts }}{{ if ne .name "data" }}{{ $mounts = append $mounts . }}{{ end }}{{ end }}
{{- $_ := set $rig "volumeMounts" $mounts }}
{{- $volumes := list }}
{{- range $pod.volumes }}{{ if ne .name "data" }}{{ $volumes = append $volumes . }}{{ end }}{{ end }}
{{- $_ := set $pod "volumes" $volumes }}
{{- toYaml $spec }}
{{- end }}

{{/* The values with monthly.version as the image's tag: what jobSpec asks of a version, it asks of that one.
PGHOST stays on the primary (platform phase 144a): the month's record reads it, and so asks nothing of that
version for the replica. */}}
{{- define "ranking-rig.monthlyContext" -}}
{{- $image := set (deepCopy .Values.image) "tag" (include "ranking-rig.monthlyVersion" .) }}
{{- $database := set (deepCopy .Values.database) "host" .Values.database.writeHost }}
{{- dict "Values" (set (set (deepCopy .Values) "image" $image) "database" $database) | toYaml }}
{{- end }}

{{- define "ranking-rig.jobSpec" -}}
# One submission, one attempt: a retried pod would be a second run of the
# same trial (or a second deletion) under a new run id.
backoffLimit: 0
ttlSecondsAfterFinished: {{ .Values.job.ttlSecondsAfterFinished }}
activeDeadlineSeconds: {{ .Values.job.activeDeadlineSeconds }}
template:
  metadata:
    labels:
      {{- include "ranking-rig.labels" . | nindent 6 }}
  spec:
    restartPolicy: Never
    serviceAccountName: ranking-rig
    automountServiceAccountToken: false
    enableServiceLinks: false
    nodeSelector:
      {{- toYaml .Values.nodeSelector | nindent 6 }}
    # Rig pods prefer the node other rig pods are on: the ReadWriteOnce volume
    # attaches to one node, and a pod elsewhere waits on the attach until the
    # other pod ends. Preferred, not required: a finished pod kept on a
    # cordoned node must not stop the next Job from scheduling anywhere.
    affinity:
      podAffinity:
        preferredDuringSchedulingIgnoredDuringExecution:
          - weight: 100
            podAffinityTerm:
              labelSelector:
                matchLabels:
                  app.kubernetes.io/part-of: ranking-rig
              topologyKey: kubernetes.io/hostname
    securityContext:
      runAsNonRoot: true
      runAsUser: 10001
      runAsGroup: 10001
      # The volume's root is group-writable for the rig's user, so
      # `rig init-ledger` can create the four roots under it.
      fsGroup: 10001
      fsGroupChangePolicy: OnRootMismatch
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: rig
        image: "{{ .Values.image.registry }}/{{ .Values.image.repository }}:{{ .Values.image.tag }}"
        imagePullPolicy: IfNotPresent
        env:
          - name: CHALUPA_RIG_LEDGER
            value: {{ include "ranking-rig.ledger" . }}
          - name: CHALUPA_RIG_EVAL_DIR
            value: "{{ .Values.storage.mountPath }}/eval{{ include "ranking-rig.chainSuffix" . }}"
          - name: CHALUPA_RIG_CACHE
            value: "{{ .Values.storage.mountPath }}/cache{{ include "ranking-rig.chainSuffix" . }}"
          - name: CHALUPA_RIG_STATE
            value: "{{ .Values.storage.mountPath }}/state{{ include "ranking-rig.chainSuffix" . }}"
          - name: CHALUPA_RIG_FILES
            value: "{{ .Values.storage.mountPath }}/files{{ include "ranking-rig.chainSuffix" . }}"
          - name: TMPDIR
            value: /tmp
          # The database backend (rig/dbbackend.py) reads libpq's PG* variables,
          # so the password is never part of a URL. Optional: a Job that reads
          # no database dataset still starts when the secret is missing.
          {{- if not (regexMatch (printf "^%s(-rw)?\\." .Values.database.cluster) (toString .Values.database.writeHost)) }}
          {{- fail (printf "database.writeHost is the primary's service (the cluster's name or its -rw), not %q" (toString .Values.database.writeHost)) }}
          {{- end }}
          {{- if and (ne .Values.database.host .Values.database.writeHost) (not (semverCompare ">=0.27.0" .Values.image.tag)) }}
          {{- fail (printf "database.host is not database.writeHost: rig %s writes where PGHOST says and waits for no replica, so it needs v0.27.0 (platform phase 144a)" .Values.image.tag) }}
          {{- end }}
          - name: PGHOST
            value: {{ .Values.database.host | quote }}
          - name: RIG_WRITE_PGHOST
            value: {{ .Values.database.writeHost | quote }}
          - name: PGPORT
            value: {{ .Values.database.port | quote }}
          - name: PGDATABASE
            value: {{ .Values.database.name | quote }}
          - name: PGUSER
            value: {{ .Values.database.user | quote }}
          - name: PGSSLMODE
            value: {{ .Values.database.sslMode | quote }}
          - name: PGCONNECT_TIMEOUT
            value: "10"
          - name: PGPASSWORD
            valueFrom:
              secretKeyRef:
                name: rig-reader-db
                key: password
                optional: true
          # The forward log's writer (rig/forwardlog.py): a second login, used
          # only by the commands that write the log. Optional, as above.
          - name: RIG_LOG_PGUSER
            value: {{ .Values.database.writer.user | quote }}
          - name: RIG_LOG_PGPASSWORD
            valueFrom:
              secretKeyRef:
                name: forward-log-writer-db
                key: password
                optional: true
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          {{- toYaml .Values.resources | nindent 10 }}
        volumeMounts:
          - name: data
            mountPath: {{ .Values.storage.mountPath }}
          - name: tmp
            mountPath: /tmp
    volumes:
      - name: data
        persistentVolumeClaim:
          claimName: ranking-rig-data
      - name: tmp
        emptyDir:
          sizeLimit: {{ .Values.tmpSizeLimit }}
{{- end }}
