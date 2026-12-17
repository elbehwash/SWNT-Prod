{{- define "swntq.labels" -}}
app.kubernetes.io/part-of: swntq
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "swntq.image" -}}
{{- $tag := default .root.Chart.AppVersion .root.Values.image.tag -}}
{{ printf "%s/%s/%s:%s" .root.Values.image.registry .root.Values.image.repository .service $tag }}
{{- end -}}

{{/*
A stateless service: Deployment + Service + HPA + PDB.
args: root (.), name, service (image name), component values, env (map), secretKeys (list),
      extraVolumes, extraMounts
*/}}
{{- define "swntq.workload" -}}
{{- $root := .root -}}
{{- $v := .values -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: swntq-{{ .name }}
  labels:
    {{- include "swntq.labels" $root | nindent 4 }}
    app.kubernetes.io/name: {{ .name }}
spec:
  replicas: {{ $v.replicas }}
  revisionHistoryLimit: 5
  strategy:
    type: RollingUpdate
    rollingUpdate: { maxUnavailable: 0, maxSurge: 1 }
  selector:
    matchLabels:
      app.kubernetes.io/name: {{ .name }}
  template:
    metadata:
      labels:
        {{- include "swntq.labels" $root | nindent 8 }}
        app.kubernetes.io/name: {{ .name }}
        {{- with .zone }}
        swntq.com/zone: {{ . }}
        {{- end }}
    spec:
      {{- with $root.Values.imagePullSecrets }}
      imagePullSecrets: {{ toYaml . | nindent 8 }}
      {{- end }}
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        fsGroup: 1000
        seccompProfile: { type: RuntimeDefault }
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: {{ .name }}
      terminationGracePeriodSeconds: 30
      containers:
        - name: {{ .name }}
          image: {{ include "swntq.image" (dict "root" $root "service" .service) }}
          imagePullPolicy: {{ $root.Values.image.pullPolicy }}
          ports:
            - { name: http, containerPort: 8080 }
          env:
            - { name: PORT, value: "8080" }
            {{- range $k, $val := .env }}
            - name: {{ $k }}
              value: {{ $val | quote }}
            {{- end }}
            {{- range .secretKeys }}
            - name: {{ . }}
              valueFrom:
                secretKeyRef: { name: {{ $root.Values.existingSecret }}, key: {{ . }} }
            {{- end }}
          readinessProbe:
            httpGet: { path: {{ default "/healthz" .readyPath }}, port: http }
            periodSeconds: 5
          livenessProbe:
            httpGet: { path: /healthz, port: http }
            initialDelaySeconds: 10
            periodSeconds: 10
          resources: {{ toYaml $v.resources | nindent 12 }}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: [ALL] }
          {{- with .extraMounts }}
          volumeMounts: {{ toYaml . | nindent 12 }}
          {{- end }}
      {{- with .extraVolumes }}
      volumes: {{ toYaml . | nindent 8 }}
      {{- end }}
      {{- with $v.nodeSelector }}
      nodeSelector: {{ toYaml . | nindent 8 }}
      {{- end }}
      {{- with $v.tolerations }}
      tolerations: {{ toYaml . | nindent 8 }}
      {{- end }}
---
apiVersion: v1
kind: Service
metadata:
  name: swntq-{{ .name }}
  labels:
    {{- include "swntq.labels" $root | nindent 4 }}
    app.kubernetes.io/name: {{ .name }}
spec:
  selector:
    app.kubernetes.io/name: {{ .name }}
  ports:
    - { name: http, port: 8080, targetPort: http }
{{- if and $v.autoscaling $v.autoscaling.enabled }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: swntq-{{ .name }}
  labels:
    {{- include "swntq.labels" $root | nindent 4 }}
spec:
  scaleTargetRef: { apiVersion: apps/v1, kind: Deployment, name: swntq-{{ .name }} }
  minReplicas: {{ $v.autoscaling.minReplicas }}
  maxReplicas: {{ $v.autoscaling.maxReplicas }}
  metrics:
    - type: Resource
      resource:
        name: cpu
        target: { type: Utilization, averageUtilization: {{ $v.autoscaling.targetCPUUtilizationPercentage }} }
  behavior:
    scaleUp: { stabilizationWindowSeconds: 0 }
    scaleDown: { stabilizationWindowSeconds: 300 }
{{- end }}
{{- if and $v.pdb (gt (int $v.pdb.minAvailable) 0) }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: swntq-{{ .name }}
  labels:
    {{- include "swntq.labels" $root | nindent 4 }}
spec:
  minAvailable: {{ $v.pdb.minAvailable }}
  selector:
    matchLabels:
      app.kubernetes.io/name: {{ .name }}
{{- end }}
{{- end -}}
