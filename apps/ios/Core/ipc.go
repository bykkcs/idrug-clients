package main

/*
#include <stdint.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif

typedef struct {
    uint64_t current;
    uint64_t peak;
} DrugIPCMemory;

static inline DrugIPCMemory drugReadTaskMemory(void) {
#ifdef __APPLE__
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS ||
        count < TASK_VM_INFO_REV1_COUNT) {
        return (DrugIPCMemory){0, 0};
    }
    uint64_t peak = 0;
    if (count >= TASK_VM_INFO_REV3_COUNT && info.ledger_phys_footprint_peak > 0) {
        peak = (uint64_t)info.ledger_phys_footprint_peak;
    }
    return (DrugIPCMemory){info.phys_footprint, peak};
#else
    return (DrugIPCMemory){0, 0};
#endif
}
*/
import "C"

import (
	"bufio"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"runtime"
	"runtime/metrics"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/xtls/xray-core/proxy/tun"
)

const (
	ipcVirtualIP = "198.18.0.10"
	ipcMaxReqLen = 2048
)

var (
	ipcSlots           = make(chan struct{}, 4)
	ipcMu              sync.Mutex
	ipcPort            atomic.Uint32
	ipcToken           atomic.Pointer[string]
	ipcListener        net.Listener
	ipcSent            atomic.Uint64
	ipcRecv            atomic.Uint64
	ipcHighMem         atomic.Uint64
	ipcLastBeat        atomic.Int64
	ipcLogCutoffMillis atomic.Int64
)

type ipcStatsPayload struct {
	Sent       uint64          `json:"sent"`
	Received   uint64          `json:"received"`
	Mem        uint64          `json:"mem"`
	High       uint64          `json:"high"`
	Peak       uint64          `json:"peak"`
	Heap       uint64          `json:"heap"`
	Inuse      uint64          `json:"inuse"`
	Goroutines int             `json:"goroutines"`
	TCP        int             `json:"tcp"`
	UDP        int             `json:"udp"`
	DW         uint64          `json:"dw"`
	Verbose    bool            `json:"verbose"`
	Perf       *ipcPerformance `json:"perf,omitempty"`
}

// Only detailed responses include these counters. GC metrics are cumulative
// for the Go process; packet and trim counters belong to the running tunnel.
type ipcPerformance struct {
	ManagedBytes uint64 `json:"managedBytes"`
	LimitBytes   uint64 `json:"limitBytes"`
	LiveBytes    uint64 `json:"liveBytes"`
	AllocBytes   uint64 `json:"allocBytes"`
	GCCycles     uint64 `json:"gcCycles"`
	GCCPUMs      uint64 `json:"gcCpuMs"`
	GoalBytes    uint64 `json:"goalBytes"`
	FreeBytes    uint64 `json:"freeBytes"`
	GCForced     uint64 `json:"gcForced"`
	GCAssistMs   uint64 `json:"gcAssistMs"`
	Trims        uint64 `json:"trims"`
	TrimUs       uint64 `json:"trimUs"`
	InFull       uint64 `json:"inFull"`
	OutFull      uint64 `json:"outFull"`
	ShortDrop    uint64 `json:"shortDrop"`
	TCPTimeouts  uint64 `json:"tcpTimeouts"`
	LastInMs     int64  `json:"lastInMs,omitempty"`
	LastOutMs    int64  `json:"lastOutMs,omitempty"`
	LastShortMs  int64  `json:"lastShortMs,omitempty"`
	LastRtoMs    int64  `json:"lastRtoMs,omitempty"`
	LastTrimMs   int64  `json:"lastTrimMs,omitempty"`
}

// Keep the cutoff in the provider as well. The host can restart after a
// successful log clear while this port and its cumulative counters survive.
func markPerformanceLogCleared() {
	ipcLogCutoffMillis.Store(time.Now().UnixMilli())
}

func (p *ipcPerformance) filterClearedEvents(cutoff int64) {
	for _, field := range []*int64{&p.LastInMs, &p.LastOutMs, &p.LastShortMs, &p.LastRtoMs, &p.LastTrimMs} {
		if *field <= cutoff {
			*field = 0
		}
	}
}

func readProcessMemory() (current, high, peak uint64) {
	m := C.drugReadTaskMemory()
	current = uint64(m.current)
	peak = uint64(m.peak)
	best := current
	if peak > best {
		best = peak
	}
	for {
		old := ipcHighMem.Load()
		if best <= old {
			high = old
			break
		}
		if ipcHighMem.CompareAndSwap(old, best) {
			high = best
			break
		}
	}
	return current, high, peak
}

func resetIPCStats() {
	ipcSent.Store(0)
	ipcRecv.Store(0)
	ipcLogCutoffMillis.Store(0)
	ipcHighMem.Store(0)
	ipcLastBeat.Store(time.Now().Unix())
	readProcessMemory()
}

func readGoHeapMetrics() (heapAlloc, heapInuse uint64) {
	return readGoMetrics(nil)
}

// Sample gauges together. Avoid ReadMemStats and leave traffic-only IPC untouched.
func readGoMetrics(perf *ipcPerformance) (heapAlloc, heapInuse uint64) {
	samples := [...]metrics.Sample{
		{Name: "/memory/classes/heap/objects:bytes"},
		{Name: "/memory/classes/heap/unused:bytes"},
		{Name: "/memory/classes/total:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
		{Name: "/gc/gomemlimit:bytes"},
		{Name: "/gc/cycles/total:gc-cycles"},
		{Name: "/gc/heap/live:bytes"},
		{Name: "/gc/heap/allocs:bytes"},
		{Name: "/cpu/classes/gc/total:cpu-seconds"},
		{Name: "/gc/heap/goal:bytes"},
		{Name: "/memory/classes/heap/free:bytes"},
		{Name: "/gc/cycles/forced:gc-cycles"},
		{Name: "/cpu/classes/gc/mark/assist:cpu-seconds"},
	}
	if perf == nil {
		metrics.Read(samples[:2])
	} else {
		metrics.Read(samples[:])
	}
	if samples[0].Value.Kind() == metrics.KindUint64 {
		heapAlloc = samples[0].Value.Uint64()
	}
	heapInuse = heapAlloc
	if samples[1].Value.Kind() == metrics.KindUint64 {
		heapInuse += samples[1].Value.Uint64()
	}
	if perf == nil || samples[8].Value.Kind() != metrics.KindFloat64 {
		return heapAlloc, heapInuse
	}
	for _, sample := range samples[2:8] {
		if sample.Value.Kind() != metrics.KindUint64 {
			return heapAlloc, heapInuse
		}
	}
	total, released := samples[2].Value.Uint64(), samples[3].Value.Uint64()
	if total > released {
		perf.ManagedBytes = total - released
	}
	perf.LimitBytes = samples[4].Value.Uint64()
	perf.GCCycles = samples[5].Value.Uint64()
	perf.LiveBytes = samples[6].Value.Uint64()
	perf.AllocBytes = samples[7].Value.Uint64()
	perf.GCCPUMs = uint64(samples[8].Value.Float64() * 1000)
	if samples[9].Value.Kind() == metrics.KindUint64 && samples[10].Value.Kind() == metrics.KindUint64 &&
		samples[11].Value.Kind() == metrics.KindUint64 && samples[12].Value.Kind() == metrics.KindFloat64 {
		perf.GoalBytes = samples[9].Value.Uint64()
		perf.FreeBytes = samples[10].Value.Uint64()
		perf.GCForced = samples[11].Value.Uint64()
		perf.GCAssistMs = uint64(samples[12].Value.Float64() * 1000)
	}
	return heapAlloc, heapInuse
}

func recordMemoryHeartbeat(force bool) {
	now := time.Now().Unix()
	prev := ipcLastBeat.Load()
	if !force && now-prev < 60 {
		return
	}
	if !force && !ipcLastBeat.CompareAndSwap(prev, now) {
		return
	}
	if force {
		ipcLastBeat.Store(now)
	}
	cur, high, peak := readProcessMemory()
	heapAlloc, heapInuse := readGoHeapMetrics()
	tcpN, udpN := tun.FlowCounts()
	dw := darkWakeCount.Load()
	appendDiag(fmt.Sprintf("mem phys=%.1fM peak=%.1fM high=%.1fM heap=%.1fM inuse=%.1fM g=%d tcp=%d udp=%d dw=%d",
		float64(cur)/1e6, float64(peak)/1e6, float64(high)/1e6,
		float64(heapAlloc)/1048576, float64(heapInuse)/1048576, runtime.NumGoroutine(), tcpN, udpN, dw))
}

func startIPCServers() {
	port := ipcPort.Load()
	tok := ipcToken.Load()
	if port == 0 || tok == nil || *tok == "" {
		return
	}
	// Register in-band TUN handler for 198.18.0.10:<port> (always reachable when Xray TUN is up).
	tun.SetMobileIPC(ipcVirtualIP, uint16(port), func(c net.Conn) {
		select {
		case ipcSlots <- struct{}{}:
			defer func() { <-ipcSlots }()
			serveTUNIPCConn(c, 2*time.Second)
		default:
			_ = c.Close()
		}
	})

	// Also start localhost listener for WireGuard/AmneziaWG and secondary fallback.
	ipcMu.Lock()
	defer ipcMu.Unlock()
	if ipcListener != nil {
		_ = ipcListener.Close()
		ipcListener = nil
	}
	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		appendDiag("ipc loopback unavailable: " + err.Error())
		return
	}
	ipcListener = ln
	go func(l net.Listener) {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			select {
			case ipcSlots <- struct{}{}:
				go func() { defer func() { <-ipcSlots }(); serveIPCConn(conn) }()
			default:
				_ = conn.Close()
			}
		}
	}(ln)
}

func stopIPCServers() {
	ipcToken.Store(nil)
	tun.ClearMobileIPC()
	ipcMu.Lock()
	ln := ipcListener
	ipcListener = nil
	ipcMu.Unlock()
	if ln != nil {
		_ = ln.Close()
	}
}

func ipcMAC(key, input string) string {
	mac := hmac.New(sha256.New, []byte(key))
	mac.Write([]byte(input))
	return hex.EncodeToString(mac.Sum(nil))
}

// The lightweight TUN TCP connection accepts SetDeadline but does not enforce
// it. Release the shared IPC slot even if an in-band client stops mid-request.
func serveTUNIPCConn(conn net.Conn, timeout time.Duration) {
	timer := time.AfterFunc(timeout, func() { _ = conn.Close() })
	defer timer.Stop()
	serveIPCConn(conn)
}

func serveIPCConn(conn net.Conn) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(2 * time.Second))

	tokPtr := ipcToken.Load()
	if tokPtr == nil || *tokPtr == "" {
		return
	}
	expectedToken := *tokPtr

	br := bufio.NewReaderSize(io.LimitReader(conn, ipcMaxReqLen), ipcMaxReqLen)
	reqLine, err := br.ReadString('\n')
	if err != nil || len(reqLine) > ipcMaxReqLen {
		return
	}
	parts := strings.Fields(strings.TrimSpace(reqLine))
	if len(parts) < 2 || parts[0] != "GET" {
		writeHTTPResponse(conn, "405 Method Not Allowed", "text/plain", []byte("method not allowed"), "")
		return
	}
	target := parts[1]

	var providedToken string
	readBytes := len(reqLine)
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return
		}
		readBytes += len(line)
		if readBytes > ipcMaxReqLen {
			return
		}
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			break
		}
		if k, v, ok := strings.Cut(trimmed, ":"); ok && strings.EqualFold(strings.TrimSpace(k), "X-Token") {
			providedToken = strings.TrimSpace(v)
		}
	}

	stamp, signature, _ := strings.Cut(providedToken, ".")
	timestamp, err := strconv.ParseInt(stamp, 10, 64)
	now := time.Now().Unix()
	if err != nil || timestamp < now-3 || timestamp > now+3 || ipcToken.Load() != tokPtr ||
		!hmac.Equal([]byte(signature), []byte(ipcMAC(expectedToken, stamp+" "+target))) {
		writeHTTPResponse(conn, "403 Forbidden", "text/plain", []byte("forbidden"), "")
		return
	}

	reply := func(contentType string, body []byte) {
		mac := hmac.New(sha256.New, []byte(expectedToken))
		mac.Write([]byte("reply " + providedToken + " "))
		mac.Write(body)
		writeHTTPResponse(conn, "200 OK", contentType, body, hex.EncodeToString(mac.Sum(nil)))
	}
	path, query, _ := strings.Cut(target, "?")
	switch path {
	case "/history":
		key, arg, _ := strings.Cut(query, "=")
		var page []byte
		switch key {
		case "before":
			page = historyReply('r', arg)
		case "clearTo":
			page = historyReply('c', arg)
		}
		if len(page) == 0 {
			writeHTTPResponse(conn, "503 Service Unavailable", "text/plain", []byte("unavailable"), "")
			return
		}
		reply("text/plain", page)
	case "/ping":
		reply("text/plain", []byte("ok"))
	case "/stats":
		var body []byte
		if query == "traffic=1" {
			cur, high, peak := readProcessMemory()
			body, _ = json.Marshal([5]uint64{ipcSent.Load(), ipcRecv.Load(), cur, high, peak})
		} else {
			body, _ = json.Marshal(coreStats())
		}
		reply("application/json", body)
	case "/logs":
		if query != "" {
			for pair := range strings.SplitSeq(query, "&") {
				switch pair {
				case "clear=1":
					markPerformanceLogCleared()
					clearDiag()
					clearTunnelEvents()
					clearLastError()
				case "verbose=1":
					setCoreVerbose(true)
				case "verbose=0":
					setCoreVerbose(false)
				}
			}
		}
		lines := combinedDiagnosticLines()
		body, _ := json.Marshal(lines)
		reply("application/json", body)
	case "/loglevel":
		if strings.Contains(query, "verbose=1") {
			setCoreVerbose(true)
		} else if strings.Contains(query, "verbose=0") {
			setCoreVerbose(false)
		}
		body := []byte(`{"verbose":` + strconv.FormatBool(isCoreVerbose()) + `}`)
		reply("application/json", body)
	default:
		writeHTTPResponse(conn, "404 Not Found", "text/plain", []byte("not found"), "")
	}
}

func writeHTTPResponse(conn net.Conn, status, contentType string, body []byte, signature string) {
	auth := ""
	if signature != "" {
		auth = "X-MAC: " + signature + "\r\n"
	}
	header := fmt.Sprintf("HTTP/1.1 %s\r\n%sContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
		status, auth, contentType, len(body))
	_, _ = conn.Write([]byte(header))
	if len(body) > 0 {
		_, _ = conn.Write(body)
	}
}

//export DrugSetIPC
func DrugSetIPC(port C.int, token *C.char) {
	if port <= 0 || port > 65535 || token == nil {
		ipcPort.Store(0)
		ipcToken.Store(nil)
		return
	}
	s := strings.TrimSpace(C.GoString(token))
	if len(s) < 16 || len(s) > 128 {
		ipcPort.Store(0)
		ipcToken.Store(nil)
		return
	}
	ipcPort.Store(uint32(port))
	ipcToken.Store(&s)
}

//export DrugSetLogLevel
func DrugSetLogLevel(verbose C.int) {
	setCoreVerbose(verbose != 0)
}

//export DrugAppendTunnelEvent
func DrugAppendTunnelEvent(line *C.char) {
	if line == nil {
		return
	}
	appendTunnelEvent(C.GoString(line))
}

//export DrugRecordMemoryBeat
func DrugRecordMemoryBeat(force C.int) {
	recordMemoryHeartbeat(force != 0)
}

func coreStats() ipcStatsPayload {
	cur, high, peak := readProcessMemory()
	var perf ipcPerformance
	heapAlloc, heapInuse := readGoMetrics(&perf)
	tcpN, udpN := tun.FlowCounts()
	stats := ipcStatsPayload{
		Sent:       ipcSent.Load(),
		Received:   ipcRecv.Load(),
		Mem:        cur,
		High:       high,
		Peak:       peak,
		Heap:       heapAlloc,
		Inuse:      heapInuse,
		Goroutines: runtime.NumGoroutine(),
		TCP:        tcpN,
		UDP:        udpN,
		DW:         darkWakeCount.Load(),
		Verbose:    isCoreVerbose(),
	}
	if port := tun.Active.Load(); port != nil && perf.ManagedBytes != 0 {
		perf.InFull, perf.OutFull, perf.ShortDrop = port.QueueDrops()
		perf.TCPTimeouts = port.TCPTimeouts()
		perf.Trims = pressureTrimCount.Load()
		perf.TrimUs = pressureTrimNanos.Load() / 1000
		perf.LastInMs, perf.LastOutMs, perf.LastShortMs, perf.LastRtoMs = port.LastLossMillis()
		perf.LastTrimMs = pressureLastTrimMillis.Load()
		perf.filterClearedEvents(ipcLogCutoffMillis.Load())
		stats.Perf = &perf
	}
	return stats
}

//export DrugReadCoreStatsJSON
func DrugReadCoreStatsJSON(buf unsafe.Pointer, capBytes C.int, sent, received C.uint64_t) C.int {
	if buf == nil || capBytes <= 0 {
		return 0
	}
	stats := coreStats()
	stats.Sent, stats.Received = uint64(sent), uint64(received)
	body, err := json.Marshal(stats)
	if err != nil || len(body) > int(capBytes) {
		return 0
	}
	dst := unsafe.Slice((*byte)(buf), int(capBytes))
	return C.int(copy(dst, body))
}
