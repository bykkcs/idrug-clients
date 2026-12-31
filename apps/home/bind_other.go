//go:build !linux

package main

import (
	"errors"
	"os"
	"os/exec"
	"syscall"
)

func bindInterface(name string) func(string, string, syscall.RawConn) error {
	return func(_, _ string, _ syscall.RawConn) error {
		return errors.New("локальный сетевой режим доступен только на Linux")
	}
}

func attachPilot(cmd *exec.Cmd) {}

func engineDirOwned(os.FileInfo) bool { return false }
func engineRoom(string) bool          { return false }
