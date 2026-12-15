{{- define "sharadar.labels" -}}
app.kubernetes.io/name: sharadar
app.kubernetes.io/part-of: sharadar
{{- end }}

{{/*
The Job every template runs: run.sh with one mode. Arguments: root (the chart
context), mode (run.sh's), deadline (seconds), key (true for the one mode that
downloads). One attempt: a retried pod would be a second run of a download.
SHARADAR_REPULL is never set here: left set, every retry would download p2 again.
*/}}
{{- define "sharadar.jobSpec" -}}
{{- $v := .root.Values -}}
backoffLimit: 0
ttlSecondsAfterFinished: {{ $v.job.ttlSecondsAfterFinished }}
activeDeadlineSeconds: {{ .deadline }}
template:
  metadata:
    labels:
      {{- include "sharadar.labels" .root | nindent 6 }}
      sharadar/mode: {{ .mode }}
  spec:
    restartPolicy: Never
    serviceAccountName: sharadar
    automountServiceAccountToken: false
    enableServiceLinks: false
    nodeSelector:
      {{- toYaml $v.nodeSelector | nindent 6 }}
    securityContext:
      runAsNonRoot: true
      runAsUser: 10001
      runAsGroup: 10001
      fsGroup: 10001
      fsGroupChangePolicy: OnRootMismatch
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: sharadar
        image: "{{ $v.image.registry }}/{{ $v.image.repository }}:{{ $v.image.tag }}"
        imagePullPolicy: IfNotPresent
        command: ["bash", "/app/scripts/sharadar_checks/run.sh"]
        args: [{{ .mode | quote }}]
        env:
          - name: JOB_NAME
            valueFrom:
              fieldRef:
                fieldPath: metadata.labels['batch.kubernetes.io/job-name']
          - name: SHARADAR_DATA_DIR
            value: {{ $v.storage.mountPath | quote }}
          # A directory per Job: a rerun never writes over an earlier run's results.
          - name: SHARADAR_RESULTS_DIR
            value: "{{ $v.storage.mountPath }}/results/$(JOB_NAME)"
          # The results files and step logs (counts, hashes, verdicts) go to the Job's log.
          - name: SHARADAR_PRINT_RESULTS
            value: "1"
          - name: SHARADAR_DISK_MARGIN_GB
            value: {{ $v.diskMarginGb | quote }}
          - name: TMPDIR
            value: /tmp
          {{- if .key }}
          - name: SHARADAR_API_KEY
            valueFrom:
              secretKeyRef:
                name: sharadar-api
                key: SHARADAR_API_KEY
          {{- end }}
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          {{- toYaml $v.resources | nindent 10 }}
        volumeMounts:
          - name: data
            mountPath: {{ $v.storage.mountPath }}
          - name: tmp
            mountPath: /tmp
    volumes:
      - name: data
        persistentVolumeClaim:
          claimName: sharadar-data
      - name: tmp
        emptyDir:
          sizeLimit: {{ $v.tmpSizeLimit }}
{{- end }}
