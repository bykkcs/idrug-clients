package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	D "github.com/miekg/dns"
	"golang.org/x/net/proxy"
)

// Real TLS over the same IP-only SOCKS ingress used by HEV. A shared-CDN DNS
// reverse mapping is deliberately ambiguous; SNI may affect rules, never the
// already selected destination. No public DNS, production server or device.
func TestRouteOnlyTLSWithSharedDNSMapping(t *testing.T) {
	dir := os.Getenv("IDRUG_ROUTING_FIXTURES")
	if dir == "" {
		t.Skip("Kotlin compiler fixtures required")
	}
	cert, _, pair := fixtureCertificate(t, t.TempDir())
	roots := x509.NewCertPool()
	roots.AppendCertsFromPEM(cert)
	target, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS12})
	if err != nil {
		t.Fatal(err)
	}
	defer target.Close()
	go func() {
		for {
			c, e := target.Accept()
			if e != nil {
				return
			}
			go func() { defer c.Close(); io.Copy(c, c) }()
		}
	}()
	targetPort := target.Addr().(*net.TCPAddr).Port
	_, _, otherPair := fixtureCertificate(t, t.TempDir())
	other, err := tls.Listen("tcp", net.JoinHostPort("127.0.0.2", strconv.Itoa(targetPort)), &tls.Config{Certificates: []tls.Certificate{otherPair}})
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	go func() {
		for {
			c, e := other.Accept()
			if e != nil {
				return
			}
			go func() { defer c.Close(); io.Copy(c, c) }()
		}
	}()
	dnsConn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	dns := &D.Server{PacketConn: dnsConn, Handler: D.HandlerFunc(func(w D.ResponseWriter, r *D.Msg) {
		reply := new(D.Msg)
		reply.SetReply(r)
		if len(r.Question) > 0 && r.Question[0].Qtype == D.TypeA {
			reply.Answer = []D.RR{&D.A{Hdr: D.RR_Header{Name: r.Question[0].Name, Rrtype: D.TypeA, Class: D.ClassINET, Ttl: 60}, A: net.ParseIP("127.0.0.2")}}
		}
		w.WriteMsg(reply)
	})}
	go dns.ActivateAndServe()
	defer dns.Shutdown()
	for _, scenario := range []struct {
		name, file string
		force      bool
	}{
		{"full-production", "full-sniff.json", false},
		{"normal-production", "normal-sniff.json", false},
		{"full-force-route-only", "full-sniff.json", true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			b, e := os.ReadFile(filepath.Join(dir, scenario.file))
			if e != nil {
				t.Fatal(e)
			}
			var raw map[string]any
			if e = json.Unmarshal(b, &raw); e != nil {
				t.Fatal(e)
			}
			reserved, e := net.Listen("tcp", "127.0.0.1:0")
			if e != nil {
				t.Fatal(e)
			}
			port := reserved.Addr().(*net.TCPAddr).Port
			reserved.Close()
			raw["socks-port"] = port
			delete(raw, "listeners")
			raw["authentication"] = []string{"route:test"}
			raw["proxies"] = []any{}
			delete(raw, "proxy-groups")
			delete(raw, "rule-providers")
			raw["rules"] = []string{"DOMAIN,test.example,DIRECT", "MATCH,REJECT"}
			raw["dns"] = map[string]any{"enable": true, "enhanced-mode": "redir-host", "nameserver": []string{dnsConn.LocalAddr().String()}, "use-hosts": false}
			// Rebind the production 443 sniff policy to the ephemeral fixture TLS port.
			sniff := raw["sniffer"].(map[string]any)
			if scenario.force {
				sniff["force-dns-mapping"] = true
				sniff["override-destination"] = false
			}
			sniff["sniff"] = map[string]any{"TLS": map[string]any{"ports": []string{strconv.Itoa(targetPort)}}}
			b, _ = json.Marshal(raw)
			PhysicalNetworkAvailable(true)
			if e = Start(string(b), t.TempDir(), testController{}); e != nil {
				t.Fatal(e)
			}
			defer Stop()
			resolver.InsertHostByIP(netip.MustParseAddr("127.0.0.1"), "other-cdn-site.invalid")
			local, e := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), &proxy.Auth{User: "route", Password: "test"}, &net.Dialer{Timeout: time.Second})
			if e != nil {
				t.Fatal(e)
			}
			conn, e := local.Dial("tcp", target.Addr().String())
			if e != nil {
				t.Fatal(e)
			}
			defer conn.Close()
			conn.SetDeadline(time.Now().Add(4 * time.Second))
			secure := tls.Client(conn, &tls.Config{ServerName: "test.example", RootCAs: roots, MinVersion: tls.VersionTLS12})
			ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			if e = secure.HandshakeContext(ctx); e != nil {
				t.Fatalf("valid TLS to original IP broken by routing: %v", e)
			}
			message := []byte("verified traffic")
			if _, e = secure.Write(message); e != nil {
				t.Fatal(e)
			}
			reply := make([]byte, len(message))
			if _, e = io.ReadFull(secure, reply); e != nil {
				t.Fatal(e)
			}
			if string(reply) != string(message) {
				t.Fatalf("payload changed: %q", reply)
			}
			// The positive fix must not accidentally accept an untrusted peer certificate.
			untrustedConn, e := local.Dial("tcp", target.Addr().String())
			if e != nil {
				t.Fatal(e)
			}
			defer untrustedConn.Close()
			untrustedConn.SetDeadline(time.Now().Add(4 * time.Second))
			untrusted := tls.Client(untrustedConn, &tls.Config{ServerName: "test.example", RootCAs: x509.NewCertPool()})
			e = untrusted.HandshakeContext(ctx)
			var unknown x509.UnknownAuthorityError
			if !errors.As(e, &unknown) {
				t.Fatalf("untrusted certificate must be rejected by x509, got %v", e)
			}

		})
	}
}
