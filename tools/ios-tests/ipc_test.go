package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/xtls/xray-core/common/mobileevents"
	"github.com/xtls/xray-core/proxy/tun"
)

func TestMobilePerformanceStats(t *testing.T) {
	oldCutoff := ipcLogCutoffMillis.Swap(0)
	defer ipcLogCutoffMillis.Store(oldCutoff)
	if coreStats().Perf != nil {
		t.Fatal("inactive port must not claim packet counters")
	}
	raw, err := tun.NewTun(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	port := raw.(*tun.PacketPort)
	// One beyond the 192 normal + 16 short output slots; input depth is 128.
	const packets = 209
	for range packets {
		_ = port.FeedPacket([]byte{1})
		_ = port.WritePacket(nil, []byte{2})
	}
	stats := coreStats()
	perf := stats.Perf
	if perf == nil || perf.ManagedBytes < stats.Heap || perf.LimitBytes == 0 || perf.AllocBytes == 0 {
		t.Fatalf("missing runtime gauges: %+v", perf)
	}
	if perf.GoalBytes == 0 || perf.FreeBytes > perf.ManagedBytes || perf.GCForced > perf.GCCycles || perf.GCAssistMs > perf.GCCPUMs {
		t.Fatalf("invalid pacing metrics: %+v", perf)
	}
	in, out, short := port.QueueDrops()
	if in != packets-128 || out != 1 || short != 1 || perf.InFull != in || perf.OutFull != out ||
		perf.ShortDrop != short || perf.TCPTimeouts != port.TCPTimeouts() {
		t.Fatalf("missing queue counters: %+v", perf)
	}
	if perf.LastInMs <= 0 || perf.LastOutMs <= 0 || perf.LastShortMs <= 0 || perf.LastRtoMs != 0 {
		t.Fatalf("unexpected loss times: %+v", perf)
	}
	markPerformanceLogCleared()
	cleared := coreStats().Perf
	if cleared == nil || cleared.LastInMs != 0 || cleared.LastOutMs != 0 || cleared.LastShortMs != 0 || cleared.OutFull != out {
		t.Fatalf("clearing must remove event dates but preserve session counters: %+v", cleared)
	}
}

func TestMobilePerformanceCutoff(t *testing.T) {
	perf := ipcPerformance{LastInMs: 99, LastOutMs: 100, LastShortMs: 101, LastRtoMs: 100, LastTrimMs: 102}
	perf.filterClearedEvents(100)
	if perf != (ipcPerformance{LastShortMs: 101, LastTrimMs: 102}) {
		t.Fatalf("invalid filtered times: %+v", perf)
	}
}

func TestMobileDetailedStatsFitXPCBuffer(t *testing.T) {
	const max = ^uint64(0)
	const maxInt = int(^uint(0) >> 1)
	const maxTime = 1<<63 - 1
	stats := ipcStatsPayload{
		Sent: max, Received: max, Mem: max, High: max, Peak: max, Heap: max, Inuse: max,
		Goroutines: maxInt, TCP: maxInt, UDP: maxInt, DW: max,
		Perf: &ipcPerformance{
			ManagedBytes: max, LimitBytes: max, LiveBytes: max, AllocBytes: max, GCCycles: max, GCCPUMs: max, Trims: max,
			TrimUs: max, InFull: max, OutFull: max, ShortDrop: max, TCPTimeouts: max,
			GoalBytes: max, FreeBytes: max, GCForced: max, GCAssistMs: max,
			LastInMs: maxTime, LastOutMs: maxTime, LastShortMs: maxTime, LastRtoMs: maxTime, LastTrimMs: maxTime,
		},
	}
	body, err := json.Marshal(stats)
	if err != nil || len(body) > 1024 {
		t.Fatalf("detailed stats %d bytes, XPC buffer 1024: %v", len(body), err)
	}
	t.Logf("max stats %d bytes", len(body))
}

// Exercise the fallback independently of NetworkExtension and of the device VPN.
func TestMobileDiagnostics(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().String()
	ipcPort.Store(uint32(l.Addr().(*net.TCPAddr).Port))
	l.Close()
	token := "test-only-session"
	ipcToken.Store(&token)
	startIPCServers()
	defer stopIPCServers()
	request := func(path, key string, age int64) string {
		c, e := net.DialTimeout("tcp4", addr, time.Second)
		if e != nil {
			t.Fatal(e)
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(3 * time.Second))
		ts := fmt.Sprint(time.Now().Unix() - age)
		fmt.Fprintf(c, "GET %s HTTP/1.1\r\nX-Token: %s.%s\r\n\r\n", path, ts, ipcMAC(key, ts+" "+path))
		body, e := io.ReadAll(c)
		if e != nil {
			t.Fatal(e)
		}
		header, payload, _ := strings.Cut(string(body), "\r\n\r\n")
		if strings.Contains(header, "200 OK") {
			proof := ts + "." + ipcMAC(key, ts+" "+path)
			if !strings.Contains(header, "X-MAC: "+ipcMAC(key, "reply "+proof+" "+payload)) {
				t.Fatal("incorrect response signature")
			}
		}
		return string(body)
	}
	if !strings.Contains(request("/logs", "wrong", 0), "403") || !strings.Contains(request("/logs", token, 10), "403") {
		t.Fatal("invalid authentication accepted")
	}
	_, fast, _ := strings.Cut(request("/stats?traffic=1", token, 0), "\r\n\r\n")
	var traffic []uint64
	if json.Unmarshal([]byte(fast), &traffic) != nil || len(traffic) != 5 {
		t.Fatal("invalid lightweight traffic counters")
	}
	stats := request("/stats", token, 0)
	if !strings.Contains(stats, `"heap":`) || !strings.Contains(stats, `"dw":`) {
		t.Fatal("missing stats")
	}
	if !strings.Contains(request("/loglevel?verbose=1", token, 0), `"verbose":true`) {
		t.Fatal("cannot enable info")
	}
	defer setCoreVerbose(false)
	for i := 0; i <= diagRingCap; i++ {
		appendDiag(fmt.Sprintf("test-line-%03d", i))
	}
	logs := request("/logs", token, 0)
	if !strings.Contains(logs, "test-line-200") || strings.Contains(logs, "test-line-000") {
		t.Fatal("invalid ring")
	}
	if !strings.HasSuffix(request("/logs?clear=1", token, 0), "[]") {
		t.Fatal("logs not cleared")
	}
	var checkpointOK atomic.Bool
	a := &eventArchive{queue: make(chan archiveCommand, 32), pruneCheckpoints: func(ms uint64) bool {
		return checkpointOK.Load()
	}}
	previous := archive.Swap(a)
	defer archive.Store(previous)
	go a.run(t.TempDir())
	defer a.request('x', 0)
	appendDiag("DNS failed to query private.example.invalid")
	mobileevents.DNS.End(mobileevents.DNS.Start(), 2)
	mobileevents.Headers.End(mobileevents.Headers.Start().Add(-time.Second), 200)
	mobileevents.H2(mobileevents.Rotate, 7, 3, 1, 16384, 3700)
	mobileevents.H2(mobileevents.Probe, 8, 1, 0, 16384, 2000)
	mobileevents.H2(mobileevents.ProbeACK, 8, 1, 0, 16384, 120)
	mobileevents.H2(mobileevents.Expire, 8, 1, 0, 16384, 10000)
	if !strings.Contains(request("/history?before=0", "wrong", 0), "403") {
		t.Fatal("history did not require a valid session")
	}
	history := request("/history?before=0", token, 0)
	if strings.Contains(history, "private.example.invalid") || !strings.Contains(history, "core failed to query") ||
		!strings.Contains(history, "stage=dns elapsedMs=") || !strings.Contains(history, "stage=xhttp.headers elapsedMs=") ||
		!strings.Contains(history, "h2 event=rotate socket=7 pending=3 unread=1 frameBytes=16384 elapsedMs=3700") ||
		!strings.Contains(history, "h2 event=probe socket=8 ") || !strings.Contains(history, "h2 event=probeAck socket=8 ") ||
		!strings.Contains(history, "h2 event=expire socket=8 ") {
		t.Fatal("missing or unsafe history events")
	}
	clearTo := fmt.Sprintf("/history?clearTo=%d", time.Now().UnixMilli())
	if !strings.Contains(request(clearTo, token, 0), "503") {
		t.Fatal("premature clear confirmation")
	}
	checkpointOK.Store(true)
	if !strings.HasSuffix(request(clearTo, token, 0), "ok") ||
		!strings.HasSuffix(request("/history?before=0", token, 0), "\r\n\r\n0\n") {
		t.Fatal("history not cleared")
	}
}
