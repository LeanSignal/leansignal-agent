# Install on Kubernetes

The agent ships as a Helm chart that deploys the collector and collects
**telemetry** — metrics, logs, and traces. It bundles a co-located store for each
signal: **VictoriaMetrics** for metrics (the upstream `victoria-metrics-single`
subchart, enable with `--set victoria-metrics-single.enabled=true`), plus
**Loki** and **Tempo** Deployments for logs and traces, both on by default in
central mode. Any of them can be swapped for a store you already run — see
[Logs & traces](#logs--traces) and
[Bring your own VictoriaMetrics](#bring-your-own-victoriametrics).

Two kinds of pod collect: the **agent** (one Deployment — cluster state, the
local stores, demand filtering, the connection to LeanSignal) and a **node
collector** on every node (a DaemonSet — kubelet and host metrics, container
logs), which forwards to the agent. See [Node collector](#node-collector).

## Install

You only need your tenant + agent key; the gRPC control host and the ingest host
are derived (`<tenant>-grpc.<domain>` / `<tenant>-ingest.<domain>`, domain
defaults to `eu11.leansignal.io` — override with `--set leansignal.domain=…`).

```bash
kubectl create namespace leansignal
# host metrics and pod logs need it - see "Node collector" below
kubectl label namespace leansignal pod-security.kubernetes.io/enforce=privileged

helm upgrade --install leansignal-agent \
  oci://ghcr.io/leansignal/charts/leansignal-agent \
  --namespace leansignal \
  --set leansignal.tenant="YOUR_TENANT" \
  --set leansignal.agentKey.value="YOUR_KEY" \
  --set clusterName="prod-eu1" \
  --set victoria-metrics-single.enabled=true
```

`clusterName` becomes the `k8s_cluster_name` label on what this cluster
produces (the Kubernetes integration filters on it); empty, it defaults to
`leansignal.agentName`, else the release name. `leansignal.agentName` sets the
agent's `leansignal_agent_name` label; empty, it defaults to the cluster name.
The `k8s-install.sh` wrapper requires `--agent-name`, takes `--cluster-name`,
`--node-collector-mode` and `--no-node-collector`, and labels the namespace
`privileged` when it carries no Pod Security label yet.

To override the derived hosts, set `leansignal.endpoint` / `dataplane.endpoint`
explicitly instead of (or alongside) `leansignal.tenant`.

Or with a values file (see [`values-example.yaml`](../deploy/helm/leansignal-agent/values-example.yaml)):

```bash
helm upgrade --install leansignal-agent \
  oci://ghcr.io/leansignal/charts/leansignal-agent \
  -n leansignal --create-namespace -f my-values.yaml
```

There is also a convenience wrapper: [`scripts/install/k8s-install.sh`](../scripts/install/k8s-install.sh).

## Edge mode (forward to a central agent)

An **edge** agent forwards OTLP to a central agent instead of running the full
pipeline — no local VM, tracker, demand filter, or control channel, so no tenant,
dataplane, or agent key is needed. Set the central agent's OTLP endpoint:

```bash
helm upgrade --install leansignal-agent-edge \
  oci://ghcr.io/leansignal/charts/leansignal-agent \
  -n leansignal --create-namespace \
  --set leansignal.agentName="edge-cluster-1" \
  --set leansignal.centralAgentGrpcUrl="central-agent.central-ns.svc:4317"
```

Setting `leansignal.centralAgentGrpcUrl` (or `leansignal.mode=edge`) switches the
rendered pipeline to the edge forwarder and leaves the bundled VM off. The central
agent's OTLP Service must be reachable and is unauthenticated by design (keep it
in-cluster / on a trusted network). The wrapper equivalent is
`k8s-install.sh --agent-name NAME --central-url HOST:PORT`.

An edge release is how a **second cluster** reports to one central agent: its
node collectors send to the edge Deployment, which forwards everything — their
pod logs included, mind the egress — to the central. Give each cluster its own
`clusterName`; the central keeps each cluster's name on its data and stamps its
own only on what it produces itself.

## Node collector

The agent pod alone sees one node: the one it runs on. So the chart also runs
the same image as a **DaemonSet**, `<release>-leansignal-agent-node`, one pod on
every Linux node (every taint tolerated; EKS Fargate and AKS virtual nodes,
which cannot run DaemonSets, are skipped). Each pod collects its node:

| Source | What | Needs |
|---|---|---|
| `kubeletstats` | node, pod and container CPU, memory, network and filesystem | the kubelet on `status.hostIP:10250` (RBAC `nodes/stats`) |
| `hostmetrics` | host CPU, load, memory, paging, disk I/O, process counts | the host's `/proc` and `/sys`, read-only |
| `filelog` | every container's logs (`/var/log/pods`), with workload labels | `/var/log/pods`, read-only, and a directory for read offsets |
| `k8sattributes` | `k8s_deployment_name` & co. on pod metrics and logs; pod logs get the workload as `service_name` | RBAC to watch the node's pods |

It forwards everything over OTLP to the agent's Service and **has no control
channel, no agent key and no tenant** — it does not count as an agent. Its data
carries `leansignal_agent_name="<cluster>/<node>"`, `host_name=<node>`,
`leansignal_mode="edge"` and `k8s_cluster_name`. The agent then stops running
its own single-node `kubeletstats`. Pod logs of `kube-system` are skipped
(`nodeCollector.logs.excludeNamespaces`; `[]` collects them too), and so are the
chart's own collectors, whose logs arrive as self-telemetry. Run the node
collector from **one release per cluster**, and turn off any pod-log or
`hostmetrics` shipping you already run into this agent (promtail/alloy, your own
DaemonSet) — or set `nodeCollector.logs.enabled=false` /
`nodeCollector.hostMetrics.enabled=false` — or everything arrives twice.

### Modes and Pod Security

| `nodeCollector.mode` | Collects | Pod |
|---|---|---|
| `full` | kubelet + host metrics + pod logs | read-only hostPath `/proc`, `/sys`, `/var/log/pods` (+ the offsets directory); uid 0, every capability dropped, no privilege escalation, read-only root filesystem, seccomp `RuntimeDefault`. Needs Pod Security **`privileged`**. |
| `kubeletOnly` | kubelet metrics only | no hostPath at all; uid 65532. Admitted by **`restricted`**. |
| `auto` (default) | `full`, unless the namespace enforces `baseline`/`restricted`: then `kubeletOnly` | as the mode it picks |

hostPath volumes are only admitted at the `privileged` level, whatever they
mount. Container log files are `0640 root:root`, hence uid 0 — with no
capabilities, root can read files it owns and nothing more, which is also why
only those paths are mounted and never the host root filesystem (the kubelet's
credentials, other pods' Secrets). The agent's own pods keep satisfying
`restricted` either way.

`auto` reads the release namespace's `pod-security.kubernetes.io/enforce`
label at install/upgrade time, and the install notes say when it fell back to
kubelet-only and what to do: label the namespace `privileged` and run the same
`helm upgrade` again, or install the chart into a dedicated `privileged`
namespace. Two things it cannot see:

- **GitOps and offline renders** — `helm template`, Argo CD, Flux, `--dry-run`
  have no cluster to ask and get `full`. **Set `nodeCollector.mode`
  explicitly there.**
- **Cluster-wide Pod Security defaults** — RKE2 with the CIS profile and k3s
  hardened enforce `restricted` on unlabelled namespaces. Label the namespace
  `privileged` (a namespace label wins over the default) or use `kubeletOnly`.

If the DaemonSet shows `DESIRED > 0` but `READY 0`, the pods were rejected:
`kubectl -n leansignal get events --field-selector reason=FailedCreate`.

### Settings

```yaml
nodeCollector:
  enabled: true          # false: no DaemonSet; the agent scrapes its own node's kubelet
  mode: auto             # full | kubeletOnly | auto
  kubeletStats:
    insecureSkipVerify: true   # kubelet certs are self-signed on kubeadm/kind; false where the cluster CA signs them
    caFile: ""                 # or a CA bundle (mount it with extraVolumes/extraVolumeMounts)
    volumes:
      enabled: false           # PVC fill metrics; needs nodes/pods (>= 1.33) or rbac.kubeletProxy
  hostMetrics:
    enabled: true
  logs:
    enabled: true
    excludeNamespaces: [kube-system]
    checkpoints:
      enabled: true            # read offsets in /var/lib/leansignal-agent/<ns>_<release> on the node
  resources:
    requests: { cpu: 100m, memory: 128Mi }
    limits: { cpu: "1", memory: 512Mi }
  priorityClassName: ""        # e.g. system-node-critical
  tolerations: [{ operator: Exists }]
```

See the chart's [`values.yaml`](../deploy/helm/leansignal-agent/values.yaml) for
the rest (`seLinuxType`, `podSecurityContext`, `nodeSelector`, `affinity`,
`extraEnv`, `existingConfigMap`, ...).

**OpenShift:** `--set openshift.enabled=true` creates a SecurityContextConstraints
for the node collector in mode `full` (hostPath, any uid, SELinux `spc_t`; not
privileged, no host namespaces or capabilities), drops the fixed uids from the
agent, Loki and Tempo pods so the default `restricted-v2` SCC assigns them, and
sets `k8s_cluster` to `distribution: openshift`. The bundled VictoriaMetrics
adapts by itself on a live install; for offline renders add
`--set global.compatibility.openshift.adaptSecurityContext=force`. SELinux
nodes elsewhere (RKE2 with SELinux, RHEL) need `nodeCollector.seLinuxType=spc_t`
to read pod logs.

**NetworkPolicy:** `networkPolicy.enabled=true` restricts ingress to the agent
pod to its OTLP (and Loki push) ports, from `networkPolicy.otlpFrom` (default:
every namespace); the node collectors are always allowed.

## Config persistence & owning the config

The chart renders the collector config into a **ConfigMap** (a standalone object),
so the config already **survives pod restarts and image/agent upgrades** — it is
not baked into the pod. A `helm upgrade` only rewrites it if your values change.

To own the config out-of-band so even `helm upgrade` never overwrites it — e.g.
you hand-edit it in the cluster — point the chart at a ConfigMap you manage
(mirrors `agentKey.existingSecret`):

```yaml
config:
  existingConfigMap: my-agent-config   # must contain a config.yaml key
```

The chart then renders no ConfigMap and mounts yours instead. (With a managed
ConfigMap the Deployment's `checksum/config` annotation rolls the pod on config
changes; with an external one you trigger the rollout yourself.)

### Editing the config from the LeanSignal app

By default the config **cannot** be edited from the app (Agents → the agent →
**Configuration**): Kubernetes mounts a ConfigMap volume **read-only**, and no
flag changes that, so the agent reports the file as non-writable and the editor
opens read-only. Reading always works.

To make it editable, give the config its own volume instead:

```yaml
config:
  writable: true
  # size: 16Mi          # the PVC is tiny; most provisioners round up anyway
  # storageClass: ""    # empty = cluster default
```

The chart then provisions a small **PVC** and an init container seeds it **once**
from the ConfigMap on first start. From then on the config is editable from the
app, from `leanctl`, or through the `agent_config_update` MCP tool — and a saved
config is validated, backed up as `config.yaml.bak`, and applied by the agent
**restarting itself** — it logs `restarting to reload the config`, exits with
status 75, and the kubelet brings the container straight back with the new
config. Expect a couple of seconds of collection gap; the co-located stores keep
everything they already received.

**The trade-off, stated plainly:** after that first boot the volume is the source
of truth, so config changes made through `helm upgrade` **no longer reach the
agent**. That is the point — you cannot have both the chart and the UI owning the
same file. Consequences worth knowing:

- To hand control back to the chart, delete `config.yaml` from the volume (or
  delete the PVC) and restart the pod; it re-seeds from the ConfigMap.
- The Deployment switches to the `Recreate` strategy, because a ReadWriteOnce
  claim cannot be attached to the old and new pod at once. Expect a few seconds
  of downtime on upgrades — the co-located stores keep running, so nothing that
  already reached them is lost.
- `helm uninstall` deletes the PVC and any edits with it.

Two things to check for your cluster before enabling it:

- **The seed image.** The volume is populated by a one-shot init container, which
  needs a shell — the agent image is distroless and has none. It defaults to
  `busybox:1.37.0`, the chart's **only** image outside `ghcr.io`. On a mirrored
  or air-gapped cluster, point it at your own registry: `config.seedImage:
  my-registry.internal/busybox:1.37.0` (anything with `/bin/sh` and `cp`). It
  runs as the agent's own uid, not root, so it is admissible in a namespace
  enforcing the `restricted` Pod Security Standard.
- **Your storage class must honour `fsGroup`.** That is what makes the volume
  writable by the nonroot agent. A few NFS/CIFS and CSI drivers ignore it; there
  the volume stays root-owned and the agent correctly reports the config as
  non-writable. Local-path, EBS, Longhorn and the common CSI drivers are fine.

**Leave this off when the config is managed by GitOps** (ArgoCD, Flux). There the
repository should stay the source of truth: an edit made in the app would be
reverted by the next sync, so the read-only default is the honest behaviour —
change the config where it is defined and let the sync roll it out.

## Using an existing Secret for the agent key

```yaml
leansignal:
  tenant: mb1
  agentKey:
    existingSecret: my-agent-secret
    existingSecretKey: agent-key
```

## Bring your own VictoriaMetrics

Disable the bundled subchart and point at your own store:

```yaml
victoria-metrics-single:
  enabled: false
localVM:
  writeEndpoint: http://my-vm.monitoring.svc:8428/api/v1/write
  # queryEndpoint is derived from writeEndpoint (with /api/v1/write trimmed) for
  # the edit-mode query tunnel; set it explicitly only if your query API is elsewhere:
  # queryEndpoint: http://my-vm.monitoring.svc:8428
```

The chart passes `queryEndpoint` to the agent as `local_vm_query_url` so LeanSignal
can read this store over the gRPC tunnel — it does not need to be exposed.

## Logs & traces

The chart's logs and traces pipelines are **enabled by default** (`logs.enabled`
/ `traces.enabled`), and so are the local stores that back them: `localLoki.deploy`
and `localTempo.deploy` both default to **true**, so a bundled Loki and Tempo
(ClusterIP, ~1h window each) are deployed alongside the collector in central mode.
The agent writes every log stream / span to the local store and forwards only the
demanded subset to the tenant store — the same pattern as metrics.

**To bring your own** Loki/Tempo, set its `writeEndpoint`; that alone disables the
bundled store (you are pointing the agent elsewhere):

```yaml
localLoki:
  # OTLP logs push endpoint (…/otlp/v1/logs) of a Loki you run.
  writeEndpoint: http://loki.monitoring.svc:3100/otlp/v1/logs
  # queryEndpoint is derived from writeEndpoint (…/otlp/v1/logs trimmed); set it
  # explicitly only if your query API is elsewhere.

localTempo:
  # OTLP traces push endpoint (…/v1/traces) of a Tempo you run.
  writeEndpoint: http://tempo.monitoring.svc:4318/v1/traces
  # queryEndpoint has NO derivation (the query API is a different port), so set it:
  queryEndpoint: http://tempo.monitoring.svc:3200
```

**To store nothing locally**, set `localLoki.deploy=false` / `localTempo.deploy=false`
without a `writeEndpoint`. Telemetry still reaches your tenant, but there is no
local buffer and nothing to explore before demanding — and the agent will log
connection-refused errors against the unused in-pod endpoints. To switch a signal
off entirely instead, use `--set logs.enabled=false` / `--set traces.enabled=false`.

**Storage.** Both bundled stores use an `emptyDir` by default, so a pod restart
drops the local window — acceptable for a ~1h buffer, and it never affects what
LeanSignal already holds. Give either one a PVC if you'd rather it survive:

```yaml
localLoki:
  persistence: { enabled: true, size: 5Gi, storageClassName: "" }
localTempo:
  persistence: { enabled: true, size: 5Gi, storageClassName: "" }
```

The windows match the host installs: Loki `max_query_lookback: 1h` (exact), Tempo
`block_retention: 1h` (approximate). In-cluster Tempo takes OTLP on **4318** — the
host installs use 4328 only because the collector owns 4317/4318 there, which is
not a conflict in a separate pod.

The **tenant** logs/traces ingest hosts are derived from the tenant slug just like
the metrics dataplane (override with `logs.tenantEndpoint` /
`traces.tenantEndpoint`); the exporters append `/otlp/v1/logs` and `/v1/traces`.
As with metrics, LeanSignal reads the local stores over the gRPC tunnel via their
`queryEndpoint`.

The chart also exposes the agent's **Loki push receiver** (promtail/alloy-style
shippers) on the OTLP Service — ports **3500** (HTTP) / **3600** (gRPC) — whenever
`logs.enabled` and the `loki` receiver are on (central mode).

## What gets created

Every name below is `<release>-leansignal-agent…` — this chart's fullname helper
always prefixes the release name, so the documented install (release
`leansignal-agent`) yields the doubled `leansignal-agent-leansignal-agent`.

| Resource | Name (release `leansignal-agent`) |
|---|---|
| Deployment + ConfigMap + Service (collector) | `leansignal-agent-leansignal-agent` |
| DaemonSet + ConfigMap + ServiceAccount + ClusterRole/Binding (node collector) | `leansignal-agent-leansignal-agent-node` |
| Deployment + ConfigMap + Service (local Loki) | `leansignal-agent-leansignal-agent-loki` |
| Deployment + ConfigMap + Service (local Tempo) | `leansignal-agent-leansignal-agent-tempo` |
| StatefulSet + Service (local VictoriaMetrics) | `leansignal-agent-victoria-metrics-single-server` |

Plus a ServiceAccount, a ClusterRole/Binding for the `k8s_cluster` receiver
(and the agent's own `kubeletstats` when the node collector is off), and a
Secret (unless you supply one). In mode `full` each node gets the directory
`/var/lib/leansignal-agent/<namespace>_<release>` for log read offsets. With
`openshift.enabled` there is a SecurityContextConstraints
`<namespace>-leansignal-agent-leansignal-agent-node`, with
`networkPolicy.enabled` a NetworkPolicy `leansignal-agent-leansignal-agent-otlp`. With
`config.writable: true` there is also a PersistentVolumeClaim
`leansignal-agent-leansignal-agent-config` holding the editable config. The OTLP Service
carries the Loki push receiver ports **3500**/**3600** when logs are enabled. The
rendered config carries the metrics, logs and traces pipelines (logs/traces in
central mode). The Loki, Tempo and VictoriaMetrics resources appear only while
their store is enabled — see [Logs & traces](#logs--traces) and
[Bring your own VictoriaMetrics](#bring-your-own-victoriametrics).

## It's already collecting

Once the pods are running, **cluster state (from the agent), kubelet and host
metrics and container logs (from every node), and OTLP are collected
automatically** and written to the co-located stores — nothing else to
configure. Verify:

```bash
kubectl -n leansignal rollout status deploy/leansignal-agent-leansignal-agent
kubectl -n leansignal rollout status ds/leansignal-agent-leansignal-agent-node   # one pod per node
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=agent -f   # connection + index sync counts

# query the local store via a port-forward
kubectl -n leansignal port-forward svc/leansignal-agent-victoria-metrics-single-server 8428:8428 &
curl -s http://127.0.0.1:8428/api/v1/label/__name__/values
```

Send your own app telemetry (metrics, and — once you've wired up a local
Loki/Tempo above — logs and traces) to the in-cluster OTLP service
`leansignal-agent-leansignal-agent.leansignal.svc:4317` (gRPC) / `:4318` (HTTP); log shippers can
push to the Loki receiver on `:3500` (HTTP) / `:3600` (gRPC).

## Manage

Names below assume the documented release name `leansignal-agent` — see
[What gets created](#what-gets-created) for why they are doubled.

```bash
# STATUS — everything the chart owns
kubectl -n leansignal get pods,deploy,sts,svc,cm

# LIVE LOGS (per component). The collector is selected by label: its
# Deployment's selector also matches the Loki/Tempo pods, so `logs deploy/…`
# can land on one of those instead.
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=agent -f   # collector
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=node-collector --prefix --tail=20   # node collectors
kubectl -n leansignal logs deploy/leansignal-agent-leansignal-agent-loki -f   # local log store
kubectl -n leansignal logs deploy/leansignal-agent-leansignal-agent-tempo -f  # local trace store
kubectl -n leansignal logs sts/leansignal-agent-victoria-metrics-single-server -f
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=agent --previous   # after a crash

# RESTART (rolling; PVCs and store data are retained)
kubectl -n leansignal rollout restart deploy/leansignal-agent-leansignal-agent
kubectl -n leansignal rollout status  deploy/leansignal-agent-leansignal-agent
kubectl -n leansignal rollout restart ds/leansignal-agent-leansignal-agent-node
kubectl -n leansignal rollout restart deploy/leansignal-agent-leansignal-agent-loki
kubectl -n leansignal rollout restart deploy/leansignal-agent-leansignal-agent-tempo
kubectl -n leansignal rollout restart sts/leansignal-agent-victoria-metrics-single-server

# REACH A LOCAL STORE from your machine
kubectl -n leansignal port-forward svc/leansignal-agent-victoria-metrics-single-server 8428:8428
kubectl -n leansignal port-forward svc/leansignal-agent-leansignal-agent-loki 3100:3100
kubectl -n leansignal port-forward svc/leansignal-agent-leansignal-agent-tempo 3200:3200
kubectl -n leansignal port-forward "$(kubectl -n leansignal get pod -o name \
  -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=agent)" 13133:13133   # agent health
```

> **Keep `replicaCount: 1`.** The edge controller and metrics tracker assume one
> process per agent — scaling the Deployment breaks index sync.

### Configuration

Configuration is **Helm values**, not files edited in place — the collector config
is a rendered ConfigMap, so hand-editing it is undone by the next `helm upgrade`
unless you own it out-of-band via `config.existingConfigMap`, or move it onto its
own volume with `config.writable: true` and edit it from the LeanSignal app
(see [Config persistence](#config-persistence--owning-the-config)).

```bash
# see the rendered collector config
kubectl -n leansignal get cm leansignal-agent-leansignal-agent -o jsonpath='{.data.config\.yaml}'

# change a value and roll it out (same chart version, so --reuse-values is safe)
helm upgrade leansignal-agent oci://ghcr.io/leansignal/charts/leansignal-agent \
  --namespace leansignal --version <installed-chart-version> --reuse-values --set <key>=<value>
```

A `helm upgrade` that changes the ConfigMap restarts the pod automatically; if you
rotate an external Secret instead, restart it yourself with `rollout restart`.

## Change the agent key or tenant

Key and tenant are Helm values — `helm upgrade` to change them (the VictoriaMetrics
PVC + data are retained):
```bash
helm upgrade leansignal-agent oci://ghcr.io/leansignal/charts/leansignal-agent \
  --namespace leansignal --version <installed-chart-version> --reuse-values \
  --set leansignal.tenant=NEW_TENANT \
  --set leansignal.agentKey.value=NEW_KEY
```
If you supply the key via an existing Secret (see "Using an existing Secret" above),
rotate that Secret instead and restart:
`kubectl -n leansignal rollout restart deploy/leansignal-agent-leansignal-agent`.

## Upgrading

```bash
helm upgrade leansignal-agent oci://ghcr.io/leansignal/charts/leansignal-agent \
  -n leansignal --version <chart-version> --reset-then-reuse-values
```
Bumping the chart `appVersion` upgrades the agent image; the VictoriaMetrics
StatefulSet + PVC are retained. See [Upgrading](upgrading.md) for the agent-only vs
VM distinction.

Use `--reset-then-reuse-values` (Helm >= 3.14) or pass your values file with
`-f`. Plain `--reuse-values` also reuses the **old chart's defaults**, so
settings a new chart version adds are missing: from 0.9.x that means no node
collector, and the agent keeps scraping only its own node's kubelet.

**Upgrading to 0.10** (the node collector):

- Label the namespace `privileged` first if you want host metrics and pod logs
  (see [Modes and Pod Security](#modes-and-pod-security)); otherwise mode
  `auto` runs the node collector kubelet-only.
- Every pod log of the cluster now flows into the local Loki: remove any
  pod-log or `hostmetrics` DaemonSet you ran per the Host Metrics or Logs docs,
  or turn the matching `nodeCollector.*` source off.
- Identity changes once: the agent's `host_name` (was the pod name) and, without
  `leansignal.agentName`, its `leansignal_agent_name` (was the node name) become
  the cluster name, and `k8s_cluster` drops `container_id`. Adjust alerts that
  filter on the old values.
- With `config.existingConfigMap` / `config.writable` the agent's config does
  not follow the chart: make it accept OTLP metrics and logs, set
  `max_recv_msg_size_mib: 16`, drop its `kubeletstats` — the install notes list
  everything.

## Uninstall

```bash
helm uninstall leansignal-agent -n leansignal
```
