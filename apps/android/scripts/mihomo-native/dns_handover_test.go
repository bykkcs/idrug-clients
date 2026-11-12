package main

import (
	"context"
	"encoding/json"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	D "github.com/miekg/dns"
)

// Real UDP DNS: a split-network answer must not survive a physical handover.
// DNS reverse mapping used by existing app sessions is a different resource.
func TestNetworkRecoveryInvalidatesForwardDNSWithoutLosingMapper(t *testing.T) {
	packet, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var octet atomic.Int32
	octet.Store(10)
	server := &D.Server{PacketConn: packet, Handler: D.HandlerFunc(func(w D.ResponseWriter, r *D.Msg) {
		answer := new(D.Msg)
		answer.SetReply(r)
		for _, q := range r.Question {
			if q.Qtype == D.TypeA {
				answer.Answer = append(answer.Answer, &D.A{Hdr: D.RR_Header{Name: q.Name, Rrtype: D.TypeA, Class: D.ClassINET, Ttl: 3600}, A: net.IPv4(192, 0, 2, byte(octet.Load()))})
			}
		}
		_ = w.WriteMsg(answer)
	})}
	go server.ActivateAndServe()
	defer server.Shutdown()
	address := "udp://" + packet.LocalAddr().String()
	raw, _ := json.Marshal(map[string]any{"mode": "rule", "log-level": "silent", "rules": []string{"MATCH,DIRECT"},
		"dns": map[string]any{"enable": true, "enhanced-mode": "redir-host", "nameserver": []string{address}, "proxy-server-nameserver": []string{address}, "direct-nameserver": []string{address}}})
	PhysicalNetworkAvailable(true)
	if err := Start(string(raw), t.TempDir(), testController{}); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	mapper := resolver.DefaultHostMapper
	lookup := func(want string) {
		t.Helper()
		for _, r := range []resolver.Resolver{resolver.DefaultResolver, resolver.ProxyServerHostResolver, resolver.DirectHostResolver} {
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			ips, err := r.LookupIPv4(ctx, "handover.idrug.test")
			cancel()
			if err != nil || len(ips) != 1 || ips[0].String() != want {
				t.Fatalf("DNS after handover = %v %v; want %s", ips, err, want)
			}
		}
	}
	lookup("192.0.2.10")
	if err := PauseNetwork(); err != nil {
		t.Fatal(err)
	}
	octet.Store(20)
	if err := ResumeNetwork(); err != nil {
		t.Fatal(err)
	}
	if mapper != resolver.DefaultHostMapper {
		t.Fatal("DNS mapper was replaced")
	}
	lookup("192.0.2.20")
}
