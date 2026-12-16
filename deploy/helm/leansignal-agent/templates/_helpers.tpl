{{/* Common name helpers */}}
{{- define "leansignal-agent.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "leansignal-agent.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "leansignal-agent.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "leansignal-agent.labels" -}}
app.kubernetes.io/name: {{ include "leansignal-agent.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- end -}}

{{- define "leansignal-agent.selectorLabels" -}}
app.kubernetes.io/name: {{ include "leansignal-agent.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{/* The collector pods only. selectorLabels alone (name + instance) also
     matches the bundled Loki/Tempo pods, which add their own component label on
     top of it — and Tempo names a port otlp-http, so a Service selecting on
     name + instance load-balanced OTLP/HTTP onto Tempo. The Deployment's
     spec.selector keeps plain selectorLabels: it is immutable, and changing it
     would make every upgrade fail. */}}
{{- define "leansignal-agent.agentSelectorLabels" -}}
{{ include "leansignal-agent.selectorLabels" . }}
app.kubernetes.io/component: agent
{{- end -}}

{{/* Cluster-scoped objects (ClusterRole/Binding) carry the release namespace,
     like the SCC: fullname alone is the same for two releases of the same name
     in different namespaces, and the second install failed on the first's
     ClusterRole. No truncation: RBAC names are not limited to 63 characters. */}}
{{- define "leansignal-agent.clusterRoleName" -}}
{{- printf "%s-%s" .Release.Namespace (include "leansignal-agent.fullname" .) -}}
{{- end -}}

{{- define "leansignal-agent.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "leansignal-agent.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{- define "leansignal-agent.image" -}}
{{- $tag := .Values.image.tag | default .Chart.AppVersion -}}
{{- printf "%s:%s" .Values.image.repository $tag -}}
{{- end -}}

{{/* Secret name holding the agent key */}}
{{- define "leansignal-agent.agentKeySecretName" -}}
{{- if .Values.leansignal.agentKey.existingSecret -}}
{{- .Values.leansignal.agentKey.existingSecret -}}
{{- else -}}
{{- printf "%s-agent-key" (include "leansignal-agent.fullname" .) -}}
{{- end -}}
{{- end -}}

{{/* Deployment mode: "edge" when leansignal.mode=edge or a central URL is set,
     else "central". Edge is a lightweight OTLP forwarder to a central agent. */}}
{{- define "leansignal-agent.mode" -}}
{{- if or (eq .Values.leansignal.mode "edge") .Values.leansignal.centralAgentGrpcUrl -}}
edge
{{- else -}}
central
{{- end -}}
{{- end -}}

{{/* ConfigMap the agent mounts: an operator-managed one (survives helm upgrades)
     if config.existingConfigMap is set, else the chart-rendered ConfigMap. */}}
{{- define "leansignal-agent.configMapName" -}}
{{- if .Values.config.existingConfigMap -}}
{{- .Values.config.existingConfigMap -}}
{{- else -}}
{{- include "leansignal-agent.fullname" . -}}
{{- end -}}
{{- end -}}

{{/* Comma-separated list of enabled receivers for the metrics/all pipeline.
     The collector's own self-metrics arrive via OTLP (see service.telemetry),
     so the otlp receiver covers them — no dedicated self-scrape receiver. */}}
{{- define "leansignal-agent.metricsReceivers" -}}
{{- $r := list -}}
{{- if .Values.receivers.otlp.enabled -}}{{- $r = append $r "otlp" -}}{{- end -}}
{{- if .Values.receivers.k8sCluster.enabled -}}{{- $r = append $r "k8s_cluster" -}}{{- end -}}
{{- if include "leansignal-agent.legacyKubeletStats" . -}}{{- $r = append $r "kubeletstats" -}}{{- end -}}
{{- if and (eq (include "leansignal-agent.mode" .) "central") .Values.localStores.scrape.enabled -}}{{- $r = append $r "prometheus/localstores" -}}{{- end -}}
{{- join ", " $r -}}
{{- end -}}

{{/* The agent's own (single-node) kubeletstats: only while no node collector
     scrapes every kubelet - both would collect the agent's node twice. */}}
{{- define "leansignal-agent.legacyKubeletStats" -}}
{{- if and .Values.receivers.kubeletStats.enabled (not (include "leansignal-agent.nodeCollector.enabled" .)) -}}true{{- end -}}
{{- end -}}

{{/* host:port scrape targets for the co-located stores' own /metrics pages —
     the query-endpoint URLs with the scheme stripped. */}}
{{- define "leansignal-agent.localVMScrapeTarget" -}}
{{- include "leansignal-agent.localVMQueryEndpoint" . | trimPrefix "https://" | trimPrefix "http://" -}}
{{- end -}}
{{- define "leansignal-agent.localLokiScrapeTarget" -}}
{{- include "leansignal-agent.localLokiQueryEndpoint" . | trimPrefix "https://" | trimPrefix "http://" -}}
{{- end -}}
{{- define "leansignal-agent.localTempoScrapeTarget" -}}
{{- include "leansignal-agent.localTempoQueryEndpoint" . | trimPrefix "https://" | trimPrefix "http://" -}}
{{- end -}}

{{/* Comma-separated list of enabled receivers for the logs/all pipeline. */}}
{{- define "leansignal-agent.logsReceivers" -}}
{{- $r := list -}}
{{- if .Values.receivers.otlp.enabled -}}{{- $r = append $r "otlp" -}}{{- end -}}
{{- if .Values.receivers.loki.enabled -}}{{- $r = append $r "loki" -}}{{- end -}}
{{- join ", " $r -}}
{{- end -}}

{{/* NOTE: the backend host endpoints (control/dataplane/loki/tempo) are no longer
     derived by the chart — the ${leansignal:...} confmap provider derives them in
     the agent binary from leansignal.tenant (+ resolved/pinned region). The chart
     only sets LEANSIGNAL_TENANT/DOMAIN/CC_URL/RESOLVE_AAT and optional per-host
     pin env vars; see templates/deployment.yaml. */}}

{{/* Local VM write endpoint: explicit value, else the bundled subchart's service, else localhost */}}
{{- define "leansignal-agent.localVMEndpoint" -}}
{{- if .Values.localVM.writeEndpoint -}}
{{- .Values.localVM.writeEndpoint -}}
{{- else if (index .Values "victoria-metrics-single" "enabled") -}}
{{- printf "http://%s-victoria-metrics-single-server.%s.svc:8428/api/v1/write" .Release.Name .Release.Namespace -}}
{{- else -}}
{{- "http://127.0.0.1:8428/api/v1/write" -}}
{{- end -}}
{{- end -}}

{{/* Local VM query base (no /api/v1/write): explicit value, else the write endpoint
     with its remote-write path trimmed, else the bundled subchart's service. */}}
{{- define "leansignal-agent.localVMQueryEndpoint" -}}
{{- if .Values.localVM.queryEndpoint -}}
{{- .Values.localVM.queryEndpoint -}}
{{- else if .Values.localVM.writeEndpoint -}}
{{- trimSuffix "/api/v1/write" .Values.localVM.writeEndpoint -}}
{{- else if (index .Values "victoria-metrics-single" "enabled") -}}
{{- printf "http://%s-victoria-metrics-single-server.%s.svc:8428" .Release.Name .Release.Namespace -}}
{{- else -}}
{{- "http://127.0.0.1:8428" -}}
{{- end -}}
{{- end -}}

{{/* Local Loki OTLP logs write endpoint: explicit value, else the bundled
     aloki Deployment's service, else localhost. */}}
{{- define "leansignal-agent.localLokiEndpoint" -}}
{{- if .Values.localLoki.writeEndpoint -}}
{{- .Values.localLoki.writeEndpoint -}}
{{- else if .Values.localLoki.deploy -}}
{{- printf "http://%s-loki.%s.svc:%v/otlp/v1/logs" (include "leansignal-agent.fullname" .) .Release.Namespace .Values.localLoki.service.port -}}
{{- else -}}
{{- "http://127.0.0.1:3100/otlp/v1/logs" -}}
{{- end -}}
{{- end -}}

{{/* Local Loki query base (no /otlp/v1/logs): explicit value, else the write
     endpoint with its OTLP push path trimmed, else the bundled aloki service,
     else localhost. */}}
{{- define "leansignal-agent.localLokiQueryEndpoint" -}}
{{- if .Values.localLoki.queryEndpoint -}}
{{- .Values.localLoki.queryEndpoint -}}
{{- else if .Values.localLoki.writeEndpoint -}}
{{- trimSuffix "/otlp/v1/logs" .Values.localLoki.writeEndpoint -}}
{{- else if .Values.localLoki.deploy -}}
{{- printf "http://%s-loki.%s.svc:%v" (include "leansignal-agent.fullname" .) .Release.Namespace .Values.localLoki.service.port -}}
{{- else -}}
{{- "http://127.0.0.1:3100" -}}
{{- end -}}
{{- end -}}

{{/* Local Tempo OTLP traces write endpoint: explicit value, else the bundled
     atempo Deployment's service (OTLP HTTP port), else localhost on 4328. */}}
{{- define "leansignal-agent.localTempoEndpoint" -}}
{{- if .Values.localTempo.writeEndpoint -}}
{{- .Values.localTempo.writeEndpoint -}}
{{- else if .Values.localTempo.deploy -}}
{{- printf "http://%s-tempo.%s.svc:%v/v1/traces" (include "leansignal-agent.fullname" .) .Release.Namespace .Values.localTempo.service.otlpPort -}}
{{- else -}}
{{- "http://127.0.0.1:4328/v1/traces" -}}
{{- end -}}
{{- end -}}

{{/* Local Tempo query base (no /v1/traces): explicit value, else the bundled
     atempo service (query port), else localhost. The query API is a different
     port from OTLP ingest, so it cannot be derived from writeEndpoint. */}}
{{- define "leansignal-agent.localTempoQueryEndpoint" -}}
{{- if .Values.localTempo.queryEndpoint -}}
{{- .Values.localTempo.queryEndpoint -}}
{{- else if .Values.localTempo.deploy -}}
{{- printf "http://%s-tempo.%s.svc:%v" (include "leansignal-agent.fullname" .) .Release.Namespace .Values.localTempo.service.queryPort -}}
{{- else -}}
{{- "http://127.0.0.1:3200" -}}
{{- end -}}
{{- end -}}

{{/* ───────────── Cluster identity ───────────── */}}

{{/* Effective cluster name, never empty: clusterName (validated), else
     leansignal.agentName reduced to the same safe characters, else the release
     name. The value lands in YAML, OTTL, env vars and OTEL_RESOURCE_ATTRIBUTES
     unescaped, so it must stay within [A-Za-z0-9._-]. */}}
{{- define "leansignal-agent.clusterName" -}}
{{- $c := .Values.clusterName | default "" | toString -}}
{{- if $c -}}
{{- if not (regexMatch "^[A-Za-z0-9]([A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$" $c) -}}
{{- fail (printf "clusterName %q: use up to 63 letters, digits, '.', '_' or '-', starting and ending with a letter or digit" $c) -}}
{{- end -}}
{{- else -}}
{{- $c = regexReplaceAll "[^A-Za-z0-9._-]+" (.Values.leansignal.agentName | default "" | toString) "-" | trunc 63 -}}
{{- $c = regexReplaceAll "^[^A-Za-z0-9]+|[^A-Za-z0-9]+$" $c "" -}}
{{- end -}}
{{- $c | default .Release.Name -}}
{{- end -}}

{{/* The agent's leansignal_agent_name: leansignal.agentName, else the cluster
     name. (Was the node name, which moved with the pod and now names that
     node's collector instead.) */}}
{{- define "leansignal-agent.centralAgentName" -}}
{{- .Values.leansignal.agentName | default (include "leansignal-agent.clusterName" .) -}}
{{- end -}}

{{/* In-cluster OTLP/gRPC address of this release's agent Service. */}}
{{- define "leansignal-agent.otlpServiceEndpoint" -}}
{{- printf "%s.%s.svc:%v" (include "leansignal-agent.fullname" .) .Release.Namespace .Values.service.otlpGRPCPort -}}
{{- end -}}

{{/* ───────────── OpenShift ───────────── */}}

{{- define "leansignal-agent.openshift" -}}
{{- if (.Values.openshift | default dict).enabled -}}true{{- end -}}
{{- end -}}

{{/* A pod securityContext as YAML. On OpenShift the fixed uid/gid/fsGroup are
     dropped: the default restricted-v2 SCC only admits ids from the
     namespace's range and assigns one itself when none is requested.
     Usage: include "leansignal-agent.podSecurityContext" (dict "ctx" $ "sc" $map) */}}
{{- define "leansignal-agent.podSecurityContext" -}}
{{- $sc := .sc | default dict -}}
{{- if include "leansignal-agent.openshift" .ctx -}}
{{- $sc = omit $sc "runAsUser" "runAsGroup" "fsGroup" -}}
{{- end -}}
{{- with $sc -}}{{- toYaml . -}}{{- end -}}
{{- end -}}

{{/* ───────────── Node collector ───────────── */}}

{{/* Built-in defaults for nodeCollector. They mirror values.yaml and fill in
     whatever the supplied values lack: `helm upgrade --reuse-values` from 0.9.x
     reuses the OLD chart's defaults, so `--set nodeCollector.enabled=true`
     there yields a block with nothing but `enabled`. Keep in sync with
     values.yaml (CI renders both ways and compares). */}}
{{- define "leansignal-agent.nodeCollector.defaults" -}}
enabled: true
mode: auto
kubeletStats:
  enabled: true
  collectionInterval: 30s
  endpoint: ""
  insecureSkipVerify: true
  caFile: ""
  volumes:
    enabled: false
hostMetrics:
  enabled: true
  collectionInterval: 30s
logs:
  enabled: true
  excludeNamespaces: [kube-system]
  maxLogSize: 102400
  checkpoints:
    enabled: true
    hostPath: /var/lib/leansignal-agent
  dockerContainers: false
k8sAttributes:
  enabled: true
serviceAccount:
  create: true
  name: ""
rbac:
  create: true
  kubeletProxy: false
seLinuxType: ""
podSecurityContext: {}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: [ALL]
resources:
  requests:
    cpu: 100m
    memory: 128Mi
  limits:
    cpu: "1"
    memory: 512Mi
gomemlimit: "400MiB"
exporter:
  queueSizeBytes: 32000000
existingConfigMap: ""
priorityClassName: ""
nodeSelector:
  kubernetes.io/os: linux
tolerations:
  - operator: Exists
affinity:
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: eks.amazonaws.com/compute-type
              operator: NotIn
              values: [fargate]
            - key: type
              operator: NotIn
              values: [virtual-kubelet]
updateStrategy:
  type: RollingUpdate
  rollingUpdate:
    maxUnavailable: 1
podAnnotations: {}
podLabels: {}
extraEnv: []
extraVolumes: []
extraVolumeMounts: []
{{- end -}}

{{/* Recursive "fill in the defaults" (dict "defaults" d "values" v "atomic" list).
     Unlike sprig's merge/mergeOverwrite, a value that is present wins even when
     it is false, 0 or an empty list. Maps named in `atomic` are taken whole
     (so a user's nodeSelector or resources replace the default rather than
     being merged into it). */}}
{{- define "leansignal-agent.fillDefaults" -}}
{{- $out := dict -}}
{{- $vals := .values | default dict -}}
{{- $atomic := .atomic -}}
{{- range $k, $d := .defaults -}}
{{- $v := index $vals $k -}}
{{- if kindIs "invalid" $v -}}
{{- $_ := set $out $k $d -}}
{{- else if and (kindIs "map" $d) (kindIs "map" $v) (not (has $k $atomic)) -}}
{{- $_ := set $out $k (include "leansignal-agent.fillDefaults" (dict "defaults" $d "values" $v "atomic" $atomic) | fromYaml) -}}
{{- else -}}
{{- $_ := set $out $k $v -}}
{{- end -}}
{{- end -}}
{{- range $k, $v := $vals -}}
{{- if not (hasKey $out $k) -}}{{- $_ := set $out $k $v -}}{{- end -}}
{{- end -}}
{{- toYaml $out -}}
{{- end -}}

{{/* The effective nodeCollector values (YAML; read with `| fromYaml`). */}}
{{- define "leansignal-agent.nodeCollector.values" -}}
{{- $d := include "leansignal-agent.nodeCollector.defaults" . | fromYaml -}}
{{- $atomic := list "nodeSelector" "affinity" "podSecurityContext" "securityContext" "resources" "updateStrategy" "podAnnotations" "podLabels" -}}
{{- include "leansignal-agent.fillDefaults" (dict "defaults" $d "values" (.Values.nodeCollector | default dict) "atomic" $atomic) -}}
{{- end -}}

{{/* On only when the values carry a nodeCollector block at all: a
     --reuse-values upgrade from 0.9.x has none and keeps the old behaviour. */}}
{{- define "leansignal-agent.nodeCollector.enabled" -}}
{{- if and (hasKey .Values "nodeCollector") (include "leansignal-agent.nodeCollector.values" . | fromYaml).enabled -}}true{{- end -}}
{{- end -}}

{{/* Pod Security enforce level of the release namespace: the label value,
     "none" when the namespace exists without the label, "" when it cannot be
     read (helm template, --dry-run, GitOps renders, or a namespace that
     `--create-namespace` has not created yet). */}}
{{- define "leansignal-agent.nodeCollector.psaLevel" -}}
{{- $ns := lookup "v1" "Namespace" "" .Release.Namespace -}}
{{- if $ns -}}
{{- dig "metadata" "labels" "pod-security.kubernetes.io/enforce" "none" $ns -}}
{{- end -}}
{{- end -}}

{{/* Resolved mode: "full" or "kubeletOnly". */}}
{{- define "leansignal-agent.nodeCollector.mode" -}}
{{- $m := (include "leansignal-agent.nodeCollector.values" . | fromYaml).mode | default "auto" -}}
{{- if not (has $m (list "auto" "full" "kubeletOnly")) -}}
{{- fail (printf "nodeCollector.mode %q: use auto, full or kubeletOnly" $m) -}}
{{- end -}}
{{- if eq $m "auto" -}}
{{- if has (include "leansignal-agent.nodeCollector.psaLevel" .) (list "baseline" "restricted") -}}kubeletOnly{{- else -}}full{{- end -}}
{{- else -}}
{{- $m -}}
{{- end -}}
{{- end -}}

{{- define "leansignal-agent.nodeCollector.hostMetricsOn" -}}
{{- $nc := include "leansignal-agent.nodeCollector.values" . | fromYaml -}}
{{- if and (eq (include "leansignal-agent.nodeCollector.mode" .) "full") $nc.hostMetrics.enabled -}}true{{- end -}}
{{- end -}}

{{- define "leansignal-agent.nodeCollector.logsOn" -}}
{{- $nc := include "leansignal-agent.nodeCollector.values" . | fromYaml -}}
{{- if and (eq (include "leansignal-agent.nodeCollector.mode" .) "full") $nc.logs.enabled .Values.logs.enabled -}}true{{- end -}}
{{- end -}}

{{- define "leansignal-agent.nodeCollector.needsHostPath" -}}
{{- if or (include "leansignal-agent.nodeCollector.hostMetricsOn" .) (include "leansignal-agent.nodeCollector.logsOn" .) -}}true{{- end -}}
{{- end -}}

{{- define "leansignal-agent.nodeCollector.fullname" -}}
{{- printf "%s-node" (include "leansignal-agent.fullname" . | trunc 58 | trimSuffix "-") -}}
{{- end -}}

{{/* Own app.kubernetes.io/name, so neither the agent Service nor the agent
     Deployment's (immutable) name+instance selector ever matches these pods. */}}
{{- define "leansignal-agent.nodeCollector.selectorLabels" -}}
app.kubernetes.io/name: {{ printf "%s-node" (include "leansignal-agent.name" .) | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: node-collector
{{- end -}}

{{- define "leansignal-agent.nodeCollector.labels" -}}
{{ include "leansignal-agent.nodeCollector.selectorLabels" . }}
app.kubernetes.io/part-of: {{ include "leansignal-agent.name" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
{{- end -}}

{{- define "leansignal-agent.nodeCollector.serviceAccountName" -}}
{{- $sa := (include "leansignal-agent.nodeCollector.values" . | fromYaml).serviceAccount -}}
{{- if $sa.create -}}
{{- $sa.name | default (include "leansignal-agent.nodeCollector.fullname" .) -}}
{{- else -}}
{{- $sa.name | default "default" -}}
{{- end -}}
{{- end -}}

{{/* The node collector's ClusterRole/Binding (cluster-scoped: namespace prefix). */}}
{{- define "leansignal-agent.nodeCollector.clusterRoleName" -}}
{{- printf "%s-%s" .Release.Namespace (include "leansignal-agent.nodeCollector.fullname" .) -}}
{{- end -}}

{{/* Name of the OpenShift SCC (cluster-scoped, hence the namespace prefix). */}}
{{- define "leansignal-agent.nodeCollector.sccName" -}}
{{- printf "%s-%s" .Release.Namespace (include "leansignal-agent.nodeCollector.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* recursiveReadOnly on the node collector's read-only hostPath mounts:
     plain readOnly leaves filesystems mounted BELOW the host path (e.g.
     /proc/sys/fs/binfmt_misc) writable. The field exists from Kubernetes 1.30
     (alpha, gate off) and is on by default from 1.31 (beta; GA in 1.33), so
     it is rendered from 1.31. IfPossible falls back to a plain read-only
     mount where the runtime or kernel cannot do it (containerd < 2.0, CRI-O <
     1.30, kernel < 5.12); a kubelet older than 1.30 ignores it. */}}
{{- define "leansignal-agent.nodeCollector.recursiveReadOnly" -}}
{{- if semverCompare ">=1.31-0" .Capabilities.KubeVersion.Version -}}true{{- end -}}
{{- end -}}

{{/* Automatic pod security context, by mode. full + pod logs: uid 0, because
     container log files are 0640 root:root (containerd and CRI-O). With every
     capability dropped (container securityContext) root has only the rights
     of a file's owner: it reads the root-owned log files, but it could also
     write any root-owned file on a writable mount - hence read-only host
     mounts (recursive where supported), no host /sys and never the host root
     filesystem. A non-root uid would also need the checkpoint directory
     (created by the kubelet as root) chowned by a root init container, and
     CRI-O nodes with 0600 log files would still need root. Otherwise uid
     65532 (the image's nonroot user), which the "restricted" Pod Security
     level admits. */}}
{{- define "leansignal-agent.nodeCollector.podSecurityContext" -}}
{{- $nc := include "leansignal-agent.nodeCollector.values" . | fromYaml -}}
{{- if $nc.podSecurityContext -}}
{{- toYaml $nc.podSecurityContext -}}
{{- else -}}
{{- $ctx := dict "seccompProfile" (dict "type" "RuntimeDefault") -}}
{{- if include "leansignal-agent.nodeCollector.logsOn" . -}}
{{- $_ := set $ctx "runAsNonRoot" false -}}
{{- $_ := set $ctx "runAsUser" 0 -}}
{{- $_ := set $ctx "runAsGroup" 0 -}}
{{- else -}}
{{- $_ := set $ctx "runAsNonRoot" true -}}
{{- if not (include "leansignal-agent.openshift" .) -}}
{{- $_ := set $ctx "runAsUser" 65532 -}}
{{- $_ := set $ctx "runAsGroup" 65532 -}}
{{- end -}}
{{- end -}}
{{- /* Only with hostPath mounts, like the SCC that admits spc_t: without
       them restricted-v2 applies, and it rejects a pod-chosen SELinux type. */ -}}
{{- if include "leansignal-agent.nodeCollector.needsHostPath" . -}}
{{- with $nc.seLinuxType | default (ternary "spc_t" "" (not (empty (include "leansignal-agent.openshift" .)))) -}}
{{- $_ := set $ctx "seLinuxOptions" (dict "type" .) -}}
{{- end -}}
{{- end -}}
{{- toYaml $ctx -}}
{{- end -}}
{{- end -}}
