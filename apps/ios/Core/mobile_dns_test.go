package dns

import (
	"bytes"
	"context"
	"io"
	"testing"
	"testing/synctest"
	"time"

	"github.com/xtls/xray-core/common/buf"
	"github.com/xtls/xray-core/common/log"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/transport"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/stat"
	"golang.org/x/net/dns/dnsmessage"
)

func TestMobileDNSCloseTwice(t *testing.T) {
	c := &outboundConn{connReady: make(chan struct{}, 1)}
	_ = c.Close()
	_ = c.Close()
	if _, err := c.Read(nil); err != io.EOF {
		t.Fatalf("read after close: %v", err)
	}
}

// Never dial the network. A failed direct dial must wake the pending response reader.
type mobileFailedDialer struct {
	internet.Dialer
	attempted chan struct{}
}

func (d mobileFailedDialer) Dial(context.Context, net.Destination) (stat.Connection, error) {
	close(d.attempted)
	return nil, io.ErrUnexpectedEOF
}

func TestMobileDNSDirectDialFailure(t *testing.T) {
	// Wait for the delayed response goroutine too. It used to close an
	// already-closed channel after Process had returned to the caller.
	// Keep Xray's process-wide background console writer out of the fake clock.
	defer log.ReplaceWithSeverityLogger(log.GetSeverity())
	log.ReplaceWithSeverityLogger(log.Severity_Error)
	synctest.Test(t, testMobileDNSDirectDialFailure)
}

func testMobileDNSDirectDialFailure(t *testing.T) {
	msg := dnsmessage.Message{Questions: []dnsmessage.Question{{
		Name: dnsmessage.MustNewName("example.invalid."), Class: dnsmessage.ClassINET, Type: dnsmessage.TypeA,
	}}}
	query, err := msg.Pack()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	ctx = session.ContextWithOutbounds(ctx, []*session.Outbound{{
		Target: net.UDPDestination(net.LocalHostIP, 53),
	}})
	h := Handler{timeout: 10 * time.Second, rules: []*DNSRule{{action: RuleAction_Direct}}}
	link := &transport.Link{Reader: buf.NewReader(bytes.NewReader(query)), Writer: buf.NewWriter(io.Discard)}
	dialer := mobileFailedDialer{attempted: make(chan struct{})}
	if err := h.Process(ctx, link, dialer); err == nil {
		t.Fatal("failed dial went unnoticed")
	}
	if ctx.Err() != nil {
		t.Fatal("DNS process waited for the external timeout")
	}
	select {
	case <-dialer.attempted:
	default:
		t.Fatal("direct dial was not attempted")
	}
}
