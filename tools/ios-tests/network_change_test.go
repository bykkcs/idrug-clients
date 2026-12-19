package main

import (
	"runtime"
	"runtime/debug"
	"testing"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/core"
)

func TestMobileNetworkChangeGC(t *testing.T) {
	// Only the presence of the instance is read. No tunnel, listener or
	// physical interface is created in this process.
	mu.Lock()
	if instance != nil || wire != nil {
		mu.Unlock()
		t.Fatal("expected an idle bridge")
	}
	instance = new(core.Instance)
	mu.Unlock()
	defer func() {
		mu.Lock()
		instance = nil
		mu.Unlock()
	}()
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(normalGoBudget))
	defer netAvailable.Store(netAvailable.Swap(true))
	defer devSleeping.Store(devSleeping.Swap(false))
	_, _, previous := idrugpath.Physical.Snapshot()
	defer idrugpath.Physical.Set(previous)
	idrugpath.Physical.Set(true)

	check := func(event string, up bool, wantGC uint32) {
		t.Helper()
		epoch, _, _ := idrugpath.Physical.Snapshot()
		var before, after runtime.MemStats
		runtime.ReadMemStats(&before)
		if up {
			DrugNetworkChanged(1)
		} else {
			DrugNetworkChanged(0)
		}
		runtime.ReadMemStats(&after)
		cycles := after.NumForcedGC - before.NumForcedGC
		if cycles != wantGC {
			t.Errorf("%s: forced GC cycles = %d, want %d", event, cycles, wantGC)
		}
		_, _, available := idrugpath.Physical.Snapshot()
		if available != (up && !devSleeping.Load()) || epoch.Err() == nil {
			t.Errorf("%s: path gate did not retire the previous epoch", event)
		}
	}
	check("switch between available paths", true, 0)
	check("path lost", false, 1)
	check("still offline", false, 0)
	check("path restored", true, 0)
	debug.SetMemoryLimit(pressureGoBudget)
	check("switch while constrained", true, 1)
	check("path lost while constrained", false, 1)
	devSleeping.Store(true)
	check("sleep while constrained", true, 0)
	devSleeping.Store(false)
	debug.SetMemoryLimit(normalGoBudget)
	mu.Lock()
	instance = nil
	mu.Unlock()
	check("non-Xray path", true, 1)
}
