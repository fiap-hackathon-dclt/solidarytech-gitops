{{- define "solidarytech-base.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{ .Values.serviceAccount.name | default .Release.Name }}
{{- else -}}
{{ .Values.serviceAccount.name | default "default" }}
{{- end -}}
{{- end -}}

{{- define "solidarytech-base.secretName" -}}
{{ printf "%s-secret" (.Values.externalSecret.name | default .Release.Name) }}
{{- end -}}

{{- define "solidarytech-base.labels" -}}
app.kubernetes.io/name: {{ .Release.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: solidarytech
{{- end -}}
