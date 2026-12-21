package splithttp

import (
	"context"
	gotls "crypto/tls"
	"errors"
	"io"
	stdnet "net"
	"sync"
	"testing"
	"time"

	"github.com/apernet/quic-go"
	"github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/transport/internet"
	"github.com/xtls/xray-core/transport/internet/reality"
	"github.com/xtls/xray-core/transport/internet/tls"
)

func TestMobileOpenStreamRejectBeforeReservation(t *testing.T) {
	dest := net.TCPDestination(net.LocalHostIP, 443)
	h3 := &tls.Config{NextProtocol: []string{"h3"}}
	invalidQuic := &internet.QuicParams{Congestion: "unsupported"}
	download := func(raw *internet.StreamConfig, cached *internet.MemoryStreamConfig) *internet.MemoryStreamConfig {
		return &internet.MemoryStreamConfig{ProtocolSettings: &Config{Mode: "stream-up", DownloadSettings: raw}, DownloadSettings: cached}
	}
	for name, cfg := range map[string]*internet.MemoryStreamConfig{
		"nil":               nil,
		"wrongType":         {ProtocolSettings: &internet.StreamConfig{}},
		"typedNil":          {ProtocolSettings: (*Config)(nil)},
		"negativePost":      {ProtocolSettings: &Config{ScMaxEachPostBytes: &RangeConfig{From: -1, To: -1}}},
		"zeroPost":          {ProtocolSettings: &Config{Mode: "packet-up", ScMaxEachPostBytes: &RangeConfig{From: 0, To: 16}}},
		"quic":              {ProtocolSettings: &Config{}, SecuritySettings: h3, QuicParams: invalidQuic},
		"noAddress":         download(&internet.StreamConfig{}, nil),
		"emptyAddress":      download(&internet.StreamConfig{Address: &net.IPOrDomain{}}, nil),
		"unknownProtocol":   download(&internet.StreamConfig{ProtocolName: "unknown", Address: net.NewIPOrDomain(net.LocalHostIP)}, nil),
		"noDestination":     download(&internet.StreamConfig{}, &internet.MemoryStreamConfig{ProtocolSettings: &Config{}}),
		"wrongDownloadType": download(&internet.StreamConfig{}, &internet.MemoryStreamConfig{Destination: &dest, ProtocolSettings: &internet.StreamConfig{}}),
		"quicDownload":      download(&internet.StreamConfig{}, &internet.MemoryStreamConfig{Destination: &dest, ProtocolSettings: &Config{}, SecuritySettings: h3, QuicParams: invalidQuic}),
	} {
		t.Run(name, func(t *testing.T) {
			trap := NewMobileXmuxManager(nil, func() XmuxConn {
				t.Fatal("invalid configuration reached transport reservation")
				return nil
			})
			previous := globalDialerMap
			defer func() { globalDialerMap = previous }()
			globalDialerMap = map[dialerConf]*XmuxManager{{dest, cfg}: trap, {net.UDPDestination(dest.Address, dest.Port), cfg}: trap}
			if conn, err := Dial(t.Context(), dest, cfg); conn != nil || err == nil {
				t.Fatal("invalid configuration accepted")
			}
		})
	}
}

func TestMobileOpenStreamDownloadCache(t *testing.T) {
	raw := &internet.StreamConfig{ProtocolName: protocolName, Port: 9443, Address: net.NewIPOrDomain(net.DomainAddress("download.invalid"))}
	parent := &internet.MemoryStreamConfig{SocketSettings: &internet.SocketConfig{Penetrate: true}}
	var wg sync.WaitGroup
	var endpoints [16]xhttpEndpoint
	for i := range endpoints {
		wg.Go(func() {
			ep, err := prepareDownload(parent, raw)
			if err != nil {
				t.Error(err)
				return
			}
			endpoints[i] = ep
		})
	}
	wg.Wait()
	for _, ep := range endpoints {
		if ep.settings == nil || ep.settings != parent.DownloadSettings || ep.settings.SocketSettings != parent.SocketSettings ||
			ep.dest.Port != 9443 || ep.target.Host != "download.invalid" {
			t.Fatal("download endpoint or cache key changed")
		}
	}
}

// A packet socket backed by net.Pipe. Invalid QUIC versions are rejected
// after transport initialization and before the first outgoing datagram.
type validationPacket struct{ stdnet.Conn }

func (p validationPacket) ReadFrom(dst []byte) (int, stdnet.Addr, error) {
	n, err := p.Read(dst)
	return n, &stdnet.UDPAddr{}, err
}
func (p validationPacket) WriteTo([]byte, stdnet.Addr) (int, error) {
	return 0, io.ErrUnexpectedEOF
}
func (p validationPacket) LocalAddr() stdnet.Addr { return &stdnet.UDPAddr{} }

func TestMobileOpenStreamSetupFailureReleasesSocket(t *testing.T) {
	for _, name := range []string{"reality", "udpType", "quic"} {
		t.Run(name, func(t *testing.T) {
			local, peer := stdnet.Pipe()
			defer peer.Close()
			defer local.Close()
			owner := newRuntimeLifetime()
			defer owner.Close()
			dest := net.TCPDestination(net.LocalHostIP, 443)
			var raw net.Conn = local
			if name == "quic" {
				dest.Network = net.Network_UDP
				raw = &net.PacketConnWrapper{PacketConn: validationPacket{local}, Dest: &stdnet.UDPAddr{Port: 443}}
			}
			conn, err := dialCustomWithLifetime(owner, t.Context(), dest, func(context.Context) (net.Conn, error) { return raw, nil })
			if err != nil {
				t.Fatal(err)
			}
			if name == "reality" {
				_, err = openReality(t.Context(), conn, &reality.Config{Fingerprint: "invalid-fingerprint"}, dest)
			} else {
				_, err = openQUIC(t.Context(), conn, &gotls.Config{}, &quic.Config{Versions: []quic.Version{0}}, &internet.QuicParams{})
			}
			if err == nil {
				t.Fatal("bad setup accepted")
			}
			owner.mu.Lock()
			count := len(owner.connections)
			owner.mu.Unlock()
			if count != 0 {
				t.Fatalf("runtime retained %d socket(s)", count)
			}
			if err := local.SetDeadline(time.Time{}); !errors.Is(err, io.ErrClosedPipe) {
				t.Fatalf("failed setup left a socket open: %v", err)
			}
		})
	}
}

type validationDialer struct {
	retiredDialerClient
	download io.ReadCloser
}

func (c validationDialer) IsClosed() bool { return false }
func (c validationDialer) OpenStream(_ context.Context, _, _ string, _ io.Reader, _ bool) (io.ReadCloser, net.Addr, net.Addr, error) {
	if c.download == nil {
		return nil, nil, nil, io.ErrClosedPipe
	}
	return c.download, nil, nil, nil
}

func TestMobileOpenStreamUploadFailureReturnsBothReservations(t *testing.T) {
	local, peer := stdnet.Pipe()
	defer local.Close()
	defer peer.Close()
	dest := net.TCPDestination(net.LocalHostIP, 443)
	downDest := net.TCPDestination(net.LocalHostIP, 9443)
	down := &internet.MemoryStreamConfig{Destination: &downDest, ProtocolSettings: &Config{}}
	cfg := &internet.MemoryStreamConfig{ProtocolSettings: &Config{Mode: "stream-up", DownloadSettings: &internet.StreamConfig{}}, DownloadSettings: down}
	upstream := NewMobileXmuxManager(nil, func() XmuxConn { return validationDialer{} })
	downstream := NewMobileXmuxManager(nil, func() XmuxConn { return validationDialer{download: local} })
	upLease, downLease := upstream.newXmuxClient(), downstream.newXmuxClient()
	previous := globalDialerMap
	defer func() { globalDialerMap = previous }()
	globalDialerMap = map[dialerConf]*XmuxManager{{dest, cfg}: upstream, {downDest, down}: downstream}
	if conn, err := Dial(t.Context(), dest, cfg); conn != nil || !errors.Is(err, io.ErrClosedPipe) {
		t.Fatalf("unexpected result on upload failure: %v", err)
	}
	if upLease.Running.Load() != 0 || downLease.Running.Load() != 0 {
		t.Fatal("one side retained its XMUX reservation")
	}
	if err := local.SetDeadline(time.Time{}); !errors.Is(err, io.ErrClosedPipe) {
		t.Fatal("upload error did not close the download")
	}
}
