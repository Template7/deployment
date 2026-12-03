{{- define "backend.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "backend.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "backend.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{ include "backend.selectorLabels" . }}
app.kubernetes.io/version: {{ include "backend.tag" . | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "backend.selectorLabels" -}}
app.kubernetes.io/name: {{ include "backend.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/* the API pods only (the in-cluster PostgreSQL/Redis pods have other components) */}}
{{- define "backend.apiSelectorLabels" -}}
{{ include "backend.selectorLabels" . }}
app.kubernetes.io/component: api
{{- end }}

{{- define "backend.tag" -}}
{{- .Values.image.tag | default .Chart.AppVersion }}
{{- end }}

{{- define "backend.secretName" -}}
{{- .Values.secrets.existingSecret | default (printf "%s-secrets" (include "backend.fullname" .)) }}
{{- end }}

{{- define "backend.postgresHost" -}}
{{- printf "%s-postgresql" (include "backend.fullname" .) }}
{{- end }}

{{- define "backend.redisHost" -}}
{{- printf "%s-redis" (include "backend.fullname" .) }}
{{- end }}

{{/*
backend.env flattens a config map into T7_* variables, one "KEY: value" line
each: {service: {port: 8080}} -> T7_SERVICE_PORT: "8080". Lists are joined
with commas (the backend splits them again).
*/}}
{{- define "backend.env" -}}
{{- range $k, $v := .values }}
{{- $name := printf "%s_%s" $.prefix (upper $k) }}
{{- if kindIs "map" $v }}
{{- include "backend.env" (dict "prefix" $name "values" $v) }}
{{- else if kindIs "slice" $v }}
{{ $name }}: {{ join "," $v | quote }}
{{- else if kindIs "float64" $v }}
{{ $name }}: {{ printf "%d" (int64 $v) | quote }}
{{- else if kindIs "invalid" $v }}
{{ $name }}: ""
{{- else }}
{{ $name }}: {{ toString $v | quote }}
{{- end }}
{{- end }}
{{- end }}

{{/* the effective backend config: values plus the in-cluster hosts */}}
{{- define "backend.config" -}}
{{- $cfg := deepCopy .Values.config }}
{{- if .Values.postgresql.enabled }}
{{- $_ := set $cfg.db.postgres "host" (include "backend.postgresHost" .) }}
{{- end }}
{{- if .Values.redis.enabled }}
{{- $_ := set $cfg.cache "host" (printf "%s:6379" (include "backend.redisHost" .)) }}
{{- end }}
{{- toYaml $cfg }}
{{- end }}
