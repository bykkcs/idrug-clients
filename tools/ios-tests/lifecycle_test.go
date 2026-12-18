package main

import (
	"context"
	"encoding/json"
	"net"
	"testing"
	"time"
	"unsafe"

	applog "github.com/xtls/xray-core/app/log"
	"github.com/xtls/xray-core/common/idrugpath"
	clog "github.com/xtls/xray-core/common/log"
	"github.com/xtls/xray-core/proxy/tun"
)

func TestMobileEpochCancel(t *testing.T) {
	epoch := DrugStartEpoch()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	resolveMu.Lock()
	resolveCancel = cancel
	resolveGen = uint64(epoch)
	resolveMu.Unlock()
	DrugCancelStart()
	if ctx.Err() != context.Canceled {
		t.Fatal("cancel did not reach resolver")
	}
	data := []byte("cancelled")
	if n := DrugStartAtEpoch(unsafe.Pointer(&data[0]), 9, 1, epoch); n != -1 {
		t.Fatalf("stale launch passed admission: %d", n)
	}
}

func TestMobileEpochPacket(t *testing.T) {
	old := DrugStartEpoch()
	DrugCancelStart()
	current := DrugStartEpoch()
	defer DrugCancelStart()
	d, err := tun.NewTun(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	p := d.(*tun.PacketPort)
	b := []byte{1}
	ptr := unsafe.Pointer(&b[0])
	if DrugFeedAtEpoch(ptr, 1, old) != -1 {
		t.Fatal("stale input admitted")
	}
	b[0] = 2
	if DrugFeedAtEpoch(ptr, 1, current) != 1 {
		t.Fatal("current input rejected")
	}
	v, err := p.ReadPacket(b)
	if err != nil || len(v) != 1 || v[0] != 2 {
		t.Fatal("input crossed a session boundary")
	}
}

func TestMobileSleepLateTimer(t *testing.T) {
	resetSleepState()
	defer resetSleepState()
	gen := uint64(DrugStartEpoch())
	defer DrugCancelStart()
	before, _, _ := idrugpath.Physical.Snapshot()
	setMobileSleep(true, time.Hour)
	seq := sleepSeq
	setMobileSleep(false, 0)
	enterDeepSleep(gen, seq)
	if devSleeping.Load() || darkWakeCount.Load() != 1 {
		t.Fatal("late callback put awake session to sleep")
	}
	setMobileSleep(true, time.Hour)
	seq = sleepSeq
	DrugCancelStart()
	enterDeepSleep(gen, seq)
	after, _, _ := idrugpath.Physical.Snapshot()
	if devSleeping.Load() || before != after {
		t.Fatal("stale timer changed the path")
	}
}

func TestMobileRebindCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	mu.Lock()
	rebindCancel = cancel
	cancelRebindLocked()
	cancelRebindLocked()
	mu.Unlock()
	if ctx.Err() != context.Canceled {
		t.Fatal("stale endpoint lookup is still active")
	}
}

type noDeadlineConn struct{ net.Conn }

func (noDeadlineConn) SetDeadline(time.Time) error { return nil }

func TestMobileIPCPartialRequest(t *testing.T) {
	a, b := net.Pipe()
	defer b.Close()
	tok := "synthetic-test-only"
	ipcToken.Store(&tok)
	defer ipcToken.Store(nil)
	done := make(chan struct{})
	go func() { serveTUNIPCConn(noDeadlineConn{a}, 50*time.Millisecond); close(done) }()
	if _, err := b.Write([]byte("GET /stats")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("partial request holds the diagnostic slot")
	}
}

func TestMobileIPCStats(t *testing.T) {
	old := darkWakeCount.Swap(12)
	defer darkWakeCount.Store(old)
	var data [1024]byte
	n := DrugReadCoreStatsJSON(unsafe.Pointer(&data[0]), 1024, 17, 29)
	var stats map[string]json.RawMessage
	if n <= 0 || json.Unmarshal(data[:n], &stats) != nil || string(stats["sent"]) != "17" || string(stats["received"]) != "29" || string(stats["dw"]) != "12" || stats["tcp"] == nil || stats["udp"] == nil || stats["heap"] == nil {
		t.Fatal("incomplete diagnostic response")
	}
	if DrugReadCoreStatsJSON(unsafe.Pointer(&data[0]), 1, 17, 29) != 0 {
		t.Fatal("truncated stats returned")
	}
}

func TestMobileRebindRetry(t *testing.T) {
	calls := 0
	err := retryWireBind(t.Context(), 0, func() error {
		calls++
		if calls == 1 {
			return net.ErrClosed
		}
		return nil
	})
	if err != nil || calls != 2 {
		t.Fatalf("transient failure: attempts=%d err=%v", calls, err)
	}
	calls = 0
	err = retryWireBind(t.Context(), 0, func() error { calls++; return net.ErrClosed })
	if err != net.ErrClosed || calls != 2 {
		t.Fatalf("permanent failure: attempts=%d err=%v", calls, err)
	}
	calls = 0
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	err = retryWireBind(ctx, time.Hour, func() error { calls++; cancel(); return net.ErrClosed })
	if err != context.Canceled || calls != 1 {
		t.Fatalf("cancelled retry: attempts=%d err=%v", calls, err)
	}
}

// A final TUN reader may log after the core starts tearing the logger down.
func TestMobileDiagnosticsDuringClose(t *testing.T) {
	defer clog.RegisterHandler(diagLogHandler{})
	g, err := applog.New(t.Context(), &applog.Config{
		ErrorLogType: applog.LogType_Console, ErrorLogLevel: clog.Severity_Error,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer g.Close()
	if g.Severity() != clog.Severity_Warning {
		t.Fatal("mobile logger not installed")
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for i := 0; i < 256; i++ {
			_ = clog.GetSeverity()
			g.Handle(&clog.GeneralMessage{Severity: clog.Severity_Debug})
		}
	}()
	for i := 0; i < 20; i++ {
		if err := g.Close(); err != nil {
			t.Fatal(err)
		}
		if err := g.Start(); err != nil {
			t.Fatal(err)
		}
	}
	<-done
}
