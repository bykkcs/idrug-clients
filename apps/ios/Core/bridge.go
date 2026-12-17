package main

/*
#include <stdint.h>
*/
import "C"

import (
	"runtime"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"unsafe"

	"github.com/xtls/xray-core/common/idrugpath"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/proxy/tun"
	"github.com/xtls/xray-core/transport/internet/grpc"
	"github.com/xtls/xray-core/transport/internet/hysteria"
	"github.com/xtls/xray-core/transport/internet/splithttp"

	// Client-only Xray modules (saves RAM & binary footprint inside 50 MiB iOS NE)
	_ "github.com/xtls/xray-core/app/dispatcher"
	_ "github.com/xtls/xray-core/app/dns"
	_ "github.com/xtls/xray-core/app/dns/fakedns"
	_ "github.com/xtls/xray-core/app/log"
	_ "github.com/xtls/xray-core/app/observatory"
	_ "github.com/xtls/xray-core/app/observatory/burst"
	_ "github.com/xtls/xray-core/app/policy"
	_ "github.com/xtls/xray-core/app/proxyman/inbound"
	_ "github.com/xtls/xray-core/app/proxyman/outbound"
	_ "github.com/xtls/xray-core/app/router"
	_ "github.com/xtls/xray-core/app/stats"
	"github.com/xtls/xray-core/mobilejson"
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
	_ "github.com/xtls/xray-core/proxy/wireguard"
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
	mu           sync.Mutex
	instance     *core.Instance
	netAvailable atomic.Bool
	devSleeping  atomic.Bool
	startGen     atomic.Uint64
)

func init() {
	netAvailable.Store(true)
	runtime.GOMAXPROCS(1)
	debug.SetGCPercent(25)
	debug.SetMemoryLimit(16 << 20)
}

func updatePhysicalGate() {
	idrugpath.Physical.Set(netAvailable.Load() && !devSleeping.Load())
}

//export DrugCompilePackage
func DrugCompilePackage(cfg unsafe.Pointer, cn C.int, res unsafe.Pointer, rn C.int, size *C.int) unsafe.Pointer {
	if cfg == nil || cn <= 0 || res == nil || rn <= 0 || size == nil {
		return nil
	}
	defer debug.FreeOSMemory()
	payload, err := mobilejson.CompilePackage(
		unsafe.Slice((*byte)(cfg), int(cn)),
		unsafe.Slice((*byte)(res), int(rn)),
	)
	if err != nil || len(payload) == 0 || len(payload) > 16<<20 {
		return nil
	}
	*size = C.int(len(payload))
	return C.CBytes(payload)
}

//export DrugCompile
func DrugCompile(data unsafe.Pointer, n C.int, size *C.int) unsafe.Pointer {
	if data == nil || n <= 0 || size == nil {
		return nil
	}
	defer debug.FreeOSMemory()
	payload, err := mobilejson.Compile(unsafe.Slice((*byte)(data), int(n)))
	if err != nil || len(payload) == 0 || len(payload) > 32<<20 {
		return nil
	}
	*size = C.int(len(payload))
	return C.CBytes(payload)
}

//export DrugStart
func DrugStart(data unsafe.Pointer, n C.int, isWire C.int) C.int {
	if n <= 0 || data == nil {
		return -1
	}
	// Swift pins Data until DrugStart returns. Both decoders consume it synchronously.
	raw := unsafe.Slice((*byte)(data), int(n))
	gen := startGen.Add(1)
	var pw *preparedWire
	if isWire != 0 {
		var status int
		pw, status = prepareWire(raw)
		if status <= 0 || pw == nil {
			return -2
		}
	}

	mu.Lock()
	defer mu.Unlock()
	if startGen.Load() != gen || instance != nil || wire != nil {
		return -1
	}
	updatePhysicalGate()

	if pw != nil {
		code := startPreparedWire(pw)
		raw = nil
		if code < 0 {
			return -2
		}
		return 0
	}

	x, err := mobilejson.Start(raw)
	raw = nil
	if err != nil || tun.Active.Load() == nil {
		idrugpath.Physical.Set(false)
		if p := tun.Active.Load(); p != nil {
			_ = p.Close()
		}
		if x != nil {
			_ = x.Close()
		}
		grpc.CloseRuntimeDialers()
		hysteria.CloseRuntimeDialers()
		splithttp.CloseRuntimeDialers()
		debug.FreeOSMemory()
		return -2
	}
	instance = x
	debug.FreeOSMemory()
	return 0
}

//export DrugStop
func DrugStop() {
	startGen.Add(1)
	cancelPendingResolve()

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
		hysteria.CloseRuntimeDialers()
		splithttp.CloseRuntimeDialers()
	}
	mobilejson.ClearCompactGeo()
	debug.FreeOSMemory()
}

//export DrugNetworkChanged
func DrugNetworkChanged(available C.int) {
	isUp := available != 0
	netAvailable.Store(isUp)
	// Pulse false -> true on path switch so stale probes cancel and fresh route probes trigger.
	idrugpath.Physical.Set(false)
	if isUp && !devSleeping.Load() {
		idrugpath.Physical.Set(true)
	}
	if isUp {
		mu.Lock()
		hasXray := instance != nil
		mu.Unlock()
		if hasXray {
			splithttp.RetireRuntimeDialers()
			grpc.RetireRuntimeDialers()
		}
		rebindWire()
	}
}

//export DrugSetSleep
func DrugSetSleep(sleeping C.int) {
	asleep := sleeping != 0
	devSleeping.Store(asleep)
	updatePhysicalGate()
	if !asleep && netAvailable.Load() {
		mu.Lock()
		hasXray := instance != nil
		mu.Unlock()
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
	pkt := tun.AcquirePacket(int(n))
	copy(pkt, unsafe.Slice((*byte)(data), int(n)))
	select {
	case p.In <- pkt:
		return n
	default:
		tun.ReleasePacket(pkt)
		return 0
	}
}

//export DrugRead
func DrugRead(data unsafe.Pointer, n C.int) C.int {
	p := tun.Active.Load()
	if p == nil || data == nil || n <= 0 {
		return -1
	}
	select {
	case <-p.Done:
		return -1
	case v := <-p.Out:
		if len(v) > int(n) {
			tun.ReleasePacket(v)
			return 0
		}
		copied := copy(unsafe.Slice((*byte)(data), int(n)), v)
		tun.ReleasePacket(v)
		return C.int(copied)
	}
}

//export DrugReadBatch
func DrugReadBatch(data unsafe.Pointer, capBytes C.int, sizes *C.uint16_t, maxPackets C.int) C.int {
	p := tun.Active.Load()
	if p == nil || data == nil || sizes == nil || capBytes <= 0 || maxPackets <= 0 {
		return -1
	}
	dst := unsafe.Slice((*byte)(data), int(capBytes))
	lens := unsafe.Slice((*uint16)(unsafe.Pointer(sizes)), int(maxPackets))

	var first []byte
	select {
	case <-p.Done:
		return -1
	case first = <-p.Out:
	}

	offset := 0
	count := 0

	appendPkt := func(v []byte) bool {
		l := len(v)
		if l == 0 || l > 65535 {
			tun.ReleasePacket(v)
			return true
		}
		if offset+l > len(dst) {
			// Put back only if channel has room; otherwise drop cleanly under pressure.
			select {
			case p.Out <- v:
			default:
				tun.ReleasePacket(v)
			}
			return false
		}
		copy(dst[offset:offset+l], v)
		tun.ReleasePacket(v)
		lens[count] = uint16(l)
		offset += l
		count++
		return count < len(lens)
	}

	if !appendPkt(first) {
		return C.int(count)
	}

	for count < len(lens) {
		select {
		case <-p.Done:
			return C.int(count)
		case next := <-p.Out:
			if !appendPkt(next) {
				return C.int(count)
			}
		default:
			return C.int(count)
		}
	}
	return C.int(count)
}

func main() {}

//export DrugGeoTables
func DrugGeoTables(ip unsafe.Pointer, ni C.int, site unsafe.Pointer, ns C.int, size *C.int) unsafe.Pointer {
	if ip == nil || site == nil || size == nil || ni <= 0 || ns <= 0 {
		return nil
	}
	defer debug.FreeOSMemory()
	data, err := mobilejson.GeoTables(unsafe.Slice((*byte)(ip), int(ni)), unsafe.Slice((*byte)(site), int(ns)))
	if err != nil || len(data) > 12<<20 {
		return nil
	}
	*size = C.int(len(data))
	return C.CBytes(data)
}
