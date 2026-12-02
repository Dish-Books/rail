{{- define "rail.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "rail.selectorLabels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "rail.labels" -}}
{{ include "rail.selectorLabels" . }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "rail.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- .Values.serviceAccount.name | default (include "rail.fullname" .) -}}
{{- else -}}
{{- .Values.serviceAccount.name | default "default" -}}
{{- end -}}
{{- end -}}

{{- define "rail.sandboxSocketName" -}}
{{- printf "%s-sandbox-socket" (include "rail.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "rail.sandboxUrl" -}}
{{- .Values.sandboxes.url | default (printf "ws://%s.%s.svc.cluster.local:%d/sandbox/socket" (include "rail.sandboxSocketName" .) .Release.Namespace (int .Values.sandboxes.socketPort)) -}}
{{- end -}}

{{- define "rail.sandboxUser" -}}
{{- .Values.sandboxes.rbac.user | default .Values.serviceAccount.googleServiceAccount -}}
{{- end -}}

{{- define "rail.pairs" -}}
{{- $pairs := list -}}
{{- range $key, $value := . -}}
{{- $pairs = append $pairs (printf "%s=%s" $key $value) -}}
{{- end -}}
{{- join "," $pairs -}}
{{- end -}}

{{- define "rail.tolerations" -}}
{{- $tolerations := list -}}
{{- range . -}}
{{- $tolerations = append $tolerations (printf "%s=%s:%s" .key .value .effect) -}}
{{- end -}}
{{- join "," $tolerations -}}
{{- end -}}
