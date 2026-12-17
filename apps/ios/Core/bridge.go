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
	"unsafe"

	"github.com/xtls/xray-core/common/idrugpath"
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
)

const (
	normalGoBudget   = 9 << 20
	pressureGoBudget = 6 << 20
)

func init() {
	netAvailable.Store(true)
	runtime.GOMAXPROCS(1)
	debug.SetGCPercent(15)
	debug.SetMemoryLimit(normalGoBudget)
}

//export DrugMemoryPressure
func DrugMemoryPressure(active C.int) {
	if active == 0 {
		debug.SetMemoryLimit(normalGoBudget)
		appendDiag("pressure off (budget=9MiB)")
		return
	}
	// The Go target is soft and excludes Swift, packetFlow and Mach dirty pages.
	debug.SetMemoryLimit(pressureGoBudget)
	debug.FreeOSMemory()
	recordMemoryHeartbeat(true)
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

//export DrugStart
func DrugStart(data unsafe.Pointer, n C.int, isWire C.int) C.int {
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
	gen := startGen.Add(1)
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
	devSleeping.Store(false)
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
	debug.FreeOSMemory()
	cur, _, peak := readProcessMemory()
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	appendDiag(fmt.Sprintf("xray started (%s %dKiB phys=%.1fM peak=%.1fM heap=%.1fM inuse=%.1fM g=%d)",
		kind, rawLen/1024, float64(cur)/1e6, float64(peak)/1e6,
		float64(ms.HeapAlloc)/1048576, float64(ms.HeapInuse)/1048576, runtime.NumGoroutine()))
	return 0
}

//export DrugStop
func DrugStop() {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	invalidateStarts()
	stopIPCServers()

	mu.Lock()
	idrugpath.Physical.Set(false)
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
	debug.FreeOSMemory()
	appendDiag("stopped")
}

//export DrugNetworkChanged
func DrugNetworkChanged(available C.int) {
	isUp := available != 0
	netAvailable.Store(isUp)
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
	mu.Lock()
	hasXray := instance != nil
	mu.Unlock()
	if hasXray {
		// Physical path changed: half-open H2/REALITY sockets cannot drain cleanly,
		// so CloseRuntimeDialers immediately reclaims old connections + framer buffers.
		splithttp.CloseRuntimeDialers()
		grpc.CloseRuntimeDialers()
	}
	if isUp {
		rebindWire()
	}
	debug.FreeOSMemory()
}

//export DrugSetSleep
func DrugSetSleep(sleeping C.int) {
	asleep := sleeping != 0
	devSleeping.Store(asleep)
	if asleep {
		appendDiag("sleep")
	} else {
		appendDiag("wake")
	}
	updatePhysicalGate()
	mu.Lock()
	hasXray := instance != nil
	mu.Unlock()
	if asleep {
		if hasXray {
			splithttp.RetireRuntimeDialers()
			grpc.RetireRuntimeDialers()
		}
		debug.FreeOSMemory()
		return
	}
	if netAvailable.Load() {
		if hasXray {
			splithttp.RetireRuntimeDialers()
			grpc.RetireRuntimeDialers()
		}
		rebindWire()
	}
}

//export DrugFeed
func DrugFeed(data unsafe.Pointer, n C.int) C.int {
	p := tun.Active.Load()
	if p == nil || data == nil || n < 1 || n > 65535 {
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
	p := tun.Active.Load()
	if p == nil || data == nil || sizes == nil || capBytes <= 0 || maxPackets <= 0 {
		return -1
	}
	dst := unsafe.Slice((*byte)(data), int(capBytes))
	lens := unsafe.Slice((*uint16)(unsafe.Pointer(sizes)), int(maxPackets))
	count := p.ReadBatch(dst, lens)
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
	clearDiag()
	clearTunnelEvents()
	clearLastError()
}
