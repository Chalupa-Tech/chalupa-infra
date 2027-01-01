{{/*
The environment both CronJobs share: telemetry, every message kind's route,
the metrics push, the account's name and re-authorization link, and the
read-only market database.
Called with a dict: Values, and runMode (report, morning or monthly); trial
makes it a trial run (trial-run.yaml), which sends nothing: sending is off, the
webhook is an address nobody listens on, and no message count is pushed.
*/}}
{{- define "go-notify.jobEnv" -}}
env:
  - name: RUN_MODE
    value: {{ .runMode | quote }}
  - name: APP_VERSION
    value: {{ .Values.image.tag | quote }}
  - name: HOST_IP
    valueFrom:
      fieldRef:
        fieldPath: status.hostIP
  - name: OTEL_EXPORTER_OTLP_ENDPOINT
    value: "http://$(HOST_IP):4317"
  - name: NOTIFY_CLOSE_SUMMARY_LEVEL
    value: {{ .Values.notifications.closeSummary.level | quote }}
  - name: NOTIFY_CLOSE_SUMMARY_THREAD_ID
    value: {{ .Values.notifications.closeSummary.threadId | quote }}
  - name: NOTIFY_CLOSE_FAILURE_LEVEL
    value: {{ .Values.notifications.closeFailure.level | quote }}
  - name: NOTIFY_CLOSE_FAILURE_THREAD_ID
    value: {{ .Values.notifications.closeFailure.threadId | quote }}
  - name: NOTIFY_TOKEN_ALERT_LEVEL
    value: {{ .Values.notifications.tokenAlert.level | quote }}
  - name: NOTIFY_TOKEN_ALERT_THREAD_ID
    value: {{ .Values.notifications.tokenAlert.threadId | quote }}
  {{- if .trial }}
  - name: ENABLE_DISCORD_REPORT
    value: "false"
  # env wins over envFrom, where schwab-secrets holds the real one.
  - name: DISCORD_WEBHOOK_URL
    value: "http://127.0.0.1:9/trial-run"
  {{- else }}
  - name: METRICS_PUSH_URL
    value: {{ .Values.metrics.pushUrl | quote }}
  {{- end }}
  - name: SCHWAB_REGISTRATION
    value: {{ .Values.schwab.registration | quote }}
  - name: SCHWAB_AUTH_URL
    value: "https://schwab-auth.chalupatech.com/auth/start"
  - name: NOTIFY_MORNING_LEVEL
    value: {{ .Values.notifications.morning.level | quote }}
  - name: NOTIFY_MORNING_THREAD_ID
    value: {{ .Values.notifications.morning.threadId | quote }}
  - name: NOTIFY_MONTHLY_LEVEL
    value: {{ .Values.notifications.monthly.level | quote }}
  - name: NOTIFY_MONTHLY_THREAD_ID
    value: {{ .Values.notifications.monthly.threadId | quote }}
  - name: NOTIFY_MONTHLY_ENABLED
    value: {{ and .Values.monthly.enabled (not .trial) | quote }}
  - name: NOTIFY_MONTHLY_PAGE_URL
    value: {{ .Values.monthly.pageUrl | quote }}
  {{- if eq .runMode "monthly" }}
  - name: NOTIFY_MONTHLY_MODELS
    value: {{ .Values.monthly.models | quote }}
  # Which months were sent is in NATS (the bucket NOTIFY_MONTHLY).
  - name: NATS_URL
    value: {{ .Values.nats.url | quote }}
  - name: NATS_STREAM_REPLICAS
    value: {{ .Values.nats.streamReplicas | quote }}
  {{- end }}
  # pgx reads the PG* variables, so the password is never part of a URL.
  - name: PGHOST
    value: {{ .Values.database.host | quote }}
  - name: PGPORT
    value: {{ .Values.database.port | quote }}
  - name: PGDATABASE
    value: {{ .Values.database.name | quote }}
  # A job that reads its own view logs in as its own role (dbUser, dbSecret):
  # the monthly job reads monthly_message_v as monthly_report.
  - name: PGUSER
    value: {{ .dbUser | default .Values.database.user | quote }}
  - name: PGSSLMODE
    value: {{ .Values.database.sslMode | quote }}
  # Optional, so a missing Secret still starts the pod: the close summary then
  # sends its failure message, and the other jobs fail to connect.
  - name: PGPASSWORD
    valueFrom:
      secretKeyRef:
        name: {{ .dbSecret | default "notify-db-secrets" }}
        key: password
        optional: true
envFrom:
  - secretRef:
      name: schwab-secrets
{{- end }}
