package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"idrug.local/router/internal/imageboard"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"idrug.local/router/internal/openwrt"
)

// On direct connections count the accepted forward leg. Transparent proxies
// receive local input instead (the original public destination precedes
// REDIRECT). For both paths the reverse NAT is visible after postrouting.
// Nothing here marks, redirects, drops or otherwise steers packets.
const meterRules = `create table ip idrug_meter
add set ip idrug_meter tx { type ether_addr . ipv4_addr; counter; }
add set ip idrug_meter rx { type ipv4_addr; counter; }
add set ip idrug_meter mismatch { type ipv4_addr; counter; }
add chain ip idrug_meter idrug_meter_v1
add chain ip idrug_meter forwarded { type filter hook forward priority 11; }
add chain ip idrug_meter local { type filter hook input priority 11; }
add chain ip idrug_meter reply { type filter hook postrouting priority 110; }
add rule ip idrug_meter forwarded iifname "br-lan" ip daddr != ` + houseReserved + ` jump idrug_meter_v1
add rule ip idrug_meter local iifname "br-lan" ct original ip daddr != ` + houseReserved + ` jump idrug_meter_v1
add rule ip idrug_meter idrug_meter_v1 ether saddr . ip saddr @tx return
add rule ip idrug_meter idrug_meter_v1 ip saddr @mismatch
add rule ip idrug_meter reply oifname "br-lan" ip saddr != ` + houseReserved + ` ip daddr @rx
`

type meteredLease struct {
	mac string
	openwrt.ClientTraffic
}

type clientMeter struct {
	history                meterHistory
	netdev, iface          string
	lan                    netip.Prefix
	leases                 string
	mu                     sync.Mutex
	closed, ready, partial bool
	next                   time.Time
	handle                 uint64
	byIP                   map[string]meteredLease
}

func newClientMeter(o options, lan netip.Prefix) *clientMeter {
	if o.lanDevice != "br-lan" || o.state != pilotDir+"plan.json" || o.owner != pilotDir+"owner.sha256" {
		return nil
	}
	board, _ := os.ReadFile("/tmp/sysinfo/board_name")
	if imageboard.Matches(strings.TrimSpace(string(board))) {
		return &clientMeter{lan: lan, leases: o.leases, netdev: o.netdev, iface: o.iface}
	}
	return nil
}

// Keep accounting independent of VPN state and panel sessions. Refresh leases
// even while nobody is watching. Only the installed TLS listener starts this.
func (m *clientMeter) start(listener net.Listener) func() {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	done := make(chan struct{})
	go func() {
		defer close(done)
		ticker := time.NewTicker(15 * time.Second)
		defer ticker.Stop()
		for {
			m.annotate(nil)
			m.recordHistory()
			select {
			case <-ctx.Done():
				listener.Close()
				return
			case <-ticker.C:
			}
		}
	}()
	return func() {
		cancel()
		<-done
		m.mu.Lock()
		defer m.mu.Unlock()
		m.closed = true
		if m.handle != 0 {
			// A replacement table has a different kernel handle.
			_, _ = houseCommand("", houseNft, "delete", "table", "ip", "handle", fmt.Sprint(m.handle))
		}
	}
}

func (m *clientMeter) annotate(s *openwrt.Snapshot) {
	if s != nil {
		s.ClientTraffic = "unavailable"
		for i := range s.Clients {
			s.Clients[i].Traffic = nil
		}
	}
	if m == nil {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return
	}
	if !time.Now().Before(m.next) {
		m.ready = m.refresh()
		wait := 500 * time.Millisecond
		if !m.ready {
			wait = 15 * time.Second
		}
		m.next = time.Now().Add(wait)
	}
	if s == nil || !m.ready || s.MissingDHCP {
		return
	}
	s.ClientTraffic = "active"
	if m.partial {
		s.ClientTraffic = "partial"
	}
	for i, c := range s.Clients {
		v, ok := m.byIP[c.IP]
		if !ok || v.mac != c.MAC || v.At == 0 {
			s.ClientTraffic = "partial"
			continue
		}
		s.Clients[i].Traffic = &v.ClientTraffic
	}
}

func (m *clientMeter) bindings(clients []openwrt.Client) map[string]meteredLease {
	want := make(map[string]meteredLease)
	for _, c := range clients {
		ip, err := netip.ParseAddr(c.IP)
		mac, me := houseMAC(c.MAC)
		if len(want) >= 256 || err != nil || me != nil || mac != c.MAC || !ip.Is4() || ip.String() != c.IP ||
			!m.lan.Contains(ip) || ip == m.lan.Addr() || ip == m.lan.Masked().Addr() || !m.lan.Contains(ip.Next()) {
			continue
		}
		want[c.IP] = meteredLease{mac: mac}
	}
	return want
}

func changeMeter(b *strings.Builder, op, ip, mac string) {
	fmt.Fprintf(b, "%s element ip idrug_meter tx { %s . %s }\n", op, mac, ip)
	fmt.Fprintf(b, "%s element ip idrug_meter rx { %s }\n", op, ip)
	fmt.Fprintf(b, "%s element ip idrug_meter mismatch { %s }\n", op, ip)
}

// Swap all three elements for a changed binding in one nft transaction. The
// previous tenant's download counter must never be shown for the next tenant.
func (m *clientMeter) refresh() bool {
	clients, err := openwrt.Clients(m.leases)
	if err != nil {
		m.byIP = nil
		return false
	}
	want := m.bindings(clients)
	before, ok := readMeter()
	var b strings.Builder
	if !ok || before.handle != m.handle || m.byIP == nil || !before.matches(m.byIP) {
		if ok {
			fmt.Fprintf(&b, "delete table ip handle %d\n", before.handle)
		}
		// Exclusive create fails without touching any unrecognised table.
		b.WriteString(meterRules)
		m.byIP = nil
		m.partial = false
	}
	for ip, old := range m.byIP {
		if want[ip].mac != old.mac {
			changeMeter(&b, "delete", ip, old.mac)
		}
	}
	for ip, v := range want {
		if old, exists := m.byIP[ip]; exists && old.mac == v.mac {
			want[ip] = old
		} else {
			changeMeter(&b, "add", ip, v.mac)
		}
	}
	if b.Len() > 0 {
		if _, err := houseCommand(b.String(), houseNft, "-f", "-"); err != nil {
			return false
		}
		before, ok = readMeter()
	}
	if !ok || !before.matches(want) {
		return false
	}
	m.partial = m.partial || before.offloaded
	m.handle = before.handle
	for ip, v := range want {
		v = before.measure(ip, v)
		want[ip] = v
	}
	m.byIP = want
	return true
}

type meterDump struct {
	handle              uint64
	at                  int64
	offloaded, complete bool
	tx, rx, mismatch    map[string]uint64
}

func (d meterDump) matches(bindings map[string]meteredLease) bool {
	if !d.complete || len(d.tx) != len(bindings) || len(d.rx) != len(bindings) || len(d.mismatch) != len(bindings) {
		return false
	}
	for ip, v := range bindings {
		_, a := d.tx[v.mac+" "+ip]
		_, b := d.rx[ip]
		_, c := d.mismatch[ip]
		if !a || !b || !c {
			return false
		}
	}
	return true
}

func (d meterDump) measure(ip string, v meteredLease) meteredLease {
	// If another MAC used this address between DHCP polls, the IP-only
	// reverse leg is ambiguous. Withhold it until a new binding is installed.
	if d.mismatch[ip] != 0 {
		v.At = 0
		return v
	}
	rx, tx := d.rx[ip], d.tx[v.mac+" "+ip]
	if v.Since == 0 || rx < v.RXBytes || tx < v.TXBytes || d.at < v.At {
		v.Since = d.at
	}
	v.RXBytes, v.TXBytes, v.At = rx, tx, d.at
	return v
}

func readMeter() (meterDump, bool) {
	// One bounded process. nft prints one JSON document per list command.
	raw, err := houseCommand("list table ip idrug_meter\nlist flowtables\n", houseNft, "-j", "-a", "-n", "-f", "-")
	if err != nil {
		return meterDump{}, false
	}
	return decodeMeter(raw, time.Now().UnixMilli())
}

func decodeMeter(raw []byte, at int64) (meterDump, bool) {
	type item struct {
		Name, Table, Family, Chain string
		Handle                     uint64
		Elem                       []struct {
			Elem struct {
				Val     json.RawMessage
				Counter struct{ Bytes *uint64 }
			}
		}
	}
	var listing, flows struct {
		Nftables []struct{ Table, Chain, Set, Flowtable, Rule *item }
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	if dec.Decode(&listing) != nil || dec.Decode(&flows) != nil || flows.Nftables == nil {
		return meterDump{}, false
	}
	d := meterDump{at: at}
	for _, obj := range flows.Nftables {
		if obj.Flowtable != nil {
			d.offloaded = true
		}
	}
	owned := false
	rules := map[string]int{}
	for _, obj := range listing.Nftables {
		if r := obj.Rule; r != nil {
			rules[r.Chain]++
		}
		if t := obj.Table; t != nil && t.Family == "ip" && t.Name == "idrug_meter" {
			d.handle = t.Handle
		}
		if c := obj.Chain; c != nil && c.Family == "ip" && c.Table == "idrug_meter" && c.Name == "idrug_meter_v1" {
			owned = true
		}
		set := obj.Set
		if set == nil {
			continue
		}
		values := make(map[string]uint64, len(set.Elem))
		switch set.Name {
		case "tx":
			d.tx = values
		case "rx":
			d.rx = values
		case "mismatch":
			d.mismatch = values
		default:
			return meterDump{}, false
		}
		for _, x := range set.Elem {
			e := x.Elem
			if e.Counter.Bytes == nil {
				return meterDump{}, false
			}
			var key string
			if set.Name == "tx" {
				var pair struct{ Concat []string }
				if json.Unmarshal(e.Val, &pair) != nil || len(pair.Concat) != 2 {
					return meterDump{}, false
				}
				key = strings.ToUpper(pair.Concat[0]) + " " + pair.Concat[1]
			} else if json.Unmarshal(e.Val, &key) != nil {
				return meterDump{}, false
			}
			values[key] = *e.Counter.Bytes
		}
	}
	// A flush can leave the sets intact but remove their counting rules.
	d.complete = len(rules) == 4 && rules["local"] == 1 && rules["forwarded"] == 1 &&
		rules["reply"] == 1 && rules["idrug_meter_v1"] == 2
	return d, owned && d.handle != 0 && d.tx != nil && d.rx != nil && d.mismatch != nil
}
