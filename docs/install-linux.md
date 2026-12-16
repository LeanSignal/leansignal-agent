# Install on Linux

Installs the agent, a co-located VictoriaMetrics (local metrics store), a
co-located Loki (local log store) and a co-located Tempo (local trace store),
registered as **systemd** services that run as the unprivileged
`leansignal-agent` system user. The installer needs root (the script uses
`sudo`); the services do not. amd64 and arm64 are supported.

## Install

You need your agent key, an agent name, and the tenant slug. The agent resolves
the tenant's region from control-center at startup and derives the gRPC + ingest
hosts from the slug — nothing else to configure.

```bash
curl -fsSL https://raw.githubusercontent.com/LeanSignal/leansignal-agent/main/scripts/install/install.sh \
  | sudo bash -s -- --agent-key YOUR_KEY --agent-name this-host --tenant YOUR_TENANT
```

> Review the script before piping it to a shell. You can also download it from a
> release bundle and run it directly. Run without flags to be prompted for the
> tenant, agent key, and agent name.

### Options

| Flag | Meaning |
|------|---------|
| `--agent-key` | agent auth key (required, both modes) |
| `--agent-name` | name identifying this agent/host; becomes the `leansignal_agent_name` label on every metric (required, both modes) |
| `--central-url` | install in **edge** mode: forward OTLP to this central agent (`host:port`, plaintext). Also via `CENTRAL_AGENT_GRPC_URL`. No local VM; `--tenant` not needed |
| `--tenant` | tenant **slug**; the agent resolves its region from control-center at startup and derives `<tenant>-grpc.<region>:443` + `<tenant>-{metrics,logs,traces}-ingest.<region>` (required for **central** mode unless the hosts are pinned) |
| `--domain` | advanced: pin the region domain (e.g. `eu11.leansignal.io`) and **skip** the control-center lookup |
| `--cc-url` | advanced: control-center origin (default `https://cc.leansignal.io`) |
| `--resolve-aat` | advanced: control-center resolve token (public default) |
| `--endpoint` | advanced: pin the gRPC control host `host:port` (skips resolution for it) |
| `--dataplane-endpoint` | advanced: pin the metrics-ingest BASE URL (exporter appends `/api/v1/write`) |
| `--loki-endpoint` | advanced: pin the logs-ingest BASE URL (exporter appends `/otlp/v1/logs`) |
| `--tempo-endpoint` | advanced: pin the traces-ingest BASE URL (exporter appends `/v1/traces`) |
| `--version vX.Y.Z` | install a specific version (default: latest) |
| `--bundle FILE` | install from a local bundle tar.gz (e.g. built by `scripts/release/build-bundles.sh`) instead of downloading a release |
| `--no-vm` | don't install the local VictoriaMetrics |
| `--no-loki` | don't install the local Loki (log store) |
| `--loki-version X.Y.Z` | override the pinned Loki version |
| `--no-tempo` | don't install the local Tempo (trace store) |
| `--tempo-version X.Y.Z` | override the pinned Tempo version |
| `--from-upstream` | pull VictoriaMetrics from upstream instead of the bundle |
| `--allow-remote-config` | let tenant admins **edit** this agent's config from the LeanSignal app (`remote_config_write: true`). Off by default; see [Editing the collector config from the UI](#editing-the-collector-config-from-the-ui). Also applied to an existing `config.yaml` when re-running the installer |

### Edge mode

To install a lightweight **edge** agent that forwards OTLP to a central agent
(no local VM, tracker, demand filter, or control channel), pass the central
agent's OTLP endpoint:

```bash
curl -fsSL https://raw.githubusercontent.com/LeanSignal/leansignal-agent/main/scripts/install/install.sh \
  | sudo bash -s -- --agent-key YOUR_KEY --agent-name this-host --central-url central.internal:4317
```

## It's already collecting

The installer creates and starts the systemd services, so the agent is running
now. **Host metrics — CPU, memory, disk, filesystem, network — are collected
automatically**; there's nothing else to configure. Verify:

```bash
curl -sf http://127.0.0.1:13133/ && echo " agent healthy"          # health check
curl -s http://127.0.0.1:8428/api/v1/label/__name__/values         # metric names in the local store
curl -sf http://127.0.0.1:3100/ready && echo " local loki ready"   # local log store
curl -sf http://127.0.0.1:3200/ready && echo " local tempo ready"  # local trace store
```

To send your own application metrics, **logs and traces**, point any
OpenTelemetry SDK at the agent's OTLP endpoint (`http://127.0.0.1:4318` for
HTTP, `:4317` for gRPC). Promtail/Alloy-style log shippers can push to the
agent's Loki receiver (`:3500` HTTP, `:3600` gRPC). All logs land in the local
Loki and all traces in the local Tempo; **nothing is forwarded to LeanSignal
until a dashboard demands it** (same demand model as metrics).

## What it installs

| Path | |
|------|---|
| `/usr/local/bin/leansignal-agent`, `/usr/local/bin/victoria-metrics`, `/usr/local/bin/loki`, `/usr/local/bin/tempo` | binaries |
| `/etc/leansignal-agent/config.yaml` | collector config |
| `/etc/leansignal-agent/loki.yaml` | local Loki config |
| `/etc/leansignal-agent/tempo.yaml` | local Tempo config |
| `/etc/leansignal-agent/agent.env` | endpoints + key (`root`, mode 0600; systemd reads it) |
| `/var/lib/leansignal-agent/vm` | local VM data |
| `/var/lib/leansignal-agent/loki` | local Loki data |
| `/var/lib/leansignal-agent/tempo` | local Tempo data |
| `/var/lib/leansignal-agent/logs-offsets`, `/var/lib/leansignal-agent/diagnostics` | the agent's read offsets and `get_diagnosis` dumps |
| `/etc/systemd/system/leansignal-agent.service`, `leansignal-victoria-metrics.service`, `leansignal-loki.service`, `leansignal-tempo.service` | services |
| `leansignal-agent` system user and group | what every service runs as |

### Service user and sandbox

All four services run as the `leansignal-agent` system user (no login shell,
home `/var/lib/leansignal-agent`), never as root:

- `/etc/leansignal-agent` and its YAML files are owned by `root` and readable
  by the `leansignal-agent` group (mode 0750/0640). The agent can change them
  only when remote config write is on (below).
- `/var/lib/leansignal-agent` is owned by `leansignal-agent`; each store writes
  only its own subdirectory.
- Each unit sets `NoNewPrivileges=yes`, `ProtectSystem=strict` (the whole
  filesystem is read-only except the unit's `ReadWritePaths=`), `PrivateTmp=yes`,
  and `ProtectHome` (`read-only` for the agent, `yes` for the stores).
- The user is in `systemd-journal`, so the journald receivers can read the
  stores' logs.
- `install.sh` and `upgrade.sh` never write, re-own or re-mode a file in
  `/etc/leansignal-agent` through a link. With remote config write on, the
  `leansignal-agent` user can create entries there, so the installer first
  takes that write access back for the rest of the run, then stops with an
  error if `config.yaml`, `loki.yaml`, `tempo.yaml`, their `.new` templates,
  `config.yaml.bak` or `agent.env` is a symlink, a hard link or not a regular
  file. Keep these as regular files (a config managed elsewhere should be
  copied in, not symlinked); an unexpected link there is worth investigating.

What this means when you add sources to `config.yaml`:

- **Files only root can read are out of reach.** Many logs under `/var/log` are
  `root:adm 0640`. Give the agent access to exactly those, for example
  `sudo setfacl -m u:leansignal-agent:r /var/log/nginx/access.log` (plus `x` on
  the directories), or add the user to the owning group:
  `sudo usermod -aG adm leansignal-agent`, then restart the agent. Prefer the
  narrowest grant: every file the agent can read is a file a config edit could
  export.
- **Anything that writes outside `/var/lib/leansignal-agent`**, such as a
  `file` exporter, needs a `ReadWritePaths=` for that path in a drop-in
  (`sudo systemctl edit leansignal-agent`).
- The `hostmetrics` scrapers work as is. The `process` scraper (not enabled by
  default) sees other users' processes only partially without root.

Running the agent as root again is possible (a drop-in with `User=root`), but
then a config edit, from you or from the app, can read every file on the host.

## Manage

Four **independent** systemd units — the collector (`leansignal-agent`), the
local metrics store (`leansignal-victoria-metrics`), the local log store
(`leansignal-loki`) and the local trace store (`leansignal-tempo`). Manage each
separately; restarting one does not touch the others.

```bash
# status of all four
systemctl status leansignal-agent leansignal-victoria-metrics leansignal-loki leansignal-tempo
systemctl is-active leansignal-agent leansignal-victoria-metrics leansignal-loki leansignal-tempo

# AGENT — start / stop / restart (VictoriaMetrics + Loki + Tempo keep running)
sudo systemctl restart leansignal-agent
sudo systemctl stop    leansignal-agent
sudo systemctl start   leansignal-agent

# VICTORIA-METRICS / LOKI / TEMPO — start / stop / restart
sudo systemctl restart leansignal-victoria-metrics
sudo systemctl restart leansignal-loki
sudo systemctl restart leansignal-tempo

# live logs (per service)
journalctl -u leansignal-agent -f
journalctl -u leansignal-victoria-metrics -f
journalctl -u leansignal-loki -f
journalctl -u leansignal-tempo -f
```

Local metrics store: `http://127.0.0.1:8428` · local log store:
`http://127.0.0.1:3100` · local trace store: `http://127.0.0.1:3200` · agent
health: `http://127.0.0.1:13133`.

### Configuration files

Edit the file, then restart **only** that service — the others keep running and
no data is lost.

| Service | Config | Restart with |
|---|---|---|
| agent (collector) | `/etc/leansignal-agent/config.yaml` | `sudo systemctl restart leansignal-agent` |
| agent connection details | `/etc/leansignal-agent/agent.env` (0600) | `sudo systemctl restart leansignal-agent` |
| VictoriaMetrics (metrics) | flags in `/etc/systemd/system/leansignal-victoria-metrics.service` | `sudo systemctl daemon-reload && sudo systemctl restart leansignal-victoria-metrics` |
| Loki (logs) | `/etc/leansignal-agent/loki.yaml` | `sudo systemctl restart leansignal-loki` |
| Tempo (traces) | `/etc/leansignal-agent/tempo.yaml` | `sudo systemctl restart leansignal-tempo` |

Re-running the installer never clobbers an existing config; it writes
`config.yaml.new` / `loki.yaml.new` / `tempo.yaml.new` beside it instead.

#### Editing the collector config from the UI

In the LeanSignal app, open **Agents**, click the agent's name, and pick the
**Configuration** tab: it shows the collector config files this agent was
started with, read live off this host. Reading is always available to tenant
admins. **Editing is off by default** and is the host operator's decision:

```bash
# at install time
curl -fsSL https://raw.githubusercontent.com/LeanSignal/leansignal-agent/main/scripts/install/install.sh \
  | sudo bash -s -- --agent-key YOUR_KEY --agent-name this-host --tenant YOUR_TENANT --allow-remote-config
```

The flag does three things: it sets `remote_config_write: true` on the
`leansignal_edge_controller` extension in `config.yaml`, makes
`/etc/leansignal-agent` writable by the `leansignal-agent` group, and adds a
systemd drop-in that re-opens that directory under `ProtectSystem=strict`.
Re-running the installer, or `upgrade.sh`, with the flag does the same for an
existing install. By hand:

```bash
# 1. add `remote_config_write: true` under leansignal_edge_controller in config.yaml
sudo chmod 0770 /etc/leansignal-agent
sudo mkdir -p /etc/systemd/system/leansignal-agent.service.d
printf '[Service]\nReadWritePaths=/etc/leansignal-agent\n' \
  | sudo tee /etc/systemd/system/leansignal-agent.service.d/remote-config-write.conf
sudo systemctl daemon-reload && sudo systemctl restart leansignal-agent
```

Setting only the YAML key is not enough: the agent then reports the file as
read-only on the host.

Why it is opt-in: an OTEL config can point a receiver at any file the agent can
read and export it anywhere, so being able to edit the config remotely means
being able to read files on this host. Anyone who can act as a tenant admin, or
who compromises the control plane, gets that. Turn it on where the LeanSignal
tenant admins and this host's operators are the same people. Running as an
unprivileged user limits it to what `leansignal-agent` can read.

Only the collector config is reachable this way; `agent.env`, `loki.yaml` and
`tempo.yaml` are not.

Saving is guarded, because a config the collector can't load takes the agent
down and only SSH gets it back:

1. the YAML must parse;
2. the agent runs `leansignal-agent validate` over the **merged** config (all
   `--config` files, with your edit substituted) — a config that fails is
   **never written**, and the validator's output comes back to the UI;
3. the file is replaced atomically and the previous contents are kept as
   `<path>.bak`;
4. the agent **restarts itself** to pick the new config up, logging
   `restarting to reload the config` and exiting with status **75**. systemd's
   `Restart=on-failure` brings it straight back — it is off for a couple of
   seconds and reconnects on its own.

The restart is deliberate rather than an in-place reload. The collector can
reload on `SIGHUP`, but the agent exports its own logs over OTLP to its own
receiver (`service.telemetry`, on by default), and that receiver is torn down
early in the reload — so flushing the logger retries against a dead endpoint for
~20s, fails, and the collector treats a failed reload as fatal and exits anyway.
Restarting on purpose is immediate, behaves the same on every platform, and
shows up as exit **75** instead of looking like a crash.

Whatever is still buffered in the pipelines at that moment is lost — at most a
second, since the batch processors flush on a 1s timer and the agent waits before
exiting. The co-located stores keep everything they already received.

If the agent won't come back after an edit, restore the backup and restart:

```bash
sudo cp /etc/leansignal-agent/config.yaml.bak /etc/leansignal-agent/config.yaml
sudo systemctl restart leansignal-agent
```

To turn UI editing off again, set `remote_config_write: false` in
`config.yaml` and close the directory again:

```bash
sudo chmod 0750 /etc/leansignal-agent
sudo rm /etc/systemd/system/leansignal-agent.service.d/remote-config-write.conf
sudo systemctl daemon-reload && sudo systemctl restart leansignal-agent
```

Re-running the installer without the flag also does the last part whenever
`config.yaml` does not say `true`.

### The stores' own logs

The agent self-monitors, and so do its stores: VictoriaMetrics, Loki and Tempo
logs are collected into the same logs pipeline and land in the local Loki as
`leansignal-victoria-metrics`, `leansignal-loki` and `leansignal-tempo` (the
agent's own arrive as `leansignal-agent`). Like all telemetry they stay local
until a dashboard or alert demands them.

```bash
curl -s --get 'http://127.0.0.1:3100/loki/api/v1/query_range' \
  --data-urlencode 'query={service_name="leansignal-loki"}' --data-urlencode 'limit=5'
```

These receivers live in `/etc/leansignal-agent/config.yaml` like everything else —
the installer writes them in, reading journald filtered to the three units (macOS
tails the daemons' log files instead; it is the one part of the config that
differs per OS). To turn them off, delete the `journald/localstore_*` receivers
and remove their ids from the `logs/all` pipeline's `receivers:` list, then
restart the agent.

### Local VM retention

The local store keeps a **fixed 1 day (24h)** of data by design — it's a short edge
buffer (full fidelity is kept locally; only the demanded subset is forwarded to the
central dataplane). It's set to `--retentionPeriod=1d` in
`/etc/systemd/system/leansignal-victoria-metrics.service` and is not a configurable
option.

### Local log window

The local Loki keeps a **~1 hour** window of logs by design — queries cannot see
past `max_query_lookback: 1h`, ingest rejects samples older than 1h, and the
compactor physically deletes chunks after `retention_period: 2h` (Loki deletion
is chunk-granular, so the disk bound is ~2× the logical window). Configured in
`/etc/leansignal-agent/loki.yaml`. Only log streams explicitly demanded by a
dashboard are forwarded to LeanSignal.

### Local trace window

The local Tempo keeps an **approximately 1 hour** window of traces —
`block_retention: 1h` in `/etc/leansignal-agent/tempo.yaml`. Unlike the local
Loki there is no exact query-lookback bound (Tempo deletion is
compaction-driven and block-granular), so queries may see slightly more than an
hour. Its OTLP receiver binds `127.0.0.1:4328` (the agent collector owns
4317/4318). Only traces of resources explicitly demanded by a dashboard are
forwarded to LeanSignal.

### Change the agent key or tenant

Connection details live in **`/etc/leansignal-agent/agent.env`**. Edit it, then
restart only the agent (VictoriaMetrics + its data are untouched):

```bash
sudo nano /etc/leansignal-agent/agent.env
```
```ini
LEANSIGNAL_TENANT=<slug>
LEANSIGNAL_AGENT_KEY=<key>
# Optional: LEANSIGNAL_DOMAIN=<region> to pin the region and skip the
# control-center lookup; LEANSIGNAL_{ENDPOINT,DATAPLANE_ENDPOINT,LOKI_ENDPOINT,
# TEMPO_ENDPOINT} to pin individual hosts (BASE URLs).
```
```bash
sudo systemctl restart leansignal-agent
```

Changing the **tenant** is now a single value — `LEANSIGNAL_TENANT` (the slug):
the agent re-resolves its region and re-derives every host on restart. To change
only the key, edit `LEANSIGNAL_AGENT_KEY`. Or just re-run the installer with
`--agent-key` / `--tenant` (it rewrites these and keeps your config + VM data).

> If `agent.env` isn't there (an older install may have set the env differently),
> find the real location with `systemctl cat leansignal-agent` — edit the file the
> `EnvironmentFile=` line points to, or if the values are inline `Environment=` lines,
> use `sudo systemctl edit leansignal-agent`. Re-running the installer normalizes it.

## Upgrading

Upgrade just the agent — the local stores (VictoriaMetrics, Loki, Tempo) and their data are untouched:
```bash
curl -fsSL https://raw.githubusercontent.com/LeanSignal/leansignal-agent/main/scripts/install/upgrade.sh | sudo bash
```
See [Upgrading](upgrading.md) for agent-only vs VM upgrades, data safety, and rollback.

Two things the upgrade script reports rather than changes:

- **Remote config write is now off unless set.** If your `config.yaml` never
  set `remote_config_write`, the agent used to accept edits from the app and
  stops after the upgrade; the script warns. Pass `--allow-remote-config` to
  keep it on.
- **An install made before the service user existed keeps running as root.**
  The script says so. To switch, re-run `install.sh` with your usual flags: it
  keeps `config.yaml` and the stored data, moves their ownership to
  `leansignal-agent`, and installs the sandboxed units. First check that no
  receiver you added reads files only root can read (see
  [Service user and sandbox](#service-user-and-sandbox)).

## Uninstall

Removes all four binaries + services (agent, VictoriaMetrics, Loki, Tempo). Keeps config + local store data, and the `leansignal-agent` user that owns them, unless you pass `--purge`.

**Download, then run** (clearest — `--purge` is a normal script argument):

```bash
curl -fsSL https://raw.githubusercontent.com/LeanSignal/leansignal-agent/main/scripts/install/uninstall.sh -o uninstall.sh
sudo bash uninstall.sh            # keep config + local store data
sudo bash uninstall.sh --purge    # also delete config + local store data
```

One-liner equivalent — `--purge` **must** come after `-s --` (that hands it to the
script; putting it on `curl` or `bash` errors with "unknown/invalid option"):

```bash
curl -fsSL https://raw.githubusercontent.com/LeanSignal/leansignal-agent/main/scripts/install/uninstall.sh | sudo bash -s -- --purge
```
