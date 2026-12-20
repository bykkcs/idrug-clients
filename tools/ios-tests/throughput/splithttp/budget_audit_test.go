package splithttp

import (
	"context"
	"io"
	"net"
	"net/http"
	"os"
	"runtime"
	"runtime/debug"
	"runtime/metrics"
	"strconv"
	"syscall"
	"testing"
	"time"

	"github.com/xtls/xray-core/common/mobilebudget"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"golang.org/x/net/http2"
)

func auditCPU() int64 {
	var u syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &u); err != nil {
		panic(err)
	}
	return u.Utime.Nano() + u.Stime.Nano()
}

func auditGC() float64 {
	s := []metrics.Sample{{Name: "/cpu/classes/gc/total:cpu-seconds"}}
	metrics.Read(s)
	return s[0].Value.Float64()
}

// No sockets: no external sources and no bandwidth limit. Each trial runs
// in a fresh process. Synthetic reachable memory is not a measured live set.
func TestAuditBudget(t *testing.T) {
	limit, err := strconv.Atoi(os.Getenv("AUDIT_MB"))
	adaptive := os.Getenv("AUDIT_MB") == "adaptive"
	if adaptive {
		limit, err = 10, nil
	}
	if err != nil || limit < 1 {
		t.Skip("Set AUDIT_MB")
	}
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	defer debug.SetGCPercent(debug.SetGCPercent(60))
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(int64(limit) << 20))
	c := createHTTPClient(xnet.TCPDestination(xnet.LocalHostIP, 443), &internet.MemoryStreamConfig{SecuritySettings: &reality.Config{}, ProtocolSettings: &Config{}}).(*DefaultDialerClient)
	tr := c.client.Transport.(*http.Transport)
	defer c.Close()
	payload := make([]byte, 128<<10)
	tr.DialTLSContext = func(context.Context, string, string) (net.Conn, error) {
		client, server := net.Pipe()
		go new(http2.Server).ServeConn(server, &http2.ServeConnOpts{Handler: http.HandlerFunc(func(rw http.ResponseWriter, r *http.Request) { rw.Write(payload) })})
		return mobileH2Conn{Conn: client}, nil
	}
	get := func() {
		resp, err := c.client.Get("https://local.invalid/")
		if err != nil {
			t.Fatal(err)
		}
		count, err := io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		if err != nil || count != int64(len(payload)) || resp.ProtoMajor != 2 {
			t.Fatal("transfer failed")
		}
	}
	get()
	var m0, m1 runtime.MemStats
	debug.FreeOSMemory()
	runtime.ReadMemStats(&m0)
	target := 8930000
	if value := os.Getenv("AUDIT_HEAP_BYTES"); value != "" {
		target, err = strconv.Atoi(value)
		if err != nil || target < 1 || target > 32_000_000 {
			t.Fatal("AUDIT_HEAP_BYTES must be between 1 and 32000000")
		}
	}
	filler := make([]byte, max(0, target-int(m0.HeapAlloc)))
	for j := 0; j < len(filler); j += 4096 {
		filler[j] = 1
	}
	debug.FreeOSMemory()
	runtime.ReadMemStats(&m0)
	// Simulate one control-queue sample before the short burst. Use the
	// observed process footprints only as inputs to the production rule.
	if adaptive {
		footprint := uint64(19_480_000)
		if target > 10_000_000 {
			footprint = 25_330_000
		}
		debug.SetMemoryLimit(mobilebudget.Read().Target(footprint, debug.SetMemoryLimit(-1), false))
	}
	cpu0 := auditCPU()
	gc0 := auditGC()
	start := time.Now()
	for range 256 {
		get()
	}
	elapsed := time.Since(start)
	cpu := auditCPU() - cpu0
	gc := auditGC() - gc0
	runtime.ReadMemStats(&m1)
	runtime.KeepAlive(filler)
	t.Logf("limit=%s budget=%d heap=%d managed=%d endManaged=%d allocated=%d gc=%d cpuMs=%.2f gcMs=%.2f wallMs=%.2f", os.Getenv("AUDIT_MB"), debug.SetMemoryLimit(-1), m0.HeapAlloc, m0.Sys-m0.HeapReleased, m1.Sys-m1.HeapReleased, m1.TotalAlloc-m0.TotalAlloc, m1.NumGC-m0.NumGC, float64(cpu)/1e6, gc*1000, elapsed.Seconds()*1e3)
}
