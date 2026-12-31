package tun_test

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"testing"
	"time"

	_ "github.com/xtls/xray-core/app/dispatcher"
	_ "github.com/xtls/xray-core/app/dns"
	_ "github.com/xtls/xray-core/app/dns/fakedns"
	_ "github.com/xtls/xray-core/app/log"
	_ "github.com/xtls/xray-core/app/observatory"
	_ "github.com/xtls/xray-core/app/observatory/burst"
	_ "github.com/xtls/xray-core/app/policy"
	_ "github.com/xtls/xray-core/app/proxyman/inbound"
	_ "github.com/xtls/xray-core/app/proxyman/outbound"
	_ "github.com/xtls/xray-core/app/router"
	_ "github.com/xtls/xray-core/app/stats"
	"github.com/xtls/xray-core/common/geodata"
	"github.com/xtls/xray-core/common/idrugpath"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/retry"
	"github.com/xtls/xray-core/common/session"
	"github.com/xtls/xray-core/core"
	"github.com/xtls/xray-core/features/routing"
	routingsession "github.com/xtls/xray-core/features/routing/session"
	"github.com/xtls/xray-core/mobilejson"
	_ "github.com/xtls/xray-core/proxy/blackhole"
	_ "github.com/xtls/xray-core/proxy/dns"
	_ "github.com/xtls/xray-core/proxy/freedom"
	_ "github.com/xtls/xray-core/proxy/http"
	_ "github.com/xtls/xray-core/proxy/loopback"
	_ "github.com/xtls/xray-core/proxy/shadowsocks"
	_ "github.com/xtls/xray-core/proxy/socks"
	_ "github.com/xtls/xray-core/proxy/trojan"
	"github.com/xtls/xray-core/proxy/tun"
	_ "github.com/xtls/xray-core/proxy/vless/outbound"
	_ "github.com/xtls/xray-core/proxy/vmess/outbound"
	_ "github.com/xtls/xray-core/proxy/wireguard"
	_ "github.com/xtls/xray-core/transport/internet/headers/http"
	_ "github.com/xtls/xray-core/transport/internet/headers/noop"
	_ "github.com/xtls/xray-core/transport/internet/httpupgrade"
	_ "github.com/xtls/xray-core/transport/internet/reality"
	_ "github.com/xtls/xray-core/transport/internet/tagged/taggedimpl"
	_ "github.com/xtls/xray-core/transport/internet/tcp"
	_ "github.com/xtls/xray-core/transport/internet/tls"
	_ "github.com/xtls/xray-core/transport/internet/udp"
	_ "github.com/xtls/xray-core/transport/internet/websocket"
)

func TestMobilePacketSizes(t *testing.T) {
	for _, n := range []int{1, 64, 96, 97, 256, 257, 1280, 1500, 1536, 1537, 65535} {
		a, b := tun.AcquirePacket(n), tun.AcquirePacket(n)
		if len(a) != n || len(b) != n || (n <= 96 && cap(a) > 96) || (n <= 256 && cap(a) > 256) || (n <= 1536 && cap(a) > 1536) {
			t.Fatalf("packet %d: unexpected length or capacity %d/%d", n, len(a), cap(a))
		}
		a[n-1], b[n-1] = 1, 2
		if a[n-1] != 1 {
			t.Fatal("live buffers overlap")
		}
		tun.ReleasePacket(a)
		tun.ReleasePacket(b)
	}
}

// Compare 64 IPv6 ACKs with steady reuse and after two GCs have aged
// buffers out of sync.Pool. The latter includes GC time. Compare B/op.
func BenchmarkMobilePacketBurst(b *testing.B) {
	for _, cold := range []bool{false, true} {
		b.Run(fmt.Sprintf("AfterTwoGC=%v", cold), func(b *testing.B) {
			raw, err := tun.NewTun(nil)
			if err != nil {
				b.Fatal(err)
			}
			p := raw.(*tun.PacketPort)
			defer p.Close()
			var src [72]byte
			var dst [32 * 72]byte
			var sizes [32]uint16
			b.ReportAllocs()
			for b.Loop() {
				if cold {
					runtime.GC()
					runtime.GC()
				}
				for range 64 {
					if err := p.WritePacket(src[:], nil); err != nil {
						b.Fatal(err)
					}
				}
				for range 2 {
					if n := p.ReadBatch(dst[:], sizes[:]); n != 32 {
						b.Fatalf("expected 32 packets, got %d", n)
					}
				}
			}
		})
	}
}

func mobilePacketPort(t *testing.T) *tun.PacketPort {
	t.Helper()
	d, err := tun.NewTun(nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	return d.(*tun.PacketPort)
}

func TestMobilePacketBatch(t *testing.T) {
	p := mobilePacketPort(t)
	packet := []byte("abc")
	if err := p.FeedPacket(packet); err != nil {
		t.Fatal(err)
	}
	if err := p.WritePacket(packet[:1], packet[1:]); err != nil {
		t.Fatal(err)
	}
	clear(packet)
	var dst [8]byte
	if v, err := p.ReadPacket(dst[:]); err != nil || string(v) != "abc" {
		t.Fatalf("feed retained caller buffer: %q, %v", v, err)
	}

	for _, msg := range []string{"def", "g", "hi"} {
		if err := p.WritePacket(nil, []byte(msg)); err != nil {
			t.Fatal(err)
		}
	}
	var sizes [3]uint16
	if count := p.ReadBatch(dst[:5], sizes[:]); count != 1 || sizes[0] != 3 || string(dst[:3]) != "abc" {
		t.Fatalf("first batch: %d, %v, %q", count, sizes, dst)
	}
	if count := p.ReadBatch(dst[:2], sizes[:]); count != 0 {
		t.Fatalf("packet should remain pending, got %d", count)
	}
	if v, err := p.ReadOutput(dst[:]); err != nil || string(v) != "def" {
		t.Fatalf("single read skipped pending packet: %q, %v", v, err)
	}
	if count := p.ReadBatch(dst[:], sizes[:]); count != 2 || sizes[0] != 1 || sizes[1] != 2 || string(dst[:3]) != "ghi" {
		t.Fatalf("last batch: %d, %v, %q", count, sizes, dst)
	}
}

func TestMobilePacketFull(t *testing.T) {
	p := mobilePacketPort(t)
	for range 64 {
		if err := p.WritePacket(nil, []byte{1}); err != nil {
			t.Fatal(err)
		}
	}
	large := make([]byte, 65535)
	allocs := testing.AllocsPerRun(100, func() {
		if err := p.WritePacket(nil, large); err != io.ErrShortWrite {
			t.Fatalf("full output queue: %v", err)
		}
	})
	if allocs != 0 {
		t.Fatalf("rejected packets caused %g allocations per call", allocs)
	}
}

// Independent release acceptance values: do not infer them from the queue.
const (
	inputDepth    = 128
	ordinaryDepth = 192
	reservedDepth = 16
)

func TestMobilePacketReserve(t *testing.T) {
	p := mobilePacketPort(t)
	var frame [257]byte
	for i := range ordinaryDepth {
		frame[0] = byte(i)
		if err := p.WritePacket(frame[:40], frame[40:]); err != nil {
			t.Fatal(err)
		}
	}
	// The combined header and payload size decides admission.
	if err := p.WritePacket(frame[:40], frame[40:]); err != io.ErrShortWrite {
		t.Fatalf("257 bytes entered the reserve: %v", err)
	}
	for i := range reservedDepth {
		frame[0] = byte(i + ordinaryDepth)
		if err := p.WritePacket(frame[:40], frame[40:256]); err != nil {
			t.Fatal(err)
		}
	}
	if err := p.WritePacket(nil, frame[:40]); err != io.ErrShortWrite {
		t.Fatalf("accepted beyond the reserve: %v", err)
	}
	if in, out, short := p.QueueDrops(); in != 0 || out != 2 || short != 1 {
		t.Fatalf("unexpected drops: %d / %d / %d", in, out, short)
	}

	var dst [32 * 257]byte
	var sizes [32]uint16
	for first := 0; first < ordinaryDepth; first += 32 {
		if n := p.ReadBatch(dst[:], sizes[:]); n != 32 {
			t.Fatalf("batch size %d", n)
		}
		for i, n := range sizes {
			if n != 257 || dst[i*257] != byte(first+i) {
				t.Fatalf("bulk order at %d", first+i)
			}
		}
	}
	// Make the first reserve packet pending, then admit another large
	// packet. Single reads and batch reads must share this order.
	if p.ReadBatch(dst[:255], sizes[:]) != 0 {
		t.Fatal("expected a pending reserve packet")
	}
	frame[0] = ordinaryDepth + reservedDepth
	if err := p.WritePacket(nil, frame[:]); err != nil {
		t.Fatal(err)
	}
	for i := ordinaryDepth; i <= ordinaryDepth+reservedDepth; i++ {
		b, err := p.ReadOutput(dst[:])
		if err != nil || len(b) < 256 || b[0] != byte(i) {
			t.Fatalf("output %d: size %d, err %v", i, len(b), err)
		}
	}
}

func TestMobilePacketConcurrentReserve(t *testing.T) {
	p := mobilePacketPort(t)
	var bulk [1200]byte
	for range ordinaryDepth {
		if err := p.WritePacket(nil, bulk[:]); err != nil {
			t.Fatal(err)
		}
	}
	var writers sync.WaitGroup
	for i := range 32 {
		writers.Go(func() {
			if err := p.WritePacket(nil, bulk[:]); err != io.ErrShortWrite {
				t.Errorf("bulk entered reserve: %v", err)
			}
			if err := p.WritePacket(nil, []byte{byte(i)}); err != nil && err != io.ErrShortWrite {
				t.Error(err)
			}
			p.QueueDrops()
		})
	}
	writers.Wait()
	if in, out, short := p.QueueDrops(); in != 0 || out != 64-reservedDepth || short != 32-reservedDepth {
		t.Fatalf("unexpected drops: %d / %d / %d", in, out, short)
	}
	if err := p.Close(); err != nil || p.WritePacket(nil, bulk[:40]) != io.ErrClosedPipe {
		t.Fatalf("close full queue: %v", err)
	}
	if _, out, short := p.QueueDrops(); out != 64-reservedDepth || short != 32-reservedDepth {
		t.Fatal("closed writes counted as overflow")
	}
}

// Match the extension's single Go processor and 32-packet bridge reads.
// The reader becomes runnable before the second burst. Scheduling order
// can vary, so check progress over the whole burst.
func TestMobilePacketBurstDrain(t *testing.T) {
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	for _, tc := range []struct{ size, limit int }{{1400, ordinaryDepth}, {96, ordinaryDepth + reservedDepth}} {
		t.Run(fmt.Sprint(tc.size), func(t *testing.T) {
			p := mobilePacketPort(t)
			frame := make([]byte, tc.size)
			const batch = 32
			dst := make([]byte, batch*tc.size)
			var sizes [batch]uint16
			var accepted []byte
			for i := range tc.limit {
				frame[0] = byte(i)
				if err := p.WritePacket(frame[:40], frame[40:]); err != nil {
					t.Fatal(err)
				}
				accepted = append(accepted, frame[0])
			}
			done := make(chan int, 1)
			go func() { done <- p.ReadBatch(dst, sizes[:]) }()
			for i := range batch {
				frame[0] = byte(tc.limit + i)
				if err := p.WritePacket(frame[:40], frame[40:]); err == nil {
					accepted = append(accepted, frame[0])
				} else if err != io.ErrShortWrite {
					t.Fatal(err)
				}
			}
			if n := <-done; n != batch || len(accepted) == tc.limit {
				t.Fatalf("read %d packets, admitted %d from second burst", n, len(accepted)-tc.limit)
			}
			for i, n := range sizes {
				if int(n) != tc.size || dst[i*tc.size] != accepted[i] {
					t.Fatalf("batch order at %d", i)
				}
			}
			for _, want := range accepted[batch:] {
				if v, err := p.ReadOutput(dst); err != nil || len(v) != tc.size || v[0] != want {
					t.Fatalf("output %d: size %d, err %v", want, len(v), err)
				}
			}
			drops := uint64(tc.limit + batch - len(accepted))
			var shorts uint64
			if tc.size <= 256 {
				shorts = drops
			}
			if in, out, short := p.QueueDrops(); in != 0 || out != drops || short != shorts {
				t.Fatalf("unexpected drops: %d / %d / %d", in, out, short)
			}
		})
	}
}

func TestMobilePacketUplinkDrops(t *testing.T) {
	p := mobilePacketPort(t)
	for range inputDepth - 1 {
		if err := p.FeedPacket([]byte{1}); err != nil {
			t.Fatal(err)
		}
	}
	n, size, closed := p.FeedBatch([]byte{1, 2, 3, 4}, []uint16{2, 1, 1})
	if n != 1 || size != 2 || closed {
		t.Fatalf("partial feed: %d, %d, %t", n, size, closed)
	}
	if err := p.FeedPacket([]byte{1}); err != io.ErrShortWrite {
		t.Fatalf("uplink exceeded %d slots: %v", inputDepth, err)
	}
	if in, out, short := p.QueueDrops(); in != 3 || out != 0 || short != 0 {
		t.Fatalf("unexpected drops: %d / %d / %d", in, out, short)
	}
}

func TestMobilePacketClose(t *testing.T) {
	for attempt := range 64 {
		p := mobilePacketPort(t)
		src := []byte("ab")
		if attempt%2 == 0 {
			if err := p.WritePacket(nil, src); err != nil {
				t.Fatal(err)
			}
			if p.ReadBatch(make([]byte, 1), make([]uint16, 1)) != 0 {
				t.Fatal("expected a pending packet")
			}
		} else if attempt%4 == 3 {
			// Also race Close against a writer at the short-packet limit.
			for range ordinaryDepth + reservedDepth {
				if err := p.WritePacket(nil, src); err != nil {
					t.Fatal(err)
				}
			}
		}

		var workers sync.WaitGroup
		workers.Go(func() { p.ReadBatch(make([]byte, 2), make([]uint16, 1)) })
		workers.Go(func() { _, _ = p.ReadOutput(make([]byte, 2)) })
		workers.Go(func() { _, _ = p.ReadPacket(make([]byte, 2)) })
		workers.Go(func() { _ = p.FeedPacket(src) })
		workers.Go(func() { _ = p.WritePacket(nil, src) })
		workers.Go(func() { p.QueueDrops() })
		workers.Go(func() { _ = p.Close() })
		done := make(chan struct{})
		go func() { workers.Wait(); close(done) }()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Fatal("close did not unblock packet processing")
		}
		if p.WritePacket(nil, src) != io.ErrClosedPipe || p.FeedPacket(src) != io.ErrClosedPipe {
			t.Fatal("closed port accepted a packet")
		}
		if p.ReadBatch(src, make([]uint16, 1)) != -1 {
			t.Fatal("closed port retained an output packet")
		}
		if _, err := p.ReadPacket(src); err != io.EOF {
			t.Fatalf("closed input: %v", err)
		}
	}
}

func exchangeMobilePacket(t *testing.T, p *tun.PacketPort, packet, dst []byte) []byte {
	t.Helper()
	if err := p.FeedPacket(packet); err != nil {
		t.Fatal(err)
	}
	timer := time.AfterFunc(5*time.Second, func() { _ = p.Close() })
	defer timer.Stop()
	var sizes [1]uint16
	if count := p.ReadBatch(dst, sizes[:]); count != 1 {
		t.Fatalf("expected one reply, got %d", count)
	}
	return dst[:sizes[0]]
}

func TestMobileUDP(t *testing.T) {
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	go func() {
		var b [2048]byte
		for {
			n, peer, err := server.ReadFrom(b[:])
			if err != nil {
				return
			}
			if _, err := server.WriteTo(b[:n], peer); err != nil {
				return
			}
		}
	}()
	cfg := fmt.Sprintf(`{"inbounds":[{"protocol":"tun","settings":{"name":"packetFlow","mtu":1400}}],"outbounds":[{"protocol":"freedom","settings":{"redirect":"%s"}}]}`, server.LocalAddr())
	for i := 0; i < 2; i++ {
		func() {
			x, err := mobilejson.Start([]byte(cfg))
			if err != nil {
				t.Fatal(err)
			}
			defer x.Close()
			port := tun.Active.Load()
			if port == nil {
				t.Fatal("No packet port")
			}
			defer port.Close()
			packet := []byte{69, 0, 0, 32, 0, 0, 0, 0, 64, 17, 0, 0, 198, 18, 0, 1, 192, 0, 2, 1, 128, 1, 20, 20, 0, 12, 0, 0, 97, 98, 99, byte(i)}
			var sum uint32
			for n := 0; n < 20; n += 2 {
				sum += uint32(binary.BigEndian.Uint16(packet[n:]))
			}
			binary.BigEndian.PutUint16(packet[10:], ^uint16(sum>>16+sum&65535))
			var dst [256]byte
			reply := exchangeMobilePacket(t, port, packet, dst[:])
			if len(reply) != 32 || !bytes.Equal(reply[28:], packet[28:]) || !bytes.Equal(reply[16:20], packet[12:16]) || !bytes.Equal(reply[22:24], packet[20:22]) {
				t.Fatalf("unexpected UDP reply %x", reply)
			}
		}()
	}
}

// A type 65 query should receive a local NODATA response, never wait on
// the provider, system resolver or a remote endpoint.
func checkHTTPSQuery(t *testing.T, p *tun.PacketPort) {
	t.Helper()
	checkHTTPSFlow(t, p, 32769)
}

func checkHTTPSFlow(t *testing.T, p *tun.PacketPort, port uint16) {
	t.Helper()
	packet := []byte{69, 0, 0, 0, 0, 0, 0, 0, 64, 17, 0, 0, 198, 18, 0, 1, 1, 1, 1, 1, 128, 1, 0, 53, 0, 0, 0, 0}
	binary.BigEndian.PutUint16(packet[20:], port)
	packet = append(packet, 0x47, 0x11, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0)
	packet = append(packet, "\x07example\x03org\x00\x00\x41\x00\x01"...)
	binary.BigEndian.PutUint16(packet[2:], uint16(len(packet)))
	binary.BigEndian.PutUint16(packet[24:], uint16(len(packet)-20))
	var sum uint32
	for n := 0; n < 20; n += 2 {
		sum += uint32(binary.BigEndian.Uint16(packet[n:]))
	}
	binary.BigEndian.PutUint16(packet[10:], ^uint16(sum>>16+sum&65535))
	var dst [256]byte
	reply := exchangeMobilePacket(t, p, packet, dst[:])
	if len(reply) < 40 || binary.BigEndian.Uint16(reply[22:]) != port || !bytes.Equal(reply[28:30], packet[28:30]) ||
		reply[30]&128 == 0 || reply[31]&15 != 0 || binary.BigEndian.Uint16(reply[34:36]) != 0 {
		t.Fatal("expected a matching NOERROR response with no answers")
	}
}

func TestMobileSwiftProfiles(t *testing.T) {
	dir := os.Getenv("IOS_SMART_OUTPUT")
	if dir == "" {
		t.Skip("requires Swift fixtures")
	}
	defer idrugpath.Physical.Set(true)
	for i := 0; i < 6; i++ {
		data, err := os.ReadFile(fmt.Sprintf("%s/smart-%d.json", dir, i))
		if err != nil {
			t.Fatal(err)
		}
		idrugpath.Physical.Set(false)
		compiled, err := mobilejson.Compile(data)
		if err != nil {
			t.Fatalf("compile Smart profile %d: %v", i, err)
		}
		t.Logf("smart-%d JSON=%d binary=%d", i, len(data), len(compiled))
		x, err := mobilejson.Start(compiled)
		if err != nil {
			t.Fatalf("Swift profile %d: %v", i, err)
		}
		p := tun.Active.Load()
		if p == nil {
			_ = x.Close()
			t.Fatal("no active packet port")
		}
		func() {
			defer x.Close()
			defer p.Close()
			checkHTTPSQuery(t, p)
			router := x.GetFeature(routing.RouterType()).(routing.Router)
			var spec struct{ Outbounds []struct{ Tag string } }
			if err := json.Unmarshal(data, &spec); err != nil {
				t.Fatal(err)
			}
			for _, host := range []string{"chat.openai.com", "www.tiktok.com", "2ip.ru", "192.168.1.1", "dns"} {
				target := xnet.TCPDestination(xnet.ParseAddress(host), 443)
				if host == "dns" {
					target = xnet.UDPDestination(xnet.ParseAddress("1.1.1.1"), 53)
				}
				ctx := session.ContextWithInbound(context.Background(), &session.Inbound{Tag: "packet", Name: "tun", Source: xnet.TCPDestination(xnet.ParseAddress("198.18.0.1"), 38121)})
				ctx = session.ContextWithOutbounds(ctx, []*session.Outbound{{Target: target}})
				route, err := router.PickRoute(routingsession.AsRoutingContext(ctx))
				if err != nil {
					t.Fatalf("Smart %d %s: %v", i, host, err)
				}
				got := route.GetOutboundTag()
				want := spec.Outbounds[0].Tag
				switch {
				case host == "dns":
					want = "idrug-dns-out"
				case i != 1 && (host == "2ip.ru" || host == "192.168.1.1"):
					want = "direct"
				case i == 0 && strings.HasPrefix(got, "auto-entry-"):
					continue
				}
				if got != want {
					t.Errorf("Smart %d %s got %q want %q", i, host, got, want)
				}
			}
		}()
		debug.FreeOSMemory()
		t.Logf("Swift smart-%d started, answered HTTPS DNS query and stopped", i)
	}
	if _, err := os.Stat(fmt.Sprintf("%s/compact-0.json", dir)); err == nil {
		resData, err := os.ReadFile(fmt.Sprintf("%s/compact-resources.json", dir))
		if err != nil {
			t.Fatal(err)
		}
		var cachedGeo []byte
		for i := 0; i < 6; i++ {
			cfgData, err := os.ReadFile(fmt.Sprintf("%s/compact-%d.json", dir, i))
			if err != nil {
				t.Fatal(err)
			}
			idrugpath.Physical.Set(false)
			resources := cachedGeo
			if resources == nil {
				resources = resData
			}
			pkg, err := mobilejson.CompilePackage(cfgData, resources)
			if err != nil {
				t.Fatalf("compile compact Smart profile %d: %v", i, err)
			}
			if cachedGeo == nil {
				if len(pkg) < 14 || string(pkg[:10]) != "iDrugPkg2\x00" {
					t.Fatal("missing Smart protobuf package header")
				}
				n := int(binary.LittleEndian.Uint32(pkg[10:14]))
				if n <= 0 || n >= len(pkg)-14 {
					t.Fatal("invalid Smart protobuf length")
				}
				cachedGeo = bytes.Clone(pkg[14+n:])
				reused, err := mobilejson.CompilePackage(cfgData, cachedGeo)
				if err != nil || !bytes.Equal(pkg, reused) {
					t.Fatalf("compiled geo cache round trip: %v", err)
				}
			}
			x, err := mobilejson.Start(pkg)
			if err != nil {
				t.Fatalf("start compact Smart profile %d: %v", i, err)
			}
			p := tun.Active.Load()
			if p == nil {
				_ = x.Close()
				mobilejson.ClearCompactGeo()
				t.Fatal("no active packet port")
			}
			func() {
				defer mobilejson.ClearCompactGeo()
				defer x.Close()
				defer p.Close()
				checkHTTPSQuery(t, p)
				router := x.GetFeature(routing.RouterType()).(routing.Router)
				var spec struct{ Outbounds []struct{ Tag string } }
				if err := json.Unmarshal(cfgData, &spec); err != nil {
					t.Fatal(err)
				}
				for _, host := range []string{"chat.openai.com", "www.tiktok.com", "2ip.ru", "sberbank.ru", "192.168.1.1", "dns"} {
					target := xnet.TCPDestination(xnet.ParseAddress(host), 443)
					if host == "dns" {
						target = xnet.UDPDestination(xnet.ParseAddress("1.1.1.1"), 53)
					}
					ctx := session.ContextWithInbound(context.Background(), &session.Inbound{Tag: "packet", Name: "tun", Source: xnet.TCPDestination(xnet.ParseAddress("198.18.0.1"), 38121)})
					ctx = session.ContextWithOutbounds(ctx, []*session.Outbound{{Target: target}})
					route, err := router.PickRoute(routingsession.AsRoutingContext(ctx))
					if err != nil {
						t.Fatalf("Compact Smart %d %s: %v", i, host, err)
					}
					got := route.GetOutboundTag()
					want := spec.Outbounds[0].Tag
					switch {
					case host == "dns":
						want = "idrug-dns-out"
					case i != 1 && (host == "2ip.ru" || host == "sberbank.ru" || host == "192.168.1.1"):
						want = "direct"
					case i == 0 && strings.HasPrefix(got, "auto-entry-"):
						continue
					}
					if got != want {
						t.Errorf("Compact Smart %d %s got %q want %q", i, host, got, want)
					}
				}
			}()
			debug.FreeOSMemory()
			t.Logf("Swift compact-%d (%d KB pkg) verified", i, len(pkg)/1024)
		}
	}
}

func TestMobileCompactGeoDNSIndices(t *testing.T) {
	resJSON := []byte(`{"domain":{"ru-proxy":["domain:blocked.ru"],"ru-direct":["domain:gosuslugi.ru"],"private":["domain:localhost"]},"ip":{"ru-direct":["77.88.8.0/24"],"ru-proxy":["1.1.1.0/24"],"private":["192.168.0.0/16"]}}`)
	geoBin, err := geodata.CompileCompactGeoFromJSON(resJSON)
	if err != nil {
		t.Fatal(err)
	}
	geo, err := geodata.LoadCompactGeo(geoBin)
	if err != nil {
		t.Fatal(err)
	}
	geodata.ActiveCompactGeo.Store(geo)
	defer geodata.ActiveCompactGeo.Store(nil)

	rules, err := geodata.ParseDomainRules([]string{
		"domain:2ip.ru",
		"domain:openai.com",
		"geosite:ru-proxy",
		"geosite:ru-direct",
		"domain:ru",
	}, geodata.Domain_Domain)
	if err != nil {
		t.Fatal(err)
	}
	m, err := geodata.DomainReg.BuildDomainMatcher(rules)
	if err != nil {
		t.Fatal(err)
	}
	// Verify exact per-rule indices (critical for app/dns server selection).
	cases := []struct {
		domain string
		want   uint32
	}{
		{"2ip.ru", 0},
		{"chat.openai.com", 1},
		{"sub.blocked.ru", 2},
		{"lk.gosuslugi.ru", 3},
		{"sberbank.ru", 4},
	}
	for _, tc := range cases {
		got := m.Match(tc.domain)
		found := false
		for _, idx := range got {
			if idx == tc.want {
				found = true
				break
			}
		}
		if !found {
			t.Errorf("Match(%q) = %v, want index %d", tc.domain, got, tc.want)
		}
	}
	// Ensure openai.com NEVER returns index 0 (which belongs to 2ip.ru / 77.88.8.8)!
	for _, idx := range m.Match("chat.openai.com") {
		if idx == 0 {
			t.Fatalf("chat.openai.com wrongly matched rule index 0!")
		}
	}
}

func TestMobileSmartMemoryBudget(t *testing.T) {
	mixedPath := os.Getenv("IOS_MIXED_FIXTURE")
	routingGzPath := os.Getenv("IOS_ROUTING_GZ")
	if mixedPath == "" || routingGzPath == "" {
		t.Skip("IOS_MIXED_FIXTURE / IOS_ROUTING_GZ not set")
	}

	rawProfiles, err := os.ReadFile(mixedPath)
	if err != nil {
		t.Fatal(err)
	}
	var profiles []map[string]any
	if err := json.Unmarshal(rawProfiles, &profiles); err != nil || len(profiles) == 0 {
		t.Fatal("failed to decode mixed.json")
	}
	prof := profiles[0]

	gzFile, err := os.Open(routingGzPath)
	if err != nil {
		t.Fatal(err)
	}
	defer gzFile.Close()
	gzReader, err := gzip.NewReader(gzFile)
	if err != nil {
		t.Fatal(err)
	}
	defer gzReader.Close()
	var resBytes bytes.Buffer
	if _, err := resBytes.ReadFrom(gzReader); err != nil {
		t.Fatal(err)
	}

	dnsObj := prof["dns"].(map[string]any)
	dnsObj["servers"] = append(dnsObj["servers"].([]any), "https://1.1.1.1/dns-query")
	prof["inbounds"] = []map[string]any{
		{"protocol": "tun", "tag": "packet", "settings": map[string]any{"name": "packetFlow", "mtu": 1400}},
	}
	if obs, ok := prof["observatory"].(map[string]any); ok {
		obs["probeInterval"] = "180s"
		obs["enableConcurrency"] = false
	}
	prof["log"] = map[string]any{"loglevel": "none"}

	cfgJSON, err := json.Marshal(prof)
	if err != nil {
		t.Fatal(err)
	}
	pkg, err := mobilejson.CompilePackage(cfgJSON, resBytes.Bytes())
	if err != nil {
		t.Fatalf("CompilePackage failed: %v", err)
	}
	t.Logf("Compact Smart package: cfgJSON=%d KB pkg=%d KB", len(cfgJSON)/1024, len(pkg)/1024)

	runtime.GOMAXPROCS(1)
	debug.SetGCPercent(15)
	debug.SetMemoryLimit(9 << 20)

	defer idrugpath.Physical.Set(true)
	for cycle := 1; cycle <= 10; cycle++ {
		var before runtime.MemStats
		runtime.ReadMemStats(&before)
		idrugpath.Physical.Set(true)
		x, err := mobilejson.Start(pkg)
		if err != nil {
			t.Fatalf("cycle %d start failed: %v", cycle, err)
		}
		debug.FreeOSMemory()
		var m runtime.MemStats
		runtime.ReadMemStats(&m)
		heapMiB := float64(m.HeapAlloc) / (1024 * 1024)
		allocDeltaMiB := float64(m.TotalAlloc-before.TotalAlloc) / (1024 * 1024)
		t.Logf("Compact Smart cycle %d: HeapAlloc=%.2f MiB HeapInuse=%.2f MiB TotalAllocDelta=%.2f MiB",
			cycle, heapMiB, float64(m.HeapInuse)/(1024*1024), allocDeltaMiB)
		if heapMiB > 8.0 {
			_ = x.Close()
			mobilejson.ClearCompactGeo()
			t.Fatalf("Compact Smart HeapAlloc %.2f MiB exceeds 8 MiB budget", heapMiB)
		}
		if allocDeltaMiB > 6.0 {
			_ = x.Close()
			mobilejson.ClearCompactGeo()
			t.Fatalf("Compact Smart startup TotalAllocDelta %.2f MiB exceeds 6 MiB budget", allocDeltaMiB)
		}
		idrugpath.Physical.Set(false)
		if p := tun.Active.Load(); p != nil {
			_ = p.Close()
		}
		if err := x.Close(); err != nil {
			t.Fatalf("cycle %d close failed: %v", cycle, err)
		}
		mobilejson.ClearCompactGeo()
	}
}

func TestMobileRejectBrokenBinary(t *testing.T) {
	if x, err := mobilejson.Start([]byte("iDrugPB1\x00")); err == nil {
		_ = x.Close()
		t.Fatal("accepted empty binary profile")
	}
}

func TestMobileCancelBackoff(t *testing.T) {
	for _, stopTunnel := range []bool{false, true} {
		idrugpath.Physical.Set(true)
		ctx, cancel := context.WithCancel(context.Background())
		waiting := make(chan struct{})
		finished := make(chan error, 1)
		attempts := 0
		go func() {
			finished <- retry.MobileDial(ctx, 5, 10000, func() error {
				attempts++
				if attempts == 2 {
					close(waiting)
				}
				return errors.New("unavailable")
			})
		}()
		select {
		case <-waiting:
		case <-time.After(time.Second):
			cancel()
			t.Fatal("missing immediate retry")
		}
		if stopTunnel {
			idrugpath.Physical.Set(false)
			idrugpath.Physical.Set(true)
		} else {
			cancel()
		}
		select {
		case err := <-finished:
			cancel()
			if !errors.Is(err, context.Canceled) || attempts != 2 {
				t.Fatalf("attempts=%d err=%v", attempts, err)
			}
		case <-time.After(time.Second):
			cancel()
			t.Fatal("retry survived cancellation")
		}
	}
}

// This measures Go-managed memory only. iOS phys_footprint is authoritative for the extension.
func TestMobileSmartDNSLoad(t *testing.T) {
	dir := os.Getenv("IOS_SMART_OUTPUT")
	if dir == "" {
		t.Skip("no Smart fixtures")
	}
	cfg, err := os.ReadFile(dir + "/compact-0.json")
	if os.IsNotExist(err) {
		t.Skip("no compact Smart fixtures")
	}
	if err != nil {
		t.Fatal(err)
	}
	res, err := os.ReadFile(dir + "/compact-resources.json")
	if err != nil {
		t.Fatal(err)
	}
	idrugpath.Physical.Set(false)
	defer idrugpath.Physical.Set(true)
	pkg, err := mobilejson.CompilePackage(cfg, res)
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.GOMAXPROCS(runtime.GOMAXPROCS(1))
	defer debug.SetGCPercent(debug.SetGCPercent(15))
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(9 << 20))
	debug.FreeOSMemory()
	x, err := mobilejson.Start(pkg)
	if err != nil {
		t.Fatal(err)
	}
	defer mobilejson.ClearCompactGeo()
	defer x.Close()
	port := tun.Active.Load()
	if port == nil {
		t.Fatal("no active packet port")
	}
	defer port.Close()
	_, heap := checkDNSBurst(t, port)
	// A regression of this size leaves very little room for Swift and NetworkExtension.
	// This is an offline regression check, not an iOS process measurement.
	if heap >= 12_000_000 {
		t.Fatalf("resident DNS flows retained too much Go heap: %d bytes", heap)
	}
}

func checkDNSBurst(t *testing.T, port *tun.PacketPort) (uint64, uint64) {
	t.Helper()
	var peak, heap uint64
	for round := 0; round < 4; round++ {
		for i := 0; i < 1024; i++ {
			checkHTTPSFlow(t, port, uint16(42000+i))
			if i%8 == 7 {
				var m runtime.MemStats
				runtime.ReadMemStats(&m)
				peak = max(peak, m.Sys-m.HeapReleased)
				heap = max(heap, m.HeapAlloc)
			}
		}
	}
	t.Logf("4096 local DNS replies / 1024 source ports, sampled Go bytes=%d heap=%d", peak, heap)
	return peak, heap
}

// Use a local endpoint for each data outbound. Keep the fixture's Smart
// routing, sniffing and DNS handling while TCP sessions remain open.
func TestMobileSmartConcurrent(t *testing.T) {
	dir := os.Getenv("IOS_SMART_OUTPUT")
	if dir == "" {
		t.Skip("no Smart fixtures")
	}
	defer mobilejson.ClearCompactGeo()
	tun.RunMobileTCP(t, func(ln *net.TCPListener) *core.Instance {
		raw, err := os.ReadFile(dir + "/compact-2.json")
		if err != nil {
			t.Fatal(err)
		}
		res, err := os.ReadFile(dir + "/compact-resources.json")
		if err != nil {
			t.Fatal(err)
		}
		var cfg map[string]any
		if err := json.Unmarshal(raw, &cfg); err != nil {
			t.Fatal(err)
		}
		delete(cfg, "observatory")
		delete(cfg, "burstObservatory")
		for _, v := range cfg["outbounds"].([]any) {
			o := v.(map[string]any)
			if o["protocol"] != "dns" && o["protocol"] != "blackhole" {
				delete(o, "streamSettings")
				o["protocol"] = "freedom"
				o["settings"] = map[string]string{"redirect": ln.Addr().String()}
			}
		}
		raw, err = json.Marshal(cfg)
		if err != nil {
			t.Fatal(err)
		}
		pkg, err := mobilejson.CompilePackage(raw, res)
		if err != nil {
			t.Fatal(err)
		}
		x, err := mobilejson.Start(pkg)
		if err != nil {
			t.Fatal(err)
		}
		return x
	}, func(p *tun.PacketPort) {
		peak, _ := checkDNSBurst(t, p)
		// Go only. Leave additional headroom for packetFlow and Swift.
		if peak >= 34_000_000 {
			t.Fatalf("combined Go memory regression: %d bytes", peak)
		}
	})
}
