# Install on Kubernetes

The agent ships as a Helm chart that collects **telemetry** — metrics, logs, and
traces — from the whole cluster. It bundles a co-located store for each signal:
**VictoriaMetrics** for metrics (the upstream `victoria-metrics-single`
subchart) plus **Loki** and **Tempo** Deployments for logs and traces, all on by
default in central mode. Any of them can be swapped for a store you already run
— see [Logs & traces](#logs--traces) and
[Bring your own VictoriaMetrics](#bring-your-own-victoriametrics).

## How it works

One release runs two kinds of collector pod, from the same image:

```text
 node 1 ─ node collector ─┐
 node 2 ─ node collector ─┼─ OTLP :4317 ─▶ agent (Deployment, 1 replica) ──────▶ LeanSignal
 node N ─ node collector ─┘                 ├ k8s_cluster (cluster state)          control stream +
 your apps ─ OTel SDK ─ OTLP :4317/4318 ──▶ ├ demand filters, control stream       demanded subset
 promtail / Alloy ─ Loki push :3500/3600 ─▶ └ local VictoriaMetrics · Loki · Tempo (everything, short window)
```

| Pod | Collects | Holds |
|---|---|---|
| **agent** (Deployment `<release>-leansignal-agent`) | cluster state (`k8s_cluster`), OTLP from your apps, Loki push, its own telemetry | the agent key, the control stream to LeanSignal, the demand filters, the local stores |
| **node collector** (DaemonSet `<release>-leansignal-agent-node`, one pod per Linux node) | its node's kubelet stats, host metrics and container logs | nothing: no key, no control stream, no local state but log read offsets |

Only the agent connects to LeanSignal and counts as an agent; the node
collectors are forwarders that never appear under **Agents**. See
[Node collector](#node-collector), and
[How the node collector talks to the agent](#how-the-node-collector-talks-to-the-agent)
for the link between the two and how to check it.

## Before you begin

- `kubectl` and Helm (3.14 or later for the `--reset-then-reuse-values` upgrades
  below).
- Your **tenant** and an **agent key** (LeanSignal app → **Agents** → **Add
  Agent**). One key per release: a key allows one connection, and the newest
  one wins.
- A **cluster name**, e.g. `prod-eu1` — up to 63 letters, digits, `.`, `_` or
  `-`, starting and ending with a letter or digit. It becomes the
  `k8s_cluster_name` label.
- **A namespace that allows Pod Security level `privileged`**, for host
  metrics and container logs: the node collector reads them through read-only
  hostPath volumes, which no stricter level admits. In a namespace enforcing
  `baseline` or `restricted` the chart still installs, with the node collector
  limited to kubelet metrics — see [Modes and Pod Security](#modes-and-pod-security).
- Linux nodes with room for the node collector (requests 100m CPU and 128Mi
  per node), and a default StorageClass for the VictoriaMetrics PVC.

## Install

You only need your tenant + agent key. The agent derives every backend host
from the tenant (`<tenant>-grpc.<region>` and
`<tenant>-{metrics,logs,traces}-ingest.<region>`) and resolves the tenant's
region from LeanSignal at startup; set `leansignal.domain` (e.g.
`eu11.leansignal.io`, the part after `<tenant>-api.` in your tenant's API
host) to pin the region and skip that lookup. **Set it:** without it the agent
needs LeanSignal's control center at every start — if it cannot reach it, the
agent exits and restarts (CrashLoopBackOff) until it can, and the node
collectors only buffer meanwhile. `k8s-install.sh` always sets it.

Until the agent has its demand set from LeanSignal it forwards nothing to
LeanSignal (fail-closed, by design): after every start, and for as long as
LeanSignal's control plane is unreachable at that point. Its local stores keep
everything meanwhile; what arrived before the demand set is not forwarded
later.

```bash
kubectl create namespace leansignal
# host metrics and pod logs need it - see "Modes and Pod Security" below
kubectl label namespace leansignal pod-security.kubernetes.io/enforce=privileged

helm upgrade --install leansignal-agent \
  oci://ghcr.io/leansignal/charts/leansignal-agent \
  --namespace leansignal \
  --set leansignal.tenant="YOUR_TENANT" \
  --set leansignal.agentKey.value="YOUR_KEY" \
  --set clusterName="prod-eu1"

kubectl -n leansignal rollout status deploy/leansignal-agent-leansignal-agent
kubectl -n leansignal rollout status ds/leansignal-agent-leansignal-agent-node
```

The install notes (`helm get notes leansignal-agent -n leansignal`) show the
node collector's mode and warn when it could not run in full.

`clusterName` becomes the `k8s_cluster_name` label on what this cluster
produces (the Kubernetes integration filters on it); empty, it defaults to
`leansignal.agentName`, else the release name. `leansignal.agentName` sets the
agent's `leansignal_agent_name` label; empty, it defaults to the cluster name.
Each node collector names itself `<cluster>/<node>`.

To override the derived hosts, set `leansignal.endpoint` / `dataplane.endpoint`
explicitly instead of (or alongside) `leansignal.tenant`.

Or with a values file (see [`values-example.yaml`](../deploy/helm/leansignal-agent/values-example.yaml)),
into the namespace created and labelled as above:

```bash
helm upgrade --install leansignal-agent \
  oci://ghcr.io/leansignal/charts/leansignal-agent \
  -n leansignal -f my-values.yaml
```

There is also a convenience wrapper,
[`scripts/install/k8s-install.sh`](../scripts/install/k8s-install.sh):

```bash
LEANSIGNAL_AGENT_KEY=YOUR_AGENT_KEY ./k8s-install.sh \
  --agent-name prod-eu1 --tenant YOUR_TENANT --cluster-name prod-eu1
```

It requires `--agent-name`, takes `--cluster-name` (default: the agent name),
`--node-collector-mode auto|full|kubeletOnly`, `--no-node-collector` and
`--no-rbac`. The key comes from `LEANSIGNAL_AGENT_KEY` or `--agent-key`
(visible in `ps` while the script runs) and reaches helm in a temporary values
file only you can read, removed on exit; `--agent-key-secret NAME` uses an existing Secret
instead. The namespace (`--namespace`, default `leansignal`; not `default` or
`kube-*`) is labelled `privileged` only when the script creates it: an
existing namespace is never relabelled, whatever its Pod Security level. If
you may not create the namespace the script stops and says so. It also stops
when `kubectl auth can-i` says you may not create ClusterRoles or
ClusterRoleBindings: have a cluster admin grant their rules (see
*Installing with namespace rights only* under
[Modes and Pod Security](#modes-and-pod-security)) and run it again with
`--no-rbac`, which sets `rbac.create=false` and
`nodeCollector.rbac.create=false`. If you may not even read the namespace, it
installs into it without `--create-namespace` and with the node collector in
`kubeletOnly` unless you pass a mode.

**GitOps (Argo CD, Flux) and `helm template`:** set `nodeCollector.mode`
explicitly (`full` or `kubeletOnly`) — see [why](#modes-and-pod-security).

## Node collector

The agent pod alone sees one node: the one it runs on. So the chart also runs
the same image as a **DaemonSet**, `<release>-leansignal-agent-node`, one pod on
every Linux node (every taint tolerated; EKS Fargate and AKS virtual nodes,
which cannot run DaemonSets, are skipped). Each pod collects its node:

| Source | What | Needs |
|---|---|---|
| `kubeletstats` | node, pod and container CPU, memory, network and filesystem | the kubelet on `status.hostIP:10250` (RBAC `nodes/stats`) |
| `hostmetrics` | host CPU, load, memory, paging, disk I/O, process counts | the host's `/proc`, read-only |
| `filelog` | every container's logs (`/var/log/pods`), with workload labels | `/var/log/pods`, read-only, and a directory for read offsets |
| `k8sattributes` | `k8s_deployment_name` & co. on pod metrics and logs; pod logs get the workload as `service_name` | RBAC to watch the node's pods |

There is no host filesystem or network scraper: neither the host root
filesystem nor `/sys` is mounted, and the pod has its own network namespace. Node filesystem and
network come from the kubelet (`k8s_node_filesystem_*`, `k8s_node_network_*`).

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

Container logs land in the local Loki as streams labelled
`k8s_cluster_name`, `k8s_namespace_name`, `k8s_pod_name`,
`k8s_container_name`, the workload (`k8s_deployment_name`,
`k8s_statefulset_name`, `k8s_daemonset_name`, `k8s_job_name` or
`k8s_cronjob_name`) and `service_name` (the workload's name, else the
container's). Only the streams you demand leave the cluster.

### Modes and Pod Security

| `nodeCollector.mode` | Collects | Pod |
|---|---|---|
| `full` | kubelet + host metrics + pod logs | read-only hostPath `/proc` and `/var/log/pods` (recursively read-only where supported, see below) + the offsets directory read-write; uid 0, every capability dropped, no privilege escalation, read-only root filesystem, seccomp `RuntimeDefault`. Needs Pod Security **`privileged`**. |
| `kubeletOnly` | kubelet metrics only | no hostPath at all; uid 65532. Admitted by **`restricted`**. |
| `auto` (default) | `full`, unless the namespace enforces `baseline`/`restricted`: then `kubeletOnly` | as the mode it picks |

hostPath volumes are only admitted at the `privileged` level, whatever they
mount. Container log files are `0640 root:root`, hence uid 0. With every
capability dropped, root keeps the rights of the **owner** of root-owned
files: it can read the log files, and it could also write any root-owned file
on a writable mount. That is why only `/proc` and `/var/log/pods` are mounted,
read-only, and never the host's `/sys` or root filesystem (the kubelet's
credentials, other pods' Secrets).

A plain read-only mount does not cover filesystems mounted **below** it (on
`/proc`, for example `/proc/sys/fs/binfmt_misc`). On Kubernetes 1.31 and later
the chart therefore sets `recursiveReadOnly: IfPossible` on those mounts (the
field is on by default from 1.31, GA in 1.33; it is rendered from the
cluster version Helm sees, `--kube-version` for offline renders). It takes
effect where the node supports it — containerd 2.0+ or CRI-O 1.30+ with
runc 1.1+/crun 1.8.6+, and Linux 5.12+ — and silently falls back to a plain
read-only mount elsewhere. **Residual risk** on older clusters, runtimes or
kernels: a compromised node collector (it parses every pod's log lines) runs
as root and could write to filesystems mounted below the host's `/proc`. A
non-root node collector is a planned follow-up: it needs a root init container
to hand it the checkpoint directory (the kubelet creates it as root) and
group-read on the log files, which CRI-O nodes with `0600` log files do not
give. Until then, use `kubeletOnly` where that risk is not acceptable.

The agent's own pods keep satisfying `restricted` either way. Turning off both
`hostMetrics` and `logs` in mode `full` also leaves no hostPath, and the pod
runs as uid 65532.

`auto` reads the release namespace's `pod-security.kubernetes.io/enforce`
label at install/upgrade time (Helm `lookup`, which needs `get` on namespaces),
and the install notes say when it fell back to kubelet-only and what to do:
label the namespace `privileged` and run the same `helm upgrade` again, or
install the chart into a dedicated `privileged` namespace. Two things it cannot
see:

- **GitOps and offline renders** — `helm template`, Argo CD, Flux and
  `helm install --dry-run` (client side, the default) have no cluster to ask
  and get `full`. **Set `nodeCollector.mode` explicitly there.**
  `--dry-run=server` does read the namespace and shows the mode a real install
  would pick.
- **Cluster-wide Pod Security defaults** — RKE2 with the CIS profile and k3s
  hardened enforce `restricted` on unlabelled namespaces (Talos enforces
  `baseline`). Label the namespace `privileged` (a namespace label wins over
  the default) or use `kubeletOnly`.

**Installing with namespace rights only** (a CI ServiceAccount or user bound
to `admin` or `edit` in the namespace through a RoleBinding): the chart
creates cluster-scoped objects — the ClusterRoles and ClusterRoleBindings of
the agent and the node collector — so such an install fails in every mode,
with `clusterroles.rbac.authorization.k8s.io "…" is forbidden`. Setting the mode
does not help. Install with `--set rbac.create=false --set
nodeCollector.rbac.create=false` (`k8s-install.sh --no-rbac`) and have a
cluster admin grant the two ServiceAccounts (`<release>-leansignal-agent` and
`<release>-leansignal-agent-node`) the rules of the chart's ClusterRoles. This
prints those ClusterRoles and their bindings, ready for the admin's
`kubectl apply -f -`; render it with the release name, namespace and values
you install with:

```bash
helm template leansignal-agent oci://ghcr.io/leansignal/charts/leansignal-agent \
  --namespace leansignal --version <chart-version> \
  --set leansignal.tenant=YOUR_TENANT --set leansignal.agentKey.value=unused \
  --set nodeCollector.serviceAccount.create=false \
  --set nodeCollector.serviceAccount.name=leansignal-agent-leansignal-agent-node \
  --show-only templates/rbac.yaml --show-only templates/node-collector-rbac.yaml
```

The two `serviceAccount` settings keep the node collector's ServiceAccount
out of the output (the name is `<release>-leansignal-agent-node`). Applied
before the install, that ServiceAccount would make `helm install` fail with
`ServiceAccount "…" exists and cannot be imported into the current release`,
and applied without `-n` it lands in the admin's current namespace. The Pod
Security label on the namespace is theirs to set as well. On OpenShift, mode `full` also creates a
SecurityContextConstraints, which needs a cluster admin too: use
`kubeletOnly` there, or install as an admin. An installer that may not even
`get` its namespace (`admin` and `edit` may) also fails in mode `auto` with
`namespaces "…" is forbidden`: set `nodeCollector.mode` explicitly, which
skips that lookup.

If the DaemonSet's `UP-TO-DATE` stays below `DESIRED`, the pods were
rejected: `kubectl -n leansignal get events --field-selector reason=FailedCreate`.
On a first install `READY` is 0; on an upgrade (say, to mode `full` in a
`restricted` namespace) the rolling update removes one node's collector,
cannot create its replacement and stops there.

### Settings

All under `nodeCollector.`; the chart's
[`values.yaml`](../deploy/helm/leansignal-agent/values.yaml) explains each.

| Value | Default | Purpose |
|---|---|---|
| `enabled` | `true` | `false`: no DaemonSet; the agent scrapes its own node's kubelet (`receivers.kubeletStats`), as before 0.10 |
| `mode` | `auto` | `full`, `kubeletOnly` or `auto` — see above |
| `kubeletStats.enabled` / `.collectionInterval` | `true` / `30s` | kubelet node, pod and container metrics |
| `kubeletStats.endpoint` | `https://${env:K8S_NODE_IP}:10250` | IPv6 single-stack clusters: `https://[${env:K8S_NODE_IP}]:10250` |
| `kubeletStats.insecureSkipVerify` | `true` | kubelet serving certificates are self-signed on kubeadm, kind and minikube; `false` verifies against the ServiceAccount CA, or set `kubeletStats.caFile` |
| `kubeletStats.volumes.enabled` | `false` | PVC fill metrics (`k8s_volume_*`); needs the kubelet's `/pods`: RBAC `nodes/pods` (Kubernetes 1.33+, granted by the chart) or `nodes/proxy` before (`rbac.kubeletProxy`) |
| `hostMetrics.enabled` / `.collectionInterval` | `true` / `30s` | host metrics (mode `full` only) |
| `logs.enabled` | `true` | container logs (mode `full` only, and only with the top-level `logs.enabled`) |
| `logs.excludeNamespaces` | `[kube-system]` | namespaces whose pod logs are skipped |
| `logs.maxLogSize` | `102400` | cap on merging the runtime's 16 KiB partial lines: a longer line is split into several entries, not truncated. At most `245760` (240 KiB), so no entry passes Loki's 256 KiB limit. A line the runtime did not split (containerd with `max_container_log_line_size: -1`) is truncated at 256 KiB |
| `logs.checkpoints.enabled` / `.hostPath` | `true` / `/var/lib/leansignal-agent` | keep read offsets on the node, in `<hostPath>/<namespace>_<release>`; off, a restarted collector starts at the end of each file |
| `logs.dockerContainers` | `false` | also mount `/var/lib/docker/containers`, for nodes running Docker Engine through cri-dockerd. Their Docker JSON lines are merged from Docker's 16 KiB pieces (up to `maxLogSize`) and lose the trailing newline, as on containerd |
| `k8sAttributes.enabled` | `true` | workload names and `service_name` on pod data |
| `seLinuxType` | `""` (`spc_t` with `openshift.enabled`) | SELinux type when the pod mounts hostPath volumes (mode `full` with host metrics or logs), on SELinux-enforcing nodes |
| `podSecurityContext` | `{}` (automatic, by mode) | a non-empty map replaces the automatic one verbatim |
| `resources` | requests 100m / 128Mi, limits 1 CPU / 512Mi | keep a memory limit: the memory limiter works in % of it |
| `gomemlimit` | `400MiB` | keep at ~75-80% of the memory limit |
| `exporter.queueSizeBytes` | `32000000` | per-node buffer while the agent is unreachable; requests are retried until the agent is back. On disk next to the log checkpoints when they are on (mode `full`), so a node collector restart during an outage loses nothing; in memory otherwise (`kubeletOnly`, pod logs or checkpoints off), and lost if the pod restarts meanwhile |
| `existingConfigMap` | `""` | your own node collector config (a `config.yaml` key) instead of the rendered one |
| `priorityClassName`, `nodeSelector`, `tolerations`, `affinity`, `updateStrategy`, `podAnnotations`, `podLabels`, `extraEnv`, `extraVolumes`, `extraVolumeMounts` | | as usual; `tolerations` default to every taint, `nodeSelector` to Linux, `affinity` excludes Fargate and virtual nodes |
| `serviceAccount.create` / `.name`, `rbac.create`, `rbac.kubeletProxy` | `true`, `""`, `true`, `false` | its own ServiceAccount and ClusterRole. With `rbac.create=false`, grant its ServiceAccount yourself: `get` on `nodes/stats`, `get`/`list`/`watch` on `pods` and `namespaces` (for `k8sAttributes`), and `nodes/pods` (or `nodes/proxy`) for `kubeletStats.volumes` |

The node collector's config is Helm-only: it has no control channel, so it is
not editable from the LeanSignal app.

### Security

| | Agent | Node collector, `full` | Node collector, `kubeletOnly` |
|---|---|---|---|
| Runs as | uid 65532 | uid 0, no capabilities | uid 65532 |
| Pod Security | fits `restricted` | needs `privileged` | fits `restricted` |
| Host paths | none | `/proc`, `/var/log/pods` read-only (recursively on 1.31+ where the runtime supports it); the offsets directory read-write | none |
| Kubernetes API | get/list/watch of cluster objects for `k8s_cluster` | `nodes/stats` get; pods and namespaces get/list/watch (it watches its own node's pods) | the same |
| Agent key | yes — the only pod that has it | no | no |
| Network | out to LeanSignal on 443; serves OTLP and Loki push in-cluster | its node's kubelet on 10250 and the agent's Service on 4317 | the same |

No ServiceAccount of the chart gets `nodes/proxy` (it allows exec into any
container on a node) unless you set `nodeCollector.rbac.kubeletProxy` for PVC
metrics on clusters older than 1.33. Pod logs can contain secrets: they stay in
the local Loki for about an hour and leave the cluster only when demanded;
exclude namespaces you never want read with `nodeCollector.logs.excludeNamespaces`.
Whoever can change the node collector's image or values can read every pod log
on the node, as with any log agent — use `kubeletOnly` where that is not
acceptable.

**NetworkPolicy:** in-cluster OTLP is plaintext and unauthenticated, as usual
for in-cluster collectors. `networkPolicy.enabled=true` restricts ingress to the
agent pod to its OTLP (and Loki push) ports, from `networkPolicy.otlpFrom`
(default: every pod in every namespace) and `networkPolicy.otlpFromCIDRs`;
this release's node collectors are always allowed. The default matches pods
only: traffic from node IPs, `hostNetwork` pods, agents on hosts and edges in
other clusters (through a load balancer or NodePort) is dropped until you add
its source range to `otlpFromCIDRs`, e.g.
`--set-json 'networkPolicy.otlpFromCIDRs=["10.20.0.0/16"]'`. Through a load
balancer or NodePort the source the policy sees can be a node or load balancer
IP rather than the client's (`externalTrafficPolicy: Cluster` SNATs to a node
IP; `Local` keeps the client's): allow that range.

## Platform notes

These notes come from each platform's documentation and the chart's rendered
output; the chart has not yet been test-installed on every platform below.
Notes marked *not yet verified* are the least certain: they depend on platform
details the documentation leaves open.

- **EKS (managed or self-managed node groups):** works as is; EKS sets no
  cluster-wide Pod Security default. **Fargate** cannot run DaemonSets: its
  nodes are excluded by the default affinity, and Fargate pods appear in
  cluster state and can send OTLP, but get no kubelet metrics or pod logs. Run
  the agent on EC2 nodes (its PVC needs EBS; install the EBS CSI driver add-on
  if there is no working default StorageClass). **Bottlerocket / Auto Mode**
  (*not yet verified*): do not set `nodeCollector.seLinuxType`; if the node
  collector logs `permission denied` on `/var/log/pods` or cannot create its
  checkpoint directory, use `kubeletOnly` or
  `nodeCollector.logs.checkpoints.enabled=false`.
- **AKS:** works as is on Linux node pools. Windows pools are skipped
  (`nodeSelector`), virtual nodes (ACI) are excluded by the affinity. Azure
  Policy pod-security initiatives can deny host paths or root containers:
  exempt the namespace, or use `kubeletOnly`. Node pools with kubelet serving
  certificate rotation have cluster-CA-signed kubelet certificates, so
  `nodeCollector.kubeletStats.insecureSkipVerify=false` is expected to work
  (*not yet verified*).
- **GKE Standard:** works as is. `insecureSkipVerify=false` is expected to
  work (*not yet verified*).
- **GKE Autopilot** (*not yet verified*): only read-only host paths under
  `/var/log` are allowed, enforced by Autopilot's own admission, which `auto`
  cannot see. Set:

  ```yaml
  nodeCollector:
    mode: full
    hostMetrics: { enabled: false }
    logs:
      checkpoints: { enabled: false }   # no writable host path: a restart resumes at the end of each file
  ```

  Never set `nodeCollector.rbac.kubeletProxy` there (Autopilot forbids
  `nodes/proxy`); `kubeletStats.volumes` needs Kubernetes 1.33+.
- **k3s:** works as is. Hardened (CIS) installs enforce `restricted`
  cluster-wide through `psa.yaml`: label the namespace `privileged`, or add it
  to the exemptions there. Kubelet certificates are signed by the server CA,
  so `insecureSkipVerify=false` is expected to work (*not yet verified*).
- **RKE2:** `profile: cis` enforces `restricted` cluster-wide through
  `rke2-pss.yaml`: label the namespace or exempt it there. With
  `selinux: true`, set `nodeCollector.seLinuxType=spc_t`, or reading pod logs
  fails with `permission denied` even as root. RKE2 ships no default
  StorageClass.
- **OpenShift** (*not yet verified*): `--set openshift.enabled=true` creates a
  SecurityContextConstraints for the node collector when it mounts hostPath
  volumes (mode `full` with host metrics or logs: any uid, SELinux `spc_t`;
  not privileged, no host namespaces or capabilities), drops the fixed uids from the agent, Loki, Tempo and
  kubelet-only node collector pods so the default `restricted-v2` SCC assigns
  them, and sets `k8s_cluster` to `distribution: openshift`. The bundled
  VictoriaMetrics adapts by itself on a live install; for offline renders add
  `--set global.compatibility.openshift.adaptSecurityContext=force`. Don't use
  an `openshift-*` namespace, and set `nodeCollector.mode` explicitly
  (OpenShift manages Pod Security labels itself). Kubelet TLS: keep
  `insecureSkipVerify: true`, or copy the `kubelet-serving-ca` ConfigMap from
  `openshift-config-managed` into the release namespace and mount it:

  ```yaml
  nodeCollector:
    kubeletStats:
      insecureSkipVerify: false
      caFile: /etc/kubelet-ca/ca-bundle.crt
    extraVolumes:
      - name: kubelet-ca
        configMap: { name: kubelet-serving-ca }
    extraVolumeMounts:
      - { name: kubelet-ca, mountPath: /etc/kubelet-ca, readOnly: true }
  ```

- **SELinux-enforcing nodes elsewhere** (RHEL family): set
  `nodeCollector.seLinuxType=spc_t` too.
- **kind, minikube, Docker Desktop:** work as is; kubelet certificates are
  self-signed (keep `insecureSkipVerify: true`), and host metrics show the
  Docker host or VM, the same for every node. Where the runtime is Docker
  Engine through cri-dockerd (minikube's `docker` runtime, for example),
  `/var/log/pods` holds symlinks into `/var/lib/docker/containers`: set
  `nodeCollector.logs.dockerContainers=true`.
- **Windows nodes** are skipped everywhere: the image is Linux-only.

## Edge releases (another cluster)

An **edge** release forwards OTLP to a central agent instead of running the
full pipeline — no local stores, tracker, demand filter, or control channel, so
no tenant, dataplane, or agent key is needed. It is how a **second cluster**
reports to one central agent:

```bash
kubectl create namespace leansignal
kubectl label namespace leansignal pod-security.kubernetes.io/enforce=privileged

helm upgrade --install leansignal-agent \
  oci://ghcr.io/leansignal/charts/leansignal-agent \
  -n leansignal \
  --set leansignal.centralAgentGrpcUrl="central-agent.example.internal:4317" \
  --set victoria-metrics-single.enabled=false \
  --set clusterName="prod-us1"
```

Setting `leansignal.centralAgentGrpcUrl` (or `leansignal.mode=edge`) switches the
rendered pipeline to the edge forwarder. The central agent's OTLP Service must
be reachable from this cluster and is unauthenticated by design (keep it on a
trusted network); see
[Another cluster: edge release → this agent](#another-cluster-edge-release--this-agent)
for a Service that exposes only port 4317, and how to check the link. The edge
forwarder speaks plaintext gRPC, so the chart's TLS `ingress` is not a way in
for it. The wrapper equivalent is
`k8s-install.sh --agent-name NAME --central-url HOST:PORT --cluster-name NAME`.

- The edge release runs its own `k8s_cluster` receiver and node collectors;
  they send to the edge Deployment, which forwards metrics, logs and traces to
  the central agent. Every node keeps its own identity labels (the edge inserts,
  never overwrites).
- Give each cluster its **own `clusterName`**: the central keeps each cluster's
  name on its data. Its own name goes on what it produces itself and on OTLP
  that arrives without a cluster name from senders that are not LeanSignal
  agents — apps, and plain OpenTelemetry Collectors even outside the cluster,
  which then appear under the central's cluster name. Left empty, it is the release name — usually the same as the central's, which
  merges both clusters in the Kubernetes integration (the install notes warn).
- **Bandwidth:** every pod log line of the edge cluster crosses the network to
  the central. Trim it with `nodeCollector.logs.excludeNamespaces`, or set
  `nodeCollector.logs.enabled=false`. If the central runs with
  `logs.enabled=false` (or `traces.enabled=false`), set the same on the edge
  release, or the central refuses every batch.
- An edge release in the **same** cluster as its central (another namespace,
  e.g. a team's own forwarder) must not collect the cluster a second time.
  The central already covers it, so set all three:
  - `nodeCollector.enabled=false` — one release per cluster runs the node
    collector; a second one reads every pod log and scrapes every node twice;
  - `receivers.k8sCluster.enabled=false` — a second `k8s_cluster` sends every
    cluster-state series (nodes, pods, workloads, quotas) to the central again:
    counted twice under the same `clusterName`, or shown as a second cluster
    under another one;
  - `receivers.kubeletStats.enabled=false` — with its node collector off, the
    edge would fall back to scraping its own node's kubelet, a node the
    central's node collectors already scrape.

  Keep the central's `clusterName` (it is the same cluster, so what apps send
  through the edge lands under it) and give the edge its own
  `leansignal.agentName`, so its own telemetry is not named like the central's.
  With both receivers off the edge does not use the Kubernetes API, so
  `rbac.create=false` is fine too. The release name may be the same as the
  central's: the ClusterRole and ClusterRoleBinding names carry the namespace.

  ```bash
  helm upgrade --install leansignal-agent \
    oci://ghcr.io/leansignal/charts/leansignal-agent \
    -n team-a --create-namespace \
    --set leansignal.mode=edge \
    --set leansignal.centralAgentGrpcUrl="leansignal-agent-leansignal-agent.leansignal.svc:4317" \
    --set victoria-metrics-single.enabled=false \
    --set nodeCollector.enabled=false \
    --set receivers.k8sCluster.enabled=false \
    --set receivers.kubeletStats.enabled=false \
    --set clusterName="prod-eu1" \
    --set leansignal.agentName="prod-eu1-team-a-edge"
  ```

  The chart does not switch these off by itself: an edge in **another**
  cluster with `nodeCollector.enabled=false` still needs its own `k8s_cluster`
  and kubelet scrape, and the chart cannot tell the two apart.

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
changes; with an external one you trigger the rollout yourself.) An agent config
you own must keep accepting what the node collectors send — see the list under
[Upgrading from 0.9.x to 0.10](#upgrading-from-09x-to-010).
`nodeCollector.existingConfigMap` does the same for the node collectors; start
from the rendered `<release>-leansignal-agent-node` ConfigMap.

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
demanded subset to the tenant store — the same pattern as metrics. Container logs
reach it from the [node collector](#node-collector); in edge mode the logs and
traces pipelines forward to the central agent instead.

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

## Sizing

- **Node collector:** the defaults (requests 100m CPU / 128Mi, limits 1 CPU /
  512Mi, `gomemlimit: 400MiB`) suit typical nodes. Raise the memory limit to
  `1Gi` on nodes with more than about 110 pods or heavy log volume, keeping
  `nodeCollector.gomemlimit` at about 80% of it.
- **Agent:** every pod log line and every node's metrics pass through it. On
  busy clusters raise `resources` (default limits 2 CPU / 2Gi) and
  `localLoki.resources` (default limit 512Mi).
- **Local Loki** keeps one stream per pod container and accepts up to 32 MB/s.
  Shed noise with `nodeCollector.logs.excludeNamespaces`.
- What counts against your plan is the **demanded** volume, not what the
  cluster produces.

## What gets created

Every name below is `<release>-leansignal-agent…` — this chart's fullname helper
always prefixes the release name, so the documented install (release
`leansignal-agent`) yields the doubled `leansignal-agent-leansignal-agent`.

| Resource | Name (release `leansignal-agent`) |
|---|---|
| Deployment + ConfigMap + Service (collector) | `leansignal-agent-leansignal-agent` |
| DaemonSet + ConfigMap + ServiceAccount (node collector) | `leansignal-agent-leansignal-agent-node` |
| ClusterRole + ClusterRoleBinding (node collector) | `leansignal-leansignal-agent-leansignal-agent-node` (`<namespace>-<release>-leansignal-agent-node`) |
| Deployment + ConfigMap + Service (local Loki) | `leansignal-agent-leansignal-agent-loki` |
| Deployment + ConfigMap + Service (local Tempo) | `leansignal-agent-leansignal-agent-tempo` |
| StatefulSet + Service (local VictoriaMetrics) | `leansignal-agent-victoria-metrics-single-server` |

Plus a ServiceAccount, a ClusterRole/Binding
`leansignal-leansignal-agent-leansignal-agent` for the `k8s_cluster` receiver
(and the agent's own `kubeletstats` when the node collector is off), and a
Secret (unless you supply one). Cluster-scoped objects (ClusterRoles,
ClusterRoleBindings, the OpenShift SCC) are prefixed with the namespace, so
releases of the same name in different namespaces do not collide. In mode `full` each node gets the directory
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
kubectl -n leansignal rollout status ds/leansignal-agent-leansignal-agent-node   # DESIRED = READY = Linux nodes
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=agent -f   # connection + index sync counts
# node collectors: no "permission denied", no "x509", no export errors
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=node-collector --prefix --tail=20

# query the local store via a port-forward
kubectl -n leansignal port-forward svc/leansignal-agent-victoria-metrics-single-server 8428:8428 &
# one row per node (the node collectors' kubelet stats)
curl -s http://127.0.0.1:8428/api/v1/query --data-urlencode 'query=count by (k8s_node_name) (k8s_node_cpu_usage)'
# one "central" (the agent) and one "edge" per node (the node collectors)
curl -s http://127.0.0.1:8428/api/v1/query --data-urlencode 'query=count by (leansignal_mode, leansignal_agent_name) (otelcol_process_uptime_seconds_total)'

# pod logs: the namespaces with streams in the local Loki
kubectl -n leansignal port-forward svc/leansignal-agent-leansignal-agent-loki 3100:3100 &
curl -s http://127.0.0.1:3100/loki/api/v1/label/k8s_namespace_name/values
```

Send your own app telemetry (metrics, logs and traces) to the in-cluster OTLP
service `leansignal-agent-leansignal-agent.leansignal.svc:4317` (gRPC) / `:4318`
(HTTP); log shippers can push to the Loki receiver on `:3500` (HTTP) / `:3600`
(gRPC). Container logs need no shipper: the node collector reads them.

## How the node collector talks to the agent

One `helm install` creates both halves and connects them. There is no address,
key or port to configure between them.

| | agent (the gateway) | node collector |
|---|---|---|
| Object | Deployment `<release>-leansignal-agent`, 1 replica | DaemonSet `<release>-leansignal-agent-node`, one pod per Linux node |
| Talks to LeanSignal | yes: control stream, and the demanded subset of the data | never |
| Receives | OTLP on Service `<release>-leansignal-agent` — `4317` gRPC, `4318` HTTP — and Loki push on `3500`/`3600` | nothing from outside (health check `13133` only) |
| Sends to | its local stores (everything) and LeanSignal (the demanded subset) | the agent's Service, OTLP/gRPC |
| Needs | the agent key and the tenant | no key, no tenant |

**The link.** Every node collector exports over **OTLP/gRPC, plaintext (h2c)**,
to the agent's Service:

```text
<release>-leansignal-agent.<namespace>.svc:4317
leansignal-agent-leansignal-agent.leansignal.svc:4317     # release leansignal-agent in namespace leansignal
```

The chart writes that address into the node collectors' ConfigMap from the
release name, the namespace and `service.otlpGRPCPort`. The hop is
unauthenticated and stays inside the cluster; the chart's optional
`networkPolicy` always admits the release's own node collectors. Node
collectors forward everything; the agent writes it all to its local stores and
sends only what is demanded to LeanSignal. While the agent is unreachable each
node collector keeps up to `nodeCollector.exporter.queueSizeBytes` (32 MB) and
retries until the agent is back. In mode `full` this buffer is on the node,
next to the log checkpoints, so it survives a node collector restart.

**What you set, and what is automatic.**

| You set | Automatic |
|---|---|
| the agent key (`leansignal.agentKey.value` or `existingSecret`) and `leansignal.tenant` — the agent only | the DaemonSet, its ServiceAccount and RBAC (`nodes/stats`, pod watch) |
| `clusterName` — stamped on the agent's data and on every node collector's | the export address above |
| the namespace label `pod-security.kubernetes.io/enforce=privileged`, for host metrics and pod logs | each node collector's identity: `leansignal_agent_name="<clusterName>/<node>"`, `host_name=<node>`, `leansignal_mode="edge"` |
| optionally `nodeCollector.mode` (`auto` reads the label above) | the agent stops its own single-node `kubeletstats` |

**Check the link.** On a 2-node kind cluster (release `leansignal-agent`,
namespace `leansignal`, `clusterName=kind-e2e`) these commands printed:

```bash
# 1. a node collector on every node, all up to date: DESIRED = READY = UP-TO-DATE
kubectl -n leansignal get ds leansignal-agent-leansignal-agent-node
# NAME                                     DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE   NODE SELECTOR
# leansignal-agent-leansignal-agent-node   2         2         2       2            2           kubernetes.io/os=linux

# 2. where they send
kubectl -n leansignal get cm leansignal-agent-leansignal-agent-node \
  -o jsonpath='{.data.config\.yaml}' | grep -A1 'otlp/central:'
#   otlp/central:
#     endpoint: "leansignal-agent-leansignal-agent.leansignal.svc:4317"

# 3. the agent pod is behind that Service (one ready endpoint)
kubectl -n leansignal get endpointslices -l kubernetes.io/service-name=leansignal-agent-leansignal-agent
# NAME                                      ADDRESSTYPE   PORTS                        ENDPOINTS
# leansignal-agent-leansignal-agent-jzzm4   IPv4          4318,3600,3500 + 1 more...   10.244.1.10

# 4. the agent has every node's data: one "central" plus one "edge" per node
kubectl -n leansignal port-forward svc/leansignal-agent-victoria-metrics-single-server 8428:8428 &
curl -s http://127.0.0.1:8428/api/v1/query \
  --data-urlencode 'query=count by (leansignal_agent_name, leansignal_mode) (otelcol_process_uptime_seconds_total)'
# kind-e2e central · kind-e2e/leansignal-e2e-control-plane edge · kind-e2e/leansignal-e2e-worker edge

# 5. nothing failed on the way: 0 for every node
curl -s http://127.0.0.1:8428/api/v1/query \
  --data-urlencode 'query=sum by (leansignal_agent_name) (otelcol_exporter_send_failed_metric_points_total{exporter="otlp/central"})'
```

### Another cluster: edge release → this agent

A second cluster (B) can report through this cluster's agent (A). B runs the
chart in **edge** mode: an edge Deployment plus its own node collectors, no
local stores, no key, no control stream. B's node collectors send to B's edge
Deployment exactly as above, and the edge Deployment forwards everything to
A's agent on port 4317.

**Cluster A** — the normal install, plus a way in for port 4317 only. The
chart's own Service is ClusterIP and carries every receiver port; the chart has
no Service annotations, so switching it to `service.type=LoadBalancer` usually
gives an internet-facing load balancer for 4317, 4318, 3500 and 3600. Add your
own Service instead:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: leansignal-agent-otlp-remote
  namespace: leansignal
  # annotations: your platform's internal load balancer annotation
spec:
  type: LoadBalancer            # internal; NodePort works too on a private network
  selector:                     # the chart Service's selector: the agent pod only
    app.kubernetes.io/name: leansignal-agent
    app.kubernetes.io/instance: leansignal-agent
    app.kubernetes.io/component: agent
  ports:
    - name: otlp-grpc
      port: 4317
      targetPort: otlp-grpc
```

**Cluster B** — no key, no tenant, its own `clusterName`:

```bash
kubectl create namespace leansignal
kubectl label namespace leansignal pod-security.kubernetes.io/enforce=privileged

helm upgrade --install leansignal-agent \
  oci://ghcr.io/leansignal/charts/leansignal-agent \
  -n leansignal \
  --set leansignal.mode=edge \
  --set leansignal.centralAgentGrpcUrl="A_ADDRESS:4317" \
  --set victoria-metrics-single.enabled=false \
  --set clusterName="prod-us1"
```

`A_ADDRESS:4317` is the address of that Service as seen from B's pods (with a
NodePort: a node IP of A and the node port). **Security:** this port is
unauthenticated, and the edge forwarder speaks plaintext gRPC — the chart has
no TLS setting for it, so the chart's `ingress` (which terminates TLS) is not a
way in for edges. Keep the path private (internal load balancer, VPN or
peering) and restrict who may connect (`loadBalancerSourceRanges`, firewall).
If you enable the chart's `networkPolicy` on A, add B's source range to
`networkPolicy.otlpFromCIDRs` (`otlpFrom` matches pods in A only, not traffic
that arrives through a load balancer or NodePort).

Check it from A, as in step 4 above with B's cluster name:
`count by (leansignal_agent_name, leansignal_mode) (otelcol_process_uptime_seconds_total{k8s_cluster_name="prod-us1"})`
returns `prod-us1` (the edge Deployment) and `prod-us1/<node>` per node, all
`edge`; `count by (k8s_node_name) (k8s_node_cpu_usage{k8s_cluster_name="prod-us1"})`
returns B's nodes. In B, nothing may be dropped:
`kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent --prefix | grep -c 'Dropping data'`
prints `0`. More in [Edge releases](#edge-releases-another-cluster).

### When the link fails

| What you see | Meaning | Fix |
|---|---|---|
| DaemonSet `UP-TO-DATE` below `DESIRED`; `kubectl -n leansignal get events --field-selector reason=FailedCreate` shows `violates PodSecurity "restricted:latest": … hostPath` | The namespace (or a cluster-wide default) does not allow `privileged`, and the chart could not tell | Label the namespace `privileged`, or `nodeCollector.mode=kubeletOnly` — see [Modes and Pod Security](#modes-and-pod-security) |
| Node collector logs: `info … Exporting failed. Will retry the request after interval … otlp/central … dial tcp <IP>:4317: connect: connection refused` | The agent is not ready yet (first seconds after install) or restarting | Nothing, if it stops once the agent pod is Ready: the data is retried, not lost. If it goes on, check the agent pod and step 3 above |
| `error … Exporting failed. Dropping data.` | Data was lost: the per-node buffer filled during a long outage, or a hand-managed config without `max_elapsed_time: 0`. Exception: with `interrupted due to shutdown` from a node collector in mode `full`, the requests stay in the on-disk buffer and the next pod sends them | Bring the agent back; raise `nodeCollector.exporter.queueSizeBytes` for longer outages |
| In cluster B: `Will retry` with `i/o timeout` or `connection refused` to `A_ADDRESS:4317`, nothing from B in A | B's pods cannot reach A's port 4317 | Test from a pod in B: `kubectl run nc --rm -it --image=busybox:1.37.0 --restart=Never -- nc -vz -w 3 A_HOST 4317`; fix the load balancer, firewall or `networkPolicy.otlpFromCIDRs` |
| Two clusters show up as one in the Kubernetes integration | Both releases use the same `clusterName` (empty means the release name, usually `leansignal-agent` on both) | Give each cluster its own `clusterName` |
| `kubectl logs deploy/leansignal-agent-leansignal-agent` prints Loki's or Tempo's log | That Deployment's selector also matches the Loki and Tempo pods | Select by label: `-l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=agent` |

## Manage

Names below assume the documented release name `leansignal-agent` — see
[What gets created](#what-gets-created) for why they are doubled.

```bash
# STATUS — everything the chart owns
kubectl -n leansignal get pods,deploy,ds,sts,svc,cm

# LIVE LOGS (per component). The collector is selected by label: its
# Deployment's selector also matches the Loki/Tempo pods, so `logs deploy/…`
# can land on one of those instead.
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=agent -f   # collector
kubectl -n leansignal logs -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=node-collector --prefix --tail=20   # node collectors
kubectl -n leansignal logs "$(kubectl -n leansignal get pod -o name --field-selector spec.nodeName=NODE \
  -l app.kubernetes.io/instance=leansignal-agent,app.kubernetes.io/component=node-collector)"   # the one on NODE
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
> process per agent — scaling the Deployment breaks index sync. (The DaemonSet
> is separate and follows your nodes.)

### Configuration

Configuration is **Helm values**, not files edited in place — the collector
configs are rendered ConfigMaps, so hand-editing them is undone by the next
`helm upgrade` unless you own the agent's out-of-band via
`config.existingConfigMap` (the node collector's via
`nodeCollector.existingConfigMap`), or move the agent's onto its own volume with
`config.writable: true` and edit it from the LeanSignal app
(see [Config persistence](#config-persistence--owning-the-config)).

```bash
# see the rendered collector configs
kubectl -n leansignal get cm leansignal-agent-leansignal-agent -o jsonpath='{.data.config\.yaml}'
kubectl -n leansignal get cm leansignal-agent-leansignal-agent-node -o jsonpath='{.data.config\.yaml}'

# change a value and roll it out (same chart version, so --reuse-values is safe)
helm upgrade leansignal-agent oci://ghcr.io/leansignal/charts/leansignal-agent \
  --namespace leansignal --version <installed-chart-version> --reuse-values --set <key>=<value>
```

A `helm upgrade` that changes a rendered ConfigMap restarts its pods
automatically; if you rotate an external Secret instead, restart them yourself
with `rollout restart`.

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
The node collectors hold no key and need no restart.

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
collector, and the agent keeps scraping only its own node's kubelet. (With
`--reuse-values --set nodeCollector.enabled=true` the chart fills in the node
collector's defaults itself.)

### Upgrading from 0.9.x to 0.10

Charts up to 0.9 ran the agent alone, scraping only the kubelet of its own node.
Before upgrading:

1. **Decide the node collector's mode.** For host metrics and pod logs, label
   the namespace first:
   `kubectl label namespace leansignal pod-security.kubernetes.io/enforce=privileged --overwrite`.
   A namespace enforcing `baseline` or `restricted` (supported since 0.8.4)
   gets `kubeletOnly`, and the install notes say so. GitOps: set
   `nodeCollector.mode` explicitly.
2. **Set `clusterName`** in the same upgrade, e.g. `--set clusterName=prod-eu1`
   (else it is `leansignal.agentName`, then the release name).
3. **Remove collectors you ran yourself for the same data.** A `hostmetrics`
   or `filelog` DaemonSet deployed per the Host Metrics or Logs docs, or
   promtail/Alloy shipping pod logs to the agent's Loki push port, now
   duplicates the node collector: every node's metrics and every pod log line
   would arrive twice. Remove it after the upgrade, e.g.
   `kubectl get ds -A | grep -Ei 'otel|hostmetrics|promtail|alloy|fluent'` to
   find it and `helm uninstall` / `kubectl delete ds` it — or keep yours and
   turn the chart's off with `nodeCollector.hostMetrics.enabled=false` /
   `nodeCollector.logs.enabled=false`.

What changes:

- A DaemonSet appears, and the agent stops scraping its own node's kubelet
  (its ClusterRole drops `nodes/stats`). Kubelet series now come from every
  node, with `leansignal_mode="edge"`, `host_name=<node>` and
  `leansignal_agent_name="<cluster>/<node>"`. Pod and container kubelet series
  also gain `k8s_node_name` and their workload's name (`k8s_deployment_name`,
  `k8s_statefulset_name`, `k8s_daemonset_name`, `k8s_job_name`,
  `k8s_cronjob_name`), so every kubelet series starts over as a new series.
- **Every pod log of the cluster** flows into the local Loki (minus
  `kube-system`): expect more load on the agent and its Loki — see
  [Sizing](#sizing).
- **Identity labels change once.** Everything gains `k8s_cluster_name`. The
  agent's `host_name` changes from the pod name to the cluster name and, unless
  you set `leansignal.agentName`, its `leansignal_agent_name` from its node's
  name to the cluster name. `k8s_cluster` drops `container_id`, so container
  series lose that label. Adjust alerts and saved queries that filter on them.
- The agent's Service now selects only the agent pod (it also sent part of the
  OTLP/HTTP traffic to the local Tempo), so it has no endpoints for a few
  seconds during the rollout; OTLP clients retry.
- The agent's ClusterRole no longer grants `nodes/proxy`.
- **The agent's ClusterRole and ClusterRoleBinding are renamed** from
  `<release>-leansignal-agent` to `<namespace>-<release>-leansignal-agent`
  (e.g. `leansignal-leansignal-agent-leansignal-agent`), so a second release
  of the same name in another namespace no longer fails on them. Helm creates
  the new objects and deletes the old ones in the same upgrade. If you
  reference the old names anywhere (a policy engine exception, an audit
  rule, an Argo CD ignore list), update them.

**Edge releases** (other clusters forwarding to a central agent) upgrade the
same way, in either order relative to the central — they cap their batches at
~3 MB, under the old 4 MiB limit. After the upgrade they:

- **need their own `clusterName`** (or a `leansignal.agentName`): without
  either, the cluster is named after the release — `leansignal-agent` for an
  edge installed as above, the same as a central installed the same way. Its
  nodes, pods and logs then merge with the central's cluster in the
  Kubernetes integration, and its agent shares the central's
  `leansignal_agent_name` (up to 0.9 both defaulted to their node names). The
  install notes warn about it;
- run node collectors too (label their namespace), so
  **every pod log line of that cluster crosses to the central** — trim with
  `nodeCollector.logs.excludeNamespaces` or turn pod logs off;
- forward their logs and traces (before 0.10 they were lost with
  `Unimplemented … LogsService`): if the central runs with
  `logs.enabled=false` or `traces.enabled=false`, set the same on the edge
  release, or the central refuses every batch;
- stamp their own `k8s_cluster_name`. Data from edge releases still on 0.9
  carries none — the central does not relabel other clusters' data with its own
  name.

**`config.existingConfigMap` / `config.writable`:** the agent's config does not
follow the chart (with `writable`, the PVC copy was seeded once), so the upgrade
cannot change it. Edit it yourself, or for `writable` delete `config.yaml` from
the volume and restart to re-seed it from the chart. It must:

- accept OTLP metrics **and** logs from the node collectors — `otlp` in the
  `metrics/all` and `logs/all` pipelines (else set
  `nodeCollector.logs.enabled=false`);
- set `max_recv_msg_size_mib: 16` on the `otlp` receiver's gRPC protocol;
- have no `kubeletstats` receiver (the node collectors scrape every kubelet;
  the agent's own node would be counted twice);
- configure `k8s_cluster` with `allocatable_types_to_report: [cpu, memory,
  ephemeral-storage, pods]`, `node_conditions_to_report: [Ready,
  MemoryPressure, DiskPressure, PIDPressure]` and the `container.id`
  resource attribute disabled — the Kubernetes integration's panels use them;
- stamp `k8s.cluster.name` on its own data (compare with the rendered
  `helm template` output of the chart for the `transform/cluster_name`
  processor).

The install notes repeat this list.

To keep 0.9's behaviour instead, upgrade with `--set nodeCollector.enabled=false`.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| DaemonSet `READY` stays `0`; events show `FailedCreate … violates PodSecurity` | The namespace or a cluster-wide default enforces `baseline`/`restricted`, and `auto` could not see it | Label the namespace `privileged`, or set `nodeCollector.mode=kubeletOnly` — see [Modes and Pod Security](#modes-and-pod-security) |
| The install notes warn that the node collector runs kubelet-only | The namespace enforces `baseline` or `restricted` | Expected; for host metrics and pod logs, label the namespace and run the same `helm upgrade` again |
| Kubelet metrics arrive, but no pod logs and no `system_*` metrics | The node collector runs `kubeletOnly` | As above |
| `permission denied` on `/var/log/pods` | SELinux-enforcing nodes, or a custom non-root `nodeCollector.podSecurityContext` | `nodeCollector.seLinuxType=spc_t`; remove the custom security context |
| No pod logs on cri-dockerd nodes; `/var/log/pods/*/*/*.log` are dangling symlinks in the pod | The files live under `/var/lib/docker/containers` | `nodeCollector.logs.dockerContainers=true` |
| `x509: certificate signed by unknown authority` (or `cannot validate certificate`) from `kubeletstats` | Kubelet TLS verification is on without the right CA | `nodeCollector.kubeletStats.insecureSkipVerify=true`, or set `nodeCollector.kubeletStats.caFile` |
| `403 Forbidden` for `nodes/stats` | The node collector's RBAC was not created | Keep `nodeCollector.rbac.create=true`, or grant `nodes/stats` to its ServiceAccount |
| Node collector logs `pods is forbidden` or `namespaces is forbidden` (`k8sattributes`), or connection errors to the API server (`dial tcp 10.96.0.1:443`, `i/o timeout`); pod metrics and logs lack `k8s_deployment_name` & co., and pod logs carry the container's name as `service_name` | The node collector may not watch pods: `nodeCollector.rbac.create=false` without your own grant, or a NetworkPolicy/egress rule blocks the API server. Everything else keeps flowing: `k8sattributes` does not hold startup for the pod cache | Keep `nodeCollector.rbac.create=true`, or grant its ServiceAccount `get`/`list`/`watch` on `pods` and `namespaces`; allow egress to the API server. Or set `nodeCollector.k8sAttributes.enabled=false` |
| The whole kubelet scrape fails after enabling `kubeletStats.volumes` | The kubelet's `/pods` is forbidden: `nodes/pods` (1.33+) or `nodes/proxy` (older) | `nodeCollector.rbac.kubeletProxy=true` on older clusters, or turn volumes off |
| Node collectors log export errors to `leansignal-agent-leansignal-agent.leansignal.svc:4317` | The agent is not ready, or a NetworkPolicy of yours blocks the node collectors | Check the agent pod; allow pods labelled `app.kubernetes.io/component: node-collector` in your policies |
| `Unimplemented … LogsService` in node collector logs, or in an edge release's agent logs | Node collectors: a hand-managed agent config without `otlp` in its `logs/all` pipeline. Edge release: its central runs with `logs.enabled=false` | Add `otlp` to the agent's `logs/all` pipeline (or set `nodeCollector.logs.enabled=false`); on the edge release, set `logs.enabled=false` |
| `ResourceExhausted … larger than max` | A hand-managed agent config still has gRPC's 4 MiB receive limit | `max_recv_msg_size_mib: 16` on its `otlp` gRPC protocol |
| A node's values are doubled, or nodes appear twice | Two sources for one node: a hand-managed agent config still running `kubeletstats`, your own `hostmetrics` DaemonSet, or a second release with the node collector | Remove the extra source; one release per cluster runs the node collector |
| Every pod log line appears twice | Your own `filelog` collector or promtail/Alloy also ships pod logs | Remove it, or `nodeCollector.logs.enabled=false` |
| `host_name` is a pod name on node collector data | A `nodeCollector.existingConfigMap` without the `env` resource detector | Start from the rendered node collector config |
| No `system_filesystem_*` / `system_network_*` from the node collector | By design: no host root filesystem, own network namespace | Use `k8s_node_filesystem_*` and `k8s_node_network_*` |
| No node collector on Fargate, virtual or Windows nodes | By design: they cannot run it | Their pods still appear in cluster state |
| Lines missing after a node collector restart | Checkpoints are off (`nodeCollector.logs.checkpoints.enabled=false`) | Turn them on where host paths are writable |
| Node CPU %, pressure or the cluster filter empty in the Kubernetes integration | A hand-managed agent config lacks the chart's `k8s_cluster` settings or the cluster name | See the `config.existingConfigMap` list under [Upgrading](#upgrading-from-09x-to-010) |
| The agent flaps between Connected and Disconnected (`superseded by a newer connection`) | Two agents use the same key — e.g. the chart installed twice | Give every release its own key |
| The agent pod restarts at startup (CrashLoopBackOff), logging `resolve tenant "…" via …` | `leansignal.domain` is empty, so the agent asks LeanSignal's control center for the tenant's region at every start, and could not reach it | Set `leansignal.domain` (e.g. `eu11.leansignal.io`): the agent then starts without that lookup. Otherwise allow egress to the control center |
| Nothing reaches LeanSignal; the agent logs `demand filter: no demand list yet, blocking all metrics` (and `log demand filter: no log demand yet…`, `trace demand filter: no trace demand yet…`) | The agent has no demand set yet: it has just started, or LeanSignal's control plane is unreachable. Fail-closed by design: nothing is forwarded until the demand set arrives; the local stores keep everything, and what arrived before is not forwarded later. The trace line also repeats while the demand set asks for no traces | Wait for the control stream to connect (the agent logs `Connected to backend successfully`); check egress to `<tenant>-grpc.<region>:443` |

## Uninstall

```bash
helm uninstall leansignal-agent -n leansignal
```

This removes everything in [What gets created](#what-gets-created) except the
VictoriaMetrics PVC (delete it with `kubectl -n leansignal delete pvc …`, or
delete the namespace), the namespace and its Pod Security label, and — in mode
`full` — the read-offset and buffer directory on each node,
`/var/lib/leansignal-agent/leansignal_leansignal-agent` (about a megabyte; the
buffer files do not shrink, so after a long agent outage up to
`nodeCollector.exporter.queueSizeBytes` per signal). A later install with the same release name and namespace picks
these offsets up: its collectors first read what pods logged in between, as far
as the log files still exist on the node — no gap, but after a long pause a
burst of old lines. For a fresh start, remove the directory on each node, e.g.
`kubectl debug node/NODE -it --image=busybox -- rm -rf /host/var/lib/leansignal-agent/leansignal_leansignal-agent`,
then delete the finished `node-debugger-NODE-…` pod it leaves behind
(`kubectl get pods`).
The agent stays listed under **Agents** as disconnected until you delete it
there.
