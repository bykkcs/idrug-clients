package libXray

import (
	"runtime"
	"runtime/debug"
)

const (
	androidMaxProcs        = 3
	androidGCPercent       = 35
	androidMemoryLimitMiB  = 96
)

func boundedAndroidProcs(numCPU int) int {
	if numCPU > androidMaxProcs {
		return androidMaxProcs
	}
	if numCPU < 1 {
		return 1
	}
	return numCPU
}

func applyAndroidRuntimeBudget() {
	runtime.GOMAXPROCS(boundedAndroidProcs(runtime.NumCPU()))
	debug.SetGCPercent(androidGCPercent)
	debug.SetMemoryLimit(androidMemoryLimitMiB << 20)
}
