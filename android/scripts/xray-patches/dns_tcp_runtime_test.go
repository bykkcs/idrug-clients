package dns

import (
	"context"
	"io"
	"net"
	"net/url"
	"testing"
	"time"

	dnsfeature "github.com/xtls/xray-core/features/dns"
)

func TestIDrugTCPLocalDNSCancellationClosesSocket(t *testing.T) {
	testTCPLocalDNSShutdown(t, false)
}

func TestIDrugDNSFeatureCloseCancelsInFlightTCP(t *testing.T) {
	testTCPLocalDNSShutdown(t, true)
}

func testTCPLocalDNSShutdown(t *testing.T, closeFeature bool) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	accepted := make(chan net.Conn, 1)
	queryRead := make(chan struct{})
	peerClosed := make(chan struct{})
	go func() {
		peer, err := listener.Accept()
		if err != nil {
			return
		}
		accepted <- peer
		defer peer.Close()
		var length [2]byte
		if _, err := io.ReadFull(peer, length[:]); err != nil {
			return
		}
		body := make([]byte, int(length[0])<<8|int(length[1]))
		if _, err := io.ReadFull(peer, body); err != nil {
			return
		}
		close(queryRead)
		_, _ = io.Copy(io.Discard, peer)
		close(peerClosed)
	}()
	u, _ := url.Parse("tcp+local://" + listener.Addr().String())
	server, err := NewTCPLocalNameServer(u, false, false, 0, nil)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, _, _ = server.QueryIP(ctx, "stall.example", dnsfeature.IPOption{IPv4Enable: true})
	}()
	var peer net.Conn
	select {
	case peer = <-accepted:
	case <-time.After(time.Second):
		t.Fatal("no TCP DNS connection")
	}
	defer peer.Close()
	select {
	case <-queryRead:
	case <-time.After(time.Second):
		t.Fatal("no DNS query")
	}
	if closeFeature {
		root := &DNS{clients: []*Client{{server: server}}}
		if err := root.Close(); err != nil {
			t.Fatal(err)
		}
	} else {
		cancel()
	}
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("DNS caller did not cancel")
	}
	select {
	case <-peerClosed:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("cancelled DNS request retained TCP socket and blocked native reader")
	}
}
