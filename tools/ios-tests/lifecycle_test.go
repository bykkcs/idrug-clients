package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"testing"
	"testing/synctest"
	"time"
	"unsafe"

	"github.com/amnezia-vpn/amneziawg-go/v3/conn"
	"github.com/amnezia-vpn/amneziawg-go/v3/device"
	wg "github.com/amnezia-vpn/amneziawg-go/v3/tun"
	applog "github.com/xtls/xray-core/app/log"
	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/common/geodata"
	"github.com/xtls/xray-core/common/idrugpath"
	clog "github.com/xtls/xray-core/common/log"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/features/policy"
	"github.com/xtls/xray-core/proxy/blackhole"
	"github.com/xtls/xray-core/proxy/tun"
	"github.com/xtls/xray-core/transport"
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

// A failed Up leaves AmneziaWG down. BindUpdate on that device returns nil
// without opening anything, so only the Up error can trigger the retry.
type unavailableWireBind struct {
	conn.Bind
	attempts int
}

func (b *unavailableWireBind) Open(uint16) ([]conn.ReceiveFunc, uint16, error) {
	b.attempts++
	return nil, 0, net.ErrClosed
}

func (*unavailableWireBind) Close() error   { return nil }
func (*unavailableWireBind) BatchSize() int { return 1 }

func TestMobileTimedReadResume(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r, w := io.Pipe()
		defer r.Close()
		defer w.Close()
		reader := &buf.TimeoutWrapperReader{Reader: buf.NewReader(r)}
		if data, err := reader.ReadMultiBufferTimeout(time.Second); data != nil || err != buf.ErrReadTimeout {
			t.Fatalf("expected Xray read timeout, got %v", err)
		}
		go func() { _, _ = w.Write([]byte("next")) }()
		data, err := reader.ReadMultiBufferTimeout(time.Second)
		defer buf.ReleaseMulti(data)
		if err != nil || data.String() != "next" {
			t.Fatalf("read after timeout lost data: %v", err)
		}
	})
}

func TestMobileAWGJunkRange(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		port, err := tun.NewTun(nil)
		if err != nil {
			t.Fatal(err)
		}
		p := &applePort{PacketPort: port.(*tun.PacketPort), events: make(chan wg.Event), mtu: 1280}
		bind := &unavailableWireBind{}
		d := device.NewDevice(p, bind, device.NewLogger(device.LogLevelSilent, ""))
		defer d.Close()
		if err := d.IpcSet("jc=1\njmin=32\njmax=64\ns4=8\n"); err != nil {
			t.Fatal(err)
		}
		if err := d.IpcSet("jc=1\njmin=64\njmax=32\n"); err == nil {
			t.Fatal("accepted inverted junk range")
		}
		if bind.attempts != 0 {
			t.Fatal("profile validation opened the network")
		}
	})
}

func TestMobileRebindAfterUpFailure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		port, err := tun.NewTun(nil)
		if err != nil {
			t.Fatal(err)
		}
		p := &applePort{PacketPort: port.(*tun.PacketPort), events: make(chan wg.Event), mtu: 1280}
		bind := &unavailableWireBind{}
		d := device.NewDevice(p, bind, device.NewLogger(device.LogLevelSilent, ""))
		defer d.Close()
		defer netAvailable.Store(netAvailable.Swap(true))
		defer devSleeping.Store(devSleeping.Swap(false))
		mu.Lock()
		wire = d
		mu.Unlock()
		defer func() {
			mu.Lock()
			cancelRebindLocked()
			wire = nil
			mu.Unlock()
		}()

		rebindWire()
		time.Sleep(time.Second)
		synctest.Wait()
		if bind.attempts != 2 {
			t.Fatalf("expected one retry after Up failed, got %d open attempts", bind.attempts)
		}
	})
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

func TestMobileFeedBatch(t *testing.T) {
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

	payload := []byte{1, 2, 3, 4, 5, 6, 7}
	sizes := []uint16{3, 4}
	if n := feedBatchAtEpoch(payload, sizes, uint64(old)); n != -1 {
		t.Fatalf("stale batch admitted: %d", n)
	}
	if n := feedBatchAtEpoch(payload, sizes, uint64(current)); n != 7 {
		t.Fatalf("expected 7 bytes accepted, got %d", n)
	}
	var scratch [16]byte
	v1, err := p.ReadPacket(scratch[:])
	if err != nil || !bytes.Equal(v1, []byte{1, 2, 3}) {
		t.Fatalf("first batch packet mismatch: %v %v", v1, err)
	}
	v2, err := p.ReadPacket(scratch[:])
	if err != nil || !bytes.Equal(v2, []byte{4, 5, 6, 7}) {
		t.Fatalf("second batch packet mismatch: %v %v", v2, err)
	}
}

func TestMobileSleepWallClockSuspend(t *testing.T) {
	resetSleepState()
	defer resetSleepState()
	_ = DrugStartEpoch()
	defer DrugCancelStart()
	beforeDW := darkWakeCount.Load()

	// Simulate Darwin SoC suspend freezing monotonic timer across > sleepGracePeriod wall clock.
	setMobileSleep(true, 20*time.Second)
	sleepMu.Lock()
	sleepWallUnix = time.Now().Unix() - 120
	sleepMu.Unlock()
	setMobileSleep(false, 0)

	if darkWakeCount.Load() != beforeDW {
		t.Fatalf("wall-clock suspend misclassified as dark-wake: before=%d after=%d", beforeDW, darkWakeCount.Load())
	}
	if devSleeping.Load() {
		t.Fatal("device remained marked sleeping after wake")
	}
}

func TestMobileAWGShortBufferDrop(t *testing.T) {
	d, err := tun.NewTun(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	p := d.(*tun.PacketPort)
	ap := &applePort{PacketPort: p, events: make(chan wg.Event, 4), mtu: 1280}
	if err := p.FeedPacket(make([]byte, 200)); err != nil {
		t.Fatal(err)
	}
	if err := p.FeedPacket([]byte{0x45, 0x00, 0x00, 0x1c}); err != nil {
		t.Fatal(err)
	}
	bufs := [][]byte{make([]byte, 80)}
	sizes := []int{0}
	n, err := ap.Read(bufs, sizes, 20)
	if err != nil || n != 1 || sizes[0] != 4 {
		t.Fatalf("expected oversized packet drop and next packet read, got n=%d size=%d err=%v", n, sizes[0], err)
	}
}

func TestMobileCompactGeoReverseMatch(t *testing.T) {
	prev := geodata.ActiveCompactGeo.Load()
	defer geodata.ActiveCompactGeo.Store(prev)
	ruStart := uint64(0x05000000) // 5.0.0.0/8
	ruEnd := uint64(0x05ffffff)
	privStart := uint64(0x0a000000) // 10.0.0.0/8
	privEnd := uint64(0x0affffff)
	geodata.ActiveCompactGeo.Store(&geodata.CompactGeo{
		IPs: map[string]*geodata.CompactIPSet{
			"ru":      {V4: []uint64{(ruStart << 32) | ruEnd}},
			"private": {V4: []uint64{(privStart << 32) | privEnd}},
		},
	})

	rules := []*geodata.IPRule{
		{Value: &geodata.IPRule_Geoip{Geoip: &geodata.GeoIPRule{Code: "ru", ReverseMatch: true}}},
		{Value: &geodata.IPRule_Geoip{Geoip: &geodata.GeoIPRule{Code: "private", ReverseMatch: true}}},
	}
	m, err := geodata.IPReg.BuildIPMatcher(rules)
	if err != nil {
		t.Fatalf("BuildIPMatcher(!geoip:ru, !geoip:private) failed: %v", err)
	}
	if m.Match(net.IPv4(5, 1, 2, 3)) {
		t.Fatal("RU IP should NOT match !geoip:ru + !geoip:private")
	}
	if m.Match(net.IPv4(10, 0, 0, 1)) {
		t.Fatal("private IP should NOT match !geoip:ru + !geoip:private")
	}
	if !m.Match(net.IPv4(1, 1, 1, 1)) {
		t.Fatal("public non-RU IP SHOULD match !geoip:ru + !geoip:private")
	}
}

func TestMobileBlackholeUDPImmediate(t *testing.T) {
	h, err := blackhole.New(t.Context(), &blackhole.Config{})
	if err != nil {
		t.Fatal(err)
	}
	ctx := session.ContextWithOutbounds(t.Context(), []*session.Outbound{{
		Target: xnet.UDPDestination(xnet.LocalHostIP, 443),
	}})
	pr, pw := io.Pipe()
	defer pw.Close()
	link := &transport.Link{Reader: buf.NewReader(pr), Writer: buf.NewWriter(io.Discard)}
	start := time.Now()
	if err := h.Process(ctx, link, nil); err != nil {
		t.Fatalf("blackhole Process error: %v", err)
	}
	if elapsed := time.Since(start); elapsed > 200*time.Millisecond {
		t.Fatalf("blackhole UDP stalled for %v (expected immediate exit)", elapsed)
	}
}

func TestMobileSessionDefaultPolicy(t *testing.T) {
	p := policy.SessionDefault()
	if p.Timeouts.Handshake != 4*time.Second || p.Timeouts.ConnectionIdle != 45*time.Second {
		t.Fatalf("unexpected SessionDefault timeouts: handshake=%v idle=%v", p.Timeouts.Handshake, p.Timeouts.ConnectionIdle)
	}
	heapAlloc, heapInuse := readGoHeapMetrics()
	if heapAlloc == 0 || heapInuse < heapAlloc {
		t.Fatalf("unexpected zero-STW runtime/metrics heap readings: alloc=%d inuse=%d", heapAlloc, heapInuse)
	}
}
