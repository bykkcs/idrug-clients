package xray

import (
	"io"
	"net"
	"os"
	"runtime"
	"testing"
	"time"

	"github.com/xtls/xray-core/app/dns/fakedns"
	"github.com/xtls/xray-core/features/dns"
)

// Real authenticated SOCKS traffic, persistent FakeDNS and repeated core
// replacement in one process. This is not an Android battery benchmark.
func TestIDrugRecoverySoak(t *testing.T) {
	value := os.Getenv("IDRUG_XRAY_SOAK_DURATION")
	if value == "" {
		t.Skip("set IDRUG_XRAY_SOAK_DURATION for endurance validation")
	}
	duration, err := time.ParseDuration(value)
	if err != nil || duration <= 0 {
		t.Fatal("invalid soak duration")
	}
	fakedns.EnablePersistentFakeDNS()
	target := routingTestListener(t, func(conn net.Conn) { _, _ = io.Copy(conn, conn) })
	reservation, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := reservation.Addr().(*net.TCPAddr).Port
	reservation.Close()
	config := runtimeConfig(t, port, target.Addr().String(), nil)
	if err := RunXray(config); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = StopXray() })
	lookup := coreServer.GetFeature(dns.ClientType()).(dns.Client)
	cached, _, err := lookup.LookupIP("cached.idrug.invalid", dns.IPOption{IPv4Enable: true, IPv6Enable: true, FakeEnable: true})
	if err != nil || len(cached) != 2 {
		t.Fatalf("FakeDNS: %v %v", cached, err)
	}
	type sample struct {
		heap            uint64
		goroutines, fds int
	}
	measure := func() sample {
		runtime.GC()
		var m runtime.MemStats
		runtime.ReadMemStats(&m)
		fds, err := os.ReadDir("/proc/self/fd")
		if err != nil {
			t.Fatal(err)
		}
		return sample{m.HeapAlloc, runtime.NumGoroutine(), len(fds)}
	}
	var baseline sample
	var maxRecovery time.Duration
	start := time.Now()
	for cycle := 0; time.Since(start) < duration || cycle < 100; cycle++ {
		streams := make([]net.Conn, 0, 16)
		for n := 0; n < 16; n++ {
			streams = append(streams, cachedConnection(t, port, cached[n%2]))
		}
		recoveryStart := time.Now()
		if err := StopXray(); err != nil {
			t.Fatal(err)
		}
		for _, conn := range streams {
			conn.SetReadDeadline(time.Now().Add(time.Second))
			_, err := conn.Read(make([]byte, 1))
			conn.Close()
			if err == nil {
				t.Fatal("retired stream stayed usable")
			}
			if e, ok := err.(net.Error); ok && e.Timeout() {
				t.Fatal("old stream waited for timeout")
			}
		}
		if err := RunXray(config); err != nil {
			t.Fatal(err)
		}
		cachedConnection(t, port, cached[cycle%2]).Close()
		elapsed := time.Since(recoveryStart)
		if elapsed > maxRecovery {
			maxRecovery = elapsed
		}
		if cycle == 50 {
			baseline = measure()
		}
		if cycle >= 100 && cycle%100 == 0 {
			current := measure()
			t.Logf("elapsed=%s cycles=%d heap=%d goroutines=%d fds=%d maxRecovery=%s baseline=%+v",
				time.Since(start).Round(time.Second), cycle, current.heap, current.goroutines, current.fds, maxRecovery, baseline)
			if current.heap > baseline.heap+32*1024*1024 || current.goroutines > baseline.goroutines+32 || current.fds > baseline.fds+32 {
				t.Fatalf("resource growth: baseline=%+v current=%+v", baseline, current)
			}
		}
		if cycle >= 100 {
			time.Sleep(time.Second)
		}
	}
	if err := StopXray(); err != nil {
		t.Fatal(err)
	}
	t.Logf("completed elapsed=%s final=%+v maxRecovery=%s", time.Since(start).Round(time.Second), measure(), maxRecovery)
}
