// Package mobilebudget paces the tunnel runtime and exposes an admission
// hint from the existing footprint samples. It never schedules a timer
// or runs a collection.
package mobilebudget

import (
	"runtime/metrics"
	"sync/atomic"
)

const (
	MiB          = 1 << 20
	Initial      = 10 * MiB
	ceiling      = 31 * MiB
	softPressure = 24_000_000 // matches PacketMemoryPolicy
	recovered    = 20_000_000
	emergency    = 32_000_000
)

// Observe the existing footprint samples, without another timer or a new
// collection. Admission can fall back to the original transport windows
// under pressure; a live HTTP/2 socket keeps its already-advertised credit.
var transportConstrained atomic.Bool

func ObserveTransportPressure(footprint uint64, systemPressure bool) {
	if systemPressure || footprint >= softPressure {
		transportConstrained.Store(true)
	} else if footprint != 0 && footprint < recovered {
		transportConstrained.Store(false)
	}
}

func AllowWideWindows() bool { return !transportConstrained.Load() }

type Reading struct {
	Live, Objects, Managed, Free uint64
}

// Read uses the last completed GC's live set. A temporary allocation burst
// must not ratchet up the target. Free pages can be returned by the scavenger.
func Read() Reading {
	samples := [...]metrics.Sample{
		{Name: "/gc/heap/live:bytes"},
		{Name: "/memory/classes/heap/objects:bytes"},
		{Name: "/memory/classes/total:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
		{Name: "/memory/classes/heap/free:bytes"},
	}
	metrics.Read(samples[:])
	for i := range samples {
		if samples[i].Value.Kind() != metrics.KindUint64 {
			return Reading{}
		}
	}
	total, released := samples[2].Value.Uint64(), samples[3].Value.Uint64()
	if released > total {
		return Reading{}
	}
	return Reading{samples[0].Value.Uint64(), samples[1].Value.Uint64(), total - released, samples[4].Value.Uint64()}
}

// Target gives the live heap, stacks, metadata and fragmentation room for
// one allocation burst. Under pressure do not grow the allowance beyond the
// existing working set. Footprint is the whole process, not additional Go RAM.
func (r Reading) Target(footprint uint64, current int64, systemPressure bool) int64 {
	if footprint == 0 || r.Live == 0 || r.Free > r.Managed || r.Objects > r.Managed-r.Free {
		return current
	}
	used := r.Managed - r.Free
	overhead := used - r.Objects
	base := min(r.Live, r.Objects) + overhead
	// Go reserves part of its soft limit before setting heapGoal. Leave
	// two additional MiB of pacing room on a comfortable device rather
	// than collecting on every burst. Taper that bonus as footprint nears
	// the existing 24 MB warning threshold; never add it under OS pressure.
	allowance := uint64(2 * MiB)
	if !systemPressure && footprint < softPressure {
		allowance += min(uint64(2*MiB), (uint64(softPressure)-footprint)/2)
	}
	spare := uint64(0)
	if footprint < emergency && !systemPressure {
		// Credit only part of the pacer's built-in reserve. This keeps
		// 256 KiB below the process threshold in the projected heap goal.
		// Unlike heapGoal, a Go memory limit covers stacks and metadata.
		spare = emergency - footprint + 3*MiB/4
	}
	target := int64(min(uint64(ceiling), max(uint64(Initial), min(base+allowance, used+spare))))
	if target > current && (systemPressure || footprint >= emergency) {
		return current
	}
	// Avoid reconfiguring the pacer on every minor change in stack usage.
	if target > current-MiB/2 && target < current+MiB/8 {
		return current
	}
	return target
}
