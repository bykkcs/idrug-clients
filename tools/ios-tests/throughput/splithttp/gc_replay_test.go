package splithttp

import (
	"os"
	"runtime"
	"runtime/debug"
	"runtime/metrics"
	"strconv"
	"testing"
	"time"

	"github.com/xtls/xray-core/common/mobilebudget"
)

// Run one mode per fresh process. Fragmented spans and a rooted slice model
// live and managed sizes, not the actual object graph or iOS footprint.
type replayReading struct {
	gc, forced, alloc, goal, live, managed, free uint64
	gcMs                                         float64
}

func replayMeter() func() replayReading {
	samples := []metrics.Sample{
		{Name: "/gc/cycles/total:gc-cycles"},
		{Name: "/gc/cycles/forced:gc-cycles"},
		{Name: "/gc/heap/allocs:bytes"},
		{Name: "/gc/heap/goal:bytes"},
		{Name: "/gc/heap/live:bytes"},
		{Name: "/memory/classes/total:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
		{Name: "/memory/classes/heap/free:bytes"},
		{Name: "/cpu/classes/gc/total:cpu-seconds"},
	}
	return func() replayReading {
		metrics.Read(samples)
		return replayReading{
			gc: samples[0].Value.Uint64(), forced: samples[1].Value.Uint64(),
			alloc: samples[2].Value.Uint64(), goal: samples[3].Value.Uint64(),
			live: samples[4].Value.Uint64(), managed: samples[5].Value.Uint64() - samples[6].Value.Uint64(),
			free: samples[7].Value.Uint64(), gcMs: samples[8].Value.Float64() * 1000,
		}
	}
}

// Freeze the previous rule from 4cee2b6 for comparison against production.
func previousReplayTarget(r mobilebudget.Reading, footprint uint64, current int64, hold bool) int64 {
	const m = 1 << 20
	if footprint == 0 || r.Live == 0 || r.Free > r.Managed || r.Objects > r.Managed-r.Free {
		return current
	}
	used := r.Managed - r.Free
	base := min(r.Live, r.Objects) + (used - r.Objects)
	var spare uint64
	if footprint < 32_000_000 && !hold {
		spare = 32_000_000 - footprint
	}
	target := int64(min(23*m, max(10*m, min(base+2*m, used+spare))))
	if target > current && (hold || footprint >= 32_000_000) {
		return current
	}
	if target > current-m/2 && target < current+m/8 {
		return current
	}
	return target
}

//go:noinline
func replayChunk() []byte { return make([]byte, 64<<10) }

func TestAuditGCReplay(t *testing.T) {
	mode := os.Getenv("AUDIT_REPLAY")
	if mode == "" {
		t.Skip("Set AUDIT_REPLAY=old or production")
	}
	if mode != "old" && mode != "production" {
		t.Fatal("AUDIT_REPLAY must be old or production")
	}
	cases := [...]struct{ phys, live, managed uint64 }{
		{30_851_856, 19_304_288, 29_944_056},
		{28_066_576, 16_746_240, 27_175_160},
		{46_416_656, 34_369_032, 45_500_664},
	}
	var index int
	if s := os.Getenv("AUDIT_CASE"); s != "" {
		n, err := strconv.Atoi(s)
		if err != nil || n < 0 || n >= len(cases) {
			t.Fatal("AUDIT_CASE must be 0, 1 or 2")
		}
		index = n
	}
	tc := cases[index]
	delay := 5 * time.Millisecond
	if os.Getenv("AUDIT_REALTIME") == "1" {
		delay = 115 * time.Millisecond
	}
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	defer debug.SetGCPercent(debug.SetGCPercent(60))
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(128 << 20))
	read := replayMeter()
	read()
	debug.FreeOSMemory()

	// Retain alternating 4 KiB objects in 8 KiB Go pages so that part of
	// managed memory cannot be reclaimed by another collection.
	var chunks []*[4096]byte
	for range 4 {
		s := read()
		excess := int64(tc.managed-tc.live) - (int64(s.managed) - int64(s.live) - int64(s.free))
		n := int(excess / 4096)
		if len(chunks) == 0 {
			n -= 100
		}
		if n < 3 {
			break
		}
		base := len(chunks)
		for range 2 * n {
			b := new([4096]byte)
			b[0] = 1
			chunks = append(chunks, b)
		}
		for i := base; i < len(chunks); i += 2 {
			chunks[i] = nil
		}
		debug.FreeOSMemory()
	}
	current := read()
	if current.live >= tc.live {
		t.Fatalf("fixture cannot fit in requested live set %d (already %d)", tc.live, current.live)
	}
	scannable := make([]*byte, int(tc.live-current.live)/(strconv.IntSize/8))
	debug.FreeOSMemory()
	debug.SetMemoryLimit(23 << 20)
	// The production callback runs roughly every 2 s when traffic flows.
	// Re-apply the rule every 18 allocations even in accelerated mode.
	// Model only the internal threshold, never iOS system pressure.
	holdUntil := -1
	sample := func(footprint uint64, step int) {
		if mode == "old" && footprint >= 32_000_000 {
			holdUntil = step + 87
		}
		r := mobilebudget.Read()
		limit := debug.SetMemoryLimit(-1)
		target := r.Target(footprint, limit, false)
		if mode == "old" {
			target = previousReplayTarget(r, footprint, limit, step < holdUntil)
		}
		if target != limit {
			debug.SetMemoryLimit(target)
		}
	}
	sample(tc.phys, 0)
	before := read()
	peak := before.managed
	startLimit := debug.SetMemoryLimit(-1)
	cpu := auditCPU()
	start := time.Now()
	// Replay a comparable allocation volume (~11.8 MB) and one explicit
	// trim, using the same workload on the two alternative memory inputs.
	for i := 1; i <= 180; i++ {
		if i == 91 {
			debug.FreeOSMemory()
		}
		runtime.KeepAlive(replayChunk())
		time.Sleep(delay)
		s := read()
		peak = max(peak, s.managed)
		if i%18 == 0 {
			// This is an input model, not an iPhone footprint measurement.
			estimated := max(0, int64(tc.phys)+int64(s.managed)-int64(before.managed))
			sample(uint64(estimated), i)
		}
	}
	elapsed := time.Since(start)
	cpu = auditCPU() - cpu
	after := read()
	runtime.KeepAlive(chunks)
	runtime.KeepAlive(scannable)
	if after.alloc-before.alloc < 180*(64<<10) || after.forced <= before.forced {
		t.Fatal("replay did not produce the expected allocation volume and forced GC")
	}
	t.Logf("mode=%s input=%d delay=%s physInput=%d targetLive=%d targetManaged=%d startLive=%d startManaged=%d startFree=%d startLimit=%d startGoal=%d peakPlus=%d endManaged=%d endLimit=%d alloc=%d gc=%d forced=%d gcMs=%.2f cpuMs=%.2f wallMs=%d",
		mode, index, delay, tc.phys, tc.live, tc.managed, before.live, before.managed, before.free, startLimit, before.goal,
		peak-before.managed, after.managed, debug.SetMemoryLimit(-1), after.alloc-before.alloc, after.gc-before.gc, after.forced-before.forced, after.gcMs-before.gcMs, float64(cpu)/1e6, elapsed.Milliseconds())
}
