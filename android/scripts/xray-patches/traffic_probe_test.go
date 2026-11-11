package xray

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"github.com/xtls/xray-core/common"
	"github.com/xtls/xray-core/common/serial"
	"github.com/xtls/xray-core/features/outbound"
	"github.com/xtls/xray-core/transport"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/xtls/xray-core/core"
)

func probeTLS(server *httptest.Server) *tls.Config {
	roots := x509.NewCertPool()
	roots.AddCert(server.Certificate())
	return &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}
}

func TestIDrugTrafficProbeIsolationAndStrictHTTP(t *testing.T) {
	var status atomic.Int32
	status.Store(204)
	var requests atomic.Int32
	web := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		w.Header().Set("Location", "/redirect")
		w.WriteHeader(int(status.Load()))
	}))
	defer web.Close()
	portListener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := portListener.Addr().(*net.TCPAddr).Port
	portListener.Close()
	proxy, err := core.StartInstance("json", []byte(fmt.Sprintf(
		`{"inbounds":[{"listen":"127.0.0.1","port":%d,"protocol":"socks","settings":{"auth":"password","accounts":[{"user":"fixture","pass":"correct"}]}}],"outbounds":[{"protocol":"freedom"}]}`, port)))
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	config := func(password string) string {
		return fmt.Sprintf(`{"outbounds":[{"protocol":"freedom","tag":"unused-direct"},{"protocol":"socks","tag":"proxy","settings":{"servers":[{"address":"127.0.0.1","port":%d,"users":[{"user":"fixture","pass":%q}]}]}}]}`, port, password)
	}
	configs := []string{config("correct"), config("wrong"), `{"outbounds":[{"protocol":"freedom","tag":"unused-direct"},{"protocol":"blackhole","tag":"proxy"}]}`, `{invalid`}
	results := make([]int64, len(configs))
	counts := make([]int, len(configs))
	if err := probeTrafficBatch(configs, web.URL, probeTLS(web), time.Second, func(i int, ms int64) { results[i] = ms; counts[i]++ }); err != nil {
		t.Fatal(err)
	}
	if results[0] < 1 || results[1] != -1 || results[2] != -1 || results[3] != -1 {
		t.Fatalf("bad per-config results: %v", results)
	}
	for _, count := range counts {
		if count != 1 {
			t.Fatal("missing/duplicate result")
		}
	}
	if requests.Load() != 1 {
		t.Fatalf("failed proxy fell back to direct: %d requests", requests.Load())
	}
	for _, code := range []int{200, 302, 403, 503} {
		status.Store(int32(code))
		if err := probeTrafficBatch(configs[:1], web.URL, probeTLS(web), time.Second, func(_ int, ms int64) {
			if ms != -1 {
				t.Errorf("accepted HTTP %d", code)
			}
		}); err != nil {
			t.Fatal(err)
		}
	}
	status.Store(204)
	if err := probeTrafficBatch(configs[:1], web.URL, nil, time.Second, func(_ int, ms int64) {
		if ms != -1 {
			t.Error("accepted untrusted TLS")
		}
	}); err != nil {
		t.Fatal(err)
	}
}

func TestIDrugTrafficProbeStreamsFastResultBeforeSlowTimeout(t *testing.T) {
	fast := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(204) }))
	defer fast.Close()
	release := make(chan struct{})
	slow := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
			w.WriteHeader(204)
		case <-r.Context().Done():
		}
	}))
	defer slow.Close()
	defer close(release)
	config := func(address string) string {
		return fmt.Sprintf(`{"outbounds":[{"tag":"proxy","protocol":"freedom","settings":{"redirect":%q}}]}`, address)
	}
	results := make(chan int, 2)
	done := make(chan error, 1)
	go func() {
		done <- probeTrafficBatch([]string{config(fast.Listener.Addr().String()), config(slow.Listener.Addr().String())},
			"https://example.com/", probeTLS(fast), 800*time.Millisecond,
			func(index int, delay int64) {
				if index == 0 && delay < 1 {
					t.Error("fast request failed")
				}
				if index == 1 && delay != -1 {
					t.Error("slow request did not time out")
				}
				results <- index
			})
	}()
	select {
	case index := <-results:
		if index != 0 {
			t.Fatal("slow result blocked fast result")
		}
		select {
		case <-done:
			t.Fatal("result withheld until whole batch completed")
		default:
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no fast result")
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestIDrugTrafficProbeUsesEightWorkersNotOneCorePerConfig(t *testing.T) {
	var running, maximum, arrivals atomic.Int32
	gate := make(chan struct{})
	web := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		current := running.Add(1)
		defer running.Add(-1)
		for old := maximum.Load(); current > old; old = maximum.Load() {
			if maximum.CompareAndSwap(old, current) {
				break
			}
		}
		if arrivals.Add(1) == 8 {
			close(gate)
		}
		select {
		case <-gate:
			w.WriteHeader(204)
		case <-r.Context().Done():
		}
	}))
	defer web.Close()
	configs := make([]string, 24)
	for i := range configs {
		configs[i] = `{"outbounds":[{"protocol":"freedom","tag":"proxy"}]}`
	}
	var count atomic.Int32
	started := time.Now()
	if err := probeTrafficBatch(configs, web.URL, probeTLS(web), 2*time.Second, func(_ int, ms int64) {
		if ms < 1 {
			t.Error("parallel request failed")
		}
		count.Add(1)
	}); err != nil {
		t.Fatal(err)
	}
	if count.Load() != 24 || maximum.Load() != 8 {
		t.Fatalf("results=%d parallel=%d", count.Load(), maximum.Load())
	}
	t.Logf("24 local HTTPS probes, peak %d workers, elapsed %s", maximum.Load(), time.Since(started))
}

func TestIDrugTrafficProbeRejectsManagedCoreAndOversizedBatch(t *testing.T) {
	if err := RunXray(`{"outbounds":[{"protocol":"freedom"}]}`); err != nil {
		t.Fatal(err)
	}
	defer StopXray()
	if err := probeTrafficBatch([]string{`{}`}, "https://example.com", nil, time.Second, func(int, int64) { t.Error("unexpected result") }); err == nil {
		t.Fatal("managed core overlap accepted")
	}
	if err := probeTrafficBatch(make([]string, 33), "https://example.com", nil, time.Second, func(int, int64) {}); err == nil {
		t.Fatal("oversized batch accepted")
	}
}

type cancellationProbeHandler struct{ entered, done, release chan struct{} }

func (*cancellationProbeHandler) Tag() string                          { return "cancellation-fixture" }
func (*cancellationProbeHandler) Start() error                         { return nil }
func (*cancellationProbeHandler) Close() error                         { return nil }
func (*cancellationProbeHandler) SenderSettings() *serial.TypedMessage { return nil }
func (*cancellationProbeHandler) ProxySettings() *serial.TypedMessage  { return nil }
func (h *cancellationProbeHandler) Dispatch(ctx context.Context, link *transport.Link) {
	close(h.entered)
	select {
	case <-ctx.Done():
	case <-h.release:
	}
	common.Interrupt(link.Reader)
	common.Interrupt(link.Writer)
	close(h.done)
}
func TestIDrugTrafficProbeTimeoutCancelsOutboundWork(t *testing.T) {
	server, err := core.StartInstance("json", []byte(`{"outbounds":[{"protocol":"freedom"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	h := &cancellationProbeHandler{make(chan struct{}), make(chan struct{}), make(chan struct{})}
	defer func() { close(h.release); <-h.done }()
	manager := server.GetFeature(outbound.ManagerType()).(outbound.Manager)
	if err := manager.AddHandler(context.Background(), h); err != nil {
		t.Fatal(err)
	}
	result := probeTraffic(server, h.Tag(), "http://192.0.2.1/", nil, 30*time.Millisecond)
	if result != -1 {
		t.Fatalf("stalled outbound reported success: %d", result)
	}
	<-h.entered
	select {
	case <-h.done:
	case <-time.After(150 * time.Millisecond):
		t.Error("probe returned but outbound work was not canceled")
	}
}
