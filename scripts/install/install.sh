#!/usr/bin/env bash
# LeanSignal Agent installer for Linux and macOS.
#
# Installs the agent (OpenTelemetry Collector), a co-located VictoriaMetrics
# (metrics, from the release bundle), a co-located Loki (logs, from the
# grafana/loki GitHub release) and a co-located Tempo (traces, from the
# grafana/tempo GitHub release), then registers them as services (systemd on
# Linux, launchd on macOS). All three stores install on both platforms.
#
# Quick start — you only need your agent key + tenant; the gRPC control host and
# the ingest host are derived as <tenant>-grpc.<domain> and <tenant>-ingest.<domain>:
#   curl -fsSL https://raw.githubusercontent.com/LeanSignal/leansignal-agent/main/scripts/install/install.sh \
#     | sudo bash -s -- --agent-key KEY --tenant TENANT
#
# Advanced: override the derived hosts with --endpoint / --dataplane-endpoint, or
# the domain with --domain (default: eu11.leansignal.io).
#
# On Linux every service runs as the unprivileged `leansignal-agent` system
# user, which the installer creates. Editing the agent's config from the
# LeanSignal app is off unless you pass --allow-remote-config.
#
# Review this script before piping it to a shell.
set -euo pipefail

REPO="${LEANSIGNAL_REPO:-LeanSignal/leansignal-agent}"
VERSION="${VERSION:-latest}"
VM_VERSION_OVERRIDE="${VM_VERSION:-}"
# Pinned Loki version for the co-located local log store. Keep in sync with the
# LOKI_VERSION file at the repo root (the single source of truth for the pin).
LOKI_VERSION_DEFAULT="3.5.12"
LOKI_VERSION="${LOKI_VERSION:-$LOKI_VERSION_DEFAULT}"
# Pinned Tempo version for the co-located local trace store. Keep in sync with
# the TEMPO_VERSION file at the repo root.
TEMPO_VERSION_DEFAULT="2.7.1"
TEMPO_VERSION="${TEMPO_VERSION:-$TEMPO_VERSION_DEFAULT}"
AGENT_KEY=""
AGENT_NAME=""
TENANT=""
# Region domain. Empty by default: the agent RESOLVES the tenant's region from
# control-center at startup (${leansignal:...} provider). Set --domain (or the
# LEANSIGNAL_DOMAIN env) only to pin the region and SKIP that lookup.
DOMAIN="${LEANSIGNAL_DOMAIN:-}"
# control-center resolve tuning (optional; sensible defaults live in the agent).
CC_URL="${LEANSIGNAL_CC_URL:-}"
RESOLVE_AAT="${LEANSIGNAL_RESOLVE_AAT:-}"
# Optional per-host pins (BASE URLs); any left empty is derived from the slug.
ENDPOINT=""
DATAPLANE_ENDPOINT=""
LOKI_ENDPOINT=""
TEMPO_ENDPOINT=""
# When CENTRAL_AGENT_GRPC_URL is set (env or --central-url), the agent installs in
# EDGE mode: a lightweight OTLP forwarder to that central agent, with no local VM,
# no local Loki/Tempo, no tracker/demand filter, and no lean-api control channel.
# Otherwise CENTRAL mode.
CENTRAL_URL="${CENTRAL_AGENT_GRPC_URL:-}"
INSTALL_VM=1
INSTALL_LOKI="${INSTALL_LOKI:-1}"
INSTALL_TEMPO="${INSTALL_TEMPO:-1}"
FROM_UPSTREAM=0
BUNDLE_FILE="${BUNDLE_FILE:-}"
ALLOW_REMOTE_CONFIG=0

BIN_DIR="/usr/local/bin"
# Linux: the unprivileged system user every LeanSignal service runs as. The
# name is fixed in the systemd units under service-templates/.
SVC_USER="leansignal-agent"

info() { printf '\033[0;36m[leansignal]\033[0m %s\n' "$*"; }
warn() { printf '\033[0;33m[leansignal] WARNING:\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[0;31m[leansignal] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# plain_conf_file PATH — succeed when PATH does not exist or is a regular file
# with one link; fail for a symlink (dangling too), a hard link, a directory or
# another special file. As root this script writes, chowns and chmods files in
# the config dir, and each of those follows a link to its target.
# (keep identical in install.sh and upgrade.sh)
plain_conf_file() {
  if [ -L "$1" ]; then return 1; fi
  if [ ! -e "$1" ]; then return 0; fi
  [ -f "$1" ] || return 1
  [ -z "$(find "$1" -maxdepth 0 -links +1)" ]
}

usage() {
  cat <<'EOF'
Usage: install.sh --agent-key KEY --agent-name NAME --tenant NAME [options]
       install.sh --agent-key KEY --agent-name NAME --central-url HOST:PORT   (edge)
  --agent-key KEY            Agent authentication key (required)
  --agent-name NAME          Human-friendly name for this agent/host; becomes the
                             agent_name label on every metric (required)
  --central-url HOST:PORT    Install in EDGE mode: forward OTLP to this central
                             agent (plaintext gRPC). Also settable via the
                             CENTRAL_AGENT_GRPC_URL env var. When set, no local VM
                             is installed and --tenant is not required.
  --tenant SLUG              Tenant slug (e.g. "lean"). The agent resolves the
                             tenant's region from control-center at startup and
                             derives the gRPC + per-signal ingest hosts from it
                             (required for CENTRAL mode unless the hosts are pinned)
  --domain DOMAIN            Advanced: pin the region domain (e.g. eu11.leansignal.io)
                             and SKIP the control-center region lookup
  --cc-url URL               Advanced: control-center origin (default https://cc.leansignal.io)
  --resolve-aat TOKEN        Advanced: control-center resolve token (has a public default)
  --endpoint HOST:PORT       Advanced: pin the gRPC control host (skips resolution
                             for it), e.g. <tenant>-grpc.<domain>:443
  --dataplane-endpoint URL   Advanced: pin the metrics-ingest BASE URL
                             (exporter appends /api/v1/write)
  --loki-endpoint URL        Advanced: pin the logs-ingest BASE URL
                             (exporter appends /otlp/v1/logs)
  --tempo-endpoint URL       Advanced: pin the traces-ingest BASE URL
                             (exporter appends /v1/traces)
  --version vX.Y.Z           Agent version to install (default: latest)
  --bundle FILE              Install from a local bundle tar.gz (e.g. built by
                             scripts/release/build-bundles.sh) instead of
                             downloading a GitHub release
  --vm-version X.Y.Z         Override bundled VictoriaMetrics version
  --loki-version X.Y.Z       Override the pinned Loki version
  --tempo-version X.Y.Z      Override the pinned Tempo version
  --no-vm                    Do not install the local VictoriaMetrics
  --no-loki                  Do not install the local Loki (log store)
  --no-tempo                 Do not install the local Tempo (trace store)
  --from-upstream            Pull VictoriaMetrics from upstream instead of the bundle
  --allow-remote-config      Let tenant admins edit this agent's config from the
                             LeanSignal app (remote_config_write: true). Off by
                             default: a config edit can read any file the agent
                             can. Also applied to an existing config.yaml
  -h, --help                 Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --agent-key) AGENT_KEY="$2"; shift 2;;
    --agent-name) AGENT_NAME="$2"; shift 2;;
    --central-url) CENTRAL_URL="$2"; shift 2;;
    --tenant) TENANT="$2"; shift 2;;
    --domain) DOMAIN="$2"; shift 2;;
    --cc-url) CC_URL="$2"; shift 2;;
    --resolve-aat) RESOLVE_AAT="$2"; shift 2;;
    --endpoint) ENDPOINT="$2"; shift 2;;
    --dataplane-endpoint) DATAPLANE_ENDPOINT="$2"; shift 2;;
    --loki-endpoint) LOKI_ENDPOINT="$2"; shift 2;;
    --tempo-endpoint) TEMPO_ENDPOINT="$2"; shift 2;;
    --version) VERSION="$2"; shift 2;;
    --vm-version) VM_VERSION_OVERRIDE="$2"; shift 2;;
    --loki-version) LOKI_VERSION="$2"; shift 2;;
    --tempo-version) TEMPO_VERSION="$2"; shift 2;;
    --bundle) BUNDLE_FILE="$2"; shift 2;;
    --no-vm) INSTALL_VM=0; shift;;
    --no-loki) INSTALL_LOKI=0; shift;;
    --no-tempo) INSTALL_TEMPO=0; shift;;
    --from-upstream) FROM_UPSTREAM=1; shift;;
    --allow-remote-config) ALLOW_REMOTE_CONFIG=1; shift;;
    -h|--help) usage; exit 0;;
    *) err "unknown option: $1";;
  esac
done

# EDGE mode when a central URL is given; it forwards OTLP and runs no local VM/Loki/Tempo.
if [ -n "$CENTRAL_URL" ]; then MODE=edge; INSTALL_VM=0; INSTALL_LOKI=0; INSTALL_TEMPO=0; else MODE=central; fi
info "install mode: ${MODE}"

[ "$(id -u)" -eq 0 ] || err "must run as root (use sudo)"

# --- platform detection ------------------------------------------------------
os="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$os" in
  linux) PLATFORM=linux; CONF_DIR=/etc/leansignal-agent; DATA_DIR=/var/lib/leansignal-agent; LOG_DIR=/var/log/leansignal-agent;;
  darwin) PLATFORM=darwin; CONF_DIR=/usr/local/etc/leansignal-agent; DATA_DIR=/usr/local/var/leansignal-agent; LOG_DIR=/usr/local/var/log/leansignal-agent;;
  *) err "unsupported OS: $os";;
esac
arch="$(uname -m)"
case "$arch" in
  x86_64|amd64) ARCH=amd64;;
  arm64|aarch64) ARCH=arm64;;
  *) err "unsupported arch: $arch";;
esac
info "platform: ${PLATFORM}/${ARCH}"

# Prompt for the required connection details when not supplied as flags.
# Reads from /dev/tty so this works even under `curl ... | sudo bash` (where
# stdin is the script itself). Non-interactive runs fall through to the errors below.
prompt_missing() {
  [ -r /dev/tty ] || return 0
  if [ "$MODE" = central ] && [ -z "$ENDPOINT" ] && [ -z "$TENANT" ]; then
    printf 'Tenant slug (the agent resolves its region + hosts from control-center): ' >/dev/tty
    IFS= read -r TENANT </dev/tty || true
  fi
  if [ -z "$AGENT_KEY" ]; then
    printf 'Agent key / secret token (input hidden): ' >/dev/tty
    IFS= read -rs AGENT_KEY </dev/tty || true
    printf '\n' >/dev/tty
  fi
  if [ -z "$AGENT_NAME" ]; then
    printf 'Agent name (identifies this host; becomes the agent_name label): ' >/dev/tty
    IFS= read -r AGENT_NAME </dev/tty || true
  fi
}
prompt_missing

# Required for BOTH modes.
[ -n "$AGENT_KEY" ] || err "agent key is required (--agent-key)"
[ -n "$AGENT_NAME" ] || err "agent name is required (--agent-name)"

if [ "$MODE" = central ]; then
  # The agent resolves the tenant's region from control-center at startup and
  # derives every backend host from the slug via the ${leansignal:...} config
  # provider. So all we need is the tenant slug — unless the operator pins the
  # hosts explicitly (each pin skips resolution for that one host). A tenant slug
  # is still required unless BOTH the gRPC and metrics hosts are pinned (the two
  # the agent can't run without).
  if { [ -z "$ENDPOINT" ] || [ -z "$DATAPLANE_ENDPOINT" ]; } && [ -z "$TENANT" ]; then
    err "tenant is required (--tenant), or pin the hosts explicitly (--endpoint and --dataplane-endpoint)"
  fi
  if [ -n "$TENANT" ]; then
    if [ -n "$DOMAIN" ]; then
      info "tenant: ${TENANT}  (region pinned: ${DOMAIN} — control-center lookup skipped)"
    else
      info "tenant: ${TENANT}  (region resolved from control-center at startup)"
    fi
  fi
  [ -n "$ENDPOINT" ]           && info "gRPC host pinned:    ${ENDPOINT}"
  [ -n "$DATAPLANE_ENDPOINT" ] && info "metrics host pinned: ${DATAPLANE_ENDPOINT}"
  [ -n "$LOKI_ENDPOINT" ]      && info "logs host pinned:    ${LOKI_ENDPOINT}"
  [ -n "$TEMPO_ENDPOINT" ]     && info "traces host pinned:  ${TEMPO_ENDPOINT}"
else
  info "central agent (OTLP): ${CENTRAL_URL}"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if [ -n "$BUNDLE_FILE" ]; then
  # --- local bundle ------------------------------------------------------------
  [ -f "$BUNDLE_FILE" ] || err "bundle not found: ${BUNDLE_FILE}"
  info "installing from local bundle: ${BUNDLE_FILE}"
  tar -xzf "$BUNDLE_FILE" -C "$tmp"
else
  # --- resolve version ---------------------------------------------------------
  if [ "$VERSION" = "latest" ]; then
    info "resolving latest release..."
    # Capture the API response fully before parsing: piping curl straight into
    # `grep -m1` closes the pipe early, so curl dies with error 23 (write failure)
    # under `set -o pipefail`. A here-string can't SIGPIPE.
    rel_json="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest")"
    VERSION="$(grep -m1 '"tag_name"' <<<"$rel_json" | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/')"
    [ -n "$VERSION" ] || err "could not resolve latest version"
  fi
  VER_NOV="${VERSION#v}"
  info "installing version: ${VERSION}"

  # --- download bundle ---------------------------------------------------------
  bundle="leansignal-agent-bundle_${VER_NOV}_${PLATFORM}_${ARCH}.tar.gz"
  base="https://github.com/${REPO}/releases/download/${VERSION}"

  info "downloading ${bundle}"
  curl -fsSL -o "$tmp/$bundle" "${base}/${bundle}" || err "download failed: ${base}/${bundle}"

  if curl -fsSL -o "$tmp/bundle-checksums.txt" "${base}/bundle-checksums.txt" 2>/dev/null; then
    ( cd "$tmp" && grep " ./${bundle}\$\| ${bundle}\$" bundle-checksums.txt >/dev/null 2>&1 \
      && { sha256sum -c <(grep "${bundle}" bundle-checksums.txt) 2>/dev/null \
           || shasum -a 256 -c <(grep "${bundle}" bundle-checksums.txt) 2>/dev/null; } ) \
      && info "checksum verified" || info "WARNING: could not verify checksum"
  fi

  tar -xzf "$tmp/$bundle" -C "$tmp"
fi

# --- install binaries & config ----------------------------------------------
install -d "$CONF_DIR" "$DATA_DIR/vm"
# With remote config write on, an earlier run left $CONF_DIR writable by the
# $SVC_USER group, so anything running as that user can have put a symlink or
# hard link at a name this script writes or re-owns, turning the root write,
# chown or chmod below into one on any file of the host. Take write access
# back from everyone but root for this run (the ownership step re-opens it when
# remote config write stays on): no new entry can appear from here on, so a
# check of what is there now holds until the end of the run.
chmod go-w "$CONF_DIR"
# Every file in $CONF_DIR this script writes, chowns or chmods (agent.env too).
CONF_FILES="config.yaml config.yaml.new config.yaml.bak loki.yaml loki.yaml.new tempo.yaml tempo.yaml.new"
for f in $CONF_FILES agent.env; do
  plain_conf_file "$CONF_DIR/$f" || err "$CONF_DIR/$f is a symbolic link, a hard link or not a regular file. The installer does not write or re-own files in $CONF_DIR through links; replace it with a regular file (or remove it) and re-run."
done
install -m 0755 "$tmp/bin/leansignal-agent" "$BIN_DIR/leansignal-agent"
info "installed $BIN_DIR/leansignal-agent"

if [ "$INSTALL_VM" -eq 1 ]; then
  if [ -f "$tmp/bin/victoria-metrics" ]; then
    install -m 0755 "$tmp/bin/victoria-metrics" "$BIN_DIR/victoria-metrics"
    info "installed $BIN_DIR/victoria-metrics"
  else
    info "WARNING: bundle has no VictoriaMetrics binary; re-run with --from-upstream or --no-vm"
    INSTALL_VM=0
  fi
fi

# The per-platform service template each store needs: a systemd unit on Linux, a
# launchd plist on macOS. Both stores ship for linux and darwin upstream, so the
# only platform difference is which template must be present in the bundle.
if [ "$PLATFORM" = linux ]; then
  LOKI_SVC_TMPL="leansignal-loki.service"
  TEMPO_SVC_TMPL="leansignal-tempo.service"
else
  LOKI_SVC_TMPL="com.leansignal.loki.plist"
  TEMPO_SVC_TMPL="com.leansignal.tempo.plist"
fi

# Local Loki (log store) - pulled from the grafana/loki GitHub release (pinned
# LOKI_VERSION).
if [ "$INSTALL_LOKI" -eq 1 ] && ! command -v unzip >/dev/null 2>&1; then
  info "WARNING: unzip not found (needed to extract the Loki release); skipping local Loki. Install unzip and re-run, or use --no-loki to silence this."
  INSTALL_LOKI=0
fi
if [ "$INSTALL_LOKI" -eq 1 ] && { [ ! -f "$tmp/service-templates/loki.yaml" ] || [ ! -f "$tmp/service-templates/${LOKI_SVC_TMPL}" ]; }; then
  info "WARNING: bundle has no Loki config/service templates for ${PLATFORM} (need a newer release); skipping local Loki"
  INSTALL_LOKI=0
fi
if [ "$INSTALL_LOKI" -eq 1 ]; then
  loki_zip="loki-${PLATFORM}-${ARCH}.zip"
  loki_url="https://github.com/grafana/loki/releases/download/v${LOKI_VERSION}/${loki_zip}"
  info "downloading Loki v${LOKI_VERSION} (${loki_zip})"
  curl -fsSL -o "$tmp/$loki_zip" "$loki_url" || err "download failed: ${loki_url}"
  unzip -oq "$tmp/$loki_zip" -d "$tmp/loki-extract"
  install -m 0755 "$tmp/loki-extract/loki-${PLATFORM}-${ARCH}" "$BIN_DIR/loki"
  install -d "$DATA_DIR/loki"
  info "installed $BIN_DIR/loki"
fi

# Local Tempo (trace store) - pulled from the grafana/tempo GitHub release
# (pinned TEMPO_VERSION).
if [ "$INSTALL_TEMPO" -eq 1 ] && { [ ! -f "$tmp/service-templates/tempo.yaml" ] || [ ! -f "$tmp/service-templates/${TEMPO_SVC_TMPL}" ]; }; then
  info "WARNING: bundle has no Tempo config/service templates for ${PLATFORM} (need a newer release); skipping local Tempo"
  INSTALL_TEMPO=0
fi
if [ "$INSTALL_TEMPO" -eq 1 ]; then
  tempo_tar="tempo_${TEMPO_VERSION}_${PLATFORM}_${ARCH}.tar.gz"
  tempo_url="https://github.com/grafana/tempo/releases/download/v${TEMPO_VERSION}/${tempo_tar}"
  info "downloading Tempo v${TEMPO_VERSION} (${tempo_tar})"
  curl -fsSL -o "$tmp/$tempo_tar" "$tempo_url" || err "download failed: ${tempo_url}"
  mkdir -p "$tmp/tempo-extract"
  tar -xzf "$tmp/$tempo_tar" -C "$tmp/tempo-extract"
  install -m 0755 "$tmp/tempo-extract/tempo" "$BIN_DIR/tempo"
  install -d "$DATA_DIR/tempo"
  info "installed $BIN_DIR/tempo"
fi

# pick the config template for this mode (edge ships a separate one in the bundle)
if [ "$MODE" = edge ]; then SRC_CONFIG="$tmp/config/config-edge.yaml"; else SRC_CONFIG="$tmp/config/config.yaml"; fi
[ -f "$SRC_CONFIG" ] || err "bundle is missing $(basename "$SRC_CONFIG") (need a newer release for edge mode)"

# Co-located store logs -> the agent's logs pipeline. Platform-specific: Linux
# reads journald, macOS tails the daemons' log files (the journald receiver is
# Linux-only and would stop the collector booting anywhere else). Only in
# central mode with at least one local store — the edge config has no logs/all
# pipeline and no stores to read.
STORE_LOGS=0
if [ "$MODE" = central ] && { [ "$INSTALL_VM" -eq 1 ] || [ "$INSTALL_LOKI" -eq 1 ] || [ "$INSTALL_TEMPO" -eq 1 ]; }; then
  STORE_LOGS=1
fi
STORE_LOG_FRAG="$tmp/service-templates/store-logs-${PLATFORM}.yaml"
if [ "$STORE_LOGS" -eq 1 ] && [ ! -f "$STORE_LOG_FRAG" ]; then
  info "WARNING: bundle has no store-log receivers for ${PLATFORM} (need a newer release); skipping"
  STORE_LOGS=0
fi

# render_config <src> — emit the final single-file config on stdout.
#
# The agent runs ONE --config. This resolves the two placeholders the base
# template carries so that what lands on disk is exactly what the collector
# runs: no overlay, no merge, no array-replace surprises. Adding a receiver to
# the installed file is all it takes for that receiver to run.
render_config() {
  if [ "$STORE_LOGS" -eq 1 ]; then
    # Receiver ids come from the fragment itself, so the list and the
    # definitions can never drift apart.
    ids=$(sed -n 's|^  \([A-Za-z0-9_]*/[A-Za-z0-9_]*\):$|\1|p' "$STORE_LOG_FRAG" | paste -sd, - | sed 's|,|, |g')
    [ -n "$ids" ] || err "store-log fragment $STORE_LOG_FRAG defines no receivers"
    sed -e "s|__LOG_DIR__|${LOG_DIR}|g" "$STORE_LOG_FRAG" > "$tmp/store-logs.rendered"
    awk -v frag="$tmp/store-logs.rendered" -v ids="$ids" '
      /^  # __LS_STORE_LOG_RECEIVERS__$/ { while ((getline l < frag) > 0) print l; next }
      /# __LS_STORE_LOG_RCV_IDS__$/ { sub(/\]  # __LS_STORE_LOG_RCV_IDS__$/, ", " ids "]"); print; next }
      { print }
    ' "$1"
  else
    awk '
      /^  # __LS_STORE_LOG_RECEIVERS__$/ { next }
      /# __LS_STORE_LOG_RCV_IDS__$/ { sub(/  # __LS_STORE_LOG_RCV_IDS__$/, ""); print; next }
      { print }
    ' "$1"
  fi | sed -e "s|__DATA_DIR__|${DATA_DIR}|g"
}

# --- remote config write (keep identical in install.sh and upgrade.sh) --------
# These read and set `remote_config_write` under the leansignal_edge_controller
# extension with awk, since a host has no YAML tool to rely on. They handle the
# block layout the shipped configs use: the extension's keys are indented under
# it and may be interleaved with blank lines and comments.

# remote_config_write_state FILE — print the setting's literal value ("true",
# "false", ...), "unset" when the extension does not set it, or "none" when
# FILE is missing or has no leansignal_edge_controller extension (edge mode).
remote_config_write_state() {
  [ -f "$1" ] || { echo none; return 0; }
  awk -v q="'" '
    function indent(s) { match(s, /^ */); return RLENGTH }
    function skip(s) { return s ~ /^[ \t]*(#.*)?$/ }
    !found && /^[ \t]*leansignal_edge_controller:[ \t]*(#.*)?$/ { found = 1; base = indent($0); next }
    found && !done && !skip($0) {
      if (indent($0) <= base) { done = 1; next }
      if ($0 ~ /^[ \t]*remote_config_write:/) {
        v = $0
        sub(/^[ \t]*remote_config_write:[ \t]*/, "", v)
        sub(/[ \t]*#.*$/, "", v)
        gsub(/"/, "", v)
        gsub(q, "", v)
        value = v
      }
    }
    END {
      if (!found) print "none"
      else if (value == "") print "unset"
      else print value
    }
  ' "$1"
}

# set_remote_config_write FILE true|false — set the key in place, inserting it
# as the extension's first key when absent. The file keeps its owner and mode.
# Returns non-zero, leaving FILE untouched, when it has no such extension.
set_remote_config_write() {
  local out
  out="$(awk -v want="$2" '
    function indent(s) { match(s, /^ */); return RLENGTH }
    function spaces(n,   s) { s = ""; while (n-- > 0) s = s " "; return s }
    function skip(s) { return s ~ /^[ \t]*(#.*)?$/ }
    function key(s) { return s ~ /^[ \t]*remote_config_write:/ }
    # Pass 1: locate the block, its key indent, and whether the key is set.
    NR == FNR {
      if (!found && $0 ~ /^[ \t]*leansignal_edge_controller:[ \t]*(#.*)?$/) { found = 1; hdr = FNR; base = indent($0); next }
      if (found && !done && !skip($0)) {
        if (indent($0) <= base) { done = 1; next }
        if (!child) child = indent($0)
        if (key($0)) has = 1
      }
      next
    }
    # Pass 2: rewrite.
    {
      if (found && FNR > hdr && !left && !skip($0) && indent($0) <= base) left = 1
      if (has && found && FNR > hdr && !left && key($0)) { print spaces(indent($0)) "remote_config_write: " want; next }
      print
      if (found && !has && FNR == hdr) print spaces(child ? child : base + 2) "remote_config_write: " want
    }
    END { if (!found) exit 3 }
  ' "$1" "$1")" || return 1
  printf '%s\n' "$out" > "$1"
}

# config (do not clobber an existing one)
if [ -f "$CONF_DIR/config.yaml" ]; then
  render_config "$SRC_CONFIG" > "$CONF_DIR/config.yaml.new"
  info "existing config kept; new template at $CONF_DIR/config.yaml.new"
else
  render_config "$SRC_CONFIG" > "$CONF_DIR/config.yaml"
  if [ "$STORE_LOGS" -eq 1 ]; then
    info "installed $CONF_DIR/config.yaml (incl. store logs -> local Loki)"
  else
    info "installed $CONF_DIR/config.yaml"
  fi
fi

# local Loki config (same no-clobber rule). __DATA_DIR__ is substituted with the
# platform data dir so one template serves both Linux and macOS.
if [ "$INSTALL_LOKI" -eq 1 ]; then
  if [ -f "$CONF_DIR/loki.yaml" ]; then
    sed -e "s|__DATA_DIR__|${DATA_DIR}|g" "$tmp/service-templates/loki.yaml" > "$CONF_DIR/loki.yaml.new"
    info "existing loki config kept; new template at $CONF_DIR/loki.yaml.new"
  else
    sed -e "s|__DATA_DIR__|${DATA_DIR}|g" "$tmp/service-templates/loki.yaml" > "$CONF_DIR/loki.yaml"
  fi
fi

# local Tempo config (same no-clobber rule)
if [ "$INSTALL_TEMPO" -eq 1 ]; then
  if [ -f "$CONF_DIR/tempo.yaml" ]; then
    sed -e "s|__DATA_DIR__|${DATA_DIR}|g" "$tmp/service-templates/tempo.yaml" > "$CONF_DIR/tempo.yaml.new"
    info "existing tempo config kept; new template at $CONF_DIR/tempo.yaml.new"
  else
    sed -e "s|__DATA_DIR__|${DATA_DIR}|g" "$tmp/service-templates/tempo.yaml" > "$CONF_DIR/tempo.yaml"
  fi
fi

# env file (used directly by systemd; substituted into the plist on macOS)
# Written to a new file: one the service user created while $CONF_DIR was
# writable to it could still be open for writing.
rm -f "$CONF_DIR/agent.env"
umask 077
if [ "$MODE" = edge ]; then
  cat > "$CONF_DIR/agent.env" <<EOF
LEANSIGNAL_AGENT_KEY=${AGENT_KEY}
LEANSIGNAL_AGENT_NAME=${AGENT_NAME}
CENTRAL_AGENT_GRPC_URL=${CENTRAL_URL}
EOF
else
  # The tenant slug drives the ${leansignal:...} provider's startup resolve; the
  # backend hosts are NOT written here unless explicitly pinned (each pin becomes
  # an override the provider returns verbatim, skipping resolution for that host).
  {
    printf 'LEANSIGNAL_TENANT=%s\n' "${TENANT}"
    printf 'LEANSIGNAL_AGENT_KEY=%s\n' "${AGENT_KEY}"
    printf 'LEANSIGNAL_AGENT_NAME=%s\n' "${AGENT_NAME}"
    if [ -n "$CC_URL" ];             then printf 'LEANSIGNAL_CC_URL=%s\n' "${CC_URL}"; fi
    if [ -n "$RESOLVE_AAT" ];        then printf 'LEANSIGNAL_RESOLVE_AAT=%s\n' "${RESOLVE_AAT}"; fi
    if [ -n "$DOMAIN" ];             then printf 'LEANSIGNAL_DOMAIN=%s\n' "${DOMAIN}"; fi
    if [ -n "$ENDPOINT" ];           then printf 'LEANSIGNAL_ENDPOINT=%s\n' "${ENDPOINT}"; fi
    if [ -n "$DATAPLANE_ENDPOINT" ]; then printf 'LEANSIGNAL_DATAPLANE_ENDPOINT=%s\n' "${DATAPLANE_ENDPOINT}"; fi
    if [ -n "$LOKI_ENDPOINT" ];      then printf 'LEANSIGNAL_LOKI_ENDPOINT=%s\n' "${LOKI_ENDPOINT}"; fi
    if [ -n "$TEMPO_ENDPOINT" ];     then printf 'LEANSIGNAL_TEMPO_ENDPOINT=%s\n' "${TEMPO_ENDPOINT}"; fi
  } > "$CONF_DIR/agent.env"
fi
umask 022
info "wrote $CONF_DIR/agent.env (0600)"

# --- remote config write -------------------------------------------------------
# Off unless asked for: a config saved from the LeanSignal app can point a
# receiver at any file the agent can read. The flag also applies to a config
# kept from an earlier install, since passing it is an explicit request.
if [ "$ALLOW_REMOTE_CONFIG" -eq 1 ]; then
  if [ "$MODE" = edge ]; then
    warn "--allow-remote-config ignored: an edge agent has no control channel to receive edits"
  else
    for f in "$CONF_DIR/config.yaml" "$CONF_DIR/config.yaml.new"; do
      [ -f "$f" ] || continue
      set_remote_config_write "$f" true || warn "$f has no leansignal_edge_controller extension; remote_config_write not set"
    done
  fi
fi
REMOTE_WRITE=0
rcw="$(remote_config_write_state "$CONF_DIR/config.yaml")"
case "$rcw" in
  true)
    REMOTE_WRITE=1
    info "remote config write: ON - tenant admins can edit $CONF_DIR/config.yaml from the LeanSignal app"
    if [ "$PLATFORM" = darwin ]; then
      warn "the agent runs as root on macOS, so a config edit from the LeanSignal app can read any file on this host"
    fi
    ;;
  none) ;; # edge mode: nothing to edit remotely
  false|unset) info "remote config write: off (re-run with --allow-remote-config to edit this config from the LeanSignal app)";;
  *) warn "remote_config_write is '${rcw}' in $CONF_DIR/config.yaml; the installer treats it as off and leaves $CONF_DIR read-only to the agent";;
esac

# --- service user + ownership (Linux) -----------------------------------------
# Every service runs as the unprivileged $SVC_USER (User= in the units), so a
# compromised or misused agent is confined to what that user can reach. The
# config stays root-owned and group-readable; the agent may replace files in
# $CONF_DIR only when remote config write is on, the one case where it writes
# its own config. agent.env stays root-only: systemd reads it as root.
if [ "$PLATFORM" = linux ]; then
  # The units this run installs, in start order.
  units="leansignal-agent.service"
  if [ "$INSTALL_TEMPO" -eq 1 ]; then units="leansignal-tempo.service $units"; fi
  if [ "$INSTALL_LOKI" -eq 1 ]; then units="leansignal-loki.service $units"; fi
  if [ "$INSTALL_VM" -eq 1 ]; then units="leansignal-victoria-metrics.service $units"; fi

  # A Loki or Tempo left from an older install and not reinstalled by this run
  # (--no-loki / --no-tempo) may still run as root and read its config from
  # $CONF_DIR. Letting the agent write there would let it rewrite that config.
  if [ "$REMOTE_WRITE" -eq 1 ]; then
    for unit in leansignal-loki.service leansignal-tempo.service; do
      case " $units " in *" $unit "*) continue;; esac
      if [ -f "/etc/systemd/system/$unit" ] && ! grep -q "^User=${SVC_USER}\$" "/etc/systemd/system/$unit"; then
        warn "$unit runs as root and reads its config from $CONF_DIR, so the agent is not allowed to write there: config edits from the LeanSignal app will be refused. Re-run without --no-loki / --no-tempo to move it to ${SVC_USER}."
        REMOTE_WRITE=0
      fi
    done
  fi

  if ! getent passwd "$SVC_USER" >/dev/null 2>&1; then
    command -v useradd >/dev/null 2>&1 || err "useradd not found; cannot create the ${SVC_USER} service user"
    nologin=/usr/sbin/nologin
    [ -x "$nologin" ] || nologin=/sbin/nologin
    [ -x "$nologin" ] || nologin=/bin/false
    useradd --system --user-group --no-create-home --home-dir "$DATA_DIR" --shell "$nologin" "$SVC_USER"
    info "created system user ${SVC_USER}"
  fi
  # The journald receivers read the co-located stores' logs from the system
  # journal, which members of systemd-journal may read.
  if [ "$STORE_LOGS" -eq 1 ]; then
    if getent group systemd-journal >/dev/null 2>&1; then
      usermod -a -G systemd-journal "$SVC_USER"
    else
      warn "no systemd-journal group; the agent cannot read the stores' logs from the journal"
    fi
  fi

  # Stop before re-owning: on a re-install over an older, root-run install, a
  # root process must not create files after the chown below. A store left out
  # of this run (--no-loki, ...) keeps running as it was.
  stop_order=""
  for unit in $units; do stop_order="$unit $stop_order"; done
  for unit in $stop_order; do
    systemctl stop "$unit" 2>/dev/null || true
  done

  chown root:"$SVC_USER" "$CONF_DIR"
  if [ "$REMOTE_WRITE" -eq 1 ]; then chmod 0770 "$CONF_DIR"; else chmod 0750 "$CONF_DIR"; fi
  # Only regular files with one link get here (checked at the start of the run).
  for f in $CONF_FILES; do
    [ -f "$CONF_DIR/$f" ] || continue
    chown root:"$SVC_USER" "$CONF_DIR/$f"
    chmod 0640 "$CONF_DIR/$f"
  done
  chown root:root "$CONF_DIR/agent.env"
  chmod 0600 "$CONF_DIR/agent.env"
  # Data written by an older, root-run install moves to the service user.
  info "setting ownership of $DATA_DIR to ${SVC_USER} (can take a moment on a large store)"
  chown -R "$SVC_USER:$SVC_USER" "$DATA_DIR"
  chmod 0750 "$DATA_DIR"
fi

# --- services ----------------------------------------------------------------
if [ "$PLATFORM" = linux ]; then
  for unit in $units; do
    cp "$tmp/service-templates/$unit" /etc/systemd/system/
  done
  # ProtectSystem=strict leaves $CONF_DIR read-only to the agent unless this
  # drop-in re-opens it, which only remote config write needs.
  dropin_dir=/etc/systemd/system/leansignal-agent.service.d
  if [ "$REMOTE_WRITE" -eq 1 ]; then
    install -d "$dropin_dir"
    cat > "$dropin_dir/remote-config-write.conf" <<EOF
# Written by install.sh because remote config write is on: lets the agent
# replace its own config when an edit is saved in the LeanSignal app.
[Service]
ReadWritePaths=${CONF_DIR}
EOF
  else
    rm -f "$dropin_dir/remote-config-write.conf"
  fi
  systemctl daemon-reload
  # restart, not `enable --now`: a re-install must pick up the new binaries,
  # units and ownership, and --now leaves an already running service alone.
  for unit in $units; do
    systemctl enable "$unit"
    systemctl restart "$unit"
  done
  info "services started as user ${SVC_USER} (systemctl status leansignal-agent)"
else
  install -d "$LOG_DIR"
  if [ "$INSTALL_VM" -eq 1 ]; then
    cp "$tmp/service-templates/com.leansignal.victoria-metrics.plist" /Library/LaunchDaemons/
    launchctl unload /Library/LaunchDaemons/com.leansignal.victoria-metrics.plist 2>/dev/null || true
    launchctl load -w /Library/LaunchDaemons/com.leansignal.victoria-metrics.plist
  fi
  if [ "$INSTALL_LOKI" -eq 1 ]; then
    cp "$tmp/service-templates/com.leansignal.loki.plist" /Library/LaunchDaemons/
    launchctl unload /Library/LaunchDaemons/com.leansignal.loki.plist 2>/dev/null || true
    launchctl load -w /Library/LaunchDaemons/com.leansignal.loki.plist
  fi
  if [ "$INSTALL_TEMPO" -eq 1 ]; then
    cp "$tmp/service-templates/com.leansignal.tempo.plist" /Library/LaunchDaemons/
    launchctl unload /Library/LaunchDaemons/com.leansignal.tempo.plist 2>/dev/null || true
    launchctl load -w /Library/LaunchDaemons/com.leansignal.tempo.plist
  fi
  # substitute env values into the agent plist
  sed -e "s|__LEANSIGNAL_TENANT__|${TENANT}|" \
      -e "s|__LEANSIGNAL_ENDPOINT__|${ENDPOINT}|" \
      -e "s|__LEANSIGNAL_AGENT_KEY__|${AGENT_KEY}|" \
      -e "s|__LEANSIGNAL_AGENT_NAME__|${AGENT_NAME}|" \
      -e "s|__LEANSIGNAL_DATAPLANE_ENDPOINT__|${DATAPLANE_ENDPOINT}|" \
      -e "s|__CENTRAL_AGENT_GRPC_URL__|${CENTRAL_URL}|" \
      "$tmp/service-templates/com.leansignal.agent.plist" > /Library/LaunchDaemons/com.leansignal.agent.plist
  chmod 600 /Library/LaunchDaemons/com.leansignal.agent.plist
  launchctl unload /Library/LaunchDaemons/com.leansignal.agent.plist 2>/dev/null || true
  launchctl load -w /Library/LaunchDaemons/com.leansignal.agent.plist
  info "launchd services loaded"
fi

summary="done. Local VictoriaMetrics: http://127.0.0.1:8428"
[ "$INSTALL_LOKI" -eq 1 ] && summary="${summary} ; local Loki: http://127.0.0.1:3100"
[ "$INSTALL_TEMPO" -eq 1 ] && summary="${summary} ; local Tempo: http://127.0.0.1:3200"
info "${summary} ; agent health: http://127.0.0.1:13133"
