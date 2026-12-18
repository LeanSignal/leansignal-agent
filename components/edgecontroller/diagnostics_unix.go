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

// leansignaledgecontroller/diagnostics_unix.go
package leansignaledgecontroller

import (
	"fmt"
	"os"
	"syscall"
)

// checkDirPrivate reports why info's directory is not safe for euid to write
// the diagnostics dumps into, or nil when it is: it must be owned by euid and
// must not be writable by every user.
//
// The group write bit is allowed: under the common user-private-group umask
// (002) every directory a user makes is group-writable, and the group is just
// that user. The dumps are staged and renamed into place (replaceFile), so even
// an entry someone else managed to plant is replaced rather than written
// through; what this check really keeps out is a directory another user owns,
// whose contents they control outright.
func checkDirPrivate(info os.FileInfo, euid int) error {
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return fmt.Errorf("cannot read the owner of %s", info.Name())
	}

	if int(st.Uid) != euid {
		return fmt.Errorf("diagnostics dir is owned by uid %d, not by this agent (uid %d)", st.Uid, euid)
	}

	if info.Mode().Perm()&0o002 != 0 {
		return fmt.Errorf("diagnostics dir is writable by every user (mode %04o)", info.Mode().Perm())
	}

	return nil
}
