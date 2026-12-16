//go:build android

package main

import (
	"runtime"
	"runtime/debug"
)

func init() {
	if runtime.NumCPU() > 3 {
		runtime.GOMAXPROCS(3)
	}
	debug.SetGCPercent(35)
	debug.SetMemoryLimit(64 << 20)
}
