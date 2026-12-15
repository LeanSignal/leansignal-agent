#!/usr/bin/env bash
# Tests for the host installers' config helpers, without installing anything.
#
# install.sh and upgrade.sh are standalone (they are piped from curl), so the
# helpers that read and set `remote_config_write` are duplicated in both. This
# checks the two copies are identical, runs them against the shipped configs
# and a few hand-written layouts, checks the rendered host config, and checks
# the systemd units agree with what the scripts expect of them.
#
#   bash scripts/test/installer-functions.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL="$ROOT/scripts/install"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

pass=0
fail=0
check() { # name got want
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    printf 'FAIL %s\n  got:  %s\n  want: %s\n' "$1" "$2" "$3"
    fail=$((fail + 1))
  fi
}
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# --- the helpers are the same in both scripts --------------------------------
helpers() {
  awk '/^# --- remote config write \(keep identical/ { p = 1 }
       p { print }
       p && /^set_remote_config_write\(\)/ { s = 1 }
       s && /^}$/ { exit }' "$1"
}
helpers "$INSTALL/install.sh" > "$work/install.fn"
helpers "$INSTALL/upgrade.sh" > "$work/upgrade.fn"
[ -s "$work/install.fn" ] || { echo "FAIL: remote config helpers not found in install.sh"; exit 1; }
if diff -u "$work/install.fn" "$work/upgrade.fn"; then pass=$((pass + 1)); else
  echo "FAIL: the remote config helpers differ between install.sh and upgrade.sh"
  fail=$((fail + 1))
fi
# shellcheck source=/dev/null
. "$work/install.fn"

# --- render the host config the way install.sh does (Linux, store logs) ------
err() { echo "ERROR: $*" >&2; exit 1; }
awk '/^render_config\(\) \{/, /^}$/' "$INSTALL/install.sh" > "$work/render.fn"
# shellcheck source=/dev/null
. "$work/render.fn"
# Globals render_config reads (see install.sh).
# shellcheck disable=SC2034
STORE_LOGS=1 STORE_LOG_FRAG="$INSTALL/service-templates/store-logs-linux.yaml" tmp="$work" \
  LOG_DIR=/var/log/leansignal-agent DATA_DIR=/var/lib/leansignal-agent
render_config "$ROOT/config/agent-config.example.yaml" > "$work/config.yaml"

check "rendered: no placeholder left" "$(grep -c '__[A-Z_]*__' "$work/config.yaml" || true)" "0"
check "rendered: remote write off" "$(remote_config_write_state "$work/config.yaml")" "false"
check "rendered: diagnostics in the data dir" \
  "$(grep -c '^    diagnostics_dir: /var/lib/leansignal-agent/diagnostics$' "$work/config.yaml")" "1"

# --- set on the shipped layout: one line changes, idempotent, mode kept ------
cp "$work/config.yaml" "$work/on.yaml"
chmod 0640 "$work/on.yaml"
set_remote_config_write "$work/on.yaml" true
check "set true: state" "$(remote_config_write_state "$work/on.yaml")" "true"
check "set true: only that line changed" \
  "$(diff "$work/config.yaml" "$work/on.yaml" | grep -c '^[<>]')" "2"
check "set true: indentation kept" "$(grep -c '^    remote_config_write: true$' "$work/on.yaml")" "1"
check "set true: mode kept" "$(mode_of "$work/on.yaml")" "640"
cp "$work/on.yaml" "$work/on-again.yaml"
set_remote_config_write "$work/on-again.yaml" true
check "set true twice: idempotent" "$(cmp -s "$work/on.yaml" "$work/on-again.yaml" && echo same)" "same"
set_remote_config_write "$work/on.yaml" false
check "set false: back to the original" "$(cmp -s "$work/config.yaml" "$work/on.yaml" && echo same)" "same"

# --- a config from before the key was written (relies on the old default) ----
grep -v '^    remote_config_write:' "$work/config.yaml" > "$work/unset.yaml"
check "old config: unset" "$(remote_config_write_state "$work/unset.yaml")" "unset"
set_remote_config_write "$work/unset.yaml" true
check "old config: set true" "$(remote_config_write_state "$work/unset.yaml")" "true"
check "old config: inserted as the first key" \
  "$(grep -A1 '^  leansignal_edge_controller:$' "$work/unset.yaml" | tail -1)" "    remote_config_write: true"

# --- edge config: no extension, nothing to set ---------------------------------
cp "$ROOT/config/agent-config.edge.yaml" "$work/edge.yaml"
check "edge: none" "$(remote_config_write_state "$work/edge.yaml")" "none"
if set_remote_config_write "$work/edge.yaml" true; then rc=0; else rc=$?; fi
check "edge: set refuses" "$rc" "1"
check "edge: file untouched" "$(cmp -s "$ROOT/config/agent-config.edge.yaml" "$work/edge.yaml" && echo same)" "same"
check "missing file: none" "$(remote_config_write_state "$work/does-not-exist.yaml")" "none"

# --- other layouts -------------------------------------------------------------
# Header with a comment, deeper indent, the key after blank and comment lines,
# quoted with a trailing comment; another extension's same-named key is not it.
cat > "$work/layout.yaml" <<'EOF'
extensions:
  leansignal_edge_controller:   # control plane
      endpoint: "x:443"

      # editing from the app
      remote_config_write: "true"  # on purpose
  health_check:
    remote_config_write: false
service: {}
EOF
check "layout: quoted value" "$(remote_config_write_state "$work/layout.yaml")" "true"
set_remote_config_write "$work/layout.yaml" false
check "layout: set false" "$(remote_config_write_state "$work/layout.yaml")" "false"
check "layout: own key rewritten at its indent" "$(grep -c '^      remote_config_write: false$' "$work/layout.yaml")" "1"
check "layout: other extension untouched" "$(grep -c '^    remote_config_write: false$' "$work/layout.yaml")" "1"

# The key only under another extension: unset here, and inserted in the block.
cat > "$work/other.yaml" <<'EOF'
extensions:
  leansignal_edge_controller:
    endpoint: "x:443"
  other:
    remote_config_write: true
EOF
check "other block: unset" "$(remote_config_write_state "$work/other.yaml")" "unset"
set_remote_config_write "$work/other.yaml" true
check "other block: inserted" "$(sed -n 3p "$work/other.yaml")" "    remote_config_write: true"
check "other block: untouched" "$(sed -n 6p "$work/other.yaml")" "    remote_config_write: true"

# --- systemd units -------------------------------------------------------------
for unit in leansignal-agent leansignal-victoria-metrics leansignal-loki leansignal-tempo; do
  f="$INSTALL/service-templates/${unit}.service"
  # upgrade.sh detects a migrated install by exactly this line.
  check "$unit: runs as the service user" "$(grep -c '^User=leansignal-agent$' "$f")" "1"
  check "$unit: ProtectSystem=strict" "$(grep -c '^ProtectSystem=strict$' "$f")" "1"
  check "$unit: NoNewPrivileges" "$(grep -c '^NoNewPrivileges=yes$' "$f")" "1"
  check "$unit: writes only under the data dir" \
    "$(grep '^ReadWritePaths=' "$f" | grep -vc '^ReadWritePaths=/var/lib/leansignal-agent' || true)" "0"
done

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
