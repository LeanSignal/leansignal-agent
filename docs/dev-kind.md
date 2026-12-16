# Developer end-to-end test on kind

`scripts/dev/kind-e2e.sh` installs the Helm chart from this checkout into a
local [kind](https://kind.sigs.k8s.io/) cluster and checks that the pieces work
together: node collectors → agent → local stores, the control stream, demand
filtering, and forwarding of the demanded subset to "LeanSignal". LeanSignal
itself is **stubbed**; nothing in the test talks to `*.leansignal.io`.

It is a developer tool, not CI: it needs Docker, and it builds images and
creates clusters on your machine.

## Quick start

```bash
make build                         # or set AGENT_BINARY / AGENT_VERSION / AGENT_IMAGE, see below
scripts/dev/kind-e2e.sh up         # cluster, DNS blackhole, images, stubs, chart (about 3 min)
scripts/dev/kind-e2e.sh check      # assertions, ends with RESULT pass=N fail=0 (about 1-2 min)
scripts/dev/kind-e2e.sh edge       # optional: a second cluster forwarding to the first one
scripts/dev/kind-e2e.sh down       # delete both clusters and the work directory
EDGE=1 scripts/dev/kind-e2e.sh all # up + check + edge + down (KEEP=1 keeps the clusters)
```

Requirements: `docker`, `kind`, `kubectl`, `helm`, `jq`, `go` (for the control
stub), `curl`. Your user must be able to run `docker` without sudo.

The script never touches `~/.kube/config`: each cluster gets its own
kubeconfig in the work directory, printed at the end of `up`:

```bash
export KUBECONFIG=${TMPDIR:-/tmp}/leansignal-kind-e2e/leansignal-e2e.kubeconfig
kubectl -n leansignal get pods -o wide
```

## What `up` does

1. **Cluster.** `kind create cluster` named `$CLUSTER` (default
   `leansignal-e2e`), 1 control-plane and `$WORKERS` workers (default 2). An
   existing cluster of that name is reused.
2. **DNS blackhole.** Adds an authoritative zone for `leansignal.io` to
   CoreDNS that answers **NXDOMAIN** for every name and logs each query. A
   busybox pod then looks up `leansignal.io`, `cc.`, `api.`, `grpc.`,
   `ingest.` and the `e2e-*.eu11.` hosts; if any resolves, the script stops
   before installing anything.
3. **Images.** The agent image is built with the repo `Dockerfile` from a
   linux binary of the docker host's architecture: `AGENT_BINARY=<path>`, else
   the release `AGENT_VERSION=vX.Y.Z` downloaded from GitHub and checked against
   `checksums.txt`, else `_build/leansignal-agent` from `make build`. Set
   `AGENT_IMAGE=ghcr.io/leansignal/leansignal-agent:X.Y.Z` to pull the
   published image instead. An existing `AGENT_IMAGE` (default
   `leansignal-agent:e2e-local`) is reused unless `REBUILD_IMAGE=1`. The control
   stub (`scripts/dev/kind-e2e/controlstub`, a separate Go module) is built and
   both images are `kind load`ed.
4. **Stubs** in namespace `ls-stubs` (`scripts/dev/kind-e2e/stubs.yaml`).
5. **Chart.** The chart is copied to the work directory and its
   VictoriaMetrics dependency fetched there (`CHART_DEPS_DIR=<dir with the
   .tgz>` skips the download), so nothing is written into the worktree. The
   render is **refused** if any non-comment line names `leansignal.io`. Then
   namespace `leansignal` is created, labelled
   `pod-security.kubernetes.io/enforce=privileged`, and the release
   `leansignal-agent` is installed with
   `scripts/dev/kind-e2e/values-central.yaml` plus the image, `clusterName`
   (`kind-e2e`) and the fake key.
6. **Smoke workload.** `e2e-smoke/smoke-logger` logs one line every 2 s.

## What is stubbed, and how far the stubs go

| Production | Stub | Differences |
|---|---|---|
| Control center (`cc.leansignal.io`, tenant → region) | Service `ls-stubs/cc`, a **canary** | The values pin `leansignal.domain=stub.invalid`, so the agent never asks. Any request is logged, and the answer points at `*.cc-canary.invalid` (NXDOMAIN). `check` fails if it was called. |
| lean-api control stream (`<tenant>-grpc`) | `controlstub` behind `ls-stubs/control:9090`, plaintext h2c | Checks `x-agent-key` (only the fake key), pushes a demand set on connect, re-pushes when the agent's ping echoes another hash (same FNV hash as lean-api), acks index messages and discards them. No agent registry, no dashboards or rules, so demand sets are given by hand. State is in memory: a restarted stub pushes nothing until a demand is set again. |
| Tenant ingress + forward-auth (`<tenant>-{metrics,logs,traces}-ingest`) | nginx `ingest-gw` behind Services `metrics-ingest`, `logs-ingest`, `traces-ingest` | Accepts exactly `Bearer <fake key>` (else 401), sets `X-Scope-OrgID` itself. Traces go to org `e2e__<X-Lean-Trace-Rule>`; unlike lean-api it accepts any rule id. No vmauth limits, no TLS. One JSON log line per request. |
| Tenant VictoriaMetrics, Loki, Tempo | `central-vm`, `central-loki` (org `e2e`), `central-tempo` | Single binaries on emptyDir. |

The agent itself, the chart, the node collectors and the local stores are the
real thing. The image built from a release binary carries the binary of that
release, while chart and collector configs come from this checkout.

Fake key: `ls-e2e-FAKE-agent-key-0000000000000000`.

## What `check` asserts

Each line prints `PASS` or `FAIL` with what it saw; the run ends with
`RESULT pass=N fail=M` and exits non-zero on any failure.

- The installed manifest names no `leansignal.io` outside comments.
- The node collector DaemonSet has DESIRED = READY = UP-TO-DATE = nodes.
- The node collectors' config exports to
  `leansignal-agent-leansignal-agent.leansignal.svc:4317`, and that Service has
  exactly one ready endpoint (the agent pod).
- Local VictoriaMetrics: `k8s_node_cpu_usage` from every node; one
  `leansignal_mode="central"` and one `"edge"` per node in
  `otelcol_process_uptime_seconds_total`; the node collectors sent metric
  points to the agent and none failed.
- Local Loki has the smoke pod's logs.
- The control stub has one stream, with the agent's Hello.
- **Fail-closed:** before any demand set, the ingest gateway has received
  nothing.
- After `scripts/dev/kind-e2e/demand.json` is pushed through the stub's admin
  API: the agent echoes its hash; the central VM gets `k8s_node_cpu_usage` from
  every node but not the undemanded `container_cpu_usage` (which is in the
  local VM); the central Loki gets the `e2e-smoke` logs but none from
  `kube-system`; every push to the gateway was authenticated and accepted.
- Safety: the control-center canary was not called, and CoreDNS logged no
  `leansignal.io` query from any pod except the DNS check pod (and did log
  those, so the canary works).

`check` asserts against the state `up` leaves: an ingest gateway that has
received nothing yet and a control stub with no demand set. A second `check`
on the same clusters fails the fail-closed assertion, because the first
one's pushes are still in the gateway log. To run it again, reset the stubs
first. Stop the agent before the gateway restarts: it keeps its demand set
in memory and would push to the new gateway.

```bash
kubectl -n leansignal scale deploy/leansignal-agent-leansignal-agent --replicas=0
kubectl -n ls-stubs rollout restart deploy/control-stub deploy/ingest-gw
kubectl -n ls-stubs rollout status deploy/control-stub && kubectl -n ls-stubs rollout status deploy/ingest-gw
scripts/dev/kind-e2e.sh up      # helm upgrade puts the agent back at 1 replica
scripts/dev/kind-e2e.sh check
```

The CoreDNS assertion reads the whole CoreDNS log. A `leansignal.io` lookup
from any pod other than the DNS check (your own `nslookup`, for example)
fails it until CoreDNS restarts; `up` then runs the DNS check again.

## `edge`: a second cluster

`edge` creates a second, single-node cluster `$EDGE_CLUSTER` (pod and service
subnets `10.245.0.0/16` and `10.97.0.0/16`) with the same DNS blackhole and
installs the chart there in **edge** mode (`values-edge.yaml`) with
`clusterName=kind-e2e-edge`. To reach the first cluster's agent it:

- adds a Service of type NodePort in the first cluster that selects the
  agent pod and exposes **only** port 4317 (nodePort `$EDGE_NODEPORT`, default
  30417);
- sets `leansignal.centralAgentGrpcUrl=<first cluster node IP>:30417`. kind
  clusters share the `kind` docker network, so the node IP is reachable from
  the other cluster's pods.

It then checks, in the first cluster's local stores, kubelet stats from every
edge node, the edge Deployment and its node collectors reporting themselves
(all `leansignal_mode="edge"`, `k8s_cluster_name="kind-e2e-edge"`), and pod
logs from the edge cluster, and that nothing was dropped in the edge cluster.
"Exporting failed. Will retry" lines from the first seconds, while the edge
Deployment starts, are expected and counted separately.

## Looking around

```bash
export KUBECONFIG=${TMPDIR:-/tmp}/leansignal-kind-e2e/leansignal-e2e.kubeconfig
P=/api/v1/namespaces

# what reached "LeanSignal": one JSON line per push
kubectl -n ls-stubs logs deploy/ingest-gw | grep '^{' | tail
# control stream state: streams, Hello, last ping and its demand hash
kubectl get --raw $P/ls-stubs/services/control-admin:8090/proxy/state | jq .
# set another demand set (POST through the API server proxy)
kubectl create --raw $P/ls-stubs/services/control-admin:8090/proxy/demand -f my-demand.json
# local VM, without a port-forward
kubectl get --raw "$P/leansignal/services/leansignal-agent-victoria-metrics-single-server:8428/proxy/api/v1/query?query=up"
# central VM
kubectl get --raw "$P/ls-stubs/services/central-vm:8428/proxy/api/v1/label/__name__/values"
```

## Settings

| Variable | Default | |
|---|---|---|
| `CLUSTER`, `EDGE_CLUSTER` | `leansignal-e2e`, `<CLUSTER>-edge` | kind cluster names |
| `WORKERS` | `2` | worker nodes of the first cluster (the edge cluster has none) |
| `KIND_NODE_IMAGE` | kind's default | e.g. `kindest/node:v1.33.1` |
| `API_PORT`, `EDGE_API_PORT` | random | host port of each API server (127.0.0.1) |
| `WORKDIR` | `${TMPDIR:-/tmp}/leansignal-kind-e2e` | kubeconfigs, chart copy, renders |
| `NAMESPACE`, `RELEASE` | `leansignal`, `leansignal-agent` | as in the install docs |
| `CLUSTER_NAME`, `EDGE_CLUSTER_NAME` | `kind-e2e`, `<CLUSTER_NAME>-edge` | the charts' `clusterName` |
| `AGENT_IMAGE`, `AGENT_BINARY`, `AGENT_VERSION`, `REBUILD_IMAGE` | see "What `up` does" | |
| `CHART_DEPS_DIR` | unset | directory with `victoria-metrics-single-*.tgz` |
| `EDGE_NODEPORT` | `30417` | NodePort for the agent's OTLP/gRPC in the first cluster |
| `TIMEOUT` | `300` | seconds each polled check may take |

## Limits

- The DNS blackhole only covers pods that use the cluster DNS. The kind nodes
  themselves (image pulls) and any `hostNetwork` pod use the host's resolver.
  The chart uses no `hostNetwork`.
- Host-installed agents are not covered; on a host there is no blackhole, so
  every `LEANSIGNAL_*_ENDPOINT` and `LEANSIGNAL_DOMAIN` must be pinned by hand.
- Traces are not asserted (no trace demand in `demand.json`).
- The stub is not lean-api; see the table above. Real tenant behaviour (rule
  validation, limits, TLS) is not tested here.
