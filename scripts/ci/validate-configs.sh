#!/usr/bin/env bash
# Run `leansignal-agent validate` on every collector config the chart renders:
# the config.yaml of the agent's and the node collector's ConfigMap in each of
# helm-test.sh's renders, once per distinct config. validate builds every
# pipeline, so it reaches each component's own config check (unknown keys, bad
# values, missing endpoints) - which kubeconform, checking only the Kubernetes
# objects, cannot.
#
# The binary runs in a container with no network at all (docker run
# --network none), from an image that holds nothing but the binary. What the
# chart's pods would get is stubbed: tenant "t" with LEANSIGNAL_DOMAIN
# stub.invalid, so the ${leansignal:...} endpoints are derived locally and the
# control center is never asked; a throwaway ServiceAccount CA and token (the
# kubeletstats receiver reads them when it is built); empty /hostfs and
# checkpoint directories.
#
# Usage: AGENT=path/to/leansignal-agent scripts/ci/validate-configs.sh RENDER_DIR
#   RENDER_DIR  helm-test.sh's OUT: <name>/configmap.yaml and
#               <name>/node-collector-configmap.yaml per render
# Env:
#   AGENT   a linux leansignal-agent binary for the docker host's architecture
#   DOCKER  docker CLI (default: docker)
set -euo pipefail

RENDERS="${1:?usage: AGENT=... $0 RENDER_DIR}"
AGENT="${AGENT:?set AGENT to a leansignal-agent binary}"
DOCKER="${DOCKER:-docker}"
IMAGE="leansignal-agent-validate:local"
[ -x "$AGENT" ] || { echo "AGENT=$AGENT is not an executable file" >&2; exit 1; }
command -v "$DOCKER" >/dev/null 2>&1 || { echo "$DOCKER not found" >&2; exit 1; }

WORK="$(mktemp -d)"
cleanup() { rm -rf "${WORK:?}"; "$DOCKER" rmi -f "$IMAGE" >/dev/null 2>&1 || true; }
trap cleanup EXIT
mkdir -p "$WORK/cfg" "$WORK/img" "$WORK/sa" "$WORK/hostfs" "$WORK/checkpoints"
chmod 0777 "$WORK/checkpoints"

# Every ${env:...} a config may use, with a stand-in value. A reference not
# listed here fails the run, so a new one is not validated as empty.
ENVS=(
  LEANSIGNAL_TENANT=t
  LEANSIGNAL_DOMAIN=stub.invalid
  LEANSIGNAL_CC_URL=http://127.0.0.1:9
  LEANSIGNAL_AGENT_KEY=validate
  LEANSIGNAL_AGENT_NAME=validate
  CENTRAL_AGENT_GRPC_URL=central.stub.invalid:4317
  K8S_NODE_NAME=node-1
  K8S_NODE_IP=10.0.0.1
  KUBERNETES_SERVICE_HOST=127.0.0.1
  KUBERNETES_SERVICE_PORT=443
)

# config.yaml of one ConfigMap, as rendered by helm (block scalar, 4 spaces in).
extract() {
  awk '/^  config\.yaml: \|/{on=1; next}
       on && /^    /{print substr($0, 5); next}
       on && /^ *$/{print ""; next}
       on{exit}' "$1"
}

n=0
for f in "$RENDERS"/*/configmap.yaml "$RENDERS"/*/node-collector-configmap.yaml; do
  [ -f "$f" ] || continue
  extract "$f" >"$WORK/one.yaml"
  [ -s "$WORK/one.yaml" ] || continue
  sum="$(sha256sum "$WORK/one.yaml" | cut -c1-16)"
  if [ ! -f "$WORK/cfg/$sum.yaml" ]; then mv "$WORK/one.yaml" "$WORK/cfg/$sum.yaml"; n=$((n + 1)); fi
  echo "$sum ${f#"$RENDERS"/}" >>"$WORK/sources"
done
[ "$n" -gt 0 ] || { echo "no collector config found under $RENDERS" >&2; exit 1; }

known="$(printf '%s\n' "${ENVS[@]}" | cut -d= -f1 | sort -u)"
# shellcheck disable=SC2016 # a literal ${env: - not a shell expansion
used="$(cat "$WORK"/cfg/*.yaml | { grep -o '\${env:[A-Za-z_][A-Za-z0-9_]*' || true; } | cut -d: -f2 | sort -u)"
unknown="$(comm -13 <(echo "$known") <(echo "$used"))"
if [ -n "$unknown" ]; then
  echo "FAIL  configs use env vars this script does not stub: $(echo "$unknown" | tr '\n' ' ')- add them to ENVS" >&2
  exit 1
fi

# A self-signed CA for the kubeletstats receiver, which loads it when built.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj /CN=validate -keyout "$WORK/sa/ca.key" -out "$WORK/sa/ca.crt" 2>/dev/null
echo validate >"$WORK/sa/token"; echo leansignal >"$WORK/sa/namespace"
rm -f "$WORK/sa/ca.key"

cp "$AGENT" "$WORK/img/leansignal-agent"
tar -C "$WORK/img" -c leansignal-agent | "$DOCKER" import --change 'ENTRYPOINT ["/leansignal-agent"]' - "$IMAGE" >/dev/null

denv=(); for e in "${ENVS[@]}"; do denv+=(-e "$e"); done
validate() {
  "$DOCKER" run --rm --network none "${denv[@]}" \
    -v "$WORK/sa:/var/run/secrets/kubernetes.io/serviceaccount:ro" \
    -v "$WORK/hostfs:/hostfs:ro" \
    -v "$WORK/checkpoints:/var/lib/leansignal-agent/checkpoints" \
    -v "$1:/config.yaml:ro" "$IMAGE" validate --config /config.yaml
}

FAILED=0
for c in "$WORK"/cfg/*.yaml; do
  sum="$(basename "$c" .yaml)"
  where="$(grep "^$sum " "$WORK/sources" | cut -d' ' -f2 | tr '\n' ' ')"
  if validate "$c" >"$WORK/out" 2>&1; then
    echo "ok    validate: $where"
  else
    echo "FAIL  validate: $where"; sed 's/^/      /' "$WORK/out" | tail -n 5; FAILED=1
  fi
done

# Negative control: a misspelt key must fail, or the run above proved nothing.
c="$(grep -l '^    check_interval: ' "$WORK"/cfg/*.yaml | sed -n 1p)"
sed '0,/^    check_interval: /s//    check_intervl: /' "$c" >"$WORK/typo.yaml"
if validate "$WORK/typo.yaml" >"$WORK/out" 2>&1; then
  echo "FAIL  validate accepted a misspelt key (check_intervl)"; FAILED=1
else
  echo "ok    validate rejects a misspelt key (check_intervl)"
fi

echo "validated $n distinct collector configs"
[ "$FAILED" -eq 0 ]
