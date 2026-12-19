{{- define "swntq.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}{{ .Release.Name | trunc 40 | trimSuffix "-" }}{{- else -}}{{ printf "%s-%s" .Release.Name .Chart.Name | trunc 40 | trimSuffix "-" }}{{- end -}}
{{- end -}}

{{- define "swntq.labels" -}}
app.kubernetes.io/part-of: swntq
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
swntq.com/environment: {{ .Values.global.environment }}
{{- end -}}

{{/* common labels plus the component name, for objects that are also selected: include "swntq.labelsWith" (list $ "api") */}}
{{- define "swntq.labelsWith" -}}
{{ include "swntq.labels" (index . 0) }}
app.kubernetes.io/name: swntq-{{ index . 1 }}
{{- end -}}

{{/* selector labels for one component: include "swntq.selector" (list $ "api") */}}
{{- define "swntq.selector" -}}
{{- $ := index . 0 -}}
app.kubernetes.io/name: swntq-{{ index . 1 }}
app.kubernetes.io/instance: {{ $.Release.Name }}
{{- end -}}

{{/* image reference; digest wins over tag. include "swntq.image" (list $ .Values.image) */}}
{{- define "swntq.image" -}}
{{- $ := index . 0 -}}{{- $img := index . 1 -}}
{{- $repo := $img.repository -}}
{{- if $.Values.global.imageRegistry }}{{- $repo = printf "%s/%s" $.Values.global.imageRegistry $img.repository -}}{{- end -}}
{{- if $img.digest -}}{{ $repo }}@{{ $img.digest }}{{- else -}}{{ $repo }}:{{ $img.tag | default $.Chart.AppVersion }}{{- end -}}
{{- end -}}

{{- define "swntq.pgCluster" -}}{{ include "swntq.fullname" . }}-pg{{- end -}}

{{- define "swntq.dbHost" -}}
{{- if eq .Values.postgres.mode "cnpg" -}}
{{- if .Values.postgres.pooler.enabled -}}{{ include "swntq.pgCluster" . }}-pooler-rw{{- else -}}{{ include "swntq.pgCluster" . }}-rw{{- end -}}
{{- else -}}{{ required "postgres.external.host is required" .Values.postgres.external.host }}{{- end -}}
{{- end -}}

{{- define "swntq.redisHost" -}}
{{- if eq .Values.redis.mode "embedded" -}}{{ include "swntq.fullname" . }}-valkey{{- else -}}{{ .Values.redis.external.host }}{{- end -}}
{{- end -}}

{{- define "swntq.kafkaBootstrap" -}}
{{- if eq .Values.kafka.mode "embedded" -}}{{ include "swntq.fullname" . }}-kafka:9092{{- else -}}{{ .Values.kafka.external.bootstrap }}{{- end -}}
{{- end -}}

{{/* Hardened container settings used by every SWNTQ container. */}}
{{- define "swntq.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  runAsNonRoot: true
  capabilities: { drop: ["ALL"] }
  seccompProfile: { type: RuntimeDefault }
{{- end -}}

{{- define "swntq.podSecurity" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  fsGroup: 65532
  seccompProfile: { type: RuntimeDefault }
{{- end -}}

{{/* Spread replicas over racks and hosts. include "swntq.spread" (list $ "api") */}}
{{- define "swntq.spread" -}}
{{- $ := index . 0 -}}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: {{ $.Values.global.topologyKey }}
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        {{- include "swntq.selector" . | nindent 8 }}
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        {{- include "swntq.selector" . | nindent 8 }}
{{- end -}}

{{/* API and worker use the runtime role and a separate migration job (CloudNativePG only). */}}
{{- define "swntq.leastPrivilege" -}}
{{- if and (eq .Values.postgres.mode "cnpg") .Values.postgres.runtimeRole.enabled }}true{{ end -}}
{{- end -}}

{{- define "swntq.runtimeSecret" -}}
{{- .Values.postgres.runtimeRole.secretName | default (printf "%s-runtime" (include "swntq.pgCluster" .)) -}}
{{- end -}}

{{/* Credentials the app logs in with. */}}
{{- define "swntq.dbCredentials" -}}
{{- if include "swntq.leastPrivilege" . }}
- name: DB_USER
  valueFrom: { secretKeyRef: { name: {{ include "swntq.runtimeSecret" . }}, key: username } }
- name: DB_PASSWORD
  valueFrom: { secretKeyRef: { name: {{ include "swntq.runtimeSecret" . }}, key: password } }
- name: FLYWAY_ENABLED
  value: "false"
{{- else if eq .Values.postgres.mode "cnpg" }}
- name: DB_USER
  valueFrom: { secretKeyRef: { name: {{ include "swntq.pgCluster" . }}-app, key: username } }
- name: DB_PASSWORD
  valueFrom: { secretKeyRef: { name: {{ include "swntq.pgCluster" . }}-app, key: password } }
{{- else }}
- name: DB_USER
  valueFrom: { secretKeyRef: { name: {{ .Values.backend.existingSecret }}, key: DB_USER } }
- name: DB_PASSWORD
  valueFrom: { secretKeyRef: { name: {{ .Values.backend.existingSecret }}, key: DB_PASSWORD } }
{{- end }}
{{- end -}}

{{- define "swntq.dbUrl" -}}
jdbc:postgresql://{{ include "swntq.dbHost" . }}:5432/swntq{{ if .Values.postgres.pooler.enabled }}?prepareThreshold=0{{ end }}
{{- end -}}

{{/* Environment shared by API and worker. */}}
{{- define "swntq.backendEnv" -}}
- name: SWNTQ_ENVIRONMENT
  value: {{ .Values.global.environment | quote }}
- name: DB_URL
  value: {{ include "swntq.dbUrl" . | quote }}
{{- include "swntq.dbCredentials" . }}
- name: DB_POOL
  value: {{ .Values.backend.dbPoolSize | quote }}
{{- if and (eq .Values.postgres.mode "cnpg") .Values.postgres.readReplicasService (gt (int .Values.postgres.instances) 1) }}
- name: DB_READ_URL
  value: "jdbc:postgresql://{{ include "swntq.pgCluster" . }}{{ if .Values.postgres.pooler.enabled }}-pooler-ro{{ else }}-ro{{ end }}:5432/swntq{{ if .Values.postgres.pooler.enabled }}?prepareThreshold=0{{ end }}"
{{- end }}
- name: REDIS_ENABLED
  value: {{ or (eq .Values.redis.mode "embedded") (ne .Values.redis.external.host "") | quote }}
- name: KAFKA_ENABLED
  value: {{ or (eq .Values.kafka.mode "embedded") (ne .Values.kafka.external.bootstrap "") | quote }}
- name: REDIS_HOST
  value: {{ include "swntq.redisHost" . | quote }}
- name: REDIS_PORT
  value: {{ .Values.redis.external.port | default 6379 | quote }}
- name: REDIS_PASSWORD
  valueFrom: { secretKeyRef: { name: {{ .Values.backend.existingSecret }}, key: REDIS_PASSWORD, optional: true } }
- name: KAFKA_BOOTSTRAP
  value: {{ include "swntq.kafkaBootstrap" . | quote }}
- name: EGYPT_POST_MODE
  value: {{ .Values.backend.egyptPost.mode | quote }}
- name: EGYPT_POST_BASE_URL
  value: {{ .Values.backend.egyptPost.baseUrl | quote }}
{{- range $k := list "JWT_SECRET" "DATA_KEY" "LOOKUP_PEPPER" "EGYPT_POST_HMAC_SECRET" }}
- name: {{ $k }}
  valueFrom: { secretKeyRef: { name: {{ $.Values.backend.existingSecret }}, key: {{ $k }} } }
{{- end }}
- name: SWNTQ_SECURITY_CONFIGKEY
  valueFrom: { secretKeyRef: { name: {{ .Values.backend.existingSecret }}, key: CONFIG_KEY, optional: {{ not .Values.console.enabled }} } }
{{- if .Values.console.enabled }}
- name: SWNTQ_CONSOLE_BOOTSTRAPEMAIL
  valueFrom: { secretKeyRef: { name: {{ .Values.console.bootstrapSecret }}, key: CONSOLE_BOOTSTRAP_EMAIL, optional: true } }
- name: SWNTQ_CONSOLE_BOOTSTRAPPASSWORD
  valueFrom: { secretKeyRef: { name: {{ .Values.console.bootstrapSecret }}, key: CONSOLE_BOOTSTRAP_PASSWORD, optional: true } }
{{- end }}
{{- range $k, $v := .Values.backend.rateLimits }}
- name: {{ $k }}
  value: {{ if kindIs "float64" $v }}{{ int64 $v | quote }}{{ else }}{{ $v | quote }}{{ end }}
{{- end }}
{{- with .Values.backend.extraEnv }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{/* Same selector, inline for flow-style YAML: include "swntq.selectorInline" (list $ "api") */}}
{{- define "swntq.selectorInline" -}}
{{- $ := index . 0 -}}
{ app.kubernetes.io/name: swntq-{{ index . 1 }}, app.kubernetes.io/instance: {{ $.Release.Name }} }
{{- end -}}

{{/* Response headers on every API answer: never cached, never sniffed, HTTPS only. */}}
{{- define "swntq.apiResponseHeaders" -}}
{ type: ResponseHeaderModifier, responseHeaderModifier: { set: [ { name: Cache-Control, value: no-store }, { name: X-Content-Type-Options, value: nosniff }, { name: Strict-Transport-Security, value: "max-age=31536000; includeSubDomains" }, { name: Referrer-Policy, value: no-referrer } ], remove: [ Server, X-Powered-By ] } }
{{- end -}}
