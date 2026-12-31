{{- /* O pod, igual no Deployment e no Rollout. */}}
{{- define "solidarytech-base.pod" -}}
metadata:
  labels:
    app: {{ .Release.Name }}
    {{- include "solidarytech-base.labels" . | nindent 4 }}
    app.kubernetes.io/version: {{ .Values.image.tag | quote }}
    {{- if .Values.rollout.enabled }}
    # A cópia de teste troca os dois, e a telemetria dela sai separada da produção.
    ambiente: {{ .Values.otel.environment }}
    telemetria: {{ .Values.otel.namespace }}
    {{- end }}
    {{- with .Values.podLabels }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  annotations:
    # Mudança no ConfigMap reinicia os pods.
    checksum/config: {{ toYaml .Values.configMapData | sha256sum }}
    {{- with .Values.podAnnotations }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
spec:
  serviceAccountName: {{ include "solidarytech-base.serviceAccountName" . }}
  # 15 s de espera, mais os 30 s que o pod já tinha para encerrar.
  terminationGracePeriodSeconds: 45
  containers:
    - name: {{ .Release.Name }}
      image: "{{ required "image.repository é obrigatório" .Values.image.repository }}:{{ required "image.tag é obrigatório" .Values.image.tag }}"
      imagePullPolicy: {{ .Values.image.pullPolicy }}
      ports:
        - name: http
          containerPort: {{ .Values.service.targetPort }}
      {{- $rollout := .Values.rollout.enabled }}
      {{- if or .Values.otel.enabled $rollout }}
      env:
        {{- if $rollout }}
        # No pod, e não no ConfigMap: com o deploy barrado, um pod antigo que reiniciasse leria a configuração nova.
        {{- range $nome, $valor := .Values.configMapData }}
        - name: {{ $nome }}
          value: {{ $valor | quote }}
        {{- end }}
        - name: AMBIENTE
          valueFrom:
            fieldRef:
              fieldPath: metadata.labels['ambiente']
        - name: TELEMETRIA
          valueFrom:
            fieldRef:
              fieldPath: metadata.labels['telemetria']
        {{- end }}
      {{- end }}
      {{- if .Values.otel.enabled }}
        # Antes das OTEL_*: o $(POD_NAME) só é resolvido se a variável vier antes na lista.
        - name: POD_NAME
          valueFrom:
            fieldRef:
              fieldPath: metadata.name
        - name: OTEL_SERVICE_NAME
          value: {{ .Release.Name }}
        - name: OTEL_RESOURCE_ATTRIBUTES
          value: "service.namespace={{ ternary "$(TELEMETRIA)" .Values.otel.namespace $rollout }},service.version={{ .Values.image.tag }},deployment.environment.name={{ ternary "$(AMBIENTE)" .Values.otel.environment $rollout }},service.instance.id=$(POD_NAME)"
        - name: OTEL_EXPORTER_OTLP_ENDPOINT
          value: {{ .Values.otel.endpoint | quote }}
        - name: OTEL_EXPORTER_OTLP_PROTOCOL
          value: {{ .Values.otel.protocol | quote }}
        {{- with .Values.otel.extraEnv }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      {{- end }}
      {{- $configMap := and .Values.configMapData (not $rollout) }}
      {{- if or $configMap .Values.externalSecret.enabled }}
      envFrom:
        {{- if $configMap }}
        - configMapRef:
            name: {{ .Release.Name }}-config
        {{- end }}
        {{- if .Values.externalSecret.enabled }}
        - secretRef:
            name: {{ include "solidarytech-base.secretName" . }}
        {{- end }}
      {{- end }}
      resources:
        {{- toYaml .Values.resources | nindent 8 }}
      lifecycle:
        # O pod segue atendendo enquanto o ALB para de mandar tráfego (desafio 0040).
        preStop:
          sleep:
            seconds: 15
      {{- if .Values.readinessProbe.enabled }}
      readinessProbe:
        httpGet:
          path: {{ .Values.readinessProbe.path }}
          port: http
        initialDelaySeconds: {{ .Values.readinessProbe.initialDelaySeconds }}
        periodSeconds: {{ .Values.readinessProbe.periodSeconds }}
      {{- end }}
      {{- if .Values.livenessProbe.enabled }}
      livenessProbe:
        httpGet:
          path: {{ .Values.livenessProbe.path }}
          port: http
        initialDelaySeconds: {{ .Values.livenessProbe.initialDelaySeconds }}
        periodSeconds: {{ .Values.livenessProbe.periodSeconds }}
      {{- end }}
  {{- with .Values.nodeSelector }}
  nodeSelector:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.affinity }}
  affinity:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.tolerations }}
  tolerations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end -}}
