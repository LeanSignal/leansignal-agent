# LeanSignal Agent - developer Makefile
# Release builds are driven by GitHub Actions + goreleaser; these targets are
# for local development and CI checks.

OCB_VERSION    ?= 0.141.0
BINARY         ?= leansignal-agent
BUILD_DIR      ?= _build
GOBIN          ?= $(shell go env GOPATH)/bin

# Pinned VictoriaMetrics version bundled with the agent (single source of truth).
VM_VERSION     := $(shell cat VM_VERSION 2>/dev/null)

# Run settings - override on the command line as needed.
# (Keep these free of trailing inline comments: make would fold the spaces into the value.)
#
# AGENT_KEY is used by BOTH local-run and cloud-run. local-run falls back to the
# dev key when AGENT_KEY is empty; cloud-run requires it. LOCAL_VM is the agent's
# own local store (used in both modes).
AGENT_KEY       ?=
DEV_AGENT_KEY   := deadbeef-dead-beef-dead-beefdeadbeef
# AGENT_NAME becomes the agent_name label; both run targets set it. Defaults to
# a dev value derived from the machine hostname.
AGENT_NAME      ?= dev-$(shell hostname -s 2>/dev/null || echo local)
LOCAL_VM        ?= http://localhost:8482
LOCAL_DATAPLANE ?= http://localhost:8483
# LOCAL_LOKI is the agent's own local Loki (write + UI query). In local-run the
# demanded log streams also go there (no tenant Loki in dev); in cloud-run they
# go to the tenant ingest origin (same host as the dataplane, path-routed).
LOCAL_LOKI      ?= http://localhost:3100
# LOCAL_TEMPO is the agent's own local Tempo query API; LOCAL_TEMPO_INGEST its
# OTLP ingest (the collector owns 4317/4318, so the local Tempo binds 4328).
LOCAL_TEMPO         ?= http://localhost:3200
LOCAL_TEMPO_INGEST  ?= http://localhost:4328

# local-avm: a standalone VictoriaMetrics acting as the agent's local store (vm-ag).
# Serves LOCAL_VM (:8482); data lives in ./vm-data (gitignored).
AVM_DATA        ?= ./vm-data
AVM_LISTEN      ?= :8482

# local-run: against a local lean-api (h2c).
LOCAL_ENDPOINT  ?= localhost:9090

# cloud-run: against a deployed tenant over TLS(443). Set AGENT_KEY + TENANT; the
# agent resolves the tenant's region from control-center at startup and derives
# every backend host (<tenant>-grpc / <tenant>-{metrics,logs,traces}-ingest) via
# the ${leansignal:...} config provider. To skip the control-center lookup (e.g.
# offline), export LEANSIGNAL_DOMAIN=<region> for the run.
TENANT          ?= mb1

.DEFAULT_GOAL := help

.PHONY: help
help: ## Show this help
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

.PHONY: install-tools
install-tools: ## Install pinned dev tools (ocb, addlicense, goreleaser)
	go install go.opentelemetry.io/collector/cmd/builder@v$(OCB_VERSION)
	go install github.com/google/addlicense@latest
	go install github.com/goreleaser/goreleaser/v2@latest

.PHONY: test
test: ## Run all unit tests with the race detector (root + proto modules)
	go test -race ./...
	cd proto && go test -race ./...

.PHONY: vet
vet: ## go vet
	go vet ./...

# golangci-lint pinned to the CI version so local == CI (see .github/workflows/ci.yml).
GOLANGCI_VERSION ?= 2.12.2
GOLANGCI         := $(GOBIN)/golangci-lint

.PHONY: golangci-install
golangci-install: ## Install golangci-lint pinned to the CI version (if missing/mismatched)
	@$(GOLANGCI) version 2>/dev/null | grep -q "$(GOLANGCI_VERSION)" || { \
	  echo "installing golangci-lint v$(GOLANGCI_VERSION)..."; \
	  curl -sSfL https://raw.githubusercontent.com/golangci/golangci-lint/HEAD/install.sh \
	    | sh -s -- -b "$(GOBIN)" v$(GOLANGCI_VERSION); }

.PHONY: lint
lint: golangci-install ## Run golangci-lint (same version + config as CI)
	$(GOLANGCI) run

.PHONY: lint-fix
lint-fix: golangci-install ## Auto-fix gofmt/goimports and other fixable lint issues
	$(GOLANGCI) run --fix

.PHONY: install-hooks
install-hooks: ## Enable the git pre-commit hook (runs 'make lint' on staged Go changes)
	@git config core.hooksPath .githooks
	@echo "installed: .githooks/pre-commit runs 'make lint' before each commit"

.PHONY: license
license: ## Add/refresh SPDX Apache-2.0 headers on first-party sources
	$(GOBIN)/addlicense -s -l apache -c "LeanSignal" -y 2026 components/

.PHONY: license-check
license-check: ## Verify license headers are present (CI)
	$(GOBIN)/addlicense -check -s -l apache -c "LeanSignal" -y 2026 components/

.PHONY: generate
generate: ## Generate the collector distribution sources into _build/ (run after manifest.yaml changes)
	$(GOBIN)/ocb --config manifest.yaml --skip-compilation

.PHONY: compile
compile: ## Fast recompile of _build/ - picks up component code edits via the local replace (generates first if needed)
	@[ -f "$(BUILD_DIR)/go.mod" ] || $(MAKE) generate
	cd $(BUILD_DIR) && CGO_ENABLED=0 go build -trimpath -o $(BINARY) .

.PHONY: build
build: generate compile ## Full build: regenerate sources from manifest.yaml + compile

.PHONY: local-build
local-build: compile ## Build the local agent binary into _build/ (run once; re-run after code edits)

.PHONY: local-avm
local-avm: ## Run a standalone VictoriaMetrics as the agent's local store (vm-ag) at :8482, data in ./vm-data
	@command -v victoria-metrics >/dev/null 2>&1 || { echo "victoria-metrics not found on PATH (install it, or use the binary from a release bundle)"; exit 1; }
	@echo "vm-ag: http://localhost$(AVM_LISTEN)  data=$(AVM_DATA)"
	victoria-metrics -storageDataPath=$(AVM_DATA) -httpListenAddr=$(AVM_LISTEN)

.PHONY: local-run
local-run: ## Run the pre-built agent vs local lean-api (:9090) + VM (:8482). Run `make local-build` first.
	@[ -x "$(BUILD_DIR)/$(BINARY)" ] || { echo "$(BUILD_DIR)/$(BINARY) not found — run 'make local-build' first"; exit 1; }
	@echo "endpoint=$(LOCAL_ENDPOINT)  vm-ag=$(LOCAL_VM)"
	LEANSIGNAL_ENDPOINT="$(LOCAL_ENDPOINT)" \
	LEANSIGNAL_AGENT_KEY="$(or $(AGENT_KEY),$(DEV_AGENT_KEY))" \
	LEANSIGNAL_AGENT_NAME="$(AGENT_NAME)" \
	LEANSIGNAL_LOCAL_VM="$(LOCAL_VM)" \
	LEANSIGNAL_DATAPLANE_ENDPOINT="$(LOCAL_DATAPLANE)" \
	LEANSIGNAL_LOCAL_LOKI="$(LOCAL_LOKI)" \
	LEANSIGNAL_LOKI_ENDPOINT="$(LOCAL_LOKI)" \
	$(BUILD_DIR)/$(BINARY) --config config/agent-config.local.yaml

.PHONY: cloud-run
cloud-run: ## Run the pre-built agent vs a CLOUD tenant over TLS(443). Requires AGENT_KEY (+ TENANT). Run `make local-build` first.
	@[ -x "$(BUILD_DIR)/$(BINARY)" ] || { echo "$(BUILD_DIR)/$(BINARY) not found — run 'make local-build' first"; exit 1; }
	@[ -n "$(AGENT_KEY)" ] || { echo "set AGENT_KEY=<tenant agent key> (see the tenant's agents table)"; exit 1; }
	@echo "tenant=$(TENANT)  (grpc + ingest hosts resolved from control-center)  local-vm=$(LOCAL_VM)"
	LEANSIGNAL_TENANT="$(TENANT)" \
	LEANSIGNAL_AGENT_KEY="$(AGENT_KEY)" \
	LEANSIGNAL_AGENT_NAME="$(AGENT_NAME)" \
	LEANSIGNAL_LOCAL_VM="$(LOCAL_VM)" \
	LEANSIGNAL_LOCAL_LOKI="$(LOCAL_LOKI)" \
	LEANSIGNAL_LOCAL_TEMPO="$(LOCAL_TEMPO)" \
	LEANSIGNAL_LOCAL_TEMPO_INGEST="$(LOCAL_TEMPO_INGEST)" \
	$(BUILD_DIR)/$(BINARY) --config config/agent-config.cloud.yaml

.PHONY: snapshot
snapshot: generate ## Local goreleaser snapshot (all platforms, no publish)
	goreleaser release --snapshot --clean

.PHONY: helm-lint
helm-lint: ## Lint the Helm chart
	helm dependency update deploy/helm/leansignal-agent
	helm lint deploy/helm/leansignal-agent

.PHONY: helm-template
helm-template: ## Render the Helm chart with example values
	helm template lsa deploy/helm/leansignal-agent -f deploy/helm/leansignal-agent/values-example.yaml

.PHONY: helm-test
helm-test: ## Render the chart across its modes, check the output, kubeconform it
	scripts/ci/helm-test.sh

.PHONY: helm-validate
helm-validate: compile ## helm-test, plus `leansignal-agent validate` on every rendered collector config (docker, no network)
	AGENT="$(CURDIR)/$(BUILD_DIR)/$(BINARY)" scripts/ci/helm-test.sh

.PHONY: shellcheck
shellcheck: ## Lint install scripts (if shellcheck installed)
	@command -v shellcheck >/dev/null 2>&1 && shellcheck scripts/install/*.sh scripts/release/*.sh scripts/ci/*.sh scripts/dev/*.sh || echo "shellcheck not installed; skipping"

.PHONY: clean
clean: ## Remove build artifacts
	rm -rf $(BUILD_DIR) dist
