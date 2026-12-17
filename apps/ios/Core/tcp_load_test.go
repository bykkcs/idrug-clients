package tun

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"runtime"
	"runtime/debug"
	"sync"
	"testing"
	"time"

	"github.com/xtls/xray-core/app/dispatcher"
	"github.com/xtls/xray-core/app/log"
	"github.com/xtls/xray-core/app/proxyman"
	_ "github.com/xtls/xray-core/app/proxyman/inbound"
	_ "github.com/xtls/xray-core/app/proxyman/outbound"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/platform"
	"github.com/xtls/xray-core/common/protocol"
	"github.com/xtls/xray-core/common/serial"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/proxy/freedom"
	_ "github.com/xtls/xray-core/transport/internet/tcp"
)

// Drive the mobile TUN, dispatcher and real socket reader. Loopback is the
// only physical destination. The server keeps sockets but no per-client readers.
func TestMobileTCPLoad(t *testing.T) {
	RunMobileTCP(t, func(ln *net.TCPListener) *core.Instance {
		endpoint := &protocol.ServerEndpoint{
			Address: xnet.NewIPOrDomain(xnet.LocalHostIP),
			Port:    uint32(ln.Addr().(*net.TCPAddr).Port),
		}
		x, err := core.New(&core.Config{
			App: []*serial.TypedMessage{
				serial.ToTypedMessage(&log.Config{}),
				serial.ToTypedMessage(&dispatcher.Config{}),
				serial.ToTypedMessage(&proxyman.InboundConfig{}),
				serial.ToTypedMessage(&proxyman.OutboundConfig{}),
			},
			Inbound: []*core.InboundHandlerConfig{{
				ReceiverSettings: serial.ToTypedMessage(&proxyman.ReceiverConfig{}),
				ProxySettings:    serial.ToTypedMessage(&Config{Name: "packetFlow", MTU: 1400}),
			}},
			Outbound: []*core.OutboundHandlerConfig{{
				ProxySettings: serial.ToTypedMessage(&freedom.Config{
					DestinationOverride: &freedom.DestinationOverride{Server: endpoint},
				}),
			}},
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := x.Start(); err != nil {
			t.Fatal(err)
		}
		return x
	}, nil)
}

// RunMobileTCP is shared with the external Smart test. Only this package
// has access to the pinned TUN stack's synthetic TCP peer.
func RunMobileTCP(t *testing.T, launch func(*net.TCPListener) *core.Instance, burst func(*PacketPort)) {
	t.Helper()
	t.Setenv(platform.UseReadV, "enable")
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	defer debug.SetGCPercent(debug.SetGCPercent(25))
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(16 << 20))
	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	x := launch(ln)
	stop := sync.OnceValue(x.Close)
	defer stop()
	port := Active.Load()
	if port == nil {
		t.Fatal("no mobile packet port")
	}
	defer port.Close()

	const streams = 384
	const timeout = 5 * time.Second
	watchdog := time.AfterFunc(timeout, func() { port.Close() })
	defer watchdog.Stop()
	peers := make([]peer, streams)
	sockets := make([]net.Conn, 0, streams)
	defer func() {
		for _, c := range sockets {
			c.Close()
		}
	}()
	feed := func(p *peer, flags byte, data []byte) {
		t.Helper()
		if err := port.FeedPacket(p.bytes(p.seq, flags, nil, data)); err != nil {
			t.Fatalf("feed %s: %v", p.src, err)
		}
		p.seq += uint32(len(data))
	}
	packet := make([]byte, testMTU)
	receive := func(p *peer) segment {
		t.Helper()
		b, err := port.ReadOutput(packet)
		if err != nil {
			t.Fatalf("read %s: %v", p.src, err)
		}
		return p.segment(b)
	}
	deliver := func(p *peer, c net.Conn, data []byte) {
		t.Helper()
		if err := c.SetDeadline(time.Now().Add(timeout)); err != nil {
			t.Fatal(err)
		}
		if _, err := c.Write(data); err != nil {
			t.Fatal(err)
		}
		for len(data) > 0 {
			s := receive(p)
			if s.flags&(tcpSyn|tcpRst|tcpFin|tcpAck) != tcpAck || s.ack != p.seq || s.seq != p.ack || !bytes.HasPrefix(data, s.payload) {
				t.Fatalf("unexpected segment for %s with %d bytes remaining", p.src, len(data))
			}
			if len(s.payload) > 0 {
				data = data[len(s.payload):]
				p.ack += uint32(len(s.payload))
				feed(p, tcpAck, nil)
			}
		}
	}
	// A burst large enough to grow the readv batch, followed by idle time.
	data := make([]byte, 56<<10)
	for i := range data {
		data[i] = byte(i)
	}
	debug.FreeOSMemory()
	var start, m runtime.MemStats
	runtime.ReadMemStats(&start)
	var peak, heap uint64
	src := netip.MustParseAddr("198.18.0.1")
	dst := netip.MustParseAddrPort("192.0.2.1:443")
	for i := range peers {
		watchdog.Reset(timeout)
		p := &peers[i]
		*p = peer{t: t, seq: 1000, window: 0xffff, src: netip.AddrPortFrom(src, uint16(31000+i)), dst: dst}
		feed(p, tcpSyn, nil)
		p.seq++
		s := receive(p)
		if s.flags != tcpSyn|tcpAck || s.ack != p.seq {
			t.Fatalf("bad SYN-ACK for %s", p.src)
		}
		p.ack = s.seq + 1
		// Include a whole HTTP header so Smart sniffing can classify the request immediately.
		req := []byte("GET / HTTP/1.1\r\nHost: 192.0.2.1\r\nUser-Agent: LocalTest\r\n\r\n")
		feed(p, tcpAck|tcpPsh, req)
		deadline := time.Now().Add(timeout)
		if err := ln.SetDeadline(deadline); err != nil {
			t.Fatal(err)
		}
		c, err := ln.AcceptTCP()
		if err != nil {
			t.Fatalf("accept %s: %v", p.src, err)
		}
		sockets = append(sockets, c)
		if err := c.SetDeadline(deadline); err != nil {
			t.Fatal(err)
		}
		if _, err := io.ReadFull(c, data[:len(req)]); err != nil || !bytes.Equal(data[:len(req)], req) {
			t.Fatalf("request for %s: %v", p.src, err)
		}
		deliver(p, c, data[:8<<10])
		deliver(p, c, data[8<<10:24<<10])
		deliver(p, c, data[24<<10:])
		if (i+1)%16 == 0 {
			runtime.ReadMemStats(&m)
			peak = max(peak, m.Sys-m.HeapReleased)
			heap = max(heap, m.HeapAlloc)
		}
	}
	if burst != nil {
		watchdog.Stop()
		burst(port)
		watchdog.Reset(timeout)
	}
	debug.FreeOSMemory()
	runtime.ReadMemStats(&m)
	growth := (int64(m.HeapAlloc) - int64(start.HeapAlloc)) / streams
	t.Logf("%d TCP streams after %d bytes each: sampled max Sys-HeapReleased=%d heap=%d, after GC Sys-HeapReleased=%d heap=%d stack=%d heap growth=%d B/stream",
		streams, len(data), peak, heap, m.Sys-m.HeapReleased, m.HeapAlloc, m.StackInuse, growth)
	// Catch large idle readv batches. This includes both loopback endpoints
	// and measures Go heap growth only, separate from iOS process footprint.
	if growth > 24<<10 {
		t.Errorf("idle TCP retained %d heap bytes per stream", growth)
	}
	// Check resumed reads on every open connection, then stop with all live.
	for i, c := range sockets {
		watchdog.Reset(timeout)
		deliver(&peers[i], c, binary.BigEndian.AppendUint16(nil, uint16(i)))
	}
	watchdog.Stop()
	port.Close()
	if err := stop(); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(timeout)
	for i, c := range sockets {
		if err := c.SetDeadline(deadline); err != nil {
			t.Fatal(err)
		}
		if _, err := c.Read(data[:1]); err != io.EOF {
			t.Fatalf("flow %d not closed: %v", i, err)
		}
	}
}
