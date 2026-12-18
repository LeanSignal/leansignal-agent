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

//go:build unix

package leansignaledgecontroller

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"
	"go.uber.org/zap/zaptest/observer"
)

// diagnosisExtension returns an extension whose get_diagnosis writes to dir,
// plus the observed logs.
func diagnosisExtension(dir string) (*edgeControllerExtension, *observer.ObservedLogs) {
	core, logs := observer.New(zapcore.WarnLevel)

	return newEdgeControllerExtension(zap.New(core), &Config{DiagnosticsDir: dir}), logs
}

func TestWriteCacheFilesCreatesAPrivateDir(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "diag")
	e, logs := diagnosisExtension(dir)

	e.writeCacheFiles()

	if n := logs.Len(); n != 0 {
		t.Fatalf("unexpected warnings: %v", logs.All())
	}

	info, err := os.Stat(dir)
	if err != nil {
		t.Fatalf("stat dir: %v", err)
	}

	if got := info.Mode().Perm(); got != diagnosticsDirPerm {
		t.Errorf("dir mode = %04o, want %04o", got, diagnosticsDirPerm)
	}

	for _, name := range []string{knownCacheFile, discoveredCacheFile, demandCacheFile} {
		fi, err := os.Lstat(filepath.Join(dir, name))
		if err != nil {
			t.Fatalf("lstat %s: %v", name, err)
		}

		if got := fi.Mode().Perm(); got != diagnosticsFilePerm {
			t.Errorf("%s mode = %04o, want %04o", name, got, diagnosticsFilePerm)
		}
	}

	// No staging files left behind.
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("readdir: %v", err)
	}

	if len(entries) != 3 {
		t.Errorf("dir holds %d entries, want exactly the 3 dumps", len(entries))
	}
}

// The attack the checks exist for: another user pre-creates the predictable
// directory, or plants a symlink at one of the fixed file names, so a root-run
// agent writes through it onto a file of their choosing.
func TestWriteCacheFilesRefusesUnsafeDirs(t *testing.T) {
	tests := []struct {
		name  string
		setup func(t *testing.T) string // returns the diagnostics dir
		want  string
	}{
		{
			name: "writable by every user",
			setup: func(t *testing.T) string {
				dir := filepath.Join(t.TempDir(), "diag")
				if err := os.Mkdir(dir, 0o700); err != nil {
					t.Fatal(err)
				}
				// Mkdir is subject to the umask; Chmod is not.
				if err := os.Chmod(dir, 0o777); err != nil {
					t.Fatal(err)
				}

				return dir
			},
			want: "writable by every user",
		},
		{
			name: "symlink to a directory",
			setup: func(t *testing.T) string {
				base := t.TempDir()
				target := filepath.Join(base, "elsewhere")
				if err := os.Mkdir(target, 0o700); err != nil {
					t.Fatal(err)
				}

				link := filepath.Join(base, "diag")
				if err := os.Symlink(target, link); err != nil {
					t.Fatal(err)
				}

				return link
			},
			want: "symlink",
		},
		{
			name: "a file, not a directory",
			setup: func(t *testing.T) string {
				path := filepath.Join(t.TempDir(), "diag")
				if err := os.WriteFile(path, []byte("x"), 0o600); err != nil {
					t.Fatal(err)
				}

				return path
			},
			want: "cannot create diagnostics dir",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			dir := tt.setup(t)
			e, logs := diagnosisExtension(dir)

			e.writeCacheFiles()

			warnings := logs.FilterMessageSnippet("not writing cache files").All()
			if len(warnings) != 1 {
				t.Fatalf("expected one refusal warning, got %v", logs.All())
			}

			if got := warnings[0].ContextMap()["error"]; !strings.Contains(got.(string), tt.want) {
				t.Errorf("error = %q, want it to mention %q", got, tt.want)
			}

			if _, err := os.Lstat(filepath.Join(dir, knownCacheFile)); err == nil {
				t.Error("a dump was written into an unsafe directory")
			}
		})
	}
}

func TestCheckDirPrivateRejectsAnotherOwner(t *testing.T) {
	info, err := os.Stat(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}

	if err := checkDirPrivate(info, os.Geteuid()); err != nil {
		t.Errorf("own dir rejected: %v", err)
	}

	err = checkDirPrivate(info, os.Geteuid()+1)
	if err == nil || !strings.Contains(err.Error(), "owned by uid") {
		t.Errorf("err = %v, want an ownership refusal", err)
	}
}

// A symlink at a dump's name is replaced, never written through.
func TestWriteCacheFilesReplacesPlantedSymlink(t *testing.T) {
	base := t.TempDir()
	victim := filepath.Join(base, "victim")
	if err := os.WriteFile(victim, []byte("precious"), 0o600); err != nil {
		t.Fatal(err)
	}

	dir := filepath.Join(base, "diag")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}

	if err := os.Symlink(victim, filepath.Join(dir, knownCacheFile)); err != nil {
		t.Fatal(err)
	}

	e, logs := diagnosisExtension(dir)
	e.writeCacheFiles()

	if n := logs.Len(); n != 0 {
		t.Fatalf("unexpected warnings: %v", logs.All())
	}

	if got, _ := os.ReadFile(victim); string(got) != "precious" {
		t.Errorf("symlink target was overwritten: %q", got)
	}

	fi, err := os.Lstat(filepath.Join(dir, knownCacheFile))
	if err != nil {
		t.Fatal(err)
	}

	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		t.Errorf("%s mode = %v, want a regular file", knownCacheFile, fi.Mode())
	}
}
