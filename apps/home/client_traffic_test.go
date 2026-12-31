package main

import (
	"fmt"
	"net/netip"
	"strings"
	"testing"
	"time"

	"idrug.local/router/internal/openwrt"
)

func TestClientTraffic(t *testing.T) {
	const mac, ip = "02:00:00:00:00:AB", "192.168.77.42"
	m := &clientMeter{lan: netip.MustParsePrefix("192.168.77.1/24"), ready: true, next: time.Now().Add(time.Hour)}
	clients := []openwrt.Client{{IP: ip, MAC: mac}, {IP: "192.168.77.1", MAC: mac}, {IP: "192.168.77.5", MAC: "bad;delete table"}, {IP: "10.0.0.5", MAC: mac}}
	m.byIP = m.bindings(clients)
	if len(m.byIP) != 1 {
		t.Fatal(m.byIP)
	}
	raw := `{"nftables":[
	{"table":{"name":"idrug_meter","family":"ip","handle":42}},
	{"chain":{"family":"ip","table":"idrug_meter","name":"idrug_meter_v1"}},
	{"rule":{"chain":"forwarded"}},
	{"rule":{"chain":"local"}},
	{"rule":{"chain":"reply"}},
	{"rule":{"chain":"idrug_meter_v1"}},
	{"rule":{"chain":"idrug_meter_v1"}},
	{"set":{"name":"tx","elem":[{"elem":{"val":{"concat":["02:00:00:00:00:ab","192.168.77.42"]},"counter":{"bytes":800}}}]}},
	{"set":{"name":"rx","elem":[{"elem":{"val":"192.168.77.42","counter":{"bytes":900}}}]}},
	{"set":{"name":"mismatch","elem":[{"elem":{"val":"192.168.77.42","counter":{"bytes":0}}}]}}
]}
{"nftables":[{"flowtable":{"name":"ft"}}]}`
	d, ok := decodeMeter([]byte(raw), 900)
	if !ok || !d.offloaded || !d.matches(m.byIP) {
		t.Fatal(d)
	}
	m.partial = true
	m.byIP[ip] = d.measure(ip, m.byIP[ip])
	s := openwrt.Snapshot{Clients: clients[:1]}
	m.annotate(&s)
	if s.ClientTraffic != "partial" || s.Clients[0].Traffic == nil || *s.Clients[0].Traffic != (openwrt.ClientTraffic{RXBytes: 900, TXBytes: 800, Since: 900, At: 900}) {
		t.Fatal(s)
	}
	s.Clients[0] = openwrt.Client{IP: ip, MAC: "02:00:00:00:00:FF"}
	m.annotate(&s)
	if s.Clients[0].Traffic != nil {
		t.Fatal("cross-client leak")
	}
	for _, invalid := range []string{"", strings.Replace(raw, "idrug_meter_v1", "other", 1), strings.Replace(raw, "800", "null", 1), strings.Replace(raw, "900", "-1", 1)} {
		if _, ok := decodeMeter([]byte(invalid), 100); ok {
			t.Fatal("untrusted dump accepted")
		}
	}
	d.at = 1300
	d.rx[ip] = 100
	if v := d.measure(ip, m.byIP[ip]); v.Since != 1300 {
		t.Fatal("counter reset not detected")
	}
	d.mismatch[ip]++
	if v := d.measure(ip, m.byIP[ip]); v.At != 0 {
		t.Fatal("IP reused")
	}
	for i := 1; i < 270; i++ {
		clients = append(clients, openwrt.Client{MAC: fmt.Sprintf("02:00:00:00:%02X:%02X", i/256, i%256), IP: fmt.Sprintf("192.168.%d.%d", i/256, i%256)})
	}
	m.lan = netip.MustParsePrefix("192.168.77.1/16")
	if len(m.bindings(clients)) != 256 {
		t.Fatal("unbounded leases")
	}
}
