// Package mobilebudget paces the tunnel runtime from the existing footprint
// samples. It never schedules a timer, runs a collection or changes flow limits.
package mobilebudget

import "runtime/metrics"

const (
	MiB       = 1 << 20
	Initial   = 10 * MiB
	ceiling   = 31 * MiB
	emergency = 32_000_000 // matches PacketMemoryPolicy
)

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
	// Go 1.27 reserves at least 1 MiB from the soft limit before setting
	// heapGoal. Keeping the old 23 MiB cap below the live set plus overhead
	// forced a collection every ~64 KiB on the device. Budget for at most
	// one extra MiB of objects, even for an unusually large live heap.
	const allowance = 2 * MiB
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
