package main

/*
#include <stdint.h>
*/
import "C"

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	appdns "github.com/xtls/xray-core/app/dns"
	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/common/mobilebudget"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/mobilejson"
	"github.com/xtls/xray-core/proxy/tun"
	"github.com/xtls/xray-core/transport/internet/grpc"
	"github.com/xtls/xray-core/transport/internet/splithttp"

	// Strictly client-only Xray modules for 50 MiB iOS PacketTunnel.
	// Excluded on purpose: infra/conf (host app only), all server inbounds,
	// proxy/wireguard (duplicate — AmneziaWG handles WG/AWG), fakedns, burst,
	// hysteria/quic-go server stacks, kcp, finalmask, lua, commander, reverse.
	_ "github.com/xtls/xray-core/app/dispatcher"
	_ "github.com/xtls/xray-core/app/dns"
	_ "github.com/xtls/xray-core/app/log"
	_ "github.com/xtls/xray-core/app/observatory"
	_ "github.com/xtls/xray-core/app/policy"
	_ "github.com/xtls/xray-core/app/proxyman/inbound"
	_ "github.com/xtls/xray-core/app/proxyman/outbound"
	_ "github.com/xtls/xray-core/app/router"
	_ "github.com/xtls/xray-core/app/stats"
	_ "github.com/xtls/xray-core/proxy/blackhole"
	_ "github.com/xtls/xray-core/proxy/dns"
	_ "github.com/xtls/xray-core/proxy/freedom"
	_ "github.com/xtls/xray-core/proxy/http"
	_ "github.com/xtls/xray-core/proxy/loopback"
	_ "github.com/xtls/xray-core/proxy/shadowsocks"
	_ "github.com/xtls/xray-core/proxy/socks"
	_ "github.com/xtls/xray-core/proxy/trojan"
	_ "github.com/xtls/xray-core/proxy/vless/outbound"
	_ "github.com/xtls/xray-core/proxy/vmess/outbound"
	_ "github.com/xtls/xray-core/transport/internet/headers/http"
	_ "github.com/xtls/xray-core/transport/internet/headers/noop"
	_ "github.com/xtls/xray-core/transport/internet/httpupgrade"
	_ "github.com/xtls/xray-core/transport/internet/reality"
	_ "github.com/xtls/xray-core/transport/internet/tagged/taggedimpl"
	_ "github.com/xtls/xray-core/transport/internet/tcp"
	_ "github.com/xtls/xray-core/transport/internet/tls"
	_ "github.com/xtls/xray-core/transport/internet/udp"
	_ "github.com/xtls/xray-core/transport/internet/websocket"
)

var (
	// Hold lifecycle through teardown so old dialers and geo tables cannot
	// be cleared after a replacement tunnel starts. Never hold it for DNS.
	lifecycle    sync.Mutex
	mu           sync.Mutex
	instance     *core.Instance
	netAvailable atomic.Bool
	devSleeping  atomic.Bool
	startGen     atomic.Uint64

	sleepMu                sync.Mutex
	sleepSeq               uint64
	sleepTimer             *time.Timer
	sleepStartedAt         time.Time
	sleepWallUnix          int64
	sleepGraceSec          int64
	lastSleepRetire        time.Time
	lastEmergency          time.Time
	darkWakeCount          atomic.Uint64
	pressureTrimCount      atomic.Uint64
	pressureTrimNanos      atomic.Uint64
	pressureLastTrimMillis atomic.Int64
)

const (
	normalGoBudget      = mobilebudget.Initial
	sleepGracePeriod    = 20 * time.Second
	sleepRetireCooldown = 2 * time.Minute
	emergencyCooldown   = 20 * time.Second
)

func init() {
	netAvailable.Store(true)
	runtime.GOMAXPROCS(1)
	// Let GOMEMLIMIT pace collection smoothly near the ceiling instead of thrashing every ~600 KiB at GOGC=15.
	debug.SetGCPercent(60)
	debug.SetMemoryLimit(normalGoBudget)
}

// Called only by the serial provider control queue. Action -1 observes,
// 0 restores admission, 1 handles a threshold, 2 handles an emergency.
// A warning from the OS takes priority over an ordinary traffic sample.
//
//export DrugMemorySample
func DrugMemorySample(footprint C.uint64_t, active, holdGrowth, restrictFlows C.int) {
	defer recordTrafficHistory(uint64(footprint), int(active))
	if port := tun.Active.Load(); port != nil {
		port.PruneFragments()
	}
	mobilebudget.ObserveTransportPressure(uint64(footprint), holdGrowth != 0 || restrictFlows != 0)
	reading := mobilebudget.Read()
	current := debug.SetMemoryLimit(-1)
	if target := reading.Target(uint64(footprint), current, holdGrowth != 0); target != current {
		debug.SetMemoryLimit(target)
	}
	tun.SetMobilePressure(restrictFlows != 0)
	if active == 0 {
		appendDiag("pressure off")
		return
	}
	if active < 1 {
		return
	}
	// Mild internal threshold crossings do not justify evicting hot pools
	// or a synchronous full GC if few free pages can actually be reclaimed.
	if active == 1 && holdGrowth == 0 && reading.Free < 2*mobilebudget.MiB {
		return
	}
	start := time.Now()
	if active >= 2 {
		sleepMu.Lock()
		canRetire := time.Since(lastEmergency) >= emergencyCooldown
		if canRetire {
			lastEmergency = time.Now()
		}
		sleepMu.Unlock()
		if canRetire {
			mu.Lock()
			hasXray := instance != nil
			mu.Unlock()
			if hasXray {
				splithttp.TrimIdleRuntimeDialers()
				grpc.TrimIdleRuntimeDialers()
				appdns.TrimIdleTransports()
			}
			appendDiag("pressure L2: retired idle dialers")
		}
	}
	debug.FreeOSMemory()
	pressureTrimNanos.Add(uint64(time.Since(start)))
	pressureLastTrimMillis.Store(time.Now().UnixMilli())
	pressureTrimCount.Add(1)
	// Throttle diagnostic heartbeat on repeated trims so diagRing isn't flooded.
	if time.Now().Unix()-ipcLastBeat.Load() >= 30 {
		recordMemoryHeartbeat(true)
	}
}

func cancelPendingSleepLocked() {
	if sleepTimer != nil {
		sleepTimer.Stop()
		sleepTimer = nil
	}
}

func resetSleepState() {
	sleepMu.Lock()
	sleepSeq++
	cancelPendingSleepLocked()
	sleepStartedAt = time.Time{}
	sleepWallUnix = 0
	sleepGraceSec = 0
	lastSleepRetire = time.Time{}
	lastEmergency = time.Time{}
	devSleeping.Store(false)
	sleepMu.Unlock()
	darkWakeCount.Store(0)
	pressureLastTrimMillis.Store(0)
	pressureTrimCount.Store(0)
	pressureTrimNanos.Store(0)
	debug.SetMemoryLimit(normalGoBudget)
	tun.SetMobilePressure(false)
}

func updatePhysicalGate() {
	idrugpath.Physical.Set(netAvailable.Load() && !devSleeping.Load())
}

func payloadFormatTag(raw []byte) string {
	switch {
	case bytes.HasPrefix(raw, []byte("iDrugPkg2\x00")):
		return "pkg2"
	case bytes.HasPrefix(raw, []byte("iDrugPkg1\x00")):
		return "pkg1"
	case bytes.HasPrefix(raw, []byte("iDrugPB1\x00")):
		return "pb"
	default:
		return "json"
	}
}

//export DrugStartEpoch
func DrugStartEpoch() C.uint64_t {
	return C.uint64_t(startGen.Add(1))
}

//export DrugCancelStart
func DrugCancelStart() {
	// Never wait for lifecycle or mu here: the serial Swift queue may be
	// blocked in a resolver that only the stop callback can cancel.
	invalidateStarts()
}

//export DrugStart
func DrugStart(data unsafe.Pointer, n C.int, isWire C.int) C.int {
	return DrugStartAtEpoch(data, n, isWire, DrugStartEpoch())
}

//export DrugStartAtEpoch
func DrugStartAtEpoch(data unsafe.Pointer, n C.int, isWire C.int, epoch C.uint64_t) C.int {
	gen := uint64(epoch)
	if gen == 0 || gen != startGen.Load() {
		return -1
	}
	clearLastError()
	if n <= 0 || data == nil {
		setLastError(errors.New("empty launch payload"))
		appendDiag("start failed: empty launch payload")
		return -1
	}
	// Swift pins Data until DrugStart returns. Both decoders consume it synchronously.
	raw := unsafe.Slice((*byte)(data), int(n))
	rawLen := len(raw)
	kind := "wire"
	if isWire == 0 {
		kind = payloadFormatTag(raw)
	}
	var pw *preparedWire
	if isWire != 0 {
		var err error
		pw, err = prepareWire(raw, gen)
		if err != nil || pw == nil {
			if err == nil {
				err = errors.New("wire config preparation failed")
			}
			setLastError(err)
			appendDiag("wire prepare failed: " + err.Error())
			return -2
		}
	}

	lifecycle.Lock()
	defer lifecycle.Unlock()
	mu.Lock()
	defer mu.Unlock()
	if startGen.Load() != gen || instance != nil || wire != nil {
		setLastError(errors.New("tunnel already active or start cancelled"))
		appendDiag("start aborted: already active or superseded")
		return -1
	}
	// Reset process-global path/sleep gates and counters on every fresh start inside a warm NE process.
	netAvailable.Store(true)
	resetSleepState()
	updatePhysicalGate()
	resetIPCStats()
	startIPCServers()

	if pw != nil {
		err := startPreparedWire(pw)
		raw = nil
		if err != nil {
			stopIPCServers()
			idrugpath.Physical.Set(false)
			setLastError(err)
			appendDiag("wire start failed: " + err.Error())
			return -2
		}
		cur, _, peak := readProcessMemory()
		appendDiag(fmt.Sprintf("wire started (mtu=%d phys=%.1fM peak=%.1fM)", pw.mtu, float64(cur)/1e6, float64(peak)/1e6))
		return 0
	}

	x, err := mobilejson.Start(raw)
	raw = nil
	if err != nil || tun.Active.Load() == nil {
		if err == nil {
			err = errors.New("tun inbound did not activate")
		}
		setLastError(err)
		appendDiag(fmt.Sprintf("xray start failed (%s %dKiB): %v", kind, rawLen/1024, err))
		stopIPCServers()
		idrugpath.Physical.Set(false)
		if p := tun.Active.Load(); p != nil {
			_ = p.Close()
		}
		if x != nil {
			_ = x.Close()
		}
		grpc.CloseRuntimeDialers()
		splithttp.CloseRuntimeDialers()
		mobilejson.ClearCompactGeo()
		debug.FreeOSMemory()
		return -2
	}
	instance = x
	cur, _, peak := readProcessMemory()
	heapAlloc, heapInuse := readGoHeapMetrics()
	appendDiag(fmt.Sprintf("xray started (%s %dKiB phys=%.1fM peak=%.1fM heap=%.1fM inuse=%.1fM g=%d)",
		kind, rawLen/1024, float64(cur)/1e6, float64(peak)/1e6,
		float64(heapAlloc)/1048576, float64(heapInuse)/1048576, runtime.NumGoroutine()))
	return 0
}

//export DrugStop
func DrugStop() {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	invalidateStarts()
	resetSleepState()
	stopIPCServers()

	mu.Lock()
	idrugpath.Physical.Set(false)
	cancelRebindLocked()
	w := wire
	wire = nil
	wireEndpoints = nil
	x := instance
	instance = nil
	p := tun.Active.Load()
	mu.Unlock()

	if w != nil {
		w.Close()
	}
	if p != nil {
		_ = p.Close()
	}
	if x != nil {
		_ = x.Close()
		grpc.CloseRuntimeDialers()
		splithttp.CloseRuntimeDialers()
	}
	mobilejson.ClearCompactGeo()
	appendDiag("stopped")
	if a := archive.Load(); a != nil {
		select {
		case a.queue <- archiveCommand{action: 'f'}:
		default:
		}
	}
	// Reclaim OS pages asynchronously so stopTunnel never stalls against iOS's teardown deadline.
	gen := startGen.Load()
	time.AfterFunc(120*time.Millisecond, func() {
		if startGen.Load() == gen {
			debug.FreeOSMemory()
		}
	})
}

//export DrugNetworkChanged
func DrugNetworkChanged(available C.int) {
	isUp := available != 0
	sleepMu.Lock()
	wasUp := netAvailable.Swap(isUp)
	if isUp {
		appendDiag("net up")
	} else {
		appendDiag("net down")
	}
	// Pulse false -> true on path switch so stale probes cancel and fresh route probes trigger.
	idrugpath.Physical.Set(false)
	if isUp && !devSleeping.Load() {
		idrugpath.Physical.Set(true)
	}
	sleepMu.Unlock()
	mu.Lock()
	cancelRebindLocked()
	hasXray := instance != nil
	mu.Unlock()
	if hasXray {
		// Physical path changed: half-open H2/REALITY/DoH sockets cannot drain cleanly,
		// so close immediately to reclaim old connections + framer buffers.
		splithttp.CloseRuntimeDialers()
		grpc.CloseRuntimeDialers()
		appdns.CloseRuntimeTransports()
	}
	if !isUp {
		pauseWire()
	} else if !devSleeping.Load() {
		rebindWire()
	}
	// A real loss should return idle pages promptly. On reconnects and path
	// switches let the normal Xray budget pace GC while pools are rebuilt.
	lostPath := wasUp && !isUp
	if !devSleeping.Load() && (!hasXray || lostPath) {
		debug.FreeOSMemory()
	}
}

//export DrugSetSleep
func DrugSetSleep(sleeping C.int) {
	setMobileSleep(sleeping != 0, sleepGracePeriod)
}

func setMobileSleep(asleep bool, grace time.Duration) {
	if asleep {
		sleepMu.Lock()
		if devSleeping.Load() || sleepTimer != nil {
			sleepMu.Unlock()
			return
		}
		sleepSeq++
		seq := sleepSeq
		gen := startGen.Load()
		sleepWallUnix = time.Now().Unix()
		sleepGraceSec = int64(grace / time.Second)
		if grace <= 0 {
			sleepMu.Unlock()
			enterDeepSleep(gen, seq)
			return
		}
		sleepTimer = time.AfterFunc(grace, func() {
			enterDeepSleep(gen, seq)
		})
		sleepMu.Unlock()
		return
	}

	sleepMu.Lock()
	sleepSeq++
	wasPending := sleepTimer != nil
	cancelPendingSleepLocked()
	wasDeep := devSleeping.Swap(false)
	wallStart := sleepWallUnix
	graceSec := sleepGraceSec
	sleepWallUnix = 0
	sleepGraceSec = 0
	var slept time.Duration
	if wasDeep && !sleepStartedAt.IsZero() {
		slept = time.Since(sleepStartedAt).Round(time.Second)
	}
	sleepStartedAt = time.Time{}
	// On Darwin/iOS, Go monotonic timers freeze during hardware SoC suspend.
	// Check wall-clock delta so an overnight suspend is not misclassified as a <20s dark-wake.
	wallElapsed := int64(0)
	if wallStart > 0 {
		wallElapsed = time.Now().Unix() - wallStart
	}
	longSuspend := !wasDeep && wasPending && graceSec > 0 && wallElapsed >= graceSec
	if wasDeep {
		updatePhysicalGate()
	}
	sleepMu.Unlock()

	if !wasDeep && !longSuspend {
		if wasPending {
			// Short iOS dark-wake (<20s): zero pool churn, zero Observatory wakeup, zero GC stall.
			darkWakeCount.Add(1)
		}
		return
	}
	if longSuspend {
		slept = time.Duration(wallElapsed) * time.Second
	}

	dw := darkWakeCount.Swap(0)
	if dw > 0 {
		appendDiag(fmt.Sprintf("wake (after %s, suppressed %d dark-wakes)", slept, dw))
	} else {
		appendDiag(fmt.Sprintf("wake (after %s)", slept))
	}
	if netAvailable.Load() {
		// Keep healthy HTTP/2 connections intact on same physical path; NWPathMonitor
		// calls DrugNetworkChanged if the physical interface actually changed.
		rebindWire()
	}
}

func enterDeepSleep(gen, seq uint64) {
	// A timer already in flight must not retire the replacement core's pools.
	lifecycle.Lock()
	defer lifecycle.Unlock()
	sleepMu.Lock()
	if sleepSeq != seq || startGen.Load() != gen {
		sleepMu.Unlock()
		return
	}
	sleepTimer = nil
	if devSleeping.Swap(true) {
		sleepMu.Unlock()
		return
	}
	sleepStartedAt = time.Now()
	shouldRetire := time.Since(lastSleepRetire) >= sleepRetireCooldown
	if shouldRetire {
		lastSleepRetire = sleepStartedAt
	}
	updatePhysicalGate()
	sleepMu.Unlock()

	appendDiag("sleep (deep)")
	mu.Lock()
	// Wake can run between updating the path gate and acquiring mu. Never
	// cancel a newly scheduled rebind for the now-awake device.
	if !devSleeping.Load() {
		mu.Unlock()
		return
	}
	cancelRebindLocked()
	hasXray := instance != nil
	// Pause AmneziaWG timers/keepalives under mu so a concurrent wake rebind cannot race ahead of Down.
	if wire != nil {
		_ = wire.Down()
	}
	mu.Unlock()
	if !shouldRetire {
		return
	}
	if hasXray {
		splithttp.TrimIdleRuntimeDialers()
		grpc.TrimIdleRuntimeDialers()
		appdns.TrimIdleTransports()
	}
	debug.FreeOSMemory()
}

//export DrugFeed
func DrugFeed(data unsafe.Pointer, n C.int) C.int {
	return DrugFeedAtEpoch(data, n, C.uint64_t(startGen.Load()))
}

//export DrugFeedAtEpoch
func DrugFeedAtEpoch(data unsafe.Pointer, n C.int, epoch C.uint64_t) C.int {
	// Capture the port BEFORE comparing epochs. Never reload Active after checking.
	p := tun.Active.Load()
	if uint64(epoch) != startGen.Load() || p == nil || data == nil || n < 1 || n > 65535 {
		return -1
	}
	err := p.FeedPacket(unsafe.Slice((*byte)(data), int(n)))
	if err == io.ErrShortWrite {
		return 0
	}
	if err != nil {
		return -1
	}
	ipcSent.Add(uint64(n))
	return n
}

func feedBatchAtEpoch(src []byte, lens []uint16, epoch uint64) int {
	p := tun.Active.Load()
	if epoch != startGen.Load() || p == nil || len(lens) == 0 {
		return -1
	}
	_, sentBytes, closed := p.FeedBatch(src, lens)
	if closed {
		return -1
	}
	if sentBytes > 0 {
		ipcSent.Add(sentBytes)
	}
	return int(sentBytes)
}

//export DrugFeedBatchAtEpoch
func DrugFeedBatchAtEpoch(data unsafe.Pointer, sizes *C.uint16_t, count C.int, epoch C.uint64_t) C.int {
	if data == nil || sizes == nil || count <= 0 {
		return -1
	}
	lens := unsafe.Slice((*uint16)(unsafe.Pointer(sizes)), int(count))
	var total int
	for _, sz := range lens {
		total += int(sz)
	}
	if total <= 0 {
		return 0
	}
	return C.int(feedBatchAtEpoch(unsafe.Slice((*byte)(data), total), lens, uint64(epoch)))
}

//export DrugRead
func DrugRead(data unsafe.Pointer, n C.int) C.int {
	p := tun.Active.Load()
	if p == nil || data == nil || n <= 0 {
		return -1
	}
	v, err := p.ReadOutput(unsafe.Slice((*byte)(data), int(n)))
	if err == io.EOF {
		return -1
	}
	if len(v) > 0 {
		ipcRecv.Add(uint64(len(v)))
	}
	return C.int(len(v))
}

//export DrugReadBatch
func DrugReadBatch(data unsafe.Pointer, capBytes C.int, sizes *C.uint16_t, maxPackets C.int) C.int {
	return DrugReadBatchAtEpoch(data, capBytes, sizes, maxPackets, C.uint64_t(startGen.Load()))
}

//export DrugReadBatchAtEpoch
func DrugReadBatchAtEpoch(data unsafe.Pointer, capBytes C.int, sizes *C.uint16_t, maxPackets C.int, epoch C.uint64_t) C.int {
	p := tun.Active.Load()
	if uint64(epoch) != startGen.Load() || p == nil || data == nil || sizes == nil || capBytes <= 0 || maxPackets <= 0 {
		return -1
	}
	dst := unsafe.Slice((*byte)(data), int(capBytes))
	lens := unsafe.Slice((*uint16)(unsafe.Pointer(sizes)), int(maxPackets))
	count := p.ReadBatch(dst, lens)
	if uint64(epoch) != startGen.Load() {
		return -1
	}
	if count > 0 {
		var total uint64
		for i := 0; i < count; i++ {
			total += uint64(lens[i])
		}
		ipcRecv.Add(total)
	}
	return C.int(count)
}

func main() {}

//export DrugLastError
func DrugLastError(buf unsafe.Pointer, capBytes C.int) C.int {
	if buf == nil || capBytes <= 0 {
		return 0
	}
	s := getLastError()
	if len(s) == 0 {
		return 0
	}
	dst := unsafe.Slice((*byte)(buf), int(capBytes))
	return C.int(copy(dst, s))
}

//export DrugRecentLogs
func DrugRecentLogs(buf unsafe.Pointer, capBytes C.int) C.int {
	if buf == nil || capBytes <= 0 {
		return 0
	}
	s := recentDiagText()
	if len(s) == 0 {
		return 0
	}
	dst := unsafe.Slice((*byte)(buf), int(capBytes))
	if len(s) <= len(dst) {
		return C.int(copy(dst, s))
	}
	tail := s[len(s)-len(dst):]
	if nl := strings.IndexByte(tail, '\n'); nl >= 0 && nl+1 < len(tail) {
		tail = tail[nl+1:]
	}
	return C.int(copy(dst, tail))
}

//export DrugClearLogs
func DrugClearLogs() {
	markPerformanceLogCleared()
	clearDiag()
	clearTunnelEvents()
	clearLastError()
}
