#!/usr/bin/env bash
# Install the LeanSignal Agent on Kubernetes via Helm (OCI chart).
#
# You need your agent key, an agent name, and the tenant; the gRPC control host
# and the ingest host are derived from the tenant and domain (default
# eu11.leansignal.io):
#   LEANSIGNAL_AGENT_KEY=KEY ./k8s-install.sh --agent-name NAME --tenant TENANT
# The key can also be given as --agent-key KEY (visible in `ps` while this
# runs), or as an existing Secret: --agent-key-secret NAME (key "agent-key").
# It reaches helm in a temporary 0600 values file, never on its command line.
#
# EDGE mode (forward OTLP to a central agent; no local VM, tenant or key needed):
#   ./k8s-install.sh --agent-name NAME --central-url HOST:PORT
#
# --cluster-name NAME sets k8s_cluster_name (default: the agent name).
# A node collector runs on every node (kubelet + host metrics + pod logs);
# --node-collector-mode auto|full|kubeletOnly picks what it may read,
# --no-node-collector turns it off. Host metrics and pod logs need Pod Security
# "privileged": a namespace this script creates is labelled so; an existing one
# is never relabelled. --namespace (default leansignal) may not be default or
# kube-*. The chart creates ClusterRoles; with rights in the namespace only, have
# a cluster admin grant them and pass --no-rbac (docs/install-kubernetes.md,
# "Installing with namespace rights only").
# Advanced: override with --endpoint / --dataplane-endpoint, or --domain.
set -euo pipefail

CHART="${CHART:-oci://ghcr.io/leansignal/charts/leansignal-agent}"
RELEASE="${RELEASE:-leansignal-agent}"
NAMESPACE="${NAMESPACE:-leansignal}"
VERSION="${CHART_VERSION:-}"
AGENT_KEY="${LEANSIGNAL_AGENT_KEY:-}"; AGENT_KEY_SECRET=""; AGENT_NAME=""; TENANT=""; DOMAIN="${LEANSIGNAL_DOMAIN:-eu11.leansignal.io}"
ENDPOINT=""; DATAPLANE_ENDPOINT=""; ENABLE_VM=1
CENTRAL_URL="${CENTRAL_AGENT_GRPC_URL:-}"
CLUSTER_NAME=""; NODE_COLLECTOR=1; NC_MODE=""; NO_RBAC=0

usage() { sed -n '2,24p' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --agent-key) AGENT_KEY="$2"; shift 2;;
    --agent-key-secret) AGENT_KEY_SECRET="$2"; shift 2;;
    --agent-name) AGENT_NAME="$2"; shift 2;;
    --central-url) CENTRAL_URL="$2"; shift 2;;
    --tenant) TENANT="$2"; shift 2;;
    --domain) DOMAIN="$2"; shift 2;;
    --endpoint) ENDPOINT="$2"; shift 2;;
    --dataplane-endpoint) DATAPLANE_ENDPOINT="$2"; shift 2;;
    --namespace) NAMESPACE="$2"; shift 2;;
    --chart-version) VERSION="$2"; shift 2;;
    --no-vm) ENABLE_VM=0; shift;;
    --cluster-name) CLUSTER_NAME="$2"; shift 2;;
    --no-node-collector) NODE_COLLECTOR=0; shift;;
    --node-collector-mode) NC_MODE="$2"; shift 2;;
    --no-rbac) NO_RBAC=1; shift;;
    -h|--help) usage; exit 0;;
    *) echo "unknown option: $1" >&2; exit 1;;
  esac
done

command -v helm >/dev/null 2>&1 || { echo "helm not found" >&2; exit 1; }
[ -n "$AGENT_NAME" ] || { echo "--agent-name required" >&2; exit 1; }

# EDGE mode: forward OTLP to a central agent; no local VM, no tenant, and no
# agent key (it authenticates to nothing - the central agent does).
if [ -n "$CENTRAL_URL" ]; then MODE=edge; ENABLE_VM=0; else MODE=central; fi
[ "$MODE" = edge ] || [ -n "$AGENT_KEY" ] || [ -n "$AGENT_KEY_SECRET" ] || { echo "agent key required: LEANSIGNAL_AGENT_KEY, --agent-key or --agent-key-secret (or use --central-url for edge mode)" >&2; exit 1; }
case "$AGENT_KEY" in *[[:cntrl:]]*) echo "agent key: contains control characters" >&2; exit 1;; esac
[ "$MODE" = edge ] || [ -n "$TENANT" ] || [ -n "$ENDPOINT" ] || { echo "--tenant required (or --endpoint), or use --central-url for edge mode" >&2; exit 1; }
# Same rule as the chart's clusterName check, so a bad name fails before helm runs.
if [ -n "$CLUSTER_NAME" ] && ! grep -Eq '^[A-Za-z0-9]([A-Za-z0-9._-]{0,61}[A-Za-z0-9])?$' <<<"$CLUSTER_NAME"; then
  echo "--cluster-name: use up to 63 letters, digits, '.', '_' or '-', starting and ending with a letter or digit" >&2; exit 1
fi
case "$NC_MODE" in ""|auto|full|kubeletOnly) ;; *) echo "--node-collector-mode: auto, full or kubeletOnly" >&2; exit 1;; esac

case "$NAMESPACE" in
  default|kube-*) echo "--namespace $NAMESPACE: use a namespace of its own (default: leansignal), not default or kube-*" >&2; exit 1;;
esac

# The chart's ClusterRoles and ClusterRoleBindings (agent and node collector)
# need cluster-wide rights; without them helm fails half way with
# "clusterroles ... is forbidden". Only an explicit "no" stops here.
if [ "$NO_RBAC" -eq 0 ] && command -v kubectl >/dev/null 2>&1; then
  for r in clusterroles clusterrolebindings; do
    if [ "$(kubectl auth can-i create "$r.rbac.authorization.k8s.io" 2>/dev/null || true)" = no ]; then
      echo "error: you may not create $r, which the chart creates for the agent and the node collector. Have a cluster admin grant the ServiceAccounts ${RELEASE}-leansignal-agent and ${RELEASE}-leansignal-agent-node the chart's ClusterRole rules (docs/install-kubernetes.md, \"Installing with namespace rights only\"), then run this again with --no-rbac." >&2
      exit 1
    fi
  done
fi

# Host metrics and pod logs mount read-only hostPath volumes, which only the
# Pod Security level "privileged" admits. Only a namespace this script creates
# is labelled: an existing one keeps whatever its admin chose (the chart then
# runs the node collector kubelet-only and says so) - even with no label, as a
# cluster-wide default may apply to it on purpose.
NEEDS_PRIVILEGED=0
if [ "$NODE_COLLECTOR" -eq 1 ] && [ "$NC_MODE" != kubeletOnly ]; then NEEDS_PRIVILEGED=1; fi
LABEL_CMD="kubectl label namespace $NAMESPACE pod-security.kubernetes.io/enforce=privileged"
CREATE_NS=1
if ! command -v kubectl >/dev/null 2>&1; then
  if [ "$NEEDS_PRIVILEGED" -eq 1 ]; then
    echo "note: kubectl not found - helm creates namespace $NAMESPACE if needed; for host metrics and pod logs it needs: $LABEL_CMD" >&2
  fi
elif NS_ERR="$(kubectl get namespace "$NAMESPACE" -o name 2>&1 >/dev/null)"; then
  CREATE_NS=0
  if [ "$NEEDS_PRIVILEGED" -eq 1 ]; then
    PSA="$(kubectl get namespace "$NAMESPACE" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}' 2>/dev/null || true)"
    if [ -z "$PSA" ]; then
      echo "note: namespace $NAMESPACE exists and has no Pod Security enforce label; it is left as is. If the cluster enforces a stricter default and the node collector pods are rejected: $LABEL_CMD" >&2
    elif [ "$PSA" != privileged ] && [ "$NC_MODE" = full ]; then
      echo "note: namespace $NAMESPACE enforces Pod Security \"$PSA\", which rejects the node collector in mode full: $LABEL_CMD --overwrite" >&2
    elif [ "$PSA" != privileged ]; then
      echo "note: namespace $NAMESPACE enforces Pod Security \"$PSA\": the node collector runs kubelet-only (no host metrics, no pod logs)." >&2
    fi
  fi
elif [[ "$NS_ERR" == *NotFound* ]]; then
  echo "+ kubectl create namespace $NAMESPACE"
  kubectl create namespace "$NAMESPACE" || {
    echo "error: cannot create namespace $NAMESPACE. Ask a cluster admin to create it (for host metrics and pod logs labelled pod-security.kubernetes.io/enforce=privileged), then run this again." >&2
    exit 1
  }
  CREATE_NS=0
  if [ "$NEEDS_PRIVILEGED" -eq 1 ]; then
    echo "+ $LABEL_CMD"
    $LABEL_CMD || echo "note: labelling failed - the node collector may be rejected; the install notes say so" >&2
  fi
elif [[ "$NS_ERR" == *[Ff]orbidden* ]]; then
  # helm's --create-namespace and the chart's mode lookup would both fail.
  echo "note: you may not read namespace $NAMESPACE; assuming it exists." >&2
  if [ "$NODE_COLLECTOR" -eq 1 ] && [ -z "$NC_MODE" ]; then
    NC_MODE=kubeletOnly
    echo "note: node collector mode kubeletOnly (its Pod Security level cannot be read). For host metrics and pod logs, have an admin label it privileged and pass --node-collector-mode full." >&2
  fi
  CREATE_NS=0
else
  echo "error: kubectl get namespace $NAMESPACE: $NS_ERR" >&2; exit 1
fi

# The agent key goes to helm in a values file only this user can read, removed
# on exit - not on helm's command line (visible in `ps`, echoed below).
KEY_VALUES=""
cleanup() { if [ -n "$KEY_VALUES" ]; then rm -f "$KEY_VALUES"; fi; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

args=(upgrade --install "$RELEASE" "$CHART"
  --namespace "$NAMESPACE"
  --set "leansignal.agentName=${AGENT_NAME}"
  --set "victoria-metrics-single.enabled=$([ "$ENABLE_VM" -eq 1 ] && echo true || echo false)")

[ "$CREATE_NS" -eq 1 ]       && args+=(--create-namespace)
if [ "$MODE" = edge ]; then
  args+=(--set "leansignal.mode=edge" --set "leansignal.centralAgentGrpcUrl=${CENTRAL_URL}")
fi
if [ -n "$AGENT_KEY_SECRET" ]; then
  args+=(--set "leansignal.agentKey.existingSecret=${AGENT_KEY_SECRET}")
elif [ -n "$AGENT_KEY" ]; then
  KEY_VALUES="$(umask 077; mktemp "${TMPDIR:-/tmp}/leansignal-agent-key.XXXXXX")"
  k="${AGENT_KEY//\\/\\\\}"; k="${k//\"/\\\"}"
  printf 'leansignal:\n  agentKey:\n    value: "%s"\n' "$k" >"$KEY_VALUES"
  args+=(-f "$KEY_VALUES")
fi
[ -n "$CLUSTER_NAME" ]       && args+=(--set "clusterName=${CLUSTER_NAME}")
[ "$NODE_COLLECTOR" -eq 0 ]  && args+=(--set "nodeCollector.enabled=false")
[ "$NO_RBAC" -eq 1 ]         && args+=(--set "rbac.create=false" --set "nodeCollector.rbac.create=false")
[ -n "$NC_MODE" ]            && args+=(--set "nodeCollector.mode=${NC_MODE}")
# Pass the tenant (chart derives the control + ingest hosts), or explicit overrides.
[ -n "$TENANT" ]             && args+=(--set "leansignal.tenant=${TENANT}" --set "leansignal.domain=${DOMAIN}")
[ -n "$ENDPOINT" ]           && args+=(--set "leansignal.endpoint=${ENDPOINT}")
[ -n "$DATAPLANE_ENDPOINT" ] && args+=(--set "dataplane.endpoint=${DATAPLANE_ENDPOINT}")
[ -n "$VERSION" ]            && args+=(--version "$VERSION")

echo "+ helm ${args[*]}"
helm "${args[@]}"
