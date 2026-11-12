package main

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/netip"
	"strconv"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	D "github.com/miekg/dns"
	"golang.org/x/net/proxy"
)

func TestNetworkRecoveryDrainsStreamsAndPreservesFakeIP(t *testing.T) {
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); _, _ = io.Copy(c, c) }()
		}
	}()
	reserved, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := reserved.Addr().(*net.TCPAddr).Port
	reserved.Close()
	raw, err := json.Marshal(map[string]any{
		"mode": "rule", "log-level": "silent", "allow-lan": false,
		"bind-address": "127.0.0.1", "socks-port": port,
		"authentication": []string{"recovery:test-secret"}, "rules": []string{"MATCH,DIRECT"},
		"dns":     map[string]any{"enable": true, "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16", "nameserver": []string{"1.1.1.1"}},
		"profile": map[string]any{"store-selected": false, "store-fake-ip": true},
	})
	if err != nil {
		t.Fatal(err)
	}
	home := t.TempDir()
	defer Stop()
	local, err := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)),
		&proxy.Auth{User: "recovery", Password: "test-secret"}, &net.Dialer{Timeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	var cached netip.Addr
	for generation := 0; generation < 3; generation++ {
		if err := Start(string(raw), home, testController{}); err != nil {
			t.Fatal(err)
		}
		if generation == 0 {
			query := new(D.Msg)
			query.SetQuestion("recovery.idrug.test.", D.TypeA)
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			answer, err := resolver.DefaultService.ServeMsg(ctx, query)
			cancel()
			if err != nil {
				t.Fatal(err)
			}
			for _, rr := range answer.Answer {
				if a, ok := rr.(*D.A); ok {
					cached = netip.MustParseAddr(a.A.String())
				}
			}
			if !cached.IsValid() {
				t.Fatal("FakeIP was not allocated")
			}
		} else {
			host, ok := resolver.DefaultHostMapper.FindHostByIP(cached)
			if !ok || host != "recovery.idrug.test" {
				t.Fatalf("cached FakeIP lost after recovery: %q %v", host, ok)
			}
		}
		stream, err := local.Dial("tcp", echo.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		stream.SetDeadline(time.Now().Add(time.Second))
		if _, err = stream.Write([]byte("data")); err != nil {
			t.Fatal(err)
		}
		data := make([]byte, 4)
		if _, err = io.ReadFull(stream, data); err != nil || string(data) != "data" {
			t.Fatalf("traffic failed: %q %v", data, err)
		}
		if err := Stop(); err != nil {
			t.Fatal(err)
		}
		stream.SetReadDeadline(time.Now().Add(time.Second))
		_, err = stream.Read(data)
		stream.Close()
		if err == nil {
			t.Fatal("retired stream is still alive")
		}
		if e, ok := err.(net.Error); ok && e.Timeout() {
			t.Fatal("retired stream stayed blocked until deadline")
		}
	}
}

func TestFakeIPRemainsRoutableAfterSwitchToRealDNS(t *testing.T) {
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			c, e := echo.Accept()
			if e != nil {
				return
			}
			go func() { defer c.Close(); io.Copy(c, c) }()
		}
	}()
	reservation, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := reservation.Addr().(*net.TCPAddr).Port
	reservation.Close()
	home := t.TempDir()
	config := map[string]any{
		"mode": "rule", "log-level": "silent", "allow-lan": false, "bind-address": "127.0.0.1", "socks-port": port,
		"authentication": []string{"continuity:test-secret"}, "rules": []string{"MATCH,DIRECT"},
		"profile": map[string]any{"store-fake-ip": true},
		"dns":     map[string]any{"enable": true, "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16", "nameserver": []string{"1.1.1.1"}},
	}
	raw, _ := json.Marshal(config)
	if err := Start(string(raw), home, testController{}); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	query := new(D.Msg)
	query.SetQuestion("continuity.idrug.test.", D.TypeA)
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	answer, err := resolver.DefaultService.ServeMsg(ctx, query)
	cancel()
	if err != nil {
		t.Fatal(err)
	}
	cached := netip.Addr{}
	for _, rr := range answer.Answer {
		if a, ok := rr.(*D.A); ok {
			cached = netip.MustParseAddr(a.A.String())
		}
	}
	if !cached.IsValid() {
		t.Fatal("FakeIP not allocated")
	}
	if err := Stop(); err != nil {
		t.Fatal(err)
	}
	config["dns"].(map[string]any)["enhanced-mode"] = "redir-host"
	config["hosts"] = map[string]any{"continuity.idrug.test": "127.0.0.1"}
	raw, _ = json.Marshal(config)
	if err := Start(string(raw), home, testController{}); err != nil {
		t.Fatal(err)
	}
	if resolver.FakeIPEnabled() {
		t.Fatal("switch changed real DNS mode into FakeIP issuance")
	}
	if host, ok := resolver.FindHostByIP(cached); !ok || host != "continuity.idrug.test" {
		t.Fatalf("cached domain lost: %s %v", host, ok)
	}
	if !resolver.IsFakeIP(cached) {
		t.Fatal("cached synthetic destination would be forwarded as real IP")
	}
	local, err := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), &proxy.Auth{User: "continuity", Password: "test-secret"}, &net.Dialer{Timeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	stream, err := local.Dial("tcp", net.JoinHostPort(cached.String(), strconv.Itoa(echo.Addr().(*net.TCPAddr).Port)))
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	stream.SetDeadline(time.Now().Add(time.Second))
	if _, err := stream.Write([]byte("ok")); err != nil {
		t.Fatal(err)
	}
	body := make([]byte, 2)
	if _, err := io.ReadFull(stream, body); err != nil || string(body) != "ok" {
		t.Fatalf("retained FakeIP failed after real-DNS switch: %q %v", body, err)
	}
}

// Handover must not destroy listeners, DNS/provider state or reparse the config.
// It must close actual physical streams and release delayed protected dials
// before the caller is allowed to change Android's selected Network.
func TestLightweightNetworkRecoveryKeepsRuntimeAndClosesPhysicalSockets(t *testing.T) {
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			c, e := echo.Accept()
			if e != nil {
				return
			}
			go func() { defer c.Close(); io.Copy(c, c) }()
		}
	}()
	reservation, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := reservation.Addr().(*net.TCPAddr).Port
	reservation.Close()
	raw, _ := json.Marshal(map[string]any{"mode": "rule", "log-level": "silent", "bind-address": "127.0.0.1", "socks-port": port,
		"authentication": []string{"handover:test-secret"}, "rules": []string{"MATCH,DIRECT"},
		"dns": map[string]any{"enable": true, "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16", "nameserver": []string{"1.1.1.1"}}})
	if err := Start(string(raw), t.TempDir(), testController{}); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	mapper := resolver.DefaultHostMapper
	local, err := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), &proxy.Auth{User: "handover", Password: "test-secret"}, &net.Dialer{Timeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	stream, err := local.Dial("tcp", echo.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	stream.SetDeadline(time.Now().Add(time.Second))
	stream.Write([]byte("data"))
	data := make([]byte, 4)
	if _, err := io.ReadFull(stream, data); err != nil {
		t.Fatal(err)
	}
	packet, err := dialer.ListenPacket(context.Background(), "udp", "127.0.0.1:0", netip.MustParseAddrPort("127.0.0.1:9"))
	if err != nil {
		t.Fatal(err)
	}
	if err := PauseNetwork(); err != nil {
		t.Fatal(err)
	}
	if _, err := packet.WriteTo([]byte("stale"), &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 9}); err == nil {
		t.Fatal("retired UDP socket still writable")
	}
	packet.Close()
	stream.SetReadDeadline(time.Now().Add(time.Second))
	_, err = stream.Read(data)
	stream.Close()
	if err == nil {
		t.Fatal("retired TCP stream survived")
	}
	if e, ok := err.(net.Error); ok && e.Timeout() {
		t.Fatal("retired stream waits for timeout")
	}
	if _, err := dialer.DialContext(context.Background(), "tcp", echo.Addr().String()); err == nil {
		t.Fatal("physical dial admitted between old/new selections")
	}
	if err := ResumeNetwork(); err != nil {
		t.Fatal(err)
	}
	if mapper != resolver.DefaultHostMapper {
		t.Fatal("recovery rebuilt DNS state")
	}
	next, err := local.Dial("tcp", echo.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer next.Close()
	next.SetDeadline(time.Now().Add(time.Second))
	next.Write([]byte("next"))
	if _, err := io.ReadFull(next, data); err != nil || string(data) != "next" {
		t.Fatalf("new generation unusable: %s %v", data, err)
	}
}

type blockedNetworkController struct{ entered, release chan struct{} }

func (c blockedNetworkController) ProtectFd(int) bool { close(c.entered); <-c.release; return true }
func TestNetworkPauseDrainsOldProtectionBeforePublishingNewNetwork(t *testing.T) {
	owner := blockedNetworkController{make(chan struct{}), make(chan struct{})}
	if err := Start(`{"log-level":"silent","rules":["MATCH,REJECT"]}`, t.TempDir(), owner); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	finished := make(chan error, 1)
	go func() {
		c, e := dialer.DialContext(context.Background(), "tcp", "198.51.100.1:9")
		if c != nil {
			c.Close()
		}
		finished <- e
	}()
	select {
	case <-owner.entered:
	case <-time.After(time.Second):
		t.Fatal("dial never reached protection callback")
	}
	paused := make(chan error, 1)
	go func() { paused <- PauseNetwork() }()
	select {
	case <-paused:
		t.Fatal("network pause returned before old protect/bind callback completed")
	case <-time.After(30 * time.Millisecond):
	}
	close(owner.release)
	select {
	case err := <-paused:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("network pause never drained cancelled dial")
	}
	select {
	case err := <-finished:
		if err == nil {
			t.Fatal("retired physical dial succeeded")
		}
	case <-time.After(time.Second):
		t.Fatal("retired dial goroutine remained")
	}
	if err := ResumeNetwork(); err != nil {
		t.Fatal(err)
	}
}
