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

package leansignaledgecontroller

import (
	"testing"

	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"
	"go.uber.org/zap/zaptest/observer"
)

// Remote config write is opt-in: a write can point a receiver at any file the
// agent can read, so a config that never mentions it must not allow it.
func TestDefaultConfigDisablesRemoteConfigWrite(t *testing.T) {
	cfg, ok := NewFactory().CreateDefaultConfig().(*Config)
	if !ok {
		t.Fatal("default config is not a *Config")
	}

	if cfg.RemoteConfigWrite {
		t.Error("RemoteConfigWrite defaults to true, want false")
	}

	if m := newConfigManager(zap.NewNop(), cfg, []string{"--config", "file:/etc/leansignal-agent/config.yaml"}); m.writeEnabled {
		t.Error("a default config produced a write-enabled config manager")
	}
}

func TestLogRemoteConfigWrite(t *testing.T) {
	tests := []struct {
		name      string
		enabled   bool
		euid      int
		wantLevel zapcore.Level
		wantMsg   string // substring; empty means no log line at all
	}{
		{"disabled says how to enable", false, 1000, zapcore.InfoLevel, "set remote_config_write: true"},
		{"disabled as root is still just info", false, 0, zapcore.InfoLevel, "Remote config write is disabled"},
		{"enabled as root warns", true, 0, zapcore.WarnLevel, "runs as root"},
		{"enabled unprivileged is quiet", true, 1000, 0, ""},
		{"enabled off Unix is quiet", true, -1, 0, ""},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			core, logs := observer.New(zapcore.DebugLevel)
			e := &edgeControllerExtension{logger: zap.New(core), config: &Config{RemoteConfigWrite: tt.enabled}}

			e.logRemoteConfigWrite(tt.euid)

			if tt.wantMsg == "" {
				if logs.Len() != 0 {
					t.Errorf("expected no log line, got %v", logs.All())
				}

				return
			}

			got := logs.FilterMessageSnippet(tt.wantMsg).All()
			if len(got) != 1 {
				t.Fatalf("expected one line containing %q, got %v", tt.wantMsg, logs.All())
			}

			if got[0].Level != tt.wantLevel {
				t.Errorf("level = %v, want %v", got[0].Level, tt.wantLevel)
			}
		})
	}
}
