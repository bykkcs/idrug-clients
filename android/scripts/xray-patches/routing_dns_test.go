package xray

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	wire "github.com/miekg/dns"
	"github.com/xtls/xray-core/features/dns"
	"golang.org/x/net/http2"
	"golang.org/x/net/proxy"
)

// These tests use the real Kotlin builder output, SOCKS listener, FakeDNS,
// router and HTTP/2 DNS client. Only the external proxy and DNS provider are
// loopback fixtures. h2c exercises DoH framing without a test CA in production.
type routingDNSRig struct {
	proxyAddress     string
	dohAddress       string
	failedDoHAddress string
	tcpDNSAddress    string
	queries          atomic.Int32
	failedQueries    atomic.Int32
	lastTarget       atomic.Value
	answerIP         net.IP
}

// Synthetic credentials shared by this loopback routing fixture and its clients.
const routingFixtureUser = "routing-fixture"
const routingFixturePassword = "synthetic-routing-password"

func routingTestListener(t *testing.T, handle func(net.Conn)) net.Listener {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var connections sync.Map
	var workers sync.WaitGroup
	workers.Add(1)
	go func() {
		defer workers.Done()
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			connections.Store(conn, true)
			workers.Add(1)
			go func() {
				defer workers.Done()
				defer connections.Delete(conn)
				defer conn.Close()
				_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
				handle(conn)
			}()
		}
	}()
	t.Cleanup(func() {
		listener.Close()
		connections.Range(func(key, _ any) bool { key.(net.Conn).Close(); return true })
		workers.Wait()
	})
	return listener
}

func newRoutingDNSRig(t *testing.T, ip string) *routingDNSRig {
	t.Helper()
	rig := &routingDNSRig{answerIP: net.ParseIP(ip)}
	doh := func(fail bool) string {
		listener := routingTestListener(t, func(conn net.Conn) {
			server := &http2.Server{}
			server.ServeConn(conn, &http2.ServeConnOpts{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				defer req.Body.Close()
				if fail {
					rig.failedQueries.Add(1)
					w.WriteHeader(http.StatusServiceUnavailable)
					return
				}
				data, err := io.ReadAll(io.LimitReader(req.Body, 65536))
				if err != nil {
					w.WriteHeader(400)
					return
				}
				var query wire.Msg
				if err := query.Unpack(data); err != nil {
					w.WriteHeader(400)
					return
				}
				answer := rig.answer(&query)
				packet, _ := answer.Pack()
				w.Header().Set("Content-Type", "application/dns-message")
				_, _ = w.Write(packet)
			})})
		})
		return listener.Addr().String()
	}
	rig.dohAddress = doh(false)
	rig.failedDoHAddress = doh(true)
	tcp := routingTestListener(t, func(conn net.Conn) {
		c := &wire.Conn{Conn: conn}
		for {
			query, err := c.ReadMsg()
			if err != nil {
				return
			}
			if err := c.WriteMsg(rig.answer(query)); err != nil {
				return
			}
		}
	})
	rig.tcpDNSAddress = tcp.Addr().String()
	proxyServer := routingTestListener(t, rig.serveProxy)
	rig.proxyAddress = proxyServer.Addr().String()
	return rig
}

func (r *routingDNSRig) answer(query *wire.Msg) *wire.Msg {
	r.queries.Add(1)
	answer := new(wire.Msg)
	answer.SetReply(query)
	answer.RecursionAvailable = true
	if len(query.Question) != 1 {
		answer.Rcode = wire.RcodeFormatError
		return answer
	}
	q := query.Question[0]
	h := wire.RR_Header{Name: q.Name, Rrtype: q.Qtype, Class: wire.ClassINET, Ttl: 60}
	switch q.Qtype {
	case wire.TypeA:
		if ip := r.answerIP.To4(); ip != nil {
			answer.Answer = []wire.RR{&wire.A{Hdr: h, A: ip}}
		}
	case wire.TypeAAAA:
		if r.answerIP.To4() == nil {
			answer.Answer = []wire.RR{&wire.AAAA{Hdr: h, AAAA: r.answerIP}}
		}
	case wire.TypeTXT:
		answer.Answer = []wire.RR{&wire.TXT{Hdr: h, Txt: []string{"through-proxy"}}}
	case wire.TypeSRV:
		answer.Answer = []wire.RR{&wire.SRV{Hdr: h, Port: 443, Target: "service.idrug.invalid."}}
	}
	return answer
}

func (r *routingDNSRig) serveProxy(conn net.Conn) {
	var greeting [2]byte
	if _, err := io.ReadFull(conn, greeting[:]); err != nil || greeting[0] != 5 {
		return
	}
	methods := make([]byte, greeting[1])
	if _, err := io.ReadFull(conn, methods); err != nil {
		return
	}
	if _, err := conn.Write([]byte{5, 0}); err != nil {
		return
	}
	var header [4]byte
	if _, err := io.ReadFull(conn, header[:]); err != nil || header[1] != 1 {
		return
	}
	host, err := readSocksHost(conn, header[3])
	if err != nil {
		return
	}
	var port [2]byte
	if _, err := io.ReadFull(conn, port[:]); err != nil {
		return
	}
	target := net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(port[:]))))
	if _, err := conn.Write([]byte{5, 0, 0, 1, 127, 0, 0, 1, 0, 0}); err != nil {
		return
	}
	if binary.BigEndian.Uint16(port[:]) == 443 {
		r.lastTarget.Store(target)
		_, _ = io.Copy(conn, conn)
		return
	}
	if target != r.dohAddress && target != r.failedDoHAddress && target != r.tcpDNSAddress {
		return // Never dial the Internet from a regression test.
	}
	upstream, err := net.DialTimeout("tcp", target, time.Second)
	if err != nil {
		return
	}
	defer upstream.Close()
	_ = upstream.SetDeadline(time.Now().Add(10 * time.Second))
	finished := make(chan struct{})
	go func() { _, _ = io.Copy(upstream, conn); upstream.Close(); close(finished) }()
	_, _ = io.Copy(conn, upstream)
	conn.Close()
	<-finished
}

func readSocksHost(reader io.Reader, kind byte) (string, error) {
	size := 0
	switch kind {
	case 1:
		size = 4
	case 4:
		size = 16
	case 3:
		var length [1]byte
		if _, err := io.ReadFull(reader, length[:]); err != nil {
			return "", err
		}
		size = int(length[0])
	default:
		return "", fmt.Errorf("unknown SOCKS address type %d", kind)
	}
	data := make([]byte, size)
	if _, err := io.ReadFull(reader, data); err != nil {
		return "", err
	}
	if kind == 3 {
		return string(data), nil
	}
	return net.IP(data).String(), nil
}

func (r *routingDNSRig) config(t *testing.T, fixture string) (map[string]any, int) {
	t.Helper()
	path := filepath.Join("..", "..", "..", "generated-xray-configs", fixture)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("run :ui:testDebugUnitTest to export routing fixtures: %v", err)
	}
	var config map[string]any
	if err := json.Unmarshal(data, &config); err != nil {
		t.Fatal(err)
	}
	probe, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := probe.Addr().(*net.TCPAddr).Port
	probe.Close()
	config["inbounds"].([]any)[0].(map[string]any)["port"] = port
	inboundSettings := config["inbounds"].([]any)[0].(map[string]any)["settings"].(map[string]any)
	inboundSettings["auth"] = "password"
	inboundSettings["accounts"] = []any{map[string]any{"user": routingFixtureUser, "pass": routingFixturePassword}}
	client := config["dns"].(map[string]any)
	var servers []any
	for _, entry := range client["servers"].([]any) {
		if entry == "fakedns" {
			servers = append(servers, entry)
		}
	}
	for _, address := range []string{r.failedDoHAddress, r.dohAddress} {
		servers = append(servers, map[string]any{"address": "h2c://" + address + "/dns-query", "timeoutMs": 500})
	}
	client["servers"] = servers
	_, proxyPort, _ := net.SplitHostPort(r.proxyAddress)
	p, _ := strconv.Atoi(proxyPort)
	_, dnsPort, _ := net.SplitHostPort(r.tcpDNSAddress)
	dp, _ := strconv.Atoi(dnsPort)
	for _, entry := range config["outbounds"].([]any) {
		outbound := entry.(map[string]any)
		switch outbound["tag"] {
		case "proxy":
			outbound["settings"] = map[string]any{"servers": []any{map[string]any{"address": "127.0.0.1", "port": p}}}
		case "direct":
			outbound["protocol"] = "blackhole"
			outbound["settings"] = map[string]any{}
		case "dns-out":
			settings := outbound["settings"].(map[string]any)
			settings["rewriteAddress"] = "127.0.0.1"
			settings["rewritePort"] = dp
		}
	}
	return config, port
}

func startRoutingFixture(t *testing.T, config map[string]any) {
	t.Helper()
	data, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	if err := RunXray(string(data)); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = StopXray() })
}

func socksRoundTrip(port int, address string, payload []byte) error {
	dialer, err := proxy.SOCKS5("tcp", fmt.Sprintf("127.0.0.1:%d", port), &proxy.Auth{User: routingFixtureUser, Password: routingFixturePassword}, &net.Dialer{Timeout: time.Second})
	if err != nil {
		return err
	}
	conn, err := dialer.Dial("tcp", address)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := conn.Write(payload); err != nil {
		return err
	}
	answer := make([]byte, len(payload))
	if _, err := io.ReadFull(conn, answer); err != nil {
		return err
	}
	if !bytes.Equal(answer, payload) {
		return fmt.Errorf("payload mismatch")
	}
	return nil
}

func TestIDrugFakeDNSRoutesByRealCIDRs(t *testing.T) {
	for _, tc := range []struct {
		name, strategy, ip string
		succeeds           bool
	}{
		{"old-AsIs-reproduces-bug", "AsIs", "203.0.113.25", false},
		{"IPIfNonMatch-still-bypassed-by-catchall", "IPIfNonMatch", "203.0.113.25", false},
		{"IPv4-CIDR", "", "203.0.113.25", true},
		{"IPv6-CIDR", "", "2001:db8:abcd::25", true},
		{"nonmatching-IP-remains-direct", "", "192.0.2.25", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rig := newRoutingDNSRig(t, tc.ip)
			config, port := rig.config(t, "dns-routing-smart.json")
			if tc.strategy != "" {
				config["routing"].(map[string]any)["domainStrategy"] = tc.strategy
			}
			startRoutingFixture(t, config)
			lookup := coreServer.GetFeature(dns.ClientType()).(dns.Client)
			ips, _, err := lookup.LookupIP(tc.name+".idrug.invalid", dns.IPOption{IPv4Enable: true, IPv6Enable: true, FakeEnable: true})
			if err != nil || len(ips) != 2 {
				t.Fatalf("fake DNS failed: %v %v", ips, err)
			}
			for _, ip := range ips {
				err := socksRoundTrip(port, net.JoinHostPort(ip.String(), "443"), []byte("IP-only routing works"))
				if (err == nil) != tc.succeeds {
					t.Fatalf("%v: expected success=%t, got %v", ip, tc.succeeds, err)
				}
			}
			if tc.strategy == "" && (rig.queries.Load() == 0 || rig.failedQueries.Load() == 0) {
				t.Fatal("real DNS and failed-primary fallback were not exercised through the proxy")
			}
		})
	}
}

func TestIDrugRealDNSWithoutHijackAndGlobalDefault(t *testing.T) {
	for _, fixture := range []string{"dns-routing-no-hijack.json", "dns-routing-global.json"} {
		t.Run(fixture, func(t *testing.T) {
			rig := newRoutingDNSRig(t, "203.0.113.25")
			config, port := rig.config(t, fixture)
			startRoutingFixture(t, config)
			if err := socksRoundTrip(port, "cidr.idrug.invalid:443", []byte("proxy")); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestIDrugSniffsCachedRealIPWithoutRewritingDestination(t *testing.T) {
	rig := newRoutingDNSRig(t, "192.0.2.25")
	config, port := rig.config(t, "dns-routing-smart.json")
	startRoutingFixture(t, config)
	payload := []byte("GET / HTTP/1.1\r\nHost: sniffed.idrug.invalid\r\n\r\n")
	if err := socksRoundTrip(port, "192.0.2.42:443", payload); err != nil {
		t.Fatal(err)
	}
	if actual := rig.lastTarget.Load(); actual != "192.0.2.42:443" {
		t.Fatalf("sniffing changed the actual destination: %v", actual)
	}
}

func TestIDrugSniffedRealIPUsesActualCIDRNotAnotherDNSAnswer(t *testing.T) {
	for _, tc := range []struct {
		target, answer string
		succeeds       bool
	}{
		{"203.0.113.42", "192.0.2.25", true},
		{"192.0.2.42", "203.0.113.25", false},
	} {
		t.Run(tc.target, func(t *testing.T) {
			rig := newRoutingDNSRig(t, tc.answer)
			config, port := rig.config(t, "dns-routing-smart.json")
			startRoutingFixture(t, config)
			payload := []byte("GET / HTTP/1.1\r\nHost: unlisted.idrug.invalid\r\n\r\n")
			err := socksRoundTrip(port, tc.target+":443", payload)
			if (err == nil) != tc.succeeds {
				t.Fatalf("actual-IP routing: want success=%t, got %v", tc.succeeds, err)
			}
			if rig.queries.Load() != 0 {
				t.Fatal("real-IP destination was needlessly resolved again")
			}
		})
	}
}

func socksDNSQuery(t *testing.T, port int, network string, query *wire.Msg) *wire.Msg {
	t.Helper()
	if network == "tcp" {
		dialer, _ := proxy.SOCKS5("tcp", fmt.Sprintf("127.0.0.1:%d", port), &proxy.Auth{User: routingFixtureUser, Password: routingFixturePassword}, &net.Dialer{Timeout: time.Second})
		conn, err := dialer.Dial("tcp", "9.9.9.9:53")
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
		client := &wire.Conn{Conn: conn}
		if err := client.WriteMsg(query); err != nil {
			t.Fatal(err)
		}
		answer, err := client.ReadMsg()
		if err != nil {
			t.Fatal(err)
		}
		return answer
	}
	control, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer control.Close()
	_ = control.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := control.Write([]byte{5, 1, 2}); err != nil {
		t.Fatal(err)
	}
	var auth [2]byte
	if _, err := io.ReadFull(control, auth[:]); err != nil || auth != [2]byte{5, 2} {
		t.Fatalf("SOCKS auth: %v %v", auth, err)
	}
	credentials := append([]byte{1, byte(len(routingFixtureUser))}, routingFixtureUser...)
	credentials = append(credentials, byte(len(routingFixturePassword)))
	credentials = append(credentials, routingFixturePassword...)
	if _, err := control.Write(credentials); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(control, auth[:]); err != nil || auth != [2]byte{1, 0} {
		t.Fatalf("SOCKS password auth: %v %v", auth, err)
	}
	if _, err := control.Write([]byte{5, 3, 0, 1, 0, 0, 0, 0, 0, 0}); err != nil {
		t.Fatal(err)
	}
	var header [4]byte
	if _, err := io.ReadFull(control, header[:]); err != nil || header[1] != 0 {
		t.Fatalf("UDP associate: %v %v", header, err)
	}
	host, err := readSocksHost(control, header[3])
	if err != nil {
		t.Fatal(err)
	}
	var bindPort [2]byte
	if _, err := io.ReadFull(control, bindPort[:]); err != nil {
		t.Fatal(err)
	}
	if ip := net.ParseIP(host); ip != nil && ip.IsUnspecified() {
		host = "127.0.0.1"
	}
	udp, err := net.DialTimeout("udp", net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(bindPort[:])))), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer udp.Close()
	_ = udp.SetDeadline(time.Now().Add(3 * time.Second))
	data, err := query.Pack()
	if err != nil {
		t.Fatal(err)
	}
	packet := append([]byte{0, 0, 0, 1, 9, 9, 9, 9, 0, 53}, data...)
	if _, err := udp.Write(packet); err != nil {
		t.Fatal(err)
	}
	buffer := make([]byte, 65535)
	n, err := udp.Read(buffer)
	if err != nil {
		t.Fatal(err)
	}
	reader := bytes.NewReader(buffer[:n])
	if _, err := io.ReadFull(reader, header[:]); err != nil || header[2] != 0 {
		t.Fatalf("UDP header: %v %v", header, err)
	}
	if _, err := readSocksHost(reader, header[3]); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(reader, bindPort[:]); err != nil {
		t.Fatal(err)
	}
	data, _ = io.ReadAll(reader)
	answer := new(wire.Msg)
	if err := answer.Unpack(data); err != nil {
		t.Fatal(err)
	}
	return answer
}

func TestIDrugDNSOutboundHandlesAddressHintsAndForwardsOtherRecords(t *testing.T) {
	rig := newRoutingDNSRig(t, "203.0.113.25")
	config, port := rig.config(t, "dns-routing-smart.json")
	startRoutingFixture(t, config)
	for _, network := range []string{"tcp", "udp"} {
		for _, kind := range []uint16{wire.TypeA, wire.TypeAAAA, wire.TypeSVCB, wire.TypeHTTPS, wire.TypeTXT, wire.TypeSRV} {
			t.Run(network+"/"+wire.TypeToString[kind], func(t *testing.T) {
				query := new(wire.Msg)
				query.SetQuestion("record.idrug.invalid.", kind)
				before := rig.queries.Load()
				answer := socksDNSQuery(t, port, network, query)
				if answer.Rcode != wire.RcodeSuccess {
					t.Fatalf("DNS failure: %v", answer)
				}
				if kind == wire.TypeSVCB || kind == wire.TypeHTTPS {
					if len(answer.Answer) != 0 || rig.queries.Load() != before {
						t.Fatal("address hints escaped FakeDNS")
					}
				} else if len(answer.Answer) != 1 {
					t.Fatalf("missing response: %v", answer)
				}
				if kind == wire.TypeTXT && !strings.Contains(answer.Answer[0].String(), "through-proxy") {
					t.Fatal(answer)
				}
			})
		}
	}
}
