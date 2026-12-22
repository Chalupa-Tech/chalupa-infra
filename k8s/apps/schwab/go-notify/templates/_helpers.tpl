{{/*
The environment both CronJobs share: telemetry, every message kind's route,
the metrics push, Schwab (the close summary's account call, and market hours
for the holiday skip) and the read-only market database.
Called with a dict: Values, and runMode (report or morning).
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
  - name: METRICS_PUSH_URL
    value: {{ .Values.metrics.pushUrl | quote }}
  - name: SCHWAB_REGISTRATION
    value: {{ .Values.schwab.registration | quote }}
  - name: SCHWAB_AUTH_URL
    value: "https://schwab-auth.chalupatech.com/auth/start"
  - name: VAULT_ADDR
    value: {{ .Values.vault.addr | quote }}
  - name: VAULT_KUBE_ROLE
    value: {{ .Values.vault.kubeRole | quote }}
  - name: VAULT_SECRET_PATH
    value: {{ .Values.vault.secretPath | quote }}
  - name: VAULT_TOKEN_PATH
    value: {{ .Values.vault.tokenPath | quote }}
  - name: NOTIFY_MORNING_LEVEL
    value: {{ .Values.notifications.morning.level | quote }}
  - name: NOTIFY_MORNING_THREAD_ID
    value: {{ .Values.notifications.morning.threadId | quote }}
  - name: NOTIFY_MONTHLY_LEVEL
    value: {{ .Values.notifications.monthly.level | quote }}
  - name: NOTIFY_MONTHLY_THREAD_ID
    value: {{ .Values.notifications.monthly.threadId | quote }}
  - name: NOTIFY_MONTHLY_ENABLED
    value: {{ .Values.monthly.enabled | quote }}
  # pgx reads the PG* variables, so the password is never part of a URL.
  - name: PGHOST
    value: {{ .Values.database.host | quote }}
  - name: PGPORT
    value: {{ .Values.database.port | quote }}
  - name: PGDATABASE
    value: {{ .Values.database.name | quote }}
  # A job that reads its own view logs in as its own role (dbUser, dbSecret):
  # the monthly job reads monthly_report_v (and nyse_closures) as monthly_report.
  - name: PGUSER
    value: {{ .dbUser | default .Values.database.user | quote }}
  - name: PGSSLMODE
    value: {{ .Values.database.sslMode | quote }}
  # Optional: without the Secret the close summary still starts and goes out
  # without its database lines; the morning job then fails to connect.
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
