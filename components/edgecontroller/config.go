// Copyright 2026 LeanSignal
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// SPDX-License-Identifier: Apache-2.0

// leansignaledgecontroller/config.go
package leansignaledgecontroller

import (
	"fmt"
	"time"
)

// Config defines settings for the leansignal_edge_controller extension.
//
// Example YAML:
//
//	extensions:
//	  leansignal_edge_controller:
//	    endpoint: "lean-api:443"          # gRPC target (host:port)
//	    agent_key: "${LEANSIGNAL_AGENT_KEY}"
//	    insecure: false                    # true for local h2c (no TLS)
//	    reconnect_interval: 5s
//	    ping_interval: 30s
//	    local_vm_query_url: "http://127.0.0.1:8428"
//	    local_loki_query_url: "http://127.0.0.1:3100"
//	    local_tempo_query_url: "http://127.0.0.1:3200"
//	    remote_config_write: false         # true allows config edits from the UI
type Config struct {
	// Endpoint is the gRPC target of the LeanSignal backend, in host:port form
	// (no scheme). Example: lean-api:443 (prod) or localhost:9090 (local dev).
	Endpoint string `mapstructure:"endpoint"`

	// AgentKey authenticates this agent (sent as the "x-agent-key" gRPC metadata).
	// Should be set via environment variable for security.
	AgentKey string `mapstructure:"agent_key"`

	// Insecure disables TLS (plaintext h2c). Use only for local development.
	Insecure bool `mapstructure:"insecure"`

	// ReconnectInterval is how long to wait before reconnecting after a disconnect.
	ReconnectInterval time.Duration `mapstructure:"reconnect_interval"`

	// PingInterval is how often to send app-level heartbeats (also the gRPC
	// keepalive interval).
	PingInterval time.Duration `mapstructure:"ping_interval"`

	// LocalVMQueryURL is the base URL of the agent's local VictoriaMetrics query
	// API (e.g. http://127.0.0.1:8428 — distinct from the OTel write endpoint
	// .../api/v1/write). lean-api proxies the UI's edit-mode queries down the
	// control stream and the agent runs them here. If empty, the agent answers
	// QueryRequests with a 503 ("query disabled").
	LocalVMQueryURL string `mapstructure:"local_vm_query_url"`

	// LocalLokiQueryURL is the base URL of the agent's local Loki query API
	// (e.g. http://127.0.0.1:3100). lean-api proxies the UI's edit-mode LOG
	// queries down the control stream (QueryRequest{target: QUERY_TARGET_LOKI})
	// and the agent runs them here. If empty, the agent answers Loki-targeted
	// QueryRequests with a 503 ("query disabled").
	LocalLokiQueryURL string `mapstructure:"local_loki_query_url"`

	// LocalTempoQueryURL is the base URL of the agent's local Tempo query API
	// (e.g. http://127.0.0.1:3200). lean-api proxies the UI's edit-mode TRACE
	// queries down the control stream (QueryRequest{target: QUERY_TARGET_TEMPO})
	// and the agent runs them here. If empty, the agent answers Tempo-targeted
	// QueryRequests with a 503 ("query disabled").
	LocalTempoQueryURL string `mapstructure:"local_tempo_query_url"`

	// DiagnosticsDir is where the get_diagnosis command writes the cache dump
	// files (KnownTimeseriesCache.yaml, DiscoveredTimeseriesCache.yaml,
	// DemandTimeseriesCache.yaml). Defaults to /tmp/leansignal-agent when empty.
	// The directory must be owned by the agent's user and not writable by every
	// user, otherwise nothing is written (see ensurePrivateDir).
	DiagnosticsDir string `mapstructure:"diagnostics_dir"`

	// RemoteConfigWrite allows the LeanSignal UI (and leanctl / the MCP
	// agent_config_update tool) to edit this agent's collector config files.
	// Reading the config is always allowed (for tenant admins); this gates
	// writes only, and defaults to false.
	//
	// It is opt-in because an OTEL config can be made to read arbitrary host
	// files (a filelog receiver) and export them anywhere, so a remote write is
	// effectively file-read on this host with the agent's privileges: anyone who
	// can act as a tenant admin, or a compromised control plane, could read
	// whatever the agent's user can. Turn it on where the LeanSignal tenant
	// admins and the host operators are the same people, ideally with the agent
	// running as an unprivileged user (the Linux installer's default). The host
	// installers set it with --allow-remote-config / -AllowRemoteConfig, the
	// Helm chart with config.writable.
	//
	// A config delivered read-only (a Kubernetes ConfigMap mount) cannot be
	// written whatever this says; the agent reports it as non-writable.
	RemoteConfigWrite bool `mapstructure:"remote_config_write"`

	// ConfigFile pins which file a remote config write targets when the request
	// does not name one. Empty (the default) means the first `--config file:...`
	// source on the command line, which is the main config in every install
	// layout LeanSignal ships.
	ConfigFile string `mapstructure:"config_file"`
}

// Validate checks if the configuration is valid.
func (cfg *Config) Validate() error {
	if cfg.Endpoint == "" {
		return fmt.Errorf("endpoint is required")
	}
	if cfg.AgentKey == "" {
		return fmt.Errorf("agent_key is required")
	}
	return nil
}
