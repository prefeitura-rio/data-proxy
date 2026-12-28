{{- /* DuckDB-specific helpers: the plugin configurations and the credential Secrets of the source connections. */ -}}
{{- define "data-proxy.duckdbConfig" -}}
{{- include "data-proxy.pluginConfig" (dict "plugins" .Values.dataProxy.plugins "name" "pg_data_proxy_duckdb" "path" "dataProxy.plugins") -}}
{{- end -}}

{{- /* Return the volumes of the credential Secrets of the source connections. It takes `root` and optional `names`. */ -}}
{{- define "data-proxy.duckdbSourceVolumes" -}}
{{- range $name, $connection := (include "data-proxy.duckdbConfig" .root | fromYaml).sources }}
{{- if or (not $.names) (has $name $.names) }}
{{- with dig "credentials" "existingSecret" "" $connection }}
- name: source-{{ $name }}
  secret:
    secretName: {{ . }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- define "data-proxy.duckdbSourceMounts" -}}
{{- range $name, $connection := (include "data-proxy.duckdbConfig" .root | fromYaml).sources }}
{{- if or (not $.names) (has $name $.names) }}
{{- if dig "credentials" "existingSecret" "" $connection }}
- name: source-{{ $name }}
  mountPath: /sources/{{ $name }}
  readOnly: true
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- /* Return the name of the CNPG Secret of the `duckdb` login: the existing Secret of the DuckLake configuration, or the generated one. */ -}}
{{- define "data-proxy.duckdbSecretName" -}}
{{- default (printf "%s-cnpg-duckdb" (include "data-proxy.fullname" .)) (include "data-proxy.duckdbConfig" . | fromYaml).ducklake.readerSecret }}
{{- end }}

{{- /* Return the DuckDB threads of each PostgreSQL backend as a quoted number, with a minimum of 1. */ -}}
{{- define "data-proxy.duckdbThreads" -}}
{{- $threads := (include "data-proxy.duckdbConfig" . | fromYaml).threads | default 4 | int -}}
{{- if lt $threads 1 -}}
  {{- $threads = 1 -}}
{{- end -}}
{{- $threads | quote -}}
{{- end }}

{{- define "data-proxy.duckdbPodPatch" -}}
{{- $secretsVolume := dict
  "name" "duckdb"
  "persistentVolumeClaim" (dict "claimName" (printf "%s-duckdb" (include "data-proxy.fullname" .)))
-}}
{{- $secretsMount := dict
  "name" "duckdb"
  "mountPath" (printf "%s/.duckdb/stored_secrets" (include "data-proxy.postgresHome" .))
  "subPath" "duckdb/secrets"
  "readOnly" false
-}}
{{- $repositoryFile := "/var/lib/postgresql/.duckdb/extension_repositories/query.farm.duckdb_extension.repo.json" -}}
{{- $prepareSecrets := dict
  "name" "prepare-duckdb-secrets"
  "image" .Values.cnpg.image
  "imagePullPolicy" "IfNotPresent"
  "command" (list "sh" "-ec" (printf "install -d -m 0700 /shared/duckdb /shared/duckdb/secrets; if [ -f %s ]; then install -D -m 0644 %s %s/.duckdb/extension_repositories/query.farm.duckdb_extension.repo.json; fi" $repositoryFile $repositoryFile (include "data-proxy.postgresHome" .)))
  "volumeMounts" (list
    (dict "name" "duckdb" "mountPath" "/shared")
    (dict "name" "pgdata" "mountPath" (include "data-proxy.postgresHome" .))
  )
-}}
{{- $tmpfsVolume := dict
  "name" "duckdb-tmpfs"
  "emptyDir" (dict "medium" "Memory" "sizeLimit" "4Gi")
-}}
{{- $tmpfsMount := dict
  "name" "duckdb-tmpfs"
  "mountPath" "/var/lib/postgresql/data/pg_duckdb/temp"
  "readOnly" false
-}}
{{- $postStart := dict
  "postStart" (dict
    "exec" (dict
      "command" (list "sh" "-c" "psql -U postgres -d data-proxy -tAc \"SELECT duckdb.raw_query('LOAD ducklake; LOAD postgres')\" > /dev/null 2>&1 || true")
    )
  )
-}}
{{- $s3Volume := include "data-proxy.s3BootstrapVolume" . | fromYamlArray | first -}}
{{- $waitForS3 := include "data-proxy.s3WaitInitContainer" . | fromYamlArray | first -}}
{{- $operations := list -}}
{{- if (include "data-proxy.duckdbConfig" . | fromYaml).secrets.storage.storageClass -}}
{{- $operations = list
  (dict "op" "add" "path" "/spec/volumes/-" "value" $secretsVolume)
  (dict "op" "add" "path" "/spec/volumes/-" "value" $s3Volume)
  (dict "op" "add" "path" "/spec/volumes/-" "value" $tmpfsVolume)
  (dict "op" "add" "path" "/spec/initContainers/-" "value" $waitForS3)
  (dict "op" "add" "path" "/spec/initContainers/-" "value" $prepareSecrets)
  (dict "op" "add" "path" "/spec/containers/0/volumeMounts/-" "value" $secretsMount)
  (dict "op" "add" "path" "/spec/containers/0/volumeMounts/-" "value" $tmpfsMount)
  (dict "op" "add" "path" "/spec/containers/0/lifecycle" "value" $postStart)
-}}
{{- end }}
{{- range (include "data-proxy.duckdbSourceVolumes" (dict "root" .) | fromYamlArray) }}
{{- $operations = append $operations (dict "op" "add" "path" "/spec/volumes/-" "value" .) -}}
{{- end }}
{{- range (include "data-proxy.duckdbSourceMounts" (dict "root" .) | fromYamlArray) }}
{{- $operations = append $operations (dict "op" "add" "path" "/spec/containers/0/volumeMounts/-" "value" .) -}}
{{- end }}
{{- $operations | toJson -}}
{{- end }}

{{- define "data-proxy.duckdbParameters" -}}
duckdb.allow_community_extensions: "on"
duckdb.autoinstall_known_extensions: "off"
duckdb.autoload_known_extensions: "off"
duckdb.extension_directory: /usr/local/lib/pg_duckdb/extensions
duckdb.unsafe_allow_execution_inside_functions: "on"
duckdb.postgres_role: {{ .Values.auth.servingRole }}
duckdb.threads: {{ include "data-proxy.duckdbThreads" . }}
duckdb.max_memory: {{ (include "data-proxy.duckdbConfig" . | fromYaml).maxMemory | quote }}
duckdb.max_temp_directory_size: "2GB"
{{- end }}

{{- define "data-proxy.duckdbSecret" -}}
{{- $root := . -}}
{{- /* Catalog reader credentials: generated once and preserved on upgrades, unless `ducklake.readerSecret` names an existing Secret */ -}}
{{- if not (include "data-proxy.duckdbConfig" $root | fromYaml).ducklake.readerSecret }}
{{- $secretName := include "data-proxy.duckdbSecretName" $root }}
{{- $existing := lookup "v1" "Secret" $root.Release.Namespace $secretName }}
{{- $password := randAlphaNum 32 }}
{{- if $existing }}
{{- $password = index $existing.data "password" | b64dec }}
{{- end }}
---
apiVersion: v1
kind: Secret
metadata:
  name: {{ $secretName }}
  namespace: {{ $root.Release.Namespace }}
  labels:
    {{- include "data-proxy.labels" $root | nindent 4 }}
type: kubernetes.io/basic-auth
stringData:
  username: duckdb
  password: {{ $password | quote }}
{{- end }}
{{- end }}
