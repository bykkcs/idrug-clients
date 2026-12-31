//go:build linux

package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"
)

// CGO_ENABLED=0 IDRUG_NFT_ROOTFS=/path/to/OpenWrt-x86_64 go test -run TestClientMeterNamespace
func TestClientMeterNamespace(t *testing.T) {
	if os.Getenv("IDRUG_METER_GUEST") != "1" {
		root := os.Getenv("IDRUG_NFT_ROOTFS")
		if root == "" {
			t.Skip("requires OpenWrt x86_64 rootfs")
		}
		bin, err := os.Executable()
		if err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command("bwrap", "--unshare-all", "--cap-add", "CAP_NET_ADMIN", "--cap-add", "CAP_NET_RAW", "--uid", "0", "--gid", "0", "--die-with-parent", "--ro-bind", root, "/", "--tmpfs", "/tmp", "--dev", "/dev", "--proc", "/proc", "--ro-bind", bin, "/tmp/meter-test", "--setenv", "IDRUG_METER_GUEST", "1", "/tmp/meter-test", "-test.run=^TestClientMeterNamespace$", "-test.v")
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("%v %s", err, out)
		}
		t.Log(string(out))
		return
	}
	if os.Getpid() != 1 && os.Getpid() != 2 {
		t.Fatal("expected isolated namespace")
	}
	nics, err := net.Interfaces()
	if err != nil || len(nics) != 1 || nics[0].Name != "lo" {
		t.Fatal("not an empty network namespace")
	}
	if out, err := houseCommand("", houseNft, "list", "tables"); err != nil || len(out) > 0 {
		t.Fatal("not an empty ruleset")
	}
	if err := os.WriteFile("/proc/sys/net/ipv4/ip_forward", []byte("1\n"), 0); err != nil {
		t.Fatal(err)
	}
	for _, args := range []string{"link set lo up", "link add name br-lan type veth", "link set br-lan up", "link set veth0 up", "addr add 192.168.77.1/24 dev br-lan", "link add name wan type veth", "link set wan up", "link set veth1 up", "addr add 11.0.0.1/24 dev wan"} {
		if out, err := exec.Command(houseIP, strings.Fields(args)...).CombinedOutput(); err != nil {
			t.Fatal(args, err, string(out))
		}
	}
	nft := func(rules string) {
		cmd := exec.Command(houseNft, "-f", "-")
		cmd.Stdin = strings.NewReader(rules + "\n")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatal(err, string(out))
		}
	}
	const client = "192.168.77.4"
	const mac = "02:00:00:00:00:01"
	m := &clientMeter{leases: "/tmp/leases", lan: netip.MustParsePrefix("192.168.77.1/24")}
	lease := func(id string) {
		if err := os.WriteFile(m.leases, []byte("0 "+id+" "+client+" test *\n"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	lease(mac)
	nft(meterRules)
	if !m.refresh() || houseConflict() != nil {
		t.Fatal("initial meter or VPN conflict")
	}
	read := func(rx, tx uint64) meteredLease {
		time.Sleep(15 * time.Millisecond)
		if !m.refresh() {
			t.Fatal("refresh")
		}
		v := m.byIP[client]
		if v.At == 0 || v.RXBytes != rx || v.TXBytes != tx {
			t.Fatalf("expected rx=%d tx=%d, got %+v", rx, tx, v)
		}
		return v
	}
	// Exercise the exact counters served to the graph, including both
	// directions, the local proxy and a DHCP reassignment. Keep this
	// inside the namespace so no real lease or listener is used.
	m.ready = true
	m.netdev, m.iface = "/proc/net/dev", "wan"
	checkChart := func(device string, status int, wantRX, wantTX uint64) {
		t.Helper()
		for _, window := range []int{300, 3600, 86400} {
			body := fmt.Sprintf(`{"window":%d,"device":%q}`, window, device)
			req := httptest.NewRequest("POST", "/api/v1/traffic", strings.NewReader(body))
			req.Header.Set("Content-Type", "application/json")
			res := httptest.NewRecorder()
			agent{meter: m}.traffic(res, req)
			if res.Code != status {
				t.Fatalf("client chart status %d, want %d", res.Code, status)
			}
			if status == 200 {
				var series trafficChart
				if err := json.Unmarshal(res.Body.Bytes(), &series); err != nil {
					t.Fatal(err)
				}
				rx, tx, _ := totals(series)
				if rx != wantRX || tx != wantTX || series.Step*int64(len(series.Points)) != int64(window) {
					t.Fatalf("chart %ds: got rx=%d tx=%d, want rx=%d tx=%d", window, rx, tx, wantRX, wantTX)
				}
			}
		}
	}
	base := read(0, 0)
	m.recordHistory()
	checkChart(mac, 200, 0, 0)
	// Exercise both directions through a virtual ethernet pair in each
	// direction. There is no physical interface or default route here.
	send := func(veth, ingress, src, dst, hw string, port uint16) {
		v, err := net.InterfaceByName(veth)
		if err != nil {
			t.Fatal(err)
		}
		in, err := net.InterfaceByName(ingress)
		if err != nil {
			t.Fatal(err)
		}
		raw := make([]byte, 14+32)
		copy(raw, in.HardwareAddr)
		s, _ := net.ParseMAC(hw)
		copy(raw[6:], s)
		raw[12] = 8
		ip := raw[14:]
		ip[0], ip[3], ip[8], ip[9] = 0x45, 32, 64, 17
		copy(ip[12:], net.ParseIP(src).To4())
		copy(ip[16:], net.ParseIP(dst).To4())
		var sum uint32
		for i := 0; i < 20; i += 2 {
			sum += uint32(binary.BigEndian.Uint16(ip[i:]))
		}
		for sum>>16 > 0 {
			sum = (sum & 65535) + (sum >> 16)
		}
		binary.BigEndian.PutUint16(ip[10:], ^uint16(sum))
		binary.BigEndian.PutUint16(ip[20:], port)
		binary.BigEndian.PutUint16(ip[22:], port)
		ip[25] = 12
		fd, err := syscall.Socket(syscall.AF_PACKET, syscall.SOCK_RAW, 0)
		if err != nil {
			t.Fatal(err)
		}
		defer syscall.Close(fd)
		if err = syscall.Sendto(fd, raw, 0, &syscall.SockaddrLinklayer{Ifindex: v.Index}); err != nil {
			t.Fatal(err)
		}
	}
	send("veth0", "br-lan", client, "11.0.0.2", mac, 23000)
	read(0, 32)
	m.recordHistory()
	checkChart(mac, 200, 0, 32)
	send("veth1", "wan", "11.0.0.2", client, mac, 23000)
	read(32, 32)
	m.recordHistory()
	checkChart(mac, 200, 32, 32)
	if err := os.WriteFile(m.leases, []byte("0 "+mac+" "+client+" test *\n0 02:00:00:00:00:07 192.168.77.7 other *\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if v := read(32, 32); v.Since != base.Since {
		t.Fatal("reset after unrelated lease addition")
	}
	// Emulate the proxy's REDIRECT and send a real UDP response.
	nft(`create table ip proxylab
add chain ip proxylab test { type nat hook prerouting priority -100; }
add rule ip proxylab test iifname "br-lan" udp dport 23001 redirect to :25000`)
	socket, err := net.ListenPacket("udp4", "192.168.77.1:25000")
	if err != nil {
		t.Fatal(err)
	}
	defer socket.Close()
	socket.SetDeadline(time.Now().Add(time.Second))
	send("veth0", "br-lan", client, "11.0.0.2", mac, 23001)
	_, addr, err := socket.ReadFrom(make([]byte, 32))
	if err != nil {
		t.Fatal(err)
	}
	if _, err = socket.WriteTo([]byte("test"), addr); err != nil {
		t.Fatal(err)
	}
	read(64, 64)
	send("veth0", "br-lan", client, "192.168.77.1", mac, 23002)
	if v := read(64, 64); v.Since != base.Since {
		t.Fatal("reset after VPN change")
	}
	m.recordHistory()
	checkChart(mac, 200, 64, 64)
	send("veth0", "br-lan", client, "11.0.0.2", "02:00:00:00:00:02", 23003)
	time.Sleep(15 * time.Millisecond)
	if !m.refresh() || m.byIP[client].At != 0 {
		t.Fatal("must withhold reused IP")
	}
	checkChart(mac, 404, 0, 0)
	lease("02:00:00:00:00:02")
	if v := read(0, 0); v.Since <= base.Since {
		t.Fatal("new tenant retained old counters")
	}
	m.recordHistory()
	checkChart(mac, 404, 0, 0)
	checkChart("02:00:00:00:00:02", 200, 0, 0)
	nft("flush table ip idrug_meter")
	afterFlush := read(0, 0)
	nft("delete table ip idrug_meter")
	if v := read(0, 0); v.Since <= afterFlush.Since {
		t.Fatal("lost table reset not detected")
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	stop := m.start(listener)
	stop()
	if _, err := houseCommand("", houseNft, "list", "table", "ip", "idrug_meter"); err == nil {
		t.Fatal("own table left behind on normal stop")
	}
	nft("create table ip idrug_meter\nadd chain ip idrug_meter foreign")
	if m.refresh() {
		t.Fatal("claimed foreign table")
	}
	out, _ := houseCommand("", houseNft, "list", "table", "ip", "idrug_meter")
	if !strings.Contains(string(out), "foreign") {
		t.Fatal("removed foreign table")
	}
	fmt.Println("Verified forwarded and redirected traffic, LAN exclusion, all 3 history windows and IP reassignment")
}
