// VpnBroker.exe is a single-purpose child of the iDRUG Rust runtime.
// It has no service, proxy-setting, IPC, or network configuration commands.
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"

	"idrug.local/profileworker/internal/worker"
	"os"
	"path/filepath"
	"strings"
)

// Set by tools/build-profile-worker.sh from the same manifest as the Rust runtime.
var pinnedXray string

func validInvocation(args []string, digest string) bool {
	if len(args) != 3 || args[1] != "--profile-worker" || !filepath.IsAbs(args[2]) || !strings.EqualFold(filepath.Ext(args[2]), ".json") {
		return false
	}
	decoded, err := hex.DecodeString(digest)
	return err == nil && len(decoded) == sha256.Size && hex.EncodeToString(decoded) == digest
}

func main() {
	if !validInvocation(os.Args, pinnedXray) {
		os.Exit(2)
	}
	if err := profileWorker(os.Args[2]); err != nil {
		if errors.Is(err, worker.ErrInvalidConfig) {
			os.Exit(23)
		}
		// Do not leak profile data or paths to the console or crash reports.
		os.Exit(1)
	}
}
