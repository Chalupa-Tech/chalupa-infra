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
            value: counted
          - name: CHALUPA_RIG_EVAL_DIR
            value: "{{ .Values.storage.mountPath }}/eval"
          - name: CHALUPA_RIG_CACHE
            value: "{{ .Values.storage.mountPath }}/cache"
          - name: CHALUPA_RIG_STATE
            value: "{{ .Values.storage.mountPath }}/state"
          - name: CHALUPA_RIG_FILES
            value: "{{ .Values.storage.mountPath }}/files"
          - name: TMPDIR
            value: /tmp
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
