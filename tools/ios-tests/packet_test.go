package tun_test

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"runtime"
	"runtime/debug"
	"strings"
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
	"github.com/xtls/xray-core/common/idrugpath"
	xnet "github.com/xtls/xray-core/common/net"
	"github.com/xtls/xray-core/common/retry"
	"github.com/xtls/xray-core/common/session"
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
	for _, n := range []int{1, 64, 256, 257, 1280, 1500, 1536, 1537, 65535} {
		a, b := tun.AcquirePacket(n), tun.AcquirePacket(n)
		if len(a) != n || len(b) != n || (n <= 256 && cap(a) > 256) || (n <= 1536 && cap(a) > 1536) {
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
			port.In <- packet
			select {
			case reply := <-port.Out:
				if len(reply) != 32 || !bytes.Equal(reply[28:], packet[28:]) || !bytes.Equal(reply[16:20], packet[12:16]) || !bytes.Equal(reply[22:24], packet[20:22]) {
					t.Fatalf("unexpected UDP reply %x", reply)
				}
				tun.ReleasePacket(reply)
			case <-time.After(5 * time.Second):
				t.Fatal("No UDP echo")
			}
		}()
	}
}

// A type 65 query should receive a local NODATA response, never wait on
// the provider, system resolver or a remote endpoint.
func checkHTTPSQuery(t *testing.T, p *tun.PacketPort) {
	t.Helper()
	packet := []byte{69, 0, 0, 0, 0, 0, 0, 0, 64, 17, 0, 0, 198, 18, 0, 1, 1, 1, 1, 1, 128, 1, 0, 53, 0, 0, 0, 0}
	packet = append(packet, 0x47, 0x11, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0)
	packet = append(packet, "\x07example\x03org\x00\x00\x41\x00\x01"...)
	binary.BigEndian.PutUint16(packet[2:], uint16(len(packet)))
	binary.BigEndian.PutUint16(packet[24:], uint16(len(packet)-20))
	var sum uint32
	for n := 0; n < 20; n += 2 {
		sum += uint32(binary.BigEndian.Uint16(packet[n:]))
	}
	binary.BigEndian.PutUint16(packet[10:], ^uint16(sum>>16+sum&65535))
	p.In <- packet
	select {
	case reply := <-p.Out:
		defer tun.ReleasePacket(reply)
		if len(reply) < 40 || !bytes.Equal(reply[28:30], packet[28:30]) ||
			reply[30]&128 == 0 || reply[31]&15 != 0 || binary.BigEndian.Uint16(reply[34:36]) != 0 {
			t.Fatal("expected a matching NOERROR response with no answers")
		}
	case <-time.After(4 * time.Second):
		t.Fatal("Smart DNS: timeout waiting for HTTPS query response")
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
	var res map[string]map[string][]string
	if err := json.NewDecoder(gzReader).Decode(&res); err != nil {
		t.Fatal(err)
	}

	expand := func(items []any, kind string) []string {
		var out []string
		for _, raw := range items {
			s, ok := raw.(string)
			if !ok {
				continue
			}
			if strings.HasPrefix(s, "geosite:") || strings.HasPrefix(s, "geoip:") {
				code := s[strings.IndexByte(s, ':')+1:]
				out = append(out, res[kind][code]...)
			} else {
				out = append(out, s)
			}
		}
		return out
	}

	routing := prof["routing"].(map[string]any)
	for _, rAny := range routing["rules"].([]any) {
		r := rAny.(map[string]any)
		if d, ok := r["domain"].([]any); ok {
			r["domain"] = expand(d, "domain")
		}
		if ip, ok := r["ip"].([]any); ok {
			r["ip"] = expand(ip, "ip")
		}
	}
	dnsObj := prof["dns"].(map[string]any)
	servers := dnsObj["servers"].([]any)
	for _, sAny := range servers {
		if sMap, ok := sAny.(map[string]any); ok {
			if d, ok := sMap["domains"].([]any); ok {
				sMap["domains"] = expand(d, "domain")
			}
		}
	}
	dnsObj["servers"] = append(servers, "https://1.1.1.1/dns-query")
	prof["inbounds"] = []map[string]any{
		{"protocol": "tun", "tag": "packet", "settings": map[string]any{"name": "packetFlow", "mtu": 1400}},
	}
	if obs, ok := prof["observatory"].(map[string]any); ok {
		obs["probeInterval"] = "180s"
		obs["enableConcurrency"] = false
	}
	prof["log"] = map[string]any{"loglevel": "none"}

	payload, err := json.Marshal(prof)
	if err != nil {
		t.Fatal(err)
	}

	runtime.GOMAXPROCS(2)
	debug.SetGCPercent(40)
	debug.SetMemoryLimit(24 << 20)

	defer idrugpath.Physical.Set(true)
	for cycle := 1; cycle <= 10; cycle++ {
		idrugpath.Physical.Set(true)
		x, err := mobilejson.Start(payload)
		if err != nil {
			t.Fatalf("cycle %d start failed: %v", cycle, err)
		}
		debug.FreeOSMemory()
		var m runtime.MemStats
		runtime.ReadMemStats(&m)
		heapMiB := float64(m.HeapAlloc) / (1024 * 1024)
		t.Logf("Smart profile cycle %d active HeapAlloc=%.2f MiB HeapInuse=%.2f MiB",
			cycle, heapMiB, float64(m.HeapInuse)/(1024*1024))
		if heapMiB > 16.0 {
			_ = x.Close()
			t.Fatalf("Smart profile HeapAlloc %.2f MiB exceeds 16 MiB mobile budget (50 MiB iOS NE limit)", heapMiB)
		}
		idrugpath.Physical.Set(false)
		if p := tun.Active.Load(); p != nil {
			_ = p.Close()
		}
		if err := x.Close(); err != nil {
			t.Fatalf("cycle %d close failed: %v", cycle, err)
		}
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
