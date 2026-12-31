package main

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strings"

	"idrug.local/router/internal/policy"
)

const houseTable = "ip idrug_home"
const houseMark = "0x1d7f9821"
const houseTTL = 30

// Never intercept local management, link-local, carrier NAT, multicast,
// special-purpose, or documentation prefixes. The router's own global
// addresses also have a separate set, refreshed together with the lease.
const houseReserved = "{ 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.88.99.0/24, 192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/3 }"

var errHouseLAN = errors.New("Проверьте адрес домашней сети и привязки устройств")

// Owned by one pilotRun. Its caller serializes start, renew and stop with
// the pilot lock. Interface names and routing resources are fixed here.
type houseNet struct {
	lan                                       netip.Prefix
	udp                                       bool
	waiting                                   []string
	bypass, denied, special, addresses, pairs []string
	handle                                    uint64
	route, rule                               bool
}

func houseMAC(raw string) (string, error) {
	mac, err := net.ParseMAC(raw)
	if err != nil || len(mac) != 6 || mac[0]&1 != 0 || mac.String() == "00:00:00:00:00:00" {
		return "", errHouseLAN
	}
	return strings.ToUpper(mac.String()), nil
}

func houseNetwork(lan netip.Prefix, bypass []string, udp bool) (*houseNet, error) {
	ip := lan.Addr()
	if !ip.Is4() || !ip.IsPrivate() || !lan.Masked().Addr().IsPrivate() || lan.Bits() > 30 || ip == lan.Masked().Addr() || !lan.Contains(ip.Next()) {
		return nil, errHouseLAN
	}
	h := &houseNet{lan: lan, udp: udp}
	for _, raw := range bypass {
		mac, err := houseMAC(raw)
		if err != nil {
			return nil, err
		}
		h.bypass = append(h.bypass, mac)
	}
	return h, nil
}

// Only addresses that can affect a personal routing decision need pinning.
// Unknown devices immediately use the home policy. Stale IP/MAC pairs cannot
// access a previous tenant's exceptions while DHCP and sing-box resync.
func (h *houseNet) devices(clients map[string]string, cfg policy.Config) error {
	personal := map[string]bool{}
	for mac := range cfg.Only {
		personal[mac] = true
	}
	for mac := range cfg.Devices {
		personal[mac] = true
	}
	for _, r := range cfg.Rules {
		personal[r.Device] = true
	}
	for _, s := range cfg.Services {
		personal[s.Device] = true
	}
	for _, list := range cfg.Lists {
		for mac := range list.Devices {
			personal[mac] = true
		}
	}
	delete(personal, "*")
	for mac, on := range cfg.Bypass {
		if on {
			personal[mac] = true
		}
	}
	used := map[netip.Addr]bool{}
	for id := range personal {
		mac, err := houseMAC(id)
		if err != nil {
			return err
		}
		if cfg.Devices[id] == "block" {
			h.denied = append(h.denied, mac)
			h.bypass = slices.DeleteFunc(h.bypass, func(v string) bool { return v == mac })
		} else if cfg.Bypass[id] {
			h.bypass = append(h.bypass, mac)
		}
		raw, ok := clients[id]
		if !ok {
			// Without a lease, sing-box cannot safely identify this device by IP.
			// Never inherit the household VPN, or bypass a blocked MAC or reserved IP.
			if _, only := cfg.Only[id]; only && cfg.Devices[id] != "block" && !cfg.Bypass[id] {
				h.waiting = append(h.waiting, mac)
			}
			continue
		}
		ip, err := netip.ParseAddr(raw)
		if err != nil || !ip.Is4() || !h.lan.Contains(ip) || ip == h.lan.Addr() || ip == h.lan.Masked().Addr() || !h.lan.Contains(ip.Next()) || used[ip] {
			return errHouseLAN
		}
		used[ip] = true
		h.special = append(h.special, mac)
		h.addresses = append(h.addresses, ip.String())
		h.pairs = append(h.pairs, mac+" . "+ip.String())
	}
	return nil
}

func houseElements(name string, values []string) string {
	if len(values) == 0 {
		return ""
	}
	values = slices.Clone(values)
	slices.Sort(values)
	return fmt.Sprintf("add element %s %s { %s }\n", houseTable, name, strings.Join(slices.Compact(values), ", "))
}

// No packet is steered until renew publishes a time-limited br-lan entry.
// No output hook: the router's own DNS and proxy connections cannot loop.
func (h *houseNet) rules() string {
	var b strings.Builder
	line := func(cmd string) { b.WriteString(cmd + "\n") }
	chain := func(name, mode string) { line("add chain " + houseTable + " " + name + " " + mode) }
	rule := func(name, expr string) { line("add rule " + houseTable + " " + name + " " + expr) }
	set := func(name, kind string, values []string) {
		line("add set " + houseTable + " " + name + " { type " + kind + "; }")
		b.WriteString(houseElements(name, values))
	}
	line("create table " + houseTable)
	chain("idrug_owned_v1", "")
	if h.udp {
		chain("idrug_udp_v1", "")
	}
	line(fmt.Sprintf("add set %s active { type ifname; flags timeout; timeout %ds; }", houseTable, houseTTL))
	set("skip_mac", "ether_addr", h.bypass)
	set("deny_mac", "ether_addr", h.denied)
	set("client_mac", "ether_addr", h.special)
	set("client_ip", "ipv4_addr", h.addresses)
	set("bindings", "ether_addr . ipv4_addr", h.pairs)
	set("router_ip", "ipv4_addr", nil)
	chain("check_lan", "{ type filter hook prerouting priority -151; policy accept; }")
	chain("validate_client", "")
	chain("proxy_udp", "")
	chain("redirect_lan", "{ type nat hook prerouting priority -105; policy accept; }")
	chain("gate", "{ type filter hook input priority -5; policy accept; }")
	lan, host := h.lan.Masked().String(), h.lan.Addr().String()
	scope := "iifname @active ip saddr " + lan + " ether saddr != @skip_mac "
	external := "ip daddr != " + houseReserved + " ip daddr != @router_ip "
	dns := "meta l4proto { tcp, udp } th dport 53 "
	rule("check_lan", scope+"ip daddr "+host+" "+dns+"jump validate_client")
	rule("check_lan", scope+external+"jump validate_client")
	rule("validate_client", "ether saddr @deny_mac counter drop")
	rule("validate_client", "ether saddr . ip saddr @bindings goto proxy_udp")
	rule("validate_client", "ether saddr @client_mac counter drop")
	rule("validate_client", "ip saddr @client_ip counter drop")
	dataScope := scope
	if len(h.waiting) != 0 {
		set("only_wait", "ether_addr", h.waiting)
		rule("validate_client", "ether saddr @only_wait return")
		dataScope += "ether saddr != @only_wait "
	}
	rule("validate_client", "goto proxy_udp")
	if h.udp {
		rule("proxy_udp", "udp dport != 53 meta mark 0 counter tproxy ip to 127.0.0.1:38920 meta mark set "+houseMark+" accept")
	} else {
		// Reject only QUIC so browsers can retry HTTPS over TCP. Unsupported UDP
		// is never presented to the caller as protected by this mode.
		chain("fallback", "{ type filter hook forward priority -5; policy accept; }")
		rule("fallback", dataScope+external+"udp dport 443 counter reject with icmp type port-unreachable")
	}
	rule("redirect_lan", scope+"ip daddr "+host+" "+dns+"counter redirect to :38918")
	rule("redirect_lan", scope+external+dns+"counter redirect to :38918")
	rule("redirect_lan", dataScope+external+"meta l4proto tcp counter redirect to :38919")
	// Local health probes use the LAN address, routed over lo.
	rule("gate", `iifname "lo" ip saddr `+host+" ip daddr "+host+" meta l4proto { tcp, udp } th dport 38918 accept")
	rule("gate", scope+"ct status dnat tcp dport { 38918, 38919 } accept")
	rule("gate", scope+"ct status dnat udp dport 38918 accept")
	if h.udp {
		rule("gate", scope+"meta mark "+houseMark+" meta l4proto udp accept")
		rule("gate", "udp dport 38920 drop")
	}
	rule("gate", "tcp dport { 38918, 38919 } drop")
	rule("gate", "udp dport 38918 drop")
	return b.String()
}

func houseRefresh(ips []netip.Addr) string {
	var addrs []string
	for _, ip := range ips {
		if ip.Is4() {
			addrs = append(addrs, ip.String())
		}
	}
	return "flush set " + houseTable + " router_ip\n" + houseElements("router_ip", addrs) +
		"flush set " + houseTable + " active\nadd element " + houseTable + " active { \"br-lan\" }\n"
}
