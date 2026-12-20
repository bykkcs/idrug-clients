package main

import (
	"runtime"
	"runtime/debug"
	"testing"

	"github.com/xtls/xray-core/common/mobilebudget"
)

func TestMobileBudgetBounds(t *testing.T) {
	const m = mobilebudget.MiB
	heap := mobilebudget.Reading{Live: 14 * m, Objects: 14 * m, Managed: 20 * m, Free: m}
	for _, tc := range []struct {
		name      string
		footprint uint64
		current   int64
		system    bool
		want      int64
	}{
		{"headroom", 25_330_000, 10 * m, false, 21 * m},
		{"near emergency", 32_000_000 - m, 10 * m, false, 20*m + 3*m/4},
		{"warning", 25_330_000, 10 * m, true, 10 * m},
		{"critical", 32_000_000, 10 * m, false, 10 * m},
		{"no positive headroom", 34_000_000, 22 * m, false, 19 * m},
		{"unknown footprint", 0, 15 * m, false, 15 * m},
		{"damping", 22_000_000, 21*m - 123, false, 21*m - 123},
	} {
		if got := heap.Target(tc.footprint, tc.current, tc.system); got != tc.want {
			t.Errorf("%s got %d want %d", tc.name, got, tc.want)
		}
	}
	heap.Live = 5 * m
	if got := heap.Target(25_000_000, 22*m, false); got != 12*m {
		t.Errorf("retained temporary objects: %d", got)
	}
	heap.Live, heap.Objects, heap.Managed = 25*m, 25*m, 31*m
	if got := heap.Target(25_000_000, 10*m, false); got != 31*m {
		t.Errorf("ceiling: %d", got)
	}
	if got := (mobilebudget.Reading{}).Target(25_000_000, 13*m, false); got != 13*m {
		t.Errorf("unknown reading: %d", got)
	}
}

func TestMobileBudgetLiveSetAfterVideoBurst(t *testing.T) {
	const old = 23 * mobilebudget.MiB
	for _, sample := range []struct {
		physical uint64
		r        mobilebudget.Reading
	}{
		{30_851_856, mobilebudget.Reading{Live: 19_304_288, Objects: 19_303_600, Managed: 29_944_056}},
		{28_066_576, mobilebudget.Reading{Live: 16_746_240, Objects: 16_745_392, Managed: 27_175_160}},
	} {
		r := sample.r
		limit := r.Target(sample.physical, old, false)
		// Near these sizes Go 1.27 withholds 1 MiB from the heap goal.
		growth := limit - int64(r.Managed) - mobilebudget.MiB
		if growth < 768<<10 || uint64(growth)+sample.physical > 32_000_000-256*1024 {
			t.Fatalf("physical=%d target=%d growth=%d", sample.physical, limit, growth)
		}
		if r.Target(sample.physical, old, true) != old {
			t.Fatal("raised the limit while the OS pressure hold was active")
		}
	}
	peak := mobilebudget.Reading{Live: 34_369_032, Objects: 34_368_184, Managed: 45_500_664}
	if peak.Target(46_416_656, old, false) != old {
		t.Fatal("raising a limit above the emergency threshold cannot free live objects")
	}
}

func TestMobileMemorySignals(t *testing.T) {
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(normalGoBudget))
	resetSleepState()
	defer resetSleepState()
	debug.FreeOSMemory()
	r := mobilebudget.Read()
	if r.Live == 0 || r.Managed < r.Objects || r.Free >= 2*mobilebudget.MiB {
		t.Fatalf("unexpected baseline %+v", r)
	}
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	DrugMemorySample(25_330_000, 1, 0, 0)
	DrugMemorySample(25_330_000, -1, 0, 0)
	runtime.ReadMemStats(&after)
	if after.NumForcedGC != before.NumForcedGC || pressureTrimCount.Load() != 0 {
		t.Fatal("forced GC on a mild reading with few reclaimable pages")
	}
	DrugMemorySample(25_330_000, 1, 1, 1)
	DrugMemorySample(32_000_000, 2, 1, 1)
	if pressureTrimCount.Load() != 2 || pressureTrimNanos.Load() == 0 || pressureLastTrimMillis.Load() == 0 {
		t.Fatal("missing pressure trims")
	}
	DrugMemorySample(19_000_000, 0, 0, 0)
	resetSleepState()
	if pressureTrimCount.Load() != 0 || pressureTrimNanos.Load() != 0 || pressureLastTrimMillis.Load() != 0 || debug.SetMemoryLimit(-1) != normalGoBudget {
		t.Fatal("warm launch retained the previous budget or counters")
	}
}
