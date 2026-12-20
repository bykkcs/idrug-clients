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
	dnsproto "github.com/xtls/xray-core/common/protocol/dns"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/common/signal"
	"github.com/xtls/xray-core/features/dns"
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

type mockIPClient struct {
	ips      []net.IP
	delay    time.Duration
	err      error
	onLookup func()
}

func (m mockIPClient) Type() interface{} { return nil }
func (m mockIPClient) Start() error      { return nil }
func (m mockIPClient) Close() error      { return nil }
func (m mockIPClient) LookupIP(domain string, _ dns.IPOption) ([]net.IP, uint32, error) {
	if m.onLookup != nil {
		m.onLookup()
	}
	if m.delay > 0 {
		time.Sleep(m.delay)
	}
	return m.ips, 60, m.err
}

// Inject the resolver's final result after fallback. A resolver deadline is
// distinct from the caller cancelling the DNS flow while the lookup is running.
func TestMobileDNSLookupFailure(t *testing.T) {
	const id = 0xfe01
	const domain = "example.invalid."
	for _, tc := range []struct {
		name       string
		qtype      dnsmessage.Type
		err        error
		want       dnsmessage.RCode
		cancelFlow bool
	}{
		{"deadline", dnsmessage.TypeA, context.DeadlineExceeded, dnsmessage.RCodeServerFailure, false},
		{"transport", dnsmessage.TypeAAAA, io.ErrUnexpectedEOF, dnsmessage.RCodeServerFailure, false},
		{"nxdomain", dnsmessage.TypeA, dns.RCodeError(dnsmessage.RCodeNameError), dnsmessage.RCodeNameError, false},
		{"emptyAAAA", dnsmessage.TypeAAAA, dns.ErrEmptyResponse, dnsmessage.RCodeSuccess, false},
		{"emptySuccess", dnsmessage.TypeAAAA, nil, dnsmessage.RCodeSuccess, false},
		{"cancelled", dnsmessage.TypeA, context.DeadlineExceeded, 0, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			client := mockIPClient{err: tc.err}
			if tc.cancelFlow {
				client.onLookup = cancel
			}
			h := Handler{client: client}
			var out bytes.Buffer
			writer := &dnsproto.UDPWriter{Writer: buf.NewWriter(&out)}
			timer := signal.CancelAfterInactivity(ctx, cancel, time.Minute)
			defer timer.SetTimeout(0)
			h.handleIPQuery(ctx, id, tc.qtype, domain, writer, timer)
			if tc.cancelFlow {
				if ctx.Err() == nil || out.Len() != 0 {
					t.Fatalf("cancelled flow: err=%v, reply bytes=%d", ctx.Err(), out.Len())
				}
				return
			}
			if ctx.Err() != nil || out.Len() == 0 {
				t.Fatalf("expected DNS reply with %v, got %d bytes, context=%v", tc.want, out.Len(), ctx.Err())
			}
			var msg dnsmessage.Message
			if err := msg.Unpack(out.Bytes()); err != nil {
				t.Fatal(err)
			}
			if tc.want == dnsmessage.RCodeServerFailure && msg.Authoritative {
				t.Fatal("local resolver failure was marked authoritative")
			}
			q := dnsmessage.Question{Name: dnsmessage.MustNewName(domain), Class: dnsmessage.ClassINET, Type: tc.qtype}
			if !msg.Response || msg.ID != id || msg.RCode != tc.want || len(msg.Answers) != 0 ||
				len(msg.Questions) != 1 || msg.Questions[0] != q {
				t.Fatalf("unexpected DNS reply: %+v", msg)
			}
		})
	}
}

func TestMobileDNSTCPHalfCloseAndConcurrentWrite(t *testing.T) {
	makeQuery := func(id uint16, name string) []byte {
		msg := dnsmessage.Message{
			Header:    dnsmessage.Header{ID: id},
			Questions: []dnsmessage.Question{{Name: dnsmessage.MustNewName(name), Class: dnsmessage.ClassINET, Type: dnsmessage.TypeA}},
		}
		raw, err := msg.Pack()
		if err != nil {
			t.Fatal(err)
		}
		frame := make([]byte, 2+len(raw))
		frame[0] = byte(len(raw) >> 8)
		frame[1] = byte(len(raw))
		copy(frame[2:], raw)
		return frame
	}

	var in bytes.Buffer
	in.Write(makeQuery(101, "one.example."))
	in.Write(makeQuery(102, "two.example."))

	var out bytes.Buffer
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	ctx = session.ContextWithOutbounds(ctx, []*session.Outbound{{
		Target: net.TCPDestination(net.LocalHostIP, 53),
	}})
	ctx = session.ContextWithInbound(ctx, &session.Inbound{
		Source: net.TCPDestination(net.LocalHostIP, 54321),
	})
	h := Handler{
		client:  mockIPClient{ips: []net.IP{{1, 2, 3, 4}}, delay: 25 * time.Millisecond},
		timeout: 5 * time.Second,
		rules:   []*DNSRule{{action: RuleAction_Hijack}},
	}
	link := &transport.Link{Reader: buf.NewReader(&in), Writer: buf.NewWriter(&out)}
	if err := h.Process(ctx, link, mobileFailedDialer{attempted: make(chan struct{})}); err != nil {
		t.Fatalf("TCP half-close Process failed: %v", err)
	}
	// Both 2-byte length-prefixed DNS replies must be flushed cleanly before Process returns.
	data := out.Bytes()
	replies := 0
	for len(data) >= 2 {
		n := int(data[0])<<8 | int(data[1])
		if n == 0 || len(data) < 2+n {
			t.Fatalf("truncated/corrupted TCP DNS frame: len=%d remaining=%d", n, len(data))
		}
		var parsed dnsmessage.Message
		if err := parsed.Unpack(data[2 : 2+n]); err != nil {
			t.Fatalf("invalid DNS reply: %v", err)
		}
		replies++
		data = data[2+n:]
	}
	if replies != 2 || len(data) != 0 {
		t.Fatalf("expected 2 intact TCP DNS replies after client write-EOF, got %d (trailing %d bytes)", replies, len(data))
	}
}
