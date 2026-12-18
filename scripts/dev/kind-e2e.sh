#!/usr/bin/env bash
# Copyright 2026 LeanSignal
# SPDX-License-Identifier: Apache-2.0
#
# Developer end-to-end test of the Helm chart on kind, with every LeanSignal
# service replaced by a local stub. See docs/dev-kind.md.
#
#   scripts/dev/kind-e2e.sh up      cluster, DNS blackhole, images, stubs, chart install
#   scripts/dev/kind-e2e.sh check   assertions against what `up` made
#   scripts/dev/kind-e2e.sh edge    second kind cluster with an edge release that
#                                   forwards to the first one's gateway, plus checks
#   scripts/dev/kind-e2e.sh down    delete both clusters and the work directory
#   scripts/dev/kind-e2e.sh all     up + check (+ edge with EDGE=1) + down (KEEP=1 keeps)
#
# Nothing here may reach *.leansignal.io: the agent's endpoints are pinned to
# the stubs, the chart render is refused if a non-comment line names
# leansignal.io, and the cluster DNS answers NXDOMAIN for the whole domain
# (checked from a pod before anything is installed).
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
D=$ROOT/scripts/dev/kind-e2e
CHART_SRC=$ROOT/deploy/helm/leansignal-agent

CLUSTER=${CLUSTER:-leansignal-e2e}
EDGE_CLUSTER=${EDGE_CLUSTER:-$CLUSTER-edge}
WORKERS=${WORKERS:-2}
KIND_NODE_IMAGE=${KIND_NODE_IMAGE:-}
API_PORT=${API_PORT:-}
EDGE_API_PORT=${EDGE_API_PORT:-}
WORKDIR=${WORKDIR:-${TMPDIR:-/tmp}/leansignal-kind-e2e}
NAMESPACE=${NAMESPACE:-leansignal}
RELEASE=${RELEASE:-leansignal-agent}
CLUSTER_NAME=${CLUSTER_NAME:-kind-e2e}
EDGE_CLUSTER_NAME=${EDGE_CLUSTER_NAME:-$CLUSTER_NAME-edge}
EDGE_NODEPORT=${EDGE_NODEPORT:-30417}
AGENT_IMAGE=${AGENT_IMAGE:-leansignal-agent:e2e-local}
AGENT_BINARY=${AGENT_BINARY:-}
AGENT_VERSION=${AGENT_VERSION:-}
AGENT_REPO=${AGENT_REPO:-LeanSignal/leansignal-agent}
REBUILD_IMAGE=${REBUILD_IMAGE:-0}
STUB_IMAGE=${STUB_IMAGE:-leansignal-e2e-controlstub:dev}
CHART_DEPS_DIR=${CHART_DEPS_DIR:-}
TIMEOUT=${TIMEOUT:-300}
FAKE_KEY=ls-e2e-FAKE-agent-key-0000000000000000

FULL=$RELEASE-leansignal-agent
VM_SVC=$RELEASE-victoria-metrics-single-server
KA=$WORKDIR/$CLUSTER.kubeconfig
KB=$WORKDIR/$EDGE_CLUSTER.kubeconfig
CHART=$WORKDIR/chart

log() { printf '\n== %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
ka() { kubectl --kubeconfig "$KA" "$@"; }
kb() { kubectl --kubeconfig "$KB" "$@"; }
urlenc() { jq -rn --arg s "$1" '$s|@uri'; }

PASS=0 FAIL=0
ok() { printf 'PASS  %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf 'FAIL  %s\n' "$*"; FAIL=$((FAIL + 1)); }
# eventually <seconds> <description> <command...>: retry until the command
# succeeds; its stdout is the observed value printed with the result.
eventually() {
  local t=$1 desc=$2 out end
  shift 2
  end=$((SECONDS + t))
  while :; do
    if out=$("$@" 2>&1); then ok "$desc: $out"; return 0; fi
    if ((SECONDS >= end)); then bad "$desc: $out"; return 1; fi
    sleep 5
  done
}

need() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null || die "$c not found in PATH"; done
}

docker_arch() { docker version -f '{{.Server.Arch}}'; }

# ---------------------------------------------------------------- cluster ---

# create_cluster <name> <workers> <api port|''> <pod subnet|''> <svc subnet|''> <kubeconfig>
create_cluster() {
  local name=$1 workers=$2 port=$3 pods=$4 svcs=$5 kc=$6 cfg i
  if grep -qx "$name" <<<"$(kind get clusters 2>/dev/null)"; then
    log "kind cluster $name exists, reusing it"
    kind get kubeconfig --name "$name" >"$kc"
    return
  fi
  cfg=$WORKDIR/$name.kind.yaml
  {
    echo 'kind: Cluster'
    echo 'apiVersion: kind.x-k8s.io/v1alpha4'
    echo 'networking:'
    echo '  apiServerAddress: "127.0.0.1"'
    [ -z "$port" ] || echo "  apiServerPort: $port"
    [ -z "$pods" ] || echo "  podSubnet: \"$pods\""
    [ -z "$svcs" ] || echo "  serviceSubnet: \"$svcs\""
    echo 'nodes:'
    echo '  - role: control-plane'
    [ -z "$KIND_NODE_IMAGE" ] || echo "    image: $KIND_NODE_IMAGE"
    for ((i = 0; i < workers; i++)); do
      echo '  - role: worker'
      [ -z "$KIND_NODE_IMAGE" ] || echo "    image: $KIND_NODE_IMAGE"
    done
  } >"$cfg"
  log "creating kind cluster $name (1 control-plane + $workers worker(s))"
  kind create cluster --name "$name" --config "$cfg" --kubeconfig "$kc" --wait 180s
}

# The blackhole: an authoritative NXDOMAIN zone for leansignal.io in CoreDNS,
# with `log` so every attempt shows up in the CoreDNS logs.
BLACKHOLE='# leansignal-kind-e2e blackhole: every name under leansignal.io is NXDOMAIN
leansignal.io:53 {
    errors
    log
    template ANY ANY leansignal.io {
        rcode NXDOMAIN
    }
}'

blackhole_dns() { # <kubeconfig>
  local kc=$1 cf
  cf=$(kubectl --kubeconfig "$kc" -n kube-system get cm coredns -o jsonpath='{.data.Corefile}')
  if grep -q 'leansignal-kind-e2e blackhole' <<<"$cf"; then
    log "CoreDNS blackhole for leansignal.io already present"
    return
  fi
  log "adding the leansignal.io NXDOMAIN zone to CoreDNS"
  kubectl --kubeconfig "$kc" -n kube-system patch cm coredns --type merge \
    -p "$(jq -n --arg c "$BLACKHOLE"$'\n'"$cf" '{data:{Corefile:$c}}')"
  kubectl --kubeconfig "$kc" -n kube-system rollout restart deploy/coredns
  kubectl --kubeconfig "$kc" -n kube-system rollout status deploy/coredns --timeout=120s
}

# dns_check <kubeconfig>: from a pod, every leansignal.io name must be NXDOMAIN
# and cluster names must still resolve. Records the pod IP (its own queries are
# the only expected entries in the CoreDNS log).
dns_check() {
  local kc=$1 phase ip
  kubectl --kubeconfig "$kc" -n default delete pod ls-dnscheck --ignore-not-found --wait=true >/dev/null
  kubectl --kubeconfig "$kc" -n default run ls-dnscheck --image=busybox:1.37.0 --restart=Never --command -- sh -c '
fail=0
for n in leansignal.io cc.leansignal.io api.leansignal.io grpc.leansignal.io ingest.leansignal.io \
         e2e-grpc.eu11.leansignal.io e2e-metrics-ingest.eu11.leansignal.io \
         e2e-logs-ingest.eu11.leansignal.io e2e-traces-ingest.eu11.leansignal.io; do
  for q in "$n" "$n."; do
    if out=$(nslookup "$q" 2>&1) && ! echo "$out" | grep -qi "NXDOMAIN\|can.t find"; then
      echo "LEAK  $q resolves"; echo "$out"; fail=1
    else
      echo "OK    $q -> NXDOMAIN"
    fi
  done
done
if nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1; then echo "OK    kubernetes.default resolves"; else echo "FAIL  cluster DNS broken"; fail=1; fi
echo "RESULT fail=$fail"; exit $fail' >/dev/null
  kubectl --kubeconfig "$kc" -n default wait --for=jsonpath='{.status.phase}'=Succeeded pod/ls-dnscheck --timeout=180s >/dev/null 2>&1 || true
  kubectl --kubeconfig "$kc" -n default logs ls-dnscheck >&2
  phase=$(kubectl --kubeconfig "$kc" -n default get pod ls-dnscheck -o jsonpath='{.status.phase}')
  ip=$(kubectl --kubeconfig "$kc" -n default get pod ls-dnscheck -o jsonpath='{.status.podIP}')
  echo "$ip" >>"$kc.dnscheck-ips"
  kubectl --kubeconfig "$kc" -n default delete pod ls-dnscheck --wait=false >/dev/null
  [ "$phase" = Succeeded ]
}

# ----------------------------------------------------------------- images ---

download_release() { # <vX.Y.Z> -> path of the extracted binary on stdout
  local ver=$1 arch dir base tgz
  arch=$(docker_arch)
  dir=$WORKDIR/release-$ver
  tgz=leansignal-agent_${ver#v}_linux_${arch}.tar.gz
  base=https://github.com/$AGENT_REPO/releases/download/$ver
  mkdir -p "$dir"
  log "downloading $base/$tgz"
  curl -fsSL -o "$dir/$tgz" "$base/$tgz"
  curl -fsSL -o "$dir/checksums.txt" "$base/checksums.txt"
  (cd "$dir" && grep " $tgz\$" checksums.txt | sha256sum -c -) >&2 || die "checksum mismatch for $tgz"
  tar -xzf "$dir/$tgz" -C "$dir" leansignal-agent
  echo "$dir/leansignal-agent"
}

build_agent_image() {
  local bin=$AGENT_BINARY ctx
  if [ "$REBUILD_IMAGE" != 1 ] && docker image inspect "$AGENT_IMAGE" >/dev/null 2>&1; then
    log "agent image $AGENT_IMAGE exists (REBUILD_IMAGE=1 rebuilds it)"
    return
  fi
  if [ -z "$bin" ] && [ -n "$AGENT_VERSION" ]; then bin=$(download_release "$AGENT_VERSION"); fi
  if [ -z "$bin" ] && [ -x "$ROOT/_build/leansignal-agent" ]; then bin=$ROOT/_build/leansignal-agent; fi
  if [ -z "$bin" ]; then
    if [[ $AGENT_IMAGE == */* ]]; then
      log "pulling $AGENT_IMAGE"
      docker pull "$AGENT_IMAGE"
      return
    fi
    die "no agent binary: run 'make build' (linux, same arch as docker), or set AGENT_BINARY=<path>, AGENT_VERSION=vX.Y.Z or AGENT_IMAGE=ghcr.io/leansignal/leansignal-agent:X.Y.Z"
  fi
  [ -x "$bin" ] || die "$bin is not an executable"
  log "building $AGENT_IMAGE from $bin with the repo Dockerfile"
  ctx=$WORKDIR/agent-image
  rm -rf "$ctx"
  mkdir -p "$ctx/config"
  cp "$bin" "$ctx/leansignal-agent"
  cp "$ROOT/config/agent-config.example.yaml" "$ctx/config/"
  cp "$ROOT/Dockerfile" "$ctx/Dockerfile"
  docker build -t "$AGENT_IMAGE" "$ctx"
}

build_stub_image() {
  local ctx=$WORKDIR/controlstub-image
  log "building the control stub image $STUB_IMAGE"
  rm -rf "$ctx"
  mkdir -p "$ctx"
  (cd "$D/controlstub" && CGO_ENABLED=0 GOOS=linux GOARCH=$(docker_arch) go build -trimpath -o "$ctx/controlstub" .)
  cp "$D/controlstub/Dockerfile" "$ctx/"
  docker build -t "$STUB_IMAGE" "$ctx"
}

# ------------------------------------------------------------------ chart ---

prepare_chart() {
  log "copying the chart to $CHART (dependencies never land in the worktree)"
  rm -rf "$CHART"
  cp -a "$CHART_SRC" "$CHART"
  rm -rf "$CHART/charts" "$CHART/Chart.lock"
  if [ -n "$CHART_DEPS_DIR" ]; then
    mkdir -p "$CHART/charts"
    cp "$CHART_DEPS_DIR"/*.tgz "$CHART/charts/"
  else
    helm dependency update "$CHART" >/dev/null
  fi
}

# render_guard <out file> <helm template args...>: refuse any non-comment line
# that names leansignal.io.
render_guard() {
  local out=$1
  shift
  helm template "$@" >"$out"
  if grep -n 'leansignal\.io' "$out" | grep -v '^[0-9]*:[[:space:]]*#'; then
    die "rendered manifests ($out) reference leansignal.io outside comments - refusing to install"
  fi
  log "render guard: $(grep -c '^kind:' "$out") objects, no non-comment leansignal.io reference"
}

central_args() {
  printf '%s\n' "$RELEASE" "$CHART" -n "$NAMESPACE" -f "$D/values-central.yaml" \
    --set "image.repository=${AGENT_IMAGE%:*}" --set "image.tag=${AGENT_IMAGE##*:}" \
    --set image.pullPolicy=Never --set "clusterName=$CLUSTER_NAME" \
    --set "leansignal.agentKey.value=$FAKE_KEY"
}

# ---------------------------------------------------------------- commands ---

cmd_up() {
  need docker kind kubectl helm jq go curl
  mkdir -p "$WORKDIR"
  create_cluster "$CLUSTER" "$WORKERS" "$API_PORT" "" "" "$KA"
  blackhole_dns "$KA"
  log "DNS check from a pod (must be NXDOMAIN for every leansignal.io name)"
  dns_check "$KA" || die "the cluster DNS still resolves leansignal.io - not installing anything"

  build_agent_image
  build_stub_image
  log "loading images into $CLUSTER"
  kind load docker-image --name "$CLUSTER" "$AGENT_IMAGE" "$STUB_IMAGE"

  log "stubs (namespace ls-stubs)"
  sed "s#__CONTROL_STUB_IMAGE__#$STUB_IMAGE#" "$D/stubs.yaml" | ka apply -f -
  for d in central-vm central-loki central-tempo ingest-gw control-stub; do
    ka -n ls-stubs rollout status "deploy/$d" --timeout=300s
  done

  prepare_chart
  local args=()
  mapfile -t args < <(central_args)
  render_guard "$WORKDIR/rendered-central.yaml" "${args[@]}"

  log "installing $RELEASE into namespace $NAMESPACE (Pod Security: privileged)"
  ka create namespace "$NAMESPACE" --dry-run=client -o yaml | ka apply -f -
  ka label namespace "$NAMESPACE" pod-security.kubernetes.io/enforce=privileged --overwrite
  helm --kubeconfig "$KA" upgrade --install "${args[@]}" --wait --timeout 10m
  ka apply -f "$D/smoke.yaml"
  ka -n e2e-smoke rollout status deploy/smoke-logger --timeout=180s
  log "up: done. KUBECONFIG=$KA"
}

nodes_of() { kubectl --kubeconfig "$1" get nodes --no-headers | wc -l; }
vm_local() { ka get --raw "/api/v1/namespaces/$NAMESPACE/services/$VM_SVC:8428/proxy/api/v1/query?query=$(urlenc "$1")"; }
vm_central() { ka get --raw "/api/v1/namespaces/ls-stubs/services/central-vm:8428/proxy/api/v1/query?query=$(urlenc "$1")"; }
loki_local() { ka get --raw "/api/v1/namespaces/$NAMESPACE/services/$FULL-loki:3100/proxy/loki/api/v1/query?query=$(urlenc "$1")"; }
loki_central() { # the tenant Loki needs X-Scope-OrgID, which the API proxy cannot add
  ka -n ls-stubs exec deploy/ingest-gw -- wget -qO- --header 'X-Scope-OrgID: e2e' \
    "http://central-loki.ls-stubs.svc.cluster.local:3100/loki/api/v1/query?query=$(urlenc "$1")"
}
stub() { ka get --raw "/api/v1/namespaces/ls-stubs/services/control-admin:8090/proxy/$1"; }
gw_lines() { ka -n ls-stubs logs deploy/ingest-gw | grep '^{' || true; }
scalar() { jq -r '.data.result[0].value[1] // "0" | tonumber | floor'; }
nresults() { jq '.data.result | length'; }

# --- individual checks: print the observation, succeed when it holds -------

c_vm_nodes() { # <query fn> <cluster name> <want>
  local n
  n=$("$1" "count by (k8s_node_name) (k8s_node_cpu_usage{k8s_cluster_name=\"$2\"})" | nresults)
  echo "$n node(s) with k8s_node_cpu_usage, want $3"
  [ "$n" -eq "$3" ]
}
c_ds() {
  local want ready updated
  read -r want ready updated <<<"$(ka -n "$NAMESPACE" get ds "$FULL-node" -o jsonpath='{.status.desiredNumberScheduled} {.status.numberReady} {.status.updatedNumberScheduled}')"
  echo "desired=$want ready=$ready up-to-date=$updated, want $NODES"
  [ "$want" -eq "$NODES" ] && [ "$ready" -eq "$NODES" ] && [ "$updated" -eq "$NODES" ]
}
c_modes() { # <cluster name> <want central> <want edge>
  local r c e
  r=$(vm_local "count by (leansignal_mode) (otelcol_process_uptime_seconds_total{k8s_cluster_name=\"$1\"})")
  c=$(jq -r '[.data.result[] | select(.metric.leansignal_mode=="central") | .value[1]][0] // "0"' <<<"$r")
  e=$(jq -r '[.data.result[] | select(.metric.leansignal_mode=="edge") | .value[1]][0] // "0"' <<<"$r")
  echo "central=$c edge=$e, want central=$2 edge=$3"
  [ "$c" = "$2" ] && [ "$e" = "$3" ]
}
c_nc_failed() {
  local sent failed
  sent=$(vm_local "sum(otelcol_exporter_sent_metric_points_total{exporter=\"otlp/central\",k8s_cluster_name=\"$CLUSTER_NAME\"})" | scalar)
  failed=$(vm_local "sum(otelcol_exporter_send_failed_metric_points_total{exporter=\"otlp/central\",k8s_cluster_name=\"$CLUSTER_NAME\"}) or vector(0)" | scalar)
  echo "node collectors sent $sent metric points to the gateway, failed $failed"
  [ "$sent" -gt 0 ] && [ "$failed" -eq 0 ]
}
c_local_logs() {
  local n
  n=$(loki_local 'sum(count_over_time({k8s_namespace_name="e2e-smoke"}[10m]))' | scalar)
  echo "$n e2e-smoke lines in the local Loki"
  [ "$n" -gt 0 ]
}
c_stream() {
  local s
  s=$(stub state)
  echo "streams=$(jq '.streams | length' <<<"$s") hello=$(jq -r '.streams[0].hello // ""' <<<"$s")"
  [ "$(jq '.streams | length' <<<"$s")" -eq 1 ] && [ -n "$(jq -r '.streams[0].hello // ""' <<<"$s")" ]
}
c_no_forwarding() {
  local n
  n=$(gw_lines | jq -s '[.[] | select(.signal=="metrics" or .signal=="logs" or .signal=="traces")] | length')
  echo "$n pushes at the ingest gateway"
  [ "$n" -eq 0 ]
}
c_demand_applied() { # <hash>
  local h
  h=$(stub state | jq -r '.streams[0].last_ping.demand_hash // "none"')
  echo "agent echoes demand_hash=$h, stub hash=$1"
  [ "$h" = "$1" ]
}
c_central_metric() {
  c_vm_nodes vm_central "$CLUSTER_NAME" "$NODES"
}
c_central_not_demanded() {
  local l c
  l=$(vm_local "count(container_cpu_usage{k8s_cluster_name=\"$CLUSTER_NAME\"})" | scalar)
  c=$(vm_central 'count(container_cpu_usage) or vector(0)' | scalar)
  echo "container_cpu_usage (not demanded): local $l series, central $c"
  [ "$l" -gt 0 ] && [ "$c" -eq 0 ]
}
c_central_logs() {
  local n o
  n=$(loki_central 'sum(count_over_time({k8s_namespace_name="e2e-smoke"}[10m]))' | scalar)
  o=$(loki_central 'sum(count_over_time({k8s_namespace_name="kube-system"}[10m]))' | scalar)
  echo "central Loki: e2e-smoke (demanded) $n lines, kube-system (not demanded) $o"
  [ "$n" -gt 0 ] && [ "$o" -eq 0 ]
}
c_gateway_auth() {
  local s
  s=$(gw_lines | jq -s -c '[.[] | select(.signal=="metrics" or .signal=="logs")] |
      {pushes: length, ok: ([.[] | select(.auth_ok==1 and .status>=200 and .status<300)] | length),
       by_signal: (group_by(.signal) | map({(.[0].signal): length}) | add)}')
  echo "$s"
  [ "$(jq '.pushes' <<<"$s")" -gt 0 ] && [ "$(jq '.pushes == .ok' <<<"$s")" = true ]
}
c_cc_canary() {
  local n
  n=$(gw_lines | jq -s '[.[] | select(.signal=="cc-resolve")] | length')
  echo "$n control-center lookups"
  [ "$n" -eq 0 ]
}
c_dns_leaks() { # <kubeconfig>: only the DNS-check pods may have asked for leansignal.io
  local kc=$1 allowed='' all others seen
  [ ! -f "$kc.dnscheck-ips" ] || allowed=$(sort -u "$kc.dnscheck-ips" | sed 's/\./\\./g' | paste -sd'|')
  all=$(kubectl --kubeconfig "$kc" -n kube-system logs -l k8s-app=kube-dns --tail=-1 |
    grep 'leansignal\.io\. ' | grep -v 'cluster\.local' || true)
  others=$(grep -Ev "\] (${allowed:-none}):" <<<"$all" || true)
  # The DNS check's own queries prove the canary logs at all (they are lost
  # only if CoreDNS restarted since).
  seen=$(grep -c . <<<"$all" || true)
  echo "logged leansignal.io queries: $seen in total, $(grep -c . <<<"$others" || true) from pods other than the DNS check"
  printf '%s\n' "$others" | head -5
  [ "$seen" -gt 0 ] && [ -z "$others" ]
}

cmd_check() {
  need kubectl helm jq
  [ -f "$KA" ] || die "no kubeconfig at $KA - run 'up' first"
  NODES=$(nodes_of "$KA")
  log "checks against $CLUSTER ($NODES nodes), release $RELEASE in $NAMESPACE"

  local leak
  leak=$(helm --kubeconfig "$KA" -n "$NAMESPACE" get manifest "$RELEASE" | grep -n 'leansignal\.io' | grep -v '^[0-9]*:[[:space:]]*#' || true)
  if [ -z "$leak" ]; then ok "installed manifest names no leansignal.io outside comments"
  else bad "installed manifest names leansignal.io outside comments: $leak"; fi

  # helm --wait returns once all but maxUnavailable (1) collectors are ready,
  # so right after an upgrade the last one may still be starting.
  eventually 120 "node collector DaemonSet" c_ds || true

  local target
  target=$(ka -n "$NAMESPACE" get cm "$FULL-node" -o jsonpath='{.data.config\.yaml}' | grep -A1 '^  otlp/central:' | sed -n 's/.*endpoint: *//p' | tr -d '"')
  if [ "$target" = "$FULL.$NAMESPACE.svc:4317" ]; then ok "node collectors export to $target"
  else bad "node collectors export to '$target', want $FULL.$NAMESPACE.svc:4317"; fi

  local eps
  eps=$(ka -n "$NAMESPACE" get endpointslices -l "kubernetes.io/service-name=$FULL" -o json |
    jq '[.items[].endpoints[]? | select(.conditions.ready)] | length')
  if [ "$eps" -eq 1 ]; then ok "Service $FULL has 1 ready endpoint (the gateway pod)"
  else bad "Service $FULL has $eps ready endpoints, want 1"; fi

  eventually "$TIMEOUT" "local VM: kubelet stats from every node" c_vm_nodes vm_local "$CLUSTER_NAME" "$NODES" || true
  eventually "$TIMEOUT" "local VM: one gateway and one node collector per node report themselves" c_modes "$CLUSTER_NAME" 1 "$NODES" || true
  eventually "$TIMEOUT" "node collector -> gateway exports" c_nc_failed || true
  eventually "$TIMEOUT" "local Loki: pod logs from the node collectors" c_local_logs || true
  eventually 120 "control stub: one stream with a Hello" c_stream || true

  # Fail-closed before any demand: the stub starts "not ready" and pushes nothing.
  if c_no_forwarding >/dev/null; then ok "nothing forwarded before a demand set: $(c_no_forwarding)"
  else bad "forwarded before any demand: $(c_no_forwarding)"; fi

  log "pushing $D/demand.json through the control stub"
  local hash
  hash=$(ka create --raw /api/v1/namespaces/ls-stubs/services/control-admin:8090/proxy/demand -f "$D/demand.json" | jq -r .hash)
  eventually 120 "agent applied the demand set" c_demand_applied "$hash" || true
  eventually "$TIMEOUT" "central VM: demanded k8s_node_cpu_usage from every node" c_central_metric || true
  eventually 60 "central VM: an undemanded metric stays local" c_central_not_demanded || true
  eventually "$TIMEOUT" "central Loki: demanded e2e-smoke logs, nothing else" c_central_logs || true
  eventually 30 "ingest gateway: every push authenticated and accepted" c_gateway_auth || true
  eventually 5 "control-center canary not called" c_cc_canary || true
  eventually 5 "CoreDNS: no leansignal.io query from any agent pod" c_dns_leaks "$KA" || true

  printf '\nRESULT pass=%d fail=%d\n' "$PASS" "$FAIL"
  [ "$FAIL" -eq 0 ]
}

cmd_edge() {
  need docker kind kubectl helm jq
  [ -f "$KA" ] || die "no kubeconfig at $KA - run 'up' first"
  NODES=$(nodes_of "$KA")

  log "exposing only the gateway's OTLP/gRPC port of $CLUSTER on NodePort $EDGE_NODEPORT"
  local sel
  sel=$(ka -n "$NAMESPACE" get svc "$FULL" -o json | jq -c '.spec.selector')
  jq -n --arg ns "$NAMESPACE" --arg name "$FULL-otlp-remote" --argjson sel "$sel" --argjson np "$EDGE_NODEPORT" '
    {apiVersion:"v1", kind:"Service", metadata:{name:$name, namespace:$ns},
     spec:{type:"NodePort", selector:$sel,
           ports:[{name:"otlp-grpc", port:4317, targetPort:"otlp-grpc", nodePort:$np, protocol:"TCP"}]}}' |
    ka apply -f -
  local ip
  ip=$(ka get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
  local central=$ip:$EDGE_NODEPORT

  create_cluster "$EDGE_CLUSTER" 0 "$EDGE_API_PORT" 10.245.0.0/16 10.97.0.0/16 "$KB"
  blackhole_dns "$KB"
  dns_check "$KB" || die "the edge cluster DNS still resolves leansignal.io - not installing anything"
  kind load docker-image --name "$EDGE_CLUSTER" "$AGENT_IMAGE"
  [ -d "$CHART" ] || prepare_chart

  local args=("$RELEASE" "$CHART" -n "$NAMESPACE" -f "$D/values-edge.yaml"
    --set "image.repository=${AGENT_IMAGE%:*}" --set "image.tag=${AGENT_IMAGE##*:}"
    --set image.pullPolicy=Never --set "clusterName=$EDGE_CLUSTER_NAME"
    --set "leansignal.centralAgentGrpcUrl=$central")
  render_guard "$WORKDIR/rendered-edge.yaml" "${args[@]}"
  log "installing the edge release in $EDGE_CLUSTER -> $central"
  kb create namespace "$NAMESPACE" --dry-run=client -o yaml | kb apply -f -
  kb label namespace "$NAMESPACE" pod-security.kubernetes.io/enforce=privileged --overwrite
  helm --kubeconfig "$KB" upgrade --install "${args[@]}" --wait --timeout 10m

  local enodes
  enodes=$(nodes_of "$KB")
  log "edge checks ($EDGE_CLUSTER: $enodes node(s), forwarding to $central)"
  eventually "$TIMEOUT" "central's local VM: kubelet stats from every edge node" c_vm_nodes vm_local "$EDGE_CLUSTER_NAME" "$enodes" || true
  # edge cluster: its edge Deployment + one node collector per node, all mode edge
  eventually "$TIMEOUT" "central's local VM: the edge release and its node collectors report themselves" c_modes "$EDGE_CLUSTER_NAME" 0 $((enodes + 1)) || true
  c_edge_logs() {
    local n
    n=$(loki_local "sum(count_over_time({k8s_cluster_name=\"$EDGE_CLUSTER_NAME\"}[10m]))" | scalar)
    echo "$n lines from $EDGE_CLUSTER_NAME in the central local Loki"
    [ "$n" -gt 0 ]
  }
  eventually "$TIMEOUT" "central's local Loki: pod logs from the edge cluster" c_edge_logs || true
  c_edge_errors() {
    # "Exporting failed. Will retry" (info) while the edge Deployment starts is
    # expected; "Dropping data" (error) is loss.
    local logs r d
    logs=$(kb -n "$NAMESPACE" logs -l "app.kubernetes.io/instance=$RELEASE" --tail=-1 --prefix)
    r=$(grep -c 'Will retry the request' <<<"$logs" || true)
    d=$(grep -c 'Dropping data' <<<"$logs" || true)
    echo "edge cluster logs: $d 'Dropping data', $r 'Will retry' (startup)"
    [ "$d" -eq 0 ]
  }
  eventually 5 "edge cluster: nothing dropped on the way to the gateway" c_edge_errors || true
  eventually 5 "edge CoreDNS: no leansignal.io query from any agent pod" c_dns_leaks "$KB" || true
  printf '\nRESULT pass=%d fail=%d\n' "$PASS" "$FAIL"
  [ "$FAIL" -eq 0 ]
}

cmd_down() {
  need kind
  local c
  for c in "$EDGE_CLUSTER" "$CLUSTER"; do
    if grep -qx "$c" <<<"$(kind get clusters 2>/dev/null)"; then kind delete cluster --name "$c"; fi
  done
  rm -rf "$WORKDIR"
}

cmd_all() {
  local rc=0
  cmd_up
  cmd_check || rc=1
  if [ "${EDGE:-0}" = 1 ]; then cmd_edge || rc=1; fi
  if [ "${KEEP:-0}" = 1 ]; then log "KEEP=1: clusters kept, KUBECONFIG=$KA"; else cmd_down; fi
  return "$rc"
}

case ${1:-} in
up) cmd_up ;;
check) cmd_check ;;
edge) cmd_edge ;;
down) cmd_down ;;
all) cmd_all ;;
*)
  sed -n '6,13p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
  ;;
esac
