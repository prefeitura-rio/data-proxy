
{{- /* Keep workers behind the successful database jobs of this Helm revision. Old successful jobs cannot release a new worker. */ -}}
{{- define "data-proxy.waitForDatabaseJobs" -}}
- name: wait-for-database-jobs
  image: {{ .Values.jobs.image | quote }}
  {{- include "data-proxy.containerSecurity" (dict "root" . "component" "jobs") | nindent 2 }}
  imagePullPolicy: {{ .Values.sync.imagePullPolicy }}
  command:
    - sh
    - -ec
    - |
      for job in {{ include "data-proxy.fullname" . }}-migrate-db-{{ .Release.Revision }} {{ include "data-proxy.fullname" . }}-provision-{{ .Release.Revision }}; do
        kubectl --namespace {{ .Release.Namespace | quote }} wait --for=create --timeout=15m "job/$job"
        kubectl --namespace {{ .Release.Namespace | quote }} wait --for=condition=complete --timeout=15m "job/$job"
      done
{{- end }}

{{- /* Return the environment of the sync engine: the database, Redis, S3 and DuckLake settings, and the Google credentials. */ -}}
{{- define "data-proxy.appEnv" -}}
- name: PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "data-proxy.dbSecretName" . }}
      key: password
- name: PG_DATABASE_URL
  value: {{ include "data-proxy.appPgDsn" . | quote }}
{{ include "data-proxy.redisConfigEnv" . }}
{{ include "data-proxy.s3Env" . }}
- name: S3_SCRATCH_PREFIX
  value: {{ .Values.s3.scratchPrefix | quote }}
{{- if and .Values.console.enabled .Values.console.storage.perSchemaIdentities }}
- name: S3_IDENTITIES
  value: "true"
{{- end }}
- name: DUCKLAKE_CATALOG_PATH
  value: {{ .Values.ducklake.catalogPath | quote }}
- name: DUCKLAKE_TARGET_FILE_SIZE
  value: {{ .Values.ducklake.targetFileSize | quote }}
- name: DUCKLAKE_SNAPSHOT_EXPIRATION
  value: {{ .Values.ducklake.snapshotExpiration | quote }}
- name: DUCKLAKE_MAX_SNAPSHOTS
  value: {{ .Values.ducklake.maxSnapshots | quote }}
- name: DUCKLAKE_MAX_COMPACTED_FILES
  value: {{ .Values.ducklake.maxCompactedFiles | quote }}
- name: DUCKLAKE_REWRITE_DELETE_THRESHOLD
  value: {{ .Values.ducklake.rewriteDeleteThreshold | quote }}
- name: PROXY_CACHE_REDIS_DB
  value: {{ .Values.proxy.cacheRedisDb | quote }}
- name: DUMP_QUEUE_MAX_ATTEMPTS
  value: {{ .Values.sync.dumpStepMaxAttempts | quote }}
- name: DUMP_QUEUE_RATE_LIMIT
  value: {{ .Values.sync.dumpQueueRateLimit | quote }}
- name: SYNC_STEP_MAX_ATTEMPTS
  value: {{ .Values.sync.stepMaxAttempts | quote }}
- name: SYNC_RUN_TIMEOUT_SECONDS
  value: {{ .Values.sync.workflowTimeoutSeconds | quote }}
- name: DBOS_SYSTEM_DATABASE_URL
  value: {{ include "data-proxy.dbosSystemDatabaseUrl" . | quote }}
- name: DBOS_APPLICATION_NAME
  value: {{ .Values.sync.dbos.applicationName | quote }}
- name: DBOS_APPLICATION_VERSION
  value: {{ .Values.sync.dbos.applicationVersion | quote }}
- name: DBOS_SYSTEM_SCHEMA
  value: {{ .Values.sync.dbos.systemSchema | quote }}
- name: OTLP_LOGS_ENDPOINT
  value: {{ .Values.observability.otlpLogsEndpoint | quote }}
- name: OTLP_TRACES_ENDPOINT
  value: {{ .Values.observability.otlpTracesEndpoint | quote }}
- name: OTLP_METRICS_ENDPOINT
  value: {{ .Values.observability.otlpMetricsEndpoint | quote }}
- name: SYNC_SCHEDULE
  value: {{ .Values.sync.schedule | quote }}
- name: DUMP_QUEUE_WORKER_CONCURRENCY
  value: {{ .Values.sync.dumpQueueWorkerConcurrency | quote }}
- name: DUCKDB_MEMORY_LIMIT
  value: {{ .Values.sync.duckdb.memoryLimit | quote }}
- name: DUCKDB_THREADS
  value: {{ .Values.sync.duckdb.threads | quote }}
- name: DUCKDB_TEMP_DIRECTORY
  value: {{ .Values.sync.duckdb.tempDirectory | quote }}
- name: SYNC_QUEUE_CONCURRENCY
  value: {{ .Values.sync.queueConcurrency | quote }}
- name: DUMP_BATCH_BYTES
  value: {{ .Values.sync.dumpBatchBytes | int64 | quote }}
- name: AUTH_ANON_ROLE
  value: {{ .Values.auth.anonRole | quote }}
- name: AUTH_USER_ROLE
  value: {{ .Values.auth.userRole | quote }}
- name: KUBERNETES_NAMESPACE
  value: {{ .Release.Namespace | quote }}
{{- if .Values.gcp.existingSecret }}
- name: GOOGLE_APPLICATION_CREDENTIALS
  value: {{ .Values.gcp.mountPath | quote }}
{{- end }}
{{- end }}

{{- /* Return the volume of the sync configuration ConfigMap. */ -}}
{{- define "data-proxy.syncConfigVolume" -}}
- name: sync-config
  configMap:
    name: {{ include "data-proxy.fullname" . }}-sync
{{- end }}

{{- /* Return the read-only mount of the sync configuration at `/config`. */ -}}
{{- define "data-proxy.syncConfigVolumeMount" -}}
- name: sync-config
  mountPath: /config
  readOnly: true
{{- end }}

{{- /* Return one container of the `provision` Job. It takes `root`, `name`, `script` and `all`, which is true for the Job of a Helm revision. */ -}}
{{- define "data-proxy.provisionContainer" -}}
{{- $root := .root -}}
- name: {{ .name }}
  image: {{ $root.Values.jobs.image | quote }}
  {{- include "data-proxy.containerSecurity" (dict "root" $root "component" "jobs") | nindent 2 }}
  imagePullPolicy: {{ $root.Values.sync.imagePullPolicy }}
  command: [nu, {{ printf "/scripts/%s" .script }}]
  workingDir: /scripts
  env:
    - name: PASSWORD
      valueFrom:
        secretKeyRef:
          name: {{ include "data-proxy.dbSecretName" $root }}
          key: password
    - name: PG_DATABASE_URL
      value: {{ include "data-proxy.appPgDsn" $root | quote }}
    - name: AUTH_USER_ROLE
      value: {{ $root.Values.auth.userRole | quote }}
    - name: AUTH_SERVING_ROLE
      value: {{ $root.Values.auth.servingRole | quote }}
    - name: AUTH_SIGNER_ROLE
      value: {{ $root.Values.auth.signerRole | quote }}
    - name: PGUSER
      value: {{ $root.Values.cnpg.db.user | quote }}
    - name: AUTH_ANON_ROLE
      value: {{ $root.Values.auth.anonRole | quote }}
    - name: PGPASSWORD
      valueFrom:
        secretKeyRef:
          name: {{ include "data-proxy.dbSecretName" $root }}
          key: password
    - name: DUCKDB_PASSWORD
      valueFrom:
        secretKeyRef:
          name: {{ include "data-proxy.duckdbSecretName" $root }}
          key: password
    - name: DUCKLAKE_ADMIN_URL
      value: {{ printf "postgresql://%s@%s-rw:5432/ducklake" $root.Values.cnpg.db.user (include "data-proxy.fullname" $root) | quote }}
    - name: DUCKLAKE_CATALOG_PATH
      value: {{ $root.Values.ducklake.catalogPath | quote }}
    - name: S3_BUCKET
      value: {{ $root.Values.s3.bucket | quote }}
    - name: S3_ENDPOINT
      value: {{ include "data-proxy.s3Endpoint" $root | quote }}
    - name: S3_USE_SSL
      value: {{ $root.Values.s3.useSsl | quote }}
    - name: AWS_ACCESS_KEY_ID
      valueFrom:
        secretKeyRef:
          name: {{ include "data-proxy.s3SecretName" $root }}
          key: S3_ACCESS_KEY
    - name: AWS_SECRET_ACCESS_KEY
      valueFrom:
        secretKeyRef:
          name: {{ include "data-proxy.s3SecretName" $root }}
          key: S3_SECRET_KEY
    {{- if $root.Values.gcp.existingSecret }}
    - name: GOOGLE_APPLICATION_CREDENTIALS
      value: {{ $root.Values.gcp.mountPath | quote }}
    {{- end }}
    - name: SYNC_CONFIG_PATH
      value: /config/sync.json
    {{- if .all }}
    - name: PROVISION_ALL
      value: "true"
    {{- end }}
  volumeMounts:
    - name: scripts
      mountPath: /scripts
      readOnly: true
    {{- include "data-proxy.syncConfigVolumeMount" $root | nindent 4 }}
    {{- include "data-proxy.gcpVolumeMount" $root | nindent 4 }}
    {{- include "data-proxy.trustedCaMount" $root | nindent 4 }}
{{- end }}

{{- /* Return the pod spec of the `provision` Job. It waits for the configuration, and then makes the database match it. The Job of a revision also writes the DuckDB secrets and imports the values file first. It takes `root` and `all`. */ -}}
{{- define "data-proxy.provisionPodSpec" -}}
{{- $root := .root -}}
restartPolicy: OnFailure
automountServiceAccountToken: false
{{- include "data-proxy.podSecurity" $root | nindent 0 }}
initContainers:
  - name: wait-for-migrations
    image: {{ $root.Values.jobs.image | quote }}
    {{- include "data-proxy.containerSecurity" (dict "root" $root "component" "jobs") | nindent 4 }}
    imagePullPolicy: {{ $root.Values.sync.imagePullPolicy }}
    command: [nu, /scripts/wait.nu, sql]
    workingDir: /scripts
    env:
      - name: PROBE_NAME
        value: the migrations of the application database and the rules
      - name: PROBE
        value: {{ printf "SELECT has_function_privilege(%s, 'config.current(jsonb)', 'EXECUTE') AND to_regprocedure('schemas.add(text,text)') IS NOT NULL AND EXISTS (SELECT FROM rbac.roles)" (squote $root.Values.auth.anonRole) | quote }}
      {{- include "data-proxy.pgEnv" $root | nindent 6 }}
    volumeMounts:
      - name: scripts
        mountPath: /scripts
        readOnly: true
  - name: wait-for-catalog
    image: {{ $root.Values.jobs.image | quote }}
    {{- include "data-proxy.containerSecurity" (dict "root" $root "component" "jobs") | nindent 4 }}
    imagePullPolicy: {{ $root.Values.sync.imagePullPolicy }}
    command: [nu, /scripts/wait.nu, sql]
    workingDir: /scripts
    env:
      - name: PROBE_NAME
        value: the migrations of the catalog database
      - name: PROBE
        value: "SELECT to_regprocedure('provision.create_reader(text,text,text)') IS NOT NULL"
      - name: PROBE_URL
        value: {{ printf "postgresql://%s@%s-rw:5432/ducklake" $root.Values.cnpg.db.user (include "data-proxy.fullname" $root) | quote }}
      {{- include "data-proxy.pgEnv" $root | nindent 6 }}
    volumeMounts:
      - name: scripts
        mountPath: /scripts
        readOnly: true
  {{- include "data-proxy.s3WaitInitContainer" $root | nindent 2 }}
  {{- if .all }}
  {{- include "data-proxy.provisionContainer" (dict "root" $root "name" "configure-ducklake" "script" "configure-ducklake.nu" "all" .all) | nindent 2 }}
  {{- include "data-proxy.provisionContainer" (dict "root" $root "name" "import-config" "script" "import-config.nu" "all" .all) | nindent 2 }}
  {{- end }}
containers:
  {{- include "data-proxy.provisionContainer" (dict "root" $root "name" "provision" "script" "provision.nu" "all" .all) | nindent 2 }}
volumes:
  {{- include "data-proxy.s3BootstrapVolume" $root | nindent 2 }}
  - name: scripts
    configMap:
      name: {{ include "data-proxy.fullname" $root }}-db-scripts
      defaultMode: 0555
  {{- include "data-proxy.syncConfigVolume" $root | nindent 2 }}
  {{- include "data-proxy.gcpVolume" $root | nindent 2 }}
  {{- include "data-proxy.trustedCaVolume" $root | nindent 2 }}
{{- end }}

{{- /* Return a Job that runs once for each Helm revision. It takes `root`, `name` and `podSpec`. */ -}}
{{- define "data-proxy.revisionJob" -}}
apiVersion: batch/v1
kind: Job
metadata:
  name: {{ include "data-proxy.fullname" .root }}-{{ .name }}-{{ .root.Release.Revision }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "data-proxy.labels" .root | nindent 4 }}
    app.kubernetes.io/component: {{ .name }}
spec:
  backoffLimit: 3
  template:
    metadata:
      labels:
        {{- include "data-proxy.selectorLabels" .root | nindent 8 }}
        app.kubernetes.io/component: {{ .name }}
    spec:
      {{- .podSpec | nindent 6 }}
{{- end }}

{{- /* Return a suspended CronJob that holds a Job template, so that a Job starts from it on demand. It takes `root`, `name`, `deadline` and `podSpec`. */ -}}
{{- define "data-proxy.templateCronJob" -}}
apiVersion: batch/v1
kind: CronJob
metadata:
  name: {{ include "data-proxy.fullname" .root }}-{{ .name }}
  namespace: {{ .root.Release.Namespace }}
  labels:
    {{- include "data-proxy.labels" .root | nindent 4 }}
    app.kubernetes.io/component: {{ .name }}-template
spec:
  suspend: true
  schedule: "0 0 1 1 *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: {{ .deadline }}
      ttlSecondsAfterFinished: 300
      template:
        metadata:
          labels:
            {{- include "data-proxy.selectorLabels" .root | nindent 12 }}
            app.kubernetes.io/component: {{ .name }}-template
        spec:
          {{- .podSpec | nindent 10 }}
{{- end }}
