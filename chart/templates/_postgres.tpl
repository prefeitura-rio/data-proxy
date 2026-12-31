
{{- /* Return the name of the CNPG Secret of the `ops` login. */ -}}
{{- define "data-proxy.dbSecretName" -}}
{{- include "data-proxy.fullname" . }}-cnpg-ops
{{- end }}

{{- /* Return the name of the Secret of the signer login of the console. */ -}}
{{- define "data-proxy.signerSecretName" -}}
{{- printf "%s-signer" (include "data-proxy.fullname" .) }}
{{- end }}

{{- /* Return the name of the CNPG Secret of the serving login. */ -}}
{{- define "data-proxy.servingSecretName" -}}
{{- printf "%s-cnpg-%s" (include "data-proxy.fullname" .) .Values.auth.servingRole }}
{{- end }}

{{- /* Return the `PG*` variables that point `psql` at the primary as the `ops` login. */ -}}
{{- define "data-proxy.pgEnv" -}}
- name: PGHOST
  value: {{ printf "%s-rw" (include "data-proxy.fullname" .) | quote }}
- name: PGPORT
  value: "5432"
- name: PGDATABASE
  value: {{ .Values.cnpg.db.name | quote }}
- name: PGUSER
  value: {{ .Values.cnpg.db.user | quote }}
- name: PGPASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "data-proxy.dbSecretName" . }}
      key: password
{{- end }}

{{- /*
PostgREST sends its queries to PgDog. Its listener needs a read-write session, which PgDog does not give,
so libpq moves on to the second host, the primary.
*/ -}}
{{- define "data-proxy.postgrestDsn" -}}
{{- $role := .Values.auth.servingRole -}}
{{- $db := .Values.cnpg.db.name -}}
{{- $cluster := include "data-proxy.fullname" . -}}
postgres://{{ $role }}:$(PGRST_PASSWORD)@{{ $cluster }}-pgdog:6432,{{ $cluster }}-rw:5432/{{ $db }}
{{- end }}

{{- /* Return the connection string of the application database on the primary. The pod sets `PASSWORD`. */ -}}
{{- define "data-proxy.appPgDsn" -}}
{{- $user := .Values.cnpg.db.user -}}
{{- $db   := .Values.cnpg.db.name -}}
{{- $cluster := include "data-proxy.fullname" . -}}
postgresql://{{ $user }}:$(PASSWORD)@{{ $cluster }}-rw:5432/{{ $db }}
{{- end }}

{{- /* Return the name of the CNPG cluster that stores the DBOS state. */ -}}
{{- define "data-proxy.dbosClusterName" -}}
{{- include "data-proxy.fullname" . -}}
{{- end }}

{{- /* Return the connection URL of the DBOS system database, with the full name of the primary service. */ -}}
{{- define "data-proxy.dbosSystemDatabaseUrl" -}}
{{- $user := .Values.cnpg.db.user -}}
{{- $db   := .Values.cnpg.db.name -}}
{{- $cluster := include "data-proxy.dbosClusterName" . -}}
postgresql://{{ $user }}:$(PASSWORD)@{{ $cluster }}-rw.{{ .Release.Namespace }}.svc.cluster.local:5432/{{ $db }}
{{- end }}

{{- /* Return the data folder of PostgreSQL in the CNPG image. */ -}}
{{- define "data-proxy.postgresHome" -}}
/var/lib/postgresql/data
{{- end }}

{{- /* Return the CNPG pod patch with the DuckDB resources, plugin files and trust bundle. */ -}}
{{- define "data-proxy.cnpgPodPatch" -}}
{{- $operations := include "data-proxy.duckdbPodPatch" . | fromJsonArray -}}
{{- $operations = append $operations (dict "op" "add" "path" "/spec/volumes/-" "value" (include "data-proxy.pluginsVolume" . | fromYamlArray | first)) -}}
{{- $operations = append $operations (dict "op" "add" "path" "/spec/containers/0/volumeMounts/-" "value" (include "data-proxy.pluginsMount" . | fromYamlArray | first)) -}}
{{- range (include "data-proxy.s3BootstrapCredentialsVolume" . | fromYamlArray) }}
{{- $operations = append $operations (dict "op" "add" "path" "/spec/volumes/-" "value" .) -}}
{{- end }}
{{- if .Values.trustedCa.existingSecret }}
{{- $operations = append $operations (dict "op" "add" "path" "/spec/volumes/-" "value" (include "data-proxy.trustedCaVolume" . | fromYamlArray | first)) -}}
{{- $operations = append $operations (dict "op" "add" "path" "/spec/containers/0/volumeMounts/-" "value" (include "data-proxy.trustedCaMount" . | fromYamlArray | first)) -}}
{{- end }}
{{- $operations | toJson -}}
{{- end }}

{{- /* Return the PostgreSQL parameters: the defaults of the chart, with `cnpg.postgresql.parameters` on top. */ -}}
{{- define "data-proxy.cnpgParameters" -}}
{{- $defaults := dict
  "shared_buffers" "1GB"
  "work_mem" "64MB"
  "maintenance_work_mem" "512MB"
  "effective_cache_size" "5GB"
  "max_parallel_workers_per_gather" "4"
  "random_page_cost" "1.1"
  "effective_io_concurrency" "200"
  "max_connections" "200"
  "max_wal_size" "4GB"
  "max_slot_wal_keep_size" "8GB"
  "min_wal_size" "1GB"
  "wal_compression" "on"
  "checkpoint_timeout" "15min"
  "checkpoint_completion_target" "0.9"
-}}
{{- if .Values.cnpg.postgresql.synchronous -}}
{{- $_ := set $defaults "synchronous_commit" "local" -}}
{{- end -}}
{{- $defaults = mergeOverwrite $defaults (include "data-proxy.duckdbParameters" . | fromYaml) -}}
{{- $params := mergeOverwrite $defaults (default (dict) .Values.cnpg.postgresql.parameters) -}}
{{- toYaml $params -}}
{{- end }}
