#!/usr/bin/env bash
# Render the Helm chart across its modes and check the output: every
# {central, edge} x {node collector off, full, kubeletOnly} x {OpenShift off, on}
# combination plus a few edge cases, a `helm upgrade --reuse-values` simulation
# from the last release, kubeconform on everything rendered and, with AGENT
# set, `leansignal-agent validate` on every rendered collector config.
#
# Works on a COPY of the chart (dependency build writes charts/ and Chart.lock;
# some checks swap values.yaml or a helper), so the repo stays untouched.
#
# Usage: scripts/ci/helm-test.sh
# Env:
#   HELM, KUBECONFORM  binaries (default: from PATH; kubeconform is skipped if absent)
#   CHART              chart directory (default: deploy/helm/leansignal-agent)
#   OUT                output directory for the renders (default: a temp dir)
#   REUSE_FROM         git ref of the release to simulate --reuse-values from
#                      (default: v0.9.0; skipped if the ref is not available)
#   AGENT              leansignal-agent binary: also run `validate` on every
#                      rendered collector config (scripts/ci/validate-configs.sh;
#                      needs docker; skipped if unset)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HELM="${HELM:-helm}"
KUBECONFORM="${KUBECONFORM:-kubeconform}"
SRC="${CHART:-$REPO_ROOT/deploy/helm/leansignal-agent}"
OUT="${OUT:-$(mktemp -d)}"
REUSE_FROM="${REUSE_FROM:-v0.9.0}"
REL=lsa; NS=leansignal
FULL="$REL-leansignal-agent"

mkdir -p "$OUT"
W="$OUT/chart"
rm -rf "$W"; cp -r "$SRC" "$W"
[ -d "$W/charts" ] || "$HELM" dependency build "$W" >/dev/null

FAILED=0
ok()  { echo "ok    $*"; }
bad() { echo "FAIL  $*"; FAILED=1; }

# render <name> [helm args...]: the full manifest goes to $OUT/<name>.yaml and
# each template's documents to $OUT/<name>/<template file>.
render() {
  local name=$1; shift
  if ! "$HELM" template "$REL" "${CHART_DIR:-$W}" -n "$NS" "$@" >"$OUT/$name.yaml" 2>"$OUT/$name.err"; then
    bad "$name: helm template failed: $(cat "$OUT/$name.err")"; return 1
  fi
  rm -rf "${OUT:?}/$name"; mkdir -p "$OUT/$name"
  awk -v d="$OUT/$name" '/^# Source: /{n=$3; sub(/^[^\/]*\/templates\//,"",n); gsub("/","_",n); f=d"/"n} f{print >> f}' "$OUT/$name.yaml"
}
# t <name> <template>: path of one template's rendered documents
t() { echo "$OUT/$1/$2"; }
# found <name> <template> <fixed string>: in a non-comment line?
# Not grep -q: it exits at the first match, the first grep can then die of
# SIGPIPE, and with pipefail a match read as "not found" now and then.
found() { [ -f "$(t "$1" "$2")" ] && grep -v '^[[:space:]]*#' "$(t "$1" "$2")" | grep -F -- "$3" >/dev/null; }
# has/hasnt <name> <template> <fixed string> <what>
has()   { if found "$1" "$2" "$3"; then ok "$1: $4"; else bad "$1: $4 (no '$3' in $2)"; fi; }
hasnt() { if found "$1" "$2" "$3"; then bad "$1: $4 ('$3' in $2)"; else ok "$1: $4"; fi; }
exists()  { if [ -f "$(t "$1" "$2")" ]; then ok "$1: renders $2"; else bad "$1: $2 missing"; fi; }
missing() { if [ -f "$(t "$1" "$2")" ]; then bad "$1: $2 rendered"; else ok "$1: no $2"; fi; }
# clusterscoped <name>: "Kind/name" of every cluster-scoped object rendered
clusterscoped() {
  awk '/^---/{k=""; m=0} /^kind: /{k=$2} /^metadata:/{m=1; next}
       m && /^  name: /{ if (k ~ /^(ClusterRole|ClusterRoleBinding|SecurityContextConstraints)$/) print k "/" $2; m=0 }' "$OUT/$1.yaml" | sort
}

# NOTES.txt: helm template never renders it, so a chart copy renders a copy of
# it (outside templates/, which .Files cannot read) as a ConfigMap through tpl.
NC="$OUT/chart-notes"
rm -rf "$NC"; cp -r "$W" "$NC"; cp "$W/templates/NOTES.txt" "$NC/notes.txt"
cat >"$NC/templates/zz-notes.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata: {name: notes}
data:
  notes: |
{{ tpl (.Files.Get "notes.txt") . | indent 4 }}
EOF
# notes <name> [helm args...]: the rendered NOTES, checked with has/hasnt <name> notes ...
notes() { local name=$1; shift; CHART_DIR="$NC" render "$name" --show-only templates/zz-notes.yaml "$@" && mv "$OUT/$name/zz-notes.yaml" "$OUT/$name/notes"; }

CENTRAL=(--set leansignal.tenant=t --set leansignal.agentKey.value=k)
EDGE=(--set leansignal.centralAgentGrpcUrl=central.example.svc:4317 --set victoria-metrics-single.enabled=false)

# ---- the matrix -----------------------------------------------------------
for mode in central edge; do
  for nc in off full kubeletOnly; do
    for os in off on; do
      n="$mode-nc_$nc-os_$os"
      args=()
      if [ "$mode" = central ]; then args+=("${CENTRAL[@]}"); else args+=("${EDGE[@]}"); fi
      if [ "$nc" = off ]; then args+=(--set nodeCollector.enabled=false); else args+=(--set "nodeCollector.mode=$nc"); fi
      [ "$os" = on ] && args+=(--set openshift.enabled=true)
      render "$n" "${args[@]}" || continue

      # Agent identity and cluster name, own data only.
      hasnt "$n" configmap.yaml "action: upsert" "identity attributes use insert"
      has "$n" configmap.yaml 'service.instance.id: "${env:LEANSIGNAL_AGENT_NAME}"' "agent self-telemetry instance is the agent name"
      has "$n" service.yaml "app.kubernetes.io/component: agent" "Service selects the agent pod only"
      has "$n" deployment.yaml 'value: "host.name=lsa"' "agent host.name pinned to the cluster name"
      if [ "$mode" = central ]; then
        has "$n" configmap.yaml 'resource.attributes["leansignal.mode"] == "central"' "cluster name only on the agent's own data"
        has "$n" configmap.yaml "resource, transform/cluster_name, batch" "transform/cluster_name in logs/traces pipelines"
        has "$n" configmap.yaml "allocatable_types_to_report:" "k8s_cluster allocatable"
        has "$n" configmap.yaml "max_recv_msg_size_mib: 16" "OTLP gRPC accepts 16 MiB"
      else
        has "$n" configmap.yaml "key: k8s.cluster.name" "edge stamps its cluster name"
        hasnt "$n" configmap.yaml "transform/cluster_name" "edge has no own-data filter"
        has "$n" configmap.yaml "logs/all:" "edge forwards logs"
        has "$n" configmap.yaml "traces/all:" "edge forwards traces"
        missing "$n" secret.yaml
      fi

      # Cluster-scoped names carry the namespace (two same-named releases).
      has "$n" rbac.yaml "name: $NS-$FULL" "agent ClusterRole/Binding named <namespace>-<fullname>"
      if clusterscoped "$n" | grep -Ev "^[A-Za-z]+/$NS-" >"$OUT/$n.unprefixed"; then
        bad "$n: cluster-scoped objects without the namespace prefix: $(tr '\n' ' ' <"$OUT/$n.unprefixed")"
      else ok "$n: every cluster-scoped name starts with the namespace"; fi
      if [ "$nc" = off ]; then
        missing "$n" node-collector-daemonset.yaml
        has "$n" configmap.yaml "kubeletstats:" "legacy kubeletstats on the agent"
        has "$n" rbac.yaml "nodes/stats" "agent ClusterRole keeps nodes/stats"
      else
        exists "$n" node-collector-daemonset.yaml
        hasnt "$n" configmap.yaml "kubeletstats:" "no kubeletstats on the agent"
        hasnt "$n" rbac.yaml "nodes/stats" "agent ClusterRole without nodes/stats"
        has "$n" node-collector-configmap.yaml "endpoint: \"$FULL.$NS.svc:4317\"" "node collector sends to this release's Service"
        has "$n" node-collector-configmap.yaml "level: normal" "node self-metrics at level normal"
        has "$n" node-collector-configmap.yaml 'service.instance.id: "${env:K8S_NODE_NAME}"' "node self-telemetry instance is the node"
        # Waiting never times out on v0.141: no API server, no healthy pod.
        has "$n" node-collector-configmap.yaml "wait_for_metadata: false" "k8sattributes does not block startup"
        hasnt "$n" node-collector-configmap.yaml "wait_for_metadata: true" "k8sattributes never waits for the pod cache"
        has "$n" node-collector-daemonset.yaml 'value: "lsa/$(K8S_NODE_NAME)"' "node agent name <cluster>/<node>"
        has "$n" node-collector-rbac.yaml "name: $NS-$FULL-node" "node ClusterRole/Binding named <namespace>-<fullname>-node"
        for s in LEANSIGNAL_AGENT_KEY secretKeyRef "privileged:" hostNetwork hostPID; do
          hasnt "$n" node-collector-daemonset.yaml "$s" "DaemonSet without $s"
        done
        if grep -qE 'path: "?/"?$' "$(t "$n" node-collector-daemonset.yaml)"; then bad "$n: host / mounted"; else ok "$n: host / not mounted"; fi
        for s in "readOnlyRootFilesystem: true" "allowPrivilegeEscalation: false" "- ALL" "type: RuntimeDefault"; do
          has "$n" node-collector-daemonset.yaml "$s" "DaemonSet $s"
        done
        if [ "$nc" = full ]; then
          has "$n" node-collector-daemonset.yaml "runAsUser: 0" "full: uid 0 (pod log files are root 0640)"
          has "$n" node-collector-daemonset.yaml "path: /var/log/pods" "full: pod logs mounted"
          has "$n" node-collector-daemonset.yaml "path: /proc" "full: host /proc mounted"
          # Host /sys left cgroupfs & co. writable for uid 0; hostmetrics needs only /proc.
          hasnt "$n" node-collector-daemonset.yaml "path: /sys" "full: host /sys not mounted"
          hasnt "$n" node-collector-daemonset.yaml "/hostfs/sys" "full: nothing at /hostfs/sys"
          # helm's built-in Kubernetes version is >= 1.31.
          has "$n" node-collector-daemonset.yaml "recursiveReadOnly: IfPossible" "full: host mounts recursively read-only"
          has "$n" node-collector-configmap.yaml "filelog/pods:" "full: pod logs collected"
          has "$n" node-collector-configmap.yaml "/var/log/pods/kube-system_*/*/*.log" "full: kube-system excluded"
          has "$n" node-collector-configmap.yaml "/var/log/pods/${NS}_$FULL-node-*/agent/*.log" "full: own pods excluded"
          has "$n" node-collector-configmap.yaml "root_path: /hostfs" "full: hostmetrics on /hostfs"
          # Loki refuses entries over 256 KiB: cut unsplit lines there, drop the rest quietly.
          has "$n" node-collector-configmap.yaml "        max_log_size: 262144" "full: filelog cuts lines at 256 KiB"
          has "$n" node-collector-configmap.yaml "id: drop-cut-off-rest" "full: cut-off pieces dropped before the container parser"
          hasnt "$n" node-collector-configmap.yaml "type: router" "full: no Docker branch without dockerContainers"
          hasnt "$n" node-collector-configmap.yaml "filesystem:" "full: no filesystem scraper (no host rootfs)"
        else
          hasnt "$n" node-collector-daemonset.yaml "hostPath" "kubeletOnly: no hostPath"
          hasnt "$n" node-collector-daemonset.yaml "recursiveReadOnly" "kubeletOnly: no recursiveReadOnly"
          has "$n" node-collector-daemonset.yaml "runAsNonRoot: true" "kubeletOnly: non-root"
          hasnt "$n" node-collector-configmap.yaml "filelog" "kubeletOnly: no pod logs"
          hasnt "$n" node-collector-configmap.yaml "hostmetrics" "kubeletOnly: no host metrics"
          hasnt "$n" node-collector-daemonset.yaml "seLinuxOptions" "kubeletOnly: no SELinux override"
          missing "$n" node-collector-scc.yaml
          [ "$os" = off ] && has "$n" node-collector-daemonset.yaml "runAsUser: 65532" "kubeletOnly: uid 65532"
        fi
      fi

      if [ "$os" = on ]; then
        hasnt "$n" deployment.yaml "runAsUser" "OpenShift: no fixed uid on the agent"
        hasnt "$n" node-collector-daemonset.yaml "runAsUser: 65532" "OpenShift: no fixed uid on a kubelet-only collector"
        [ "$mode" = central ] && hasnt "$n" loki.yaml "runAsUser" "OpenShift: no fixed uid on Loki"
        [ "$mode" = central ] && hasnt "$n" tempo.yaml "runAsUser" "OpenShift: no fixed uid on Tempo"
        has "$n" configmap.yaml "distribution: openshift" "OpenShift: k8s_cluster distribution"
        has "$n" rbac.yaml "clusterresourcequotas" "OpenShift: cluster quota RBAC"
        if [ "$nc" = full ]; then
          exists "$n" node-collector-scc.yaml
          has "$n" node-collector-rbac.yaml "securitycontextconstraints" "OpenShift: SCC use grant"
          has "$n" node-collector-daemonset.yaml "type: spc_t" "OpenShift: SELinux spc_t"
        fi
      else
        has "$n" deployment.yaml "runAsUser: 65532" "agent keeps uid 65532"
        missing "$n" node-collector-scc.yaml
      fi
    done
  done
done

# ---- edge cases -------------------------------------------------------------
render example -f "$W/values-example.yaml" --set leansignal.agentKey.value=k
exists example node-collector-daemonset.yaml

render named "${CENTRAL[@]}" --set clusterName=prod-eu1 --set leansignal.agentName=gw1
has named configmap.yaml '"k8s.cluster.name"], "prod-eu1")' "clusterName stamped"
has named deployment.yaml 'value: "gw1"' "agentName names the agent"
has named node-collector-daemonset.yaml 'value: "prod-eu1/$(K8S_NODE_NAME)"' "node agent name from clusterName"

render agentname "${CENTRAL[@]}" --set "leansignal.agentName=My Agent (eu)!"
has agentname deployment.yaml 'value: "My Agent (eu)!"' "agentName kept verbatim as the agent name"
has agentname configmap.yaml '"k8s.cluster.name"], "My-Agent-eu")' "cluster name derived from agentName, sanitised"

if "$HELM" template "$REL" "$W" -n "$NS" "${CENTRAL[@]}" --set clusterName=bad/name >/dev/null 2>"$OUT/badname.err"; then
  bad "invalid clusterName accepted"
elif grep -q 'clusterName "bad/name"' "$OUT/badname.err"; then ok "invalid clusterName rejected"; else bad "invalid clusterName: $(cat "$OUT/badname.err")"; fi
if "$HELM" template "$REL" "$W" -n "$NS" "${CENTRAL[@]}" --set nodeCollector.mode=nope >/dev/null 2>"$OUT/badmode.err"; then
  bad "invalid nodeCollector.mode accepted"
else ok "invalid nodeCollector.mode rejected"; fi

# maxLogSize + one 16 KiB partial must stay under Loki's 256 KiB.
render maxlog-ok "${CENTRAL[@]}" --set nodeCollector.mode=full --set nodeCollector.logs.maxLogSize=245760
has maxlog-ok node-collector-configmap.yaml "max_log_size: 245760" "maxLogSize 245760 accepted"
if "$HELM" template "$REL" "$W" -n "$NS" "${CENTRAL[@]}" --set nodeCollector.mode=full --set nodeCollector.logs.maxLogSize=245761 >/dev/null 2>"$OUT/maxlog.err"; then
  bad "maxLogSize over 240 KiB accepted"
elif grep -q 'maxLogSize 245761: use at most 245760' "$OUT/maxlog.err"; then ok "maxLogSize over 240 KiB rejected"; else bad "maxLogSize: $(cat "$OUT/maxlog.err")"; fi

render options "${CENTRAL[@]}" --set networkPolicy.enabled=true --set nodeCollector.kubeletStats.volumes.enabled=true \
  --set-json 'nodeCollector.logs.excludeNamespaces=[]' --set nodeCollector.hostMetrics.enabled=false \
  --set-json 'nodeCollector.tolerations=[]' --set nodeCollector.kubeletStats.insecureSkipVerify=false
has options networkpolicy.yaml "app.kubernetes.io/component: node-collector" "NetworkPolicy admits the node collectors"
has options networkpolicy.yaml "- namespaceSelector: {}" "NetworkPolicy default: every pod"
hasnt options networkpolicy.yaml "ipBlock" "NetworkPolicy: no ipBlock by default"
render np-cidrs "${CENTRAL[@]}" --set networkPolicy.enabled=true --set-json 'networkPolicy.otlpFromCIDRs=["10.20.0.0/16","192.168.1.0/24"]'
has np-cidrs networkpolicy.yaml 'cidr: "10.20.0.0/16"' "otlpFromCIDRs: first range"
has np-cidrs networkpolicy.yaml 'cidr: "192.168.1.0/24"' "otlpFromCIDRs: second range"
has np-cidrs networkpolicy.yaml "- namespaceSelector: {}" "otlpFromCIDRs keeps the in-cluster default"
has options node-collector-rbac.yaml "nodes/pods" "volumes: nodes/pods"
has options node-collector-configmap.yaml "extra_metadata_labels: [k8s.volume.type]" "volumes: volume metadata"
has options node-collector-configmap.yaml "insecure_skip_verify: false" "kubelet TLS verification can be enabled"
hasnt options node-collector-configmap.yaml "kube-system" "excludeNamespaces can be emptied"
hasnt options node-collector-configmap.yaml "hostmetrics" "hostMetrics can be disabled"
hasnt options node-collector-daemonset.yaml "path: /proc" "no /proc mount without host metrics"
hasnt options node-collector-daemonset.yaml "tolerations:" "tolerations can be emptied"

# OpenShift, mode full, nothing that needs hostPath: no SCC is rendered, so
# restricted-v2 applies - and it rejects a pod that picks its SELinux type.
render os-nohostpath "${CENTRAL[@]}" --set openshift.enabled=true --set nodeCollector.mode=full \
  --set nodeCollector.hostMetrics.enabled=false --set nodeCollector.logs.enabled=false
missing os-nohostpath node-collector-scc.yaml
hasnt os-nohostpath node-collector-daemonset.yaml "hostPath" "OpenShift, nothing on the host: no hostPath"
hasnt os-nohostpath node-collector-daemonset.yaml "seLinuxOptions" "OpenShift without the SCC: no SELinux type"

# recursiveReadOnly: on by default from Kubernetes 1.31 (alpha, gate off, in
# 1.30). On every read-only host mount from 1.31, on none before.
rro() { grep -c "recursiveReadOnly: IfPossible" "$(t "$1" node-collector-daemonset.yaml)" || true; }
for kv in 1.31.0 1.31.4-eks-1234567 1.35.0; do
  render "rro-$kv" "${CENTRAL[@]}" --set nodeCollector.mode=full --set nodeCollector.logs.dockerContainers=true --kube-version "$kv"
  c=$(rro "rro-$kv")
  if [ "$c" = 3 ]; then ok "rro-$kv: /proc, /var/log/pods and docker containers recursively read-only"; else bad "rro-$kv: recursiveReadOnly on $c of 3 host mounts"; fi
  hasnt "rro-$kv" node-collector-daemonset.yaml "path: /sys" "host /sys not mounted"
done
# dockerContainers: Docker JSON lines get their own branch (merge 16 KiB pieces, drop the "\n").
for s in "id: runtime-format" "format: docker" "id: docker-partials" "is_last_entry: 'body endsWith \"\\n\"'" "id: docker-newline" "id: parsed"; do
  has rro-1.31.0 node-collector-configmap.yaml "$s" "dockerContainers: $s"
done
has rro-1.31.0 node-collector-configmap.yaml "output: parsed" "dockerContainers: CRI lines skip the Docker branch"
for kv in 1.29.0 1.30.9; do
  render "rro-$kv" "${CENTRAL[@]}" --set nodeCollector.mode=full --set nodeCollector.logs.dockerContainers=true --kube-version "$kv"
  hasnt "rro-$kv" node-collector-daemonset.yaml "recursiveReadOnly" "no recursiveReadOnly before 1.31"
  has "rro-$kv" node-collector-daemonset.yaml "path: /var/log/pods" "still mounts pod logs"
done
hasnt rro-1.31.0 node-collector-daemonset.yaml "mountPropagation" "no mountPropagation (recursiveReadOnly needs None)"

# Two releases of the same name in different namespaces (an edge next to its
# central): no cluster-scoped name in common, and every binding points at its
# own release's role.
render twins-a "${CENTRAL[@]}" --set openshift.enabled=true --set nodeCollector.mode=full -n ns-a
render twins-b "${EDGE[@]}" --set openshift.enabled=true --set nodeCollector.mode=full -n ns-b
clusterscoped twins-a >"$OUT/twins-a.names"; clusterscoped twins-b >"$OUT/twins-b.names"
if [ "$(wc -l <"$OUT/twins-a.names")" -ge 5 ] && [ "$(wc -l <"$OUT/twins-b.names")" -ge 5 ]; then
  ok "twins: both render ClusterRoles, ClusterRoleBindings and the SCC"
else bad "twins: expected >= 5 cluster-scoped objects each ($(tr '\n' ' ' <"$OUT/twins-a.names"))"; fi
common="$(comm -12 "$OUT/twins-a.names" "$OUT/twins-b.names")"
if [ -z "$common" ]; then ok "twins: same release name in two namespaces, no cluster-scoped name collides"
else bad "twins: cluster-scoped names collide: $common"; fi
for x in a b; do
  for role in "ns-$x-$FULL" "ns-$x-$FULL-node"; do
    if grep -A2 '^  kind: ClusterRole$' "$OUT/twins-$x.yaml" | grep -x "  name: $role" >/dev/null; then
      ok "twins-$x: a binding refers to ClusterRole $role"; else bad "twins-$x: no roleRef to $role"; fi
  done
done

# Several replicas must not share one service.instance.id: keep the random one.
render replicas "${CENTRAL[@]}" --set replicaCount=2
hasnt replicas configmap.yaml "service.instance.id" "replicaCount 2: no fixed instance id"

render nologs "${CENTRAL[@]}" --set logs.enabled=false
hasnt nologs node-collector-configmap.yaml "filelog" "logs.enabled=false: no pod logs"
hasnt nologs node-collector-daemonset.yaml "runAsUser: 0" "no pod logs: not root"

render longname "${CENTRAL[@]}" --set fullnameOverride=a-very-long-release-name-that-goes-on-and-on-for-sixty-chars
if grep -qE '/var/log/pods/leansignal_.{58}\*/agent/\*\.log' "$(t longname node-collector-configmap.yaml)"; then
  ok "longname: self-exclusion uses the 58-char pod-name prefix"; else bad "longname: self-exclusion prefix"; fi

# auto mode on a namespace that enforces restricted: stub the lookup.
rm -rf "$OUT/chart-restricted"; cp -r "$W" "$OUT/chart-restricted"
sed -i 's|{{- \$ns := lookup "v1" "Namespace" "" .Release.Namespace -}}|{{- $ns := dict "metadata" (dict "labels" (dict "pod-security.kubernetes.io/enforce" "restricted")) -}}|' \
  "$OUT/chart-restricted/templates/_helpers.tpl"
CHART_DIR="$OUT/chart-restricted" render auto-restricted "${CENTRAL[@]}"
hasnt auto-restricted node-collector-daemonset.yaml "hostPath" "auto on a restricted namespace: kubelet-only"
has auto-restricted node-collector-daemonset.yaml "runAsUser: 65532" "auto on a restricted namespace: non-root"
CHART_DIR="$OUT/chart-restricted" render auto-restricted-full "${CENTRAL[@]}" --set nodeCollector.mode=full
has auto-restricted-full node-collector-daemonset.yaml "path: /var/log/pods" "explicit mode full is not overridden"

# Install notes: edge mode names the central and skips central-only lines;
# an edge with no cluster name of its own is warned about.
notes notes-edge "${EDGE[@]}"
has notes-edge notes "Mode:           edge - forwarding to the central agent at central.example.svc:4317" "edge notes: mode and central"
for s in "Tenant:" "Local VM:" "bundled local VictoriaMetrics is disabled"; do
  hasnt notes-edge notes "$s" "edge notes: no '$s'"
done
has notes-edge notes "WARNING: no clusterName set" "edge notes: warns without clusterName"
notes notes-edge-named "${EDGE[@]}" --set clusterName=prod-us1
hasnt notes-edge-named notes "WARNING: no clusterName set" "edge notes: no warning with clusterName"
notes notes-central "${CENTRAL[@]}"
has notes-central notes "Tenant:         t" "central notes: tenant"
hasnt notes-central notes "WARNING: no clusterName set" "central notes: no cluster name warning"
hasnt notes-central notes "no nodeCollector block" "central notes: no reuse-values note"
notes notes-central-nonc "${CENTRAL[@]}" --set nodeCollector.enabled=false
hasnt notes-central-nonc notes "no nodeCollector block" "notes, node collector off on purpose: no reuse-values note"

# The checklist for a config the chart does not manage prints with or without
# the node collector; its node collector items only with it.
notes notes-own-nc "${CENTRAL[@]}" --set config.existingConfigMap=mine
has notes-own-nc notes "allocatable_types_to_report" "own config notes: k8s_cluster items"
has notes-own-nc notes "has no kubeletstats receiver" "own config notes: node collector items"
notes notes-own-nonc "${CENTRAL[@]}" --set config.existingConfigMap=mine --set nodeCollector.enabled=false
has notes-own-nonc notes "allocatable_types_to_report" "own config notes without node collector: k8s_cluster items"
hasnt notes-own-nonc notes "has no kubeletstats receiver" "own config notes without node collector: no node collector items"

# An installer without `get` on namespaces: lookup errors out (only NotFound
# yields an empty result). An explicit mode must not need it - NOTES included.
rm -rf "$OUT/chart-forbidden"; cp -r "$NC" "$OUT/chart-forbidden"
sed -i 's|{{- \$ns := lookup "v1" "Namespace" "" .Release.Namespace -}}|{{- $ns := fail "namespaces is forbidden" -}}|' \
  "$OUT/chart-forbidden/templates/_helpers.tpl"
for m in full kubeletOnly; do
  CHART_DIR="$OUT/chart-forbidden" render "forbidden-$m" "${CENTRAL[@]}" --set "nodeCollector.mode=$m" &&
    exists "forbidden-$m" zz-notes.yaml
done
if "$HELM" template "$REL" "$OUT/chart-forbidden" -n "$NS" "${CENTRAL[@]}" >/dev/null 2>&1; then
  bad "forbidden: lookup stub not reached in mode auto"; else ok "forbidden: lookup stub reached in mode auto"; fi

# The helper's built-in nodeCollector defaults must equal values.yaml: render
# with the block removed from values.yaml (as after --reuse-values) and compare.
rm -rf "$OUT/chart-nodefaults"; cp -r "$W" "$OUT/chart-nodefaults"
awk '/^nodeCollector:/{skip=1; next} skip && /^[^ #]/{skip=0} !skip' "$W/values.yaml" >"$OUT/chart-nodefaults/values.yaml"
CHART_DIR="$OUT/chart-nodefaults" render nodefaults "${CENTRAL[@]}" --set nodeCollector.enabled=true
render default-full "${CENTRAL[@]}" --set nodeCollector.enabled=true
if diff -u "$OUT/default-full.yaml" "$OUT/nodefaults.yaml" >"$OUT/nodefaults.diff"; then
  ok "built-in nodeCollector defaults match values.yaml"
else bad "built-in nodeCollector defaults differ from values.yaml (see $OUT/nodefaults.diff)"; fi

# helm upgrade --reuse-values from the last release reuses THAT chart's values.yaml.
if OLD_VALUES="$(git -C "$REPO_ROOT" show "$REUSE_FROM:deploy/helm/leansignal-agent/values.yaml" 2>/dev/null)"; then
  rm -rf "$OUT/chart-reuse"; cp -r "$W" "$OUT/chart-reuse"
  printf '%s\n' "$OLD_VALUES" >"$OUT/chart-reuse/values.yaml"
  CHART_DIR="$OUT/chart-reuse" render reuse "${CENTRAL[@]}"
  missing reuse node-collector-daemonset.yaml
  has reuse configmap.yaml "kubeletstats:" "reuse: legacy kubeletstats kept"
  has reuse configmap.yaml "transform/cluster_name" "reuse: cluster name still stamped"
  rm -rf "$OUT/chart-reuse-notes"; cp -r "$NC" "$OUT/chart-reuse-notes"
  printf '%s\n' "$OLD_VALUES" >"$OUT/chart-reuse-notes/values.yaml"
  NC="$OUT/chart-reuse-notes" notes reuse-notes "${CENTRAL[@]}"
  has reuse-notes notes "no nodeCollector block" "reuse notes: say the node collector is off and why"
  CHART_DIR="$OUT/chart-reuse" render reuse-nc "${CENTRAL[@]}" --set nodeCollector.enabled=true
  exists reuse-nc node-collector-daemonset.yaml
  has reuse-nc node-collector-daemonset.yaml "path: /var/log/pods" "reuse + nodeCollector.enabled: defaults filled in"
  hasnt reuse-nc configmap.yaml "kubeletstats:" "reuse + nodeCollector.enabled: no agent kubeletstats"
  CHART_DIR="$OUT/chart-reuse" render reuse-edge "${EDGE[@]}" --set nodeCollector.enabled=true --set nodeCollector.mode=kubeletOnly
  exists reuse-edge node-collector-daemonset.yaml
else
  echo "skip  --reuse-values simulation: $REUSE_FROM not available (git fetch --tags)"
fi

# ---- schema validation ------------------------------------------------------
if command -v "$KUBECONFORM" >/dev/null 2>&1; then
  if "$KUBECONFORM" -strict -ignore-missing-schemas -summary "$OUT"/*.yaml; then ok "kubeconform"; else bad "kubeconform"; fi
else
  echo "skip  kubeconform not installed"
fi

# ---- collector configs -----------------------------------------------------
# Every rendered agent and node collector config through `leansignal-agent
# validate`, in docker with no network (validate-configs.sh).
if [ -n "${AGENT:-}" ]; then
  if "$REPO_ROOT/scripts/ci/validate-configs.sh" "$OUT"; then ok "leansignal-agent validate"; else bad "leansignal-agent validate"; fi
else
  echo "skip  leansignal-agent validate: set AGENT to a leansignal-agent binary (needs docker)"
fi

echo "renders in $OUT"
[ "$FAILED" -eq 0 ] || { echo "helm-test: FAILED"; exit 1; }
echo "helm-test: all checks passed"
