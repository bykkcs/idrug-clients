package xray

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/xtls/xray-core/app/dns/fakedns"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/features/dns"
	"golang.org/x/net/proxy"
)

func runtimeConfig(t *testing.T, port int, target string, mutate func(map[string]any)) string {
	t.Helper()
	var cfg map[string]any
	err := json.Unmarshal([]byte(fmt.Sprintf(`{
      "log":{"loglevel":"none"},
      "dns":{"servers":["fakedns"],"queryStrategy":"UseIP"},
      "fakedns":[{"ipPool":"198.18.0.0/15","poolSize":65535},{"ipPool":"fc00::/96","poolSize":65535}],
      "inbounds":[{"tag":"socks","listen":"127.0.0.1","port":%d,"protocol":"socks","settings":{"udp":true},"sniffing":{"enabled":true,"destOverride":["fakedns"],"metadataOnly":true}}],
      "outbounds":[{"tag":"reject","protocol":"blackhole"},{"tag":"echo","protocol":"freedom","settings":{"redirect":%q},"streamSettings":{"sockopt":{"tcpKeepAliveIdle":300,"tcpKeepAliveInterval":60}}}],
      "routing":{"domainStrategy":"AsIs","rules":[{"type":"field","domain":["full:cached.idrug.invalid"],"outboundTag":"echo"}]}
    }`, port, target)), &cfg)
	if err != nil {
		t.Fatal(err)
	}
	if mutate != nil {
		mutate(cfg)
	}
	settings := cfg["inbounds"].([]any)[0].(map[string]any)["settings"].(map[string]any)
	settings["auth"] = "password"
	settings["accounts"] = []any{map[string]any{"user": routingFixtureUser, "pass": routingFixturePassword}}
	data, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func cachedConnection(t *testing.T, port int, cached net.IP) net.Conn {
	t.Helper()
	dialer, err := proxy.SOCKS5("tcp", fmt.Sprintf("127.0.0.1:%d", port), &proxy.Auth{User: routingFixtureUser, Password: routingFixturePassword}, &net.Dialer{Timeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	conn, err := dialer.Dial("tcp", net.JoinHostPort(cached.String(), "443"))
	if err != nil {
		t.Fatal(err)
	}
	if err := conn.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	payload := []byte("cached-ip retains original domain, no DNS lookup")
	if _, err := conn.Write(payload); err != nil {
		t.Fatal(err)
	}
	response := make([]byte, len(payload))
	if _, err := io.ReadFull(conn, response); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(response, payload) {
		t.Fatal("echo stream differs")
	}
	return conn
}

// Simulate network recovery with live HEV-side SOCKS sessions: retain listener
// port, credentials and cached FakeIP, but require retired streams to fail fast.
func TestIDrugNetworkRecoveryClosesStaleStreamsAndPreservesProxyContract(t *testing.T) {
	fakedns.EnablePersistentFakeDNS()
	target := routingTestListener(t, func(c net.Conn) { _, _ = io.Copy(c, c) })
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
	ips, _, err := lookup.LookupIP("cached.idrug.invalid", dns.IPOption{IPv4Enable: true, FakeEnable: true})
	if err != nil || len(ips) == 0 {
		t.Fatalf("fake DNS: %v %v", ips, err)
	}
	for i := 0; i < 3; i++ {
		old := cachedConnection(t, port, ips[0])
		old.SetDeadline(time.Now().Add(2 * time.Second))
		if err := StopXray(); err != nil {
			t.Fatal(err)
		}
		var one [1]byte
		_, err := old.Read(one[:])
		old.Close()
		if err == nil {
			t.Fatal("retired session stayed usable")
		}
		if timeout, ok := err.(net.Error); ok && timeout.Timeout() {
			t.Fatal("retired session did not fail promptly")
		}
		if err := RunXray(config); err != nil {
			t.Fatal(err)
		}
		cachedConnection(t, port, ips[0]).Close()
	}
}

func TestIDrugCachedFakeDNSAcrossRuntimeGenerations(t *testing.T) {
	fakedns.EnablePersistentFakeDNS()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		for {
			c, err := listener.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	probe, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := probe.Addr().(*net.TCPAddr).Port
	probe.Close()
	initial := runtimeConfig(t, port, listener.Addr().String(), nil)
	if err := RunXray(initial); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = StopXray() })
	lookup := coreServer.GetFeature(dns.ClientType()).(dns.Client)
	cached, _, err := lookup.LookupIP("cached.idrug.invalid", dns.IPOption{IPv4Enable: true, IPv6Enable: true, FakeEnable: true})
	if err != nil || len(cached) != 2 {
		t.Fatalf("DNS resolution: %v %v", cached, err)
	}
	for _, ip := range cached {
		cachedConnection(t, port, ip).Close()
	}
	updates := []struct {
		name   string
		change func(map[string]any)
	}{
		{"routing", func(c map[string]any) { c["routing"].(map[string]any)["domainMatcher"] = "linear" }},
		{"sniffing", func(c map[string]any) {
			s := c["inbounds"].([]any)[0].(map[string]any)["sniffing"].(map[string]any)
			s["destOverride"] = []string{"fakedns", "http", "tls", "quic"}
			s["metadataOnly"] = false
		}},
		{"dns-hijack-off", func(c map[string]any) { c["dns"].(map[string]any)["servers"] = []string{"localhost"} }},
		{"quic-policy", func(c map[string]any) {
			r := c["routing"].(map[string]any)
			r["rules"] = append(r["rules"].([]any), map[string]any{"type": "field", "network": "udp", "port": "443", "outboundTag": "reject"})
		}},
		{"mux", func(c map[string]any) {
			c["outbounds"].([]any)[1].(map[string]any)["mux"] = map[string]any{"enabled": false, "concurrency": 8}
		}},
		{"xudp", func(c map[string]any) {
			c["outbounds"].([]any)[1].(map[string]any)["mux"] = map[string]any{"enabled": false, "xudpConcurrency": 8, "xudpProxyUDP443": "reject"}
		}},
		{"ipv6-off", func(c map[string]any) { c["dns"].(map[string]any)["queryStrategy"] = "UseIPv4" }},
		{"dns-server", func(c map[string]any) { c["dns"].(map[string]any)["servers"] = []string{"127.0.0.1"} }},
		{"network-replacement", nil},
	}
	for repeat := 0; repeat < 2; repeat++ {
		for _, update := range updates {
			t.Run(fmt.Sprintf("%d/%s", repeat, update.name), func(t *testing.T) {
				active := cachedConnection(t, port, cached[0])
				// Mirror Android's HEV quiesce: close accepted packet sessions
				// before replacing the core and admitting the next generation.
				active.Close()
				if err := StopXray(); err != nil {
					t.Fatal(err)
				}
				if _, err := active.Write([]byte("stale generation")); err == nil {
					t.Fatal("closed old generation remained writable")
				}
				cfg := runtimeConfig(t, port, listener.Addr().String(), update.change)
				if err := RunXray(cfg); err != nil {
					t.Fatal(err)
				}
				mapper := coreServer.GetFeature((*dns.FakeDNSEngine)(nil)).(dns.FakeDNSEngine)
				for _, ip := range cached {
					if domain := mapper.GetDomainFromFakeDNS(xnet.IPAddress(ip)); domain != "cached.idrug.invalid" {
						t.Fatalf("wrong cached domain: %q", domain)
					}
					cachedConnection(t, port, ip).Close()
				}
			})
		}
	}
	t.Run("actual-Kotlin-builder-updates", func(t *testing.T) {
		paths, err := filepath.Glob(filepath.Join("..", "..", "..", "generated-xray-configs", "update-*.json"))
		if err != nil {
			t.Fatal(err)
		}
		if len(paths) == 0 {
			t.Skip("run ui JVM tests to export actual builder update fixtures, then rerun this suite")
		}
		for repeat := 0; repeat < 2; repeat++ {
			for _, path := range paths {
				t.Run(fmt.Sprintf("%d/%s", repeat, filepath.Base(path)), func(t *testing.T) {
					data, err := os.ReadFile(path)
					if err != nil {
						t.Fatal(err)
					}
					var config map[string]any
					if err := json.Unmarshal(data, &config); err != nil {
						t.Fatal(err)
					}
					for _, entry := range config["inbounds"].([]any) {
						inbound := entry.(map[string]any)
						if inbound["protocol"] == "socks" {
							inbound["port"] = port
							settings := inbound["settings"].(map[string]any)
							settings["auth"] = "password"
							settings["accounts"] = []any{map[string]any{"user": routingFixtureUser, "pass": routingFixturePassword}}
						}
					}
					config["outbounds"] = append(config["outbounds"].([]any), map[string]any{
						"tag": "test-echo", "protocol": "freedom", "settings": map[string]any{"redirect": listener.Addr().String()},
					})
					routing := config["routing"].(map[string]any)
					rules, _ := routing["rules"].([]any)
					routing["rules"] = append([]any{map[string]any{
						"type": "field", "domain": []string{"full:cached.idrug.invalid"}, "outboundTag": "test-echo",
					}}, rules...)
					data, err = json.Marshal(config)
					if err != nil {
						t.Fatal(err)
					}
					active := cachedConnection(t, port, cached[0])
					active.Close()
					if err := StopXray(); err != nil {
						t.Fatal(err)
					}
					if err := RunXray(string(data)); err != nil {
						t.Fatal(err)
					}
					for _, ip := range cached {
						cachedConnection(t, port, ip).Close()
					}
				})
			}
		}
	})
	if err := StopXray(); err != nil {
		t.Fatal(err)
	}
	if err := RunXray(`{"outbounds":[`); err == nil {
		t.Fatal("invalid replacement succeeded")
	}
	var blocked map[string]any
	if err := json.Unmarshal([]byte(initial), &blocked); err != nil {
		t.Fatal(err)
	}
	blocked["inbounds"] = append(blocked["inbounds"].([]any), map[string]any{
		"tag": "occupied", "listen": "127.0.0.1", "port": listener.Addr().(*net.TCPAddr).Port,
		"protocol": "socks", "settings": map[string]any{"udp": false},
	})
	blockedJSON, err := json.Marshal(blocked)
	if err != nil {
		t.Fatal(err)
	}
	if err := RunXray(string(blockedJSON)); err == nil {
		t.Fatal("replacement with occupied listener succeeded")
	}
	if GetXrayState() {
		t.Fatal("failed replacement published running instance")
	}
	if err := RunXray(initial); err != nil {
		t.Fatal(err)
	}
	for _, ip := range cached {
		cachedConnection(t, port, ip).Close()
	}
	// Configuration validation constructs a second instance. It must never clear
	// the mapper owned by the currently active core.
	validation := runtimeConfig(t, 0, listener.Addr().String(), nil)
	cfg, err := core.LoadConfig("json", bytes.NewBufferString(validation))
	if err != nil {
		t.Fatal(err)
	}
	other, err := core.New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	other.Close()
	for _, ip := range cached {
		cachedConnection(t, port, ip).Close()
	}
}

// A real SOCKS -> VLESS/XHTTP request reaches an accepting TCP server which
// deliberately never answers ClientHello. Shutdown must cancel that native
// handshake before draining inbound handlers; closing the SOCKS fd alone cannot.
func TestIDrugStopCancelsStalledXHTTPHandshakeBeforeInboundDrain(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	accepted := make(chan net.Conn, 1)
	clientHello := make(chan struct{}, 1)
	disconnected := make(chan struct{}, 1)
	go func() {
		peer, err := listener.Accept()
		if err != nil {
			return
		}
		accepted <- peer
		defer peer.Close()
		record := make([]byte, 5)
		if _, err := io.ReadFull(peer, record); err != nil {
			return
		}
		clientHello <- struct{}{}
		_, _ = io.Copy(io.Discard, peer)
		disconnected <- struct{}{}
	}()
	reserved, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := reserved.Addr().(*net.TCPAddr).Port
	reserved.Close()
	raw := fmt.Sprintf(`{"log":{"loglevel":"none"},"inbounds":[{"listen":"127.0.0.1","port":%d,"protocol":"socks","settings":{"auth":"password","accounts":[{"user":"shutdown","pass":"test-secret"}]}}],"outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":"127.0.0.1","port":%d,"users":[{"id":"11111111-1111-4111-8111-111111111111","encryption":"none"}]}]},"streamSettings":{"network":"xhttp","security":"tls","tlsSettings":{"serverName":"stalled.idrug.test","alpn":["h2"],"fingerprint":"chrome"},"xhttpSettings":{"mode":"stream-one","path":"/test"}}}]}`, port, listener.Addr().(*net.TCPAddr).Port)
	if err := RunXray(raw); err != nil {
		t.Fatal(err)
	}
	dialer, err := proxy.SOCKS5("tcp", fmt.Sprintf("127.0.0.1:%d", port), &proxy.Auth{User: "shutdown", Password: "test-secret"}, &net.Dialer{Timeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	stream, err := dialer.Dial("tcp", "example.org:443")
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	var peer net.Conn
	select {
	case peer = <-accepted:
	case <-time.After(3 * time.Second):
		_ = StopXray()
		t.Fatal("XHTTP never connected to local TLS blackhole")
	}
	defer peer.Close()
	select {
	case <-clientHello:
	case <-time.After(3 * time.Second):
		peer.Close()
		_ = StopXray()
		t.Fatal("XHTTP never sent ClientHello")
	}
	stopped := make(chan error, 1)
	go func() { stopped <- StopXray() }()
	select {
	case err := <-stopped:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		// Release the blackhole so the pre-fix test reports instead of hanging.
		peer.Close()
		select {
		case <-stopped:
		case <-time.After(5 * time.Second):
		}
		t.Fatal("StopXray waited for a blackholed TLS handshake instead of cancelling it before inbound drain")
	}
	select {
	case <-disconnected:
	case <-time.After(time.Second):
		t.Fatal("retired physical socket survived native shutdown")
	}
}
