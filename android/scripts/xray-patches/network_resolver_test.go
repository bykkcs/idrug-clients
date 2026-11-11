package dns

import (
	"context"
	"io"
	"net"
	"slices"
	"testing"
	"time"

	wire "github.com/miekg/dns"
)

func TestIDrugNetworkResolverRetainsAllAddresses(t *testing.T) {
	resolver := newNetworkResolver(func(host string) string {
		if host != "endpoint.idrug.invalid" {
			t.Errorf("unexpected lookup %q", host)
		}
		return "192.0.2.1\n192.0.2.2\n64:ff9b::c000:201\n2001:db8::1\n192.0.2.1"
	})
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	ips, err := resolver.LookupIP(ctx, "ip", "endpoint.idrug.invalid.")
	if err != nil {
		t.Fatal(err)
	}
	var actual []string
	for _, ip := range ips {
		actual = append(actual, ip.String())
	}
	slices.Sort(actual)
	want := []string{"192.0.2.1", "192.0.2.2", "2001:db8::1", "64:ff9b::c000:201"}
	if !slices.Equal(actual, want) {
		t.Fatalf("addresses lost: %v", actual)
	}
}

func TestIDrugNetworkResolverFailureAndFamilyAbsence(t *testing.T) {
	for _, tc := range []struct {
		name      string
		addresses string
		qtype     uint16
		rcode     int
	}{
		{"unavailable", "", wire.TypeA, wire.RcodeServerFailure},
		{"invalid", "not-an-ip", wire.TypeA, wire.RcodeServerFailure},
		{"IPv6-only-is-not-NXDOMAIN", "64:ff9b::c000:201", wire.TypeA, wire.RcodeSuccess},
		{"unsupported", "192.0.2.1", wire.TypeTXT, wire.RcodeNotImplemented},
	} {
		t.Run(tc.name, func(t *testing.T) {
			query := new(wire.Msg)
			query.SetQuestion("endpoint.idrug.invalid.", tc.qtype)
			answer := networkAnswer(query, func(string) string { return tc.addresses })
			if answer.Rcode != tc.rcode || len(answer.Answer) != 0 {
				t.Fatalf("wrong DNS response: %v", answer)
			}
		})
	}
}

func TestIDrugNetworkResolverFallsBackFromUnreachableFirstAddress(t *testing.T) {
	server, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	go func() {
		conn, err := server.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = conn.Write([]byte("OK"))
	}()
	dialer := net.Dialer{
		Timeout:  time.Second,
		Resolver: newNetworkResolver(func(string) string { return "127.0.0.2 127.0.0.1" }),
	}
	_, port, _ := net.SplitHostPort(server.Addr().String())
	conn, err := dialer.Dial("tcp4", net.JoinHostPort("endpoint.idrug.invalid", port))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(time.Second))
	var response [2]byte
	if _, err := io.ReadFull(conn, response[:]); err != nil || string(response[:]) != "OK" {
		t.Fatalf("fallback failed: %q %v", response, err)
	}
}

func TestIDrugNetworkResolverCancellationReleasesCaller(t *testing.T) {
	entered := make(chan struct{}, 2)
	release := make(chan struct{})
	defer close(release)
	resolver := newNetworkResolver(func(string) string {
		entered <- struct{}{}
		<-release
		return "192.0.2.1"
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	finished := make(chan error, 1)
	go func() { _, err := resolver.LookupIP(ctx, "ip4", "endpoint.idrug.invalid."); finished <- err }()
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("callback not entered")
	}
	cancel()
	select {
	case err := <-finished:
		if err == nil {
			t.Fatal("cancelled lookup succeeded")
		}
	case <-time.After(time.Second):
		t.Fatal("JNI callback blocked cancellation")
	}
}
