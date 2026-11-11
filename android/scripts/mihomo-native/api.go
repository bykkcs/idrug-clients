// Android binding for pinned Mihomo. GPL-3.0, like the upstream core.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/common/idrugpath"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/fakeip"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type SocketController interface{ ProtectFd(fd int) bool }
type controllerHolder struct{ controller SocketController }

var controller atomic.Pointer[controllerHolder]
var lifecycle sync.Mutex
var active bool
var networkPaused atomic.Bool
var physicalNetworkRequested atomic.Bool
var physicalStateMu sync.Mutex

// Android/app DNS caches outlive a core configuration. Keep at most the current
// IPv4/IPv6 pools for reverse lookup, even when subsequent DNS uses real answers.
var retainedFakeIP struct {
	home   string
	v4, v6 *fakeip.Pool
}

func retainFakeIP(parsed *config.Config, home string) error {
	if retainedFakeIP.home != home {
		retainedFakeIP = struct {
			home   string
			v4, v6 *fakeip.Pool
		}{home: home}
	}
	for _, entry := range []struct {
		next     **fakeip.Pool
		retained **fakeip.Pool
	}{
		{&parsed.DNS.FakeIPPool, &retainedFakeIP.v4}, {&parsed.DNS.FakeIPPool6, &retainedFakeIP.v6},
	} {
		if *entry.next != nil && *entry.retained != nil && (*entry.next).IPNet() != (*entry.retained).IPNet() {
			return errors.New("cannot replace a FakeIP range while Android may retain its addresses")
		}
		if *entry.retained != nil {
			*entry.next = *entry.retained
		} else if *entry.next != nil {
			*entry.retained = *entry.next
		}
	}
	return nil
}

func main() {}

func init() {
	physicalNetworkRequested.Store(true)
	// Install once: swapping the holder is atomic, unlike mutating a live hook.
	dialer.DefaultSocketHook = func(network, address string, conn syscall.RawConn) error {
		host, _, _ := net.SplitHostPort(address)
		if ip, err := netip.ParseAddr(host); err == nil && ip.IsLoopback() {
			return nil
		}
		owner := controller.Load()
		if owner == nil || owner.controller == nil {
			return errors.New("physical network owner absent")
		}
		protected := false
		if err := conn.Control(func(fd uintptr) { protected = owner.controller.ProtectFd(int(fd)) }); err != nil {
			return err
		}
		if !protected {
			return errors.New("outbound socket protection failed")
		}
		return nil
	}
}

func Validate(raw string) error {
	if len(raw) > 8*1024*1024 {
		return errors.New("configuration exceeds limit")
	}
	_, err := config.Parse([]byte(raw))
	return err
}

func Start(raw, home string, sockets SocketController) error {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if sockets == nil || home == "" {
		return errors.New("Android platform unavailable")
	}
	if len(raw) > 8*1024*1024 {
		return errors.New("configuration exceeds limit")
	}
	if err := os.MkdirAll(home, 0700); err != nil {
		return err
	}
	C.SetHomeDir(home)
	parsed, err := config.Parse([]byte(raw))
	if err != nil {
		return err
	}
	if err := retainFakeIP(parsed, home); err != nil {
		return err
	}
	controller.Store(&controllerHolder{sockets})
	dialer.ResumeAndroidNetwork()
	setNetworkPaused(false)
	executor.ApplyConfig(parsed, true)
	active = true
	return nil
}

func Stop() error {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if !active {
		return nil
	}
	tunnel.OnSuspend()
	setNetworkPaused(true)
	dialer.SuspendAndroidNetwork()
	statistic.DefaultManager.Range(func(connection statistic.Tracker) bool { _ = connection.Close(); return true })
	executor.Shutdown() // Persists fake-IP mappings before disabling DNS/listeners.
	empty, err := config.Parse([]byte(`{"mode":"rule","log-level":"silent","allow-lan":false,"rules":["MATCH,REJECT"],"dns":{"enable":false},"profile":{"store-selected":false,"store-fake-ip":false}}`))
	if err != nil {
		return err
	}
	executor.ApplyConfig(empty, true)
	tunnel.OnSuspend()
	active = false
	controller.Store(nil)
	return nil
}

func Downloaded() int64 { _, down := statistic.DefaultManager.Total(); return down }
func Uploaded() int64   { up, _ := statistic.DefaultManager.Total(); return up }
func Version() string   { return "1.19.32" }

// Probes only the supplied proxy, with no DIRECT fallback or Android TUN.
// The caller owns a separate probe process and has installed a physical-network hook.
func Probe(rawProxy, caPEM string) int64 {
	if len(rawProxy) > 1024*1024 || len(caPEM) > 1024*1024 {
		return -1
	}
	var mapping map[string]any
	if json.Unmarshal([]byte(rawProxy), &mapping) != nil {
		return -1
	}
	proxy, err := adapter.ParseProxy(mapping)
	if err != nil {
		return -1
	}
	defer proxy.Close()
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM([]byte(caPEM)) {
		return -1
	}
	transport := &http.Transport{DisableKeepAlives: true, TLSClientConfig: &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}}
	transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(address)
		if err != nil {
			return nil, err
		}
		p, err := strconv.ParseUint(port, 10, 16)
		if err != nil {
			return nil, err
		}
		metadata := &C.Metadata{NetWork: C.TCP, Host: host, DstPort: uint16(p)}
		if ip, err := netip.ParseAddr(host); err == nil {
			metadata.DstIP = ip
			metadata.Host = ""
		}
		return proxy.DialContext(ctx, metadata)
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 4 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
	target, _ := url.Parse("https://www.gstatic.com/generate_204")
	started := time.Now()
	response, err := client.Get(target.String())
	if err != nil {
		return -1
	}
	defer response.Body.Close()
	body, err := io.ReadAll(io.LimitReader(response.Body, 1024))
	if err != nil || response.StatusCode != 204 || len(body) != 0 {
		return -1
	}
	return max(1, time.Since(started).Milliseconds())
}

// Pause is completed before Kotlin changes the selected Android Network. The
// pending-dial barrier guarantees no old protect/bind callback can observe it.
func PauseNetwork() error {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if !active {
		return errors.New("Mihomo runtime is unavailable")
	}
	setNetworkPaused(true)
	tunnel.OnSuspend()
	dialer.SuspendAndroidNetwork()
	statistic.DefaultManager.Range(func(connection statistic.Tracker) bool { _ = connection.Close(); return true })
	resetNetworkDNS()
	return nil
}

func ResumeNetwork() error {
	lifecycle.Lock()
	defer lifecycle.Unlock()
	if !active || controller.Load() == nil {
		return errors.New("Mihomo runtime is unavailable")
	}
	// DNS teardown completed while physical dials were paused. Never schedule
	// asynchronous reset work that could close a fresh generation's sockets.
	dialer.ResumeAndroidNetwork()
	tunnel.OnRunning()
	setNetworkPaused(false)
	return nil
}

func PhysicalNetworkAvailable(available bool) {
	physicalStateMu.Lock()
	defer physicalStateMu.Unlock()
	physicalNetworkRequested.Store(available)
	idrugpath.Physical.Set(available && !networkPaused.Load())
}

// Serialize callback-driven availability with native pause/resume. Otherwise a
// stale true loaded by Resume can overwrite a newer Android offline callback.
func setNetworkPaused(paused bool) {
	physicalStateMu.Lock()
	defer physicalStateMu.Unlock()
	networkPaused.Store(paused)
	idrugpath.Physical.Set(!paused && physicalNetworkRequested.Load())
}

// Same forward-cache invalidation principle as FlClash resetNetwork; our pinned
// core exposes Resolvers rather than dns.ClearAll. Reverse/FakeIP mapping is
// deliberately retained, since apps can still hold those synthetic addresses.
func resetNetworkDNS() {
	for _, r := range []resolver.Resolver{resolver.DefaultResolver, resolver.SystemResolver} {
		if r != nil {
			r.ResetConnection()
			r.ClearCache()
		}
	}
}
