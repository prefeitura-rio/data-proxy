{{- /* Return the JSON object that maps each plugin name of `plugins` to its configuration. It does not read the configuration. */ -}}
{{- define "data-proxy.pluginsConfig" -}}
{{- $configs := dict -}}
{{- range .plugins -}}
{{- $name := required "Plugin name is required" .name -}}
{{- if hasKey $configs $name -}}
{{- fail (printf "%s contains duplicate plugin %s" $.path $name) -}}
{{- end -}}
{{- $_ := set $configs $name (default (dict) .config) -}}
{{- end -}}
{{- toJson $configs -}}
{{- end -}}

{{- /* Return the name of the ConfigMap with the plugin configuration files. */ -}}
{{- define "data-proxy.pluginsConfigMapName" -}}
{{- printf "%s-plugins" (include "data-proxy.fullname" .) -}}
{{- end -}}

{{- define "data-proxy.pluginsEnv" -}}
- name: PLUGINS_CONFIG_DIR
  value: /plugins
{{- end -}}

{{- define "data-proxy.pluginsVolume" -}}
- name: plugins
  configMap:
    name: {{ include "data-proxy.pluginsConfigMapName" . }}
{{- end -}}

{{- define "data-proxy.pluginsMount" -}}
- name: plugins
  mountPath: /plugins
  readOnly: true
{{- end -}}

{{- /* Return the configuration of the plugin `name` from `plugins`. It fails when the list has no such plugin. */ -}}
{{- define "data-proxy.pluginConfig" -}}
{{- $configs := include "data-proxy.pluginsConfig" . | fromJson -}}
{{- if not (hasKey $configs .name) -}}
{{- fail (printf "%s must include %s" .path .name) -}}
{{- end -}}
{{- index $configs .name | toYaml -}}
{{- end -}}
