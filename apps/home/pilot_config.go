package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"idrug.local/router/internal/policy"
)

// One locally provisioned connection. No route, file, listener or process
// options may be supplied alongside the outbound.
type pilotVLESS struct {
	Type           string          `json:"type"`
	Tag            string          `json:"tag"`
	Server         string          `json:"server"`
	ServerPort     uint16          `json:"server_port"`
	UUID           string          `json:"uuid"`
	TLS            json.RawMessage `json:"tls"`
	Transport      json.RawMessage `json:"transport,omitempty"`
	Flow           string          `json:"flow,omitempty"`
	PacketEncoding *string         `json:"packet_encoding,omitempty"`
}

type pilotObject = map[string]any

// The connection importer has already checked the subscription. Never accept
// complete sing-box configs, extra dialers, group membership or custom tags.
func pilotOutbounds(raw []byte) ([]any, []string, error) {
	bad := errors.New("нужно от одного до трёх разных профилей VLESS с TLS")
	if len(raw) > 64<<10 {
		return nil, nil, bad
	}
	raw = bytes.TrimSpace(raw)
	var profiles []pilotVLESS
	if len(raw) > 0 && raw[0] == '[' {
		if strictJSON(bytes.NewReader(raw), &profiles) != nil || len(profiles) == 0 || len(profiles) > 3 {
			return nil, nil, bad
		}
	} else {
		profiles = make([]pilotVLESS, 1)
		if strictJSON(bytes.NewReader(raw), &profiles[0]) != nil {
			return nil, nil, bad
		}
	}
	var out []any
	var servers, tags []string
	for i, proxy := range profiles {
		var tls struct{ Enabled bool }
		if proxy.Type != "vless" || strings.TrimSpace(proxy.Server) == "" || proxy.ServerPort == 0 ||
			strings.TrimSpace(proxy.UUID) == "" || json.Unmarshal(proxy.TLS, &tls) != nil || !tls.Enabled {
			return nil, nil, bad
		}
		for _, prev := range profiles[:i] {
			if prev.ServerPort == proxy.ServerPort && strings.EqualFold(prev.Server, proxy.Server) {
				return nil, nil, bad
			}
		}
		proxy.Tag = "idrug-vpn"
		if len(profiles) > 1 {
			proxy.Tag += "-" + strconv.Itoa(i+1)
		}
		tags = append(tags, proxy.Tag)
		servers = append(servers, proxy.Server)
		out = append(out, proxy)
	}
	if len(profiles) > 1 {
		// Probe a real HTTPS destination through each supplied tunnel. Never
		// include "direct" in this group or drop healthy established streams.
		out = append(out, pilotObject{
			"type": "urltest", "tag": "idrug-vpn", "outbounds": tags,
			"url": "https://www.gstatic.com/generate_204", "interval": "1m",
			"tolerance": 50, "interrupt_exist_connections": false,
		})
	}
	return append(out, pilotObject{"type": "direct", "tag": "direct"}), servers, nil
}

func pilotConfig(p plan, mac, ip, listen string, outbound []byte) ([]byte, error) {
	return pilotConfigDNS(p, mac, ip, listen, outbound, false)
}

var errPilotLAN = errors.New("проверьте адреса домашней сети и план")

func pilotConfigDNS(p plan, mac, ip, listen string, outbound []byte, secureDNS bool) ([]byte, error) {
	lan, err := netip.ParseAddr(listen)
	client, clientErr := netip.ParseAddr(ip)
	if err != nil || clientErr != nil || !lan.Is4() || !lan.IsPrivate() || !client.Is4() || !client.IsPrivate() || client == lan || p.index == nil {
		return nil, errPilotLAN
	}
	return pilotScope{listen: listen, source: ip + "/32", dns: secureDNS}.config(p, map[string]string{mac: ip}, outbound)
}

func pilotHomeConfig(p plan, clients map[string]string, lan netip.Prefix, outbound []byte, udp bool) ([]byte, error) {
	addr, subnet := lan.Addr(), lan.Masked()
	if p.index == nil || !lan.IsValid() || !addr.Is4() || !addr.IsPrivate() || !subnet.Addr().IsPrivate() ||
		addr == subnet.Addr() || !lan.Contains(addr.Next()) || (addr.As4()[0] == 10 && lan.Bits() < 8) ||
		(addr.As4()[0] == 172 && lan.Bits() < 12) || (addr.As4()[0] == 192 && lan.Bits() < 16) {
		return nil, errPilotLAN
	}
	for _, ip := range clients {
		client, err := netip.ParseAddr(ip)
		if err != nil || !lan.Contains(client) || client == addr || client == subnet.Addr() || !lan.Contains(client.Next()) {
			return nil, errPilotLAN
		}
	}
	return pilotScope{listen: addr.String(), source: subnet.String(), home: true, dns: true, udp: udp}.config(p, clients, outbound)
}

// Compile a separate network-only fallback for all unbound or newly joined
// clients. No synthetic MAC can inherit an offline device's private exceptions.
// Shared domain slices are read-only and the original plan stays immutable.
func pilotSharedFields(c policy.Config, ip string) ([]policy.XrayRule, error) {
	shared := policy.Config{Default: c.Default, Smart: c.Smart}
	for _, r := range c.Rules {
		if r.Device == "*" {
			shared.Rules = append(shared.Rules, r)
		}
	}
	for _, r := range c.Services {
		if r.Device == "*" {
			shared.Services = append(shared.Services, r)
		}
	}
	for _, l := range c.Lists {
		if l.Route != "" {
			l.Devices = nil
			shared.Lists = append(shared.Lists, l)
		}
	}
	idx, err := policy.NewIndex(shared)
	if err != nil {
		return nil, err
	}
	return idx.CompileFields(map[string]string{"02:00:00:00:00:00": ip})
}

type pilotScope struct {
	listen, source string
	home, dns, udp bool
}

// The native Telegram client can connect to a data centre by IP without
// a TLS hostname. IPv4 snapshot from https://core.telegram.org/resources/cidr.txt
var telegramIPv4 = []string{
	"91.108.56.0/22", "91.108.4.0/22", "91.108.8.0/22", "91.108.16.0/22",
	"91.108.12.0/22", "149.154.160.0/20", "91.105.192.0/23", "91.108.20.0/22", "185.76.151.0/24",
}

// Resolve the canonical service domain through the same policy index as
// hostname routing. A personal direct or reject must precede the home rule.
func (s pilotScope) telegramRules(idx *policy.Index, clients map[string]string, ingress any) ([]pilotObject, error) {
	var rules []pilotObject
	add := func(source, route string) {
		rule := pilotObject{"inbound": ingress, "source_ip_cidr": source, "ip_cidr": telegramIPv4, "action": "route"}
		if !s.udp {
			rule["network"] = "tcp"
		}
		switch route {
		case "vpn":
			rule["outbound"] = "idrug-vpn"
		case "direct":
			rule["outbound"] = "direct"
		default:
			rule["action"] = "reject"
		}
		rules = append(rules, rule)
	}
	shared, err := idx.ResolveNetwork("telegram.org")
	if err != nil {
		return nil, err
	}
	var macs []string
	for mac := range clients {
		macs = append(macs, mac)
	}
	slices.Sort(macs)
	for _, mac := range macs {
		d, err := idx.Resolve(mac, "telegram.org")
		if err != nil {
			return nil, err
		}
		if !s.home || d.Route != shared.Route {
			add(clients[mac]+"/32", d.Route)
		}
	}
	if s.home {
		add(s.source, shared.Route)
	}
	return rules, nil
}

func (s pilotScope) config(p plan, clients map[string]string, outbound []byte) ([]byte, error) {
	out, servers, err := pilotOutbounds(outbound)
	if err != nil {
		return nil, err
	}
	compiled, err := p.index.CompileFields(clients)
	if err != nil {
		return nil, err
	}
	// The first block includes a terminal fallback for each confirmed IP.
	// Only then may the broad LAN prefix match. The firewall is responsible
	// for checking IP/MAC pairs while the live lease snapshot is in use.
	bound := len(compiled)
	if s.home {
		shared, err := pilotSharedFields(p.Config, s.listen)
		if err != nil {
			return nil, err
		}
		compiled = append(compiled, shared...)
	}
	inbounds := []pilotObject{{"type": "redirect", "tag": "idrug-lan", "listen": s.listen, "listen_port": 38919}}
	rules := []pilotObject{{"inbound": "idrug-lan", "source_ip_cidr": s.source, "network": "tcp", "action": "sniff", "sniffer": []string{"http", "tls"}, "timeout": "500ms"}}
	var ingress any = "idrug-lan"
	if s.udp {
		inbounds = append(inbounds, pilotObject{"type": "tproxy", "tag": "idrug-udp", "listen": "127.0.0.1", "listen_port": 38920, "network": "udp"})
		ingress = []string{"idrug-lan", "idrug-udp"}
		rules = append(rules, pilotObject{"inbound": "idrug-udp", "source_ip_cidr": s.source, "network": "udp", "action": "sniff", "sniffer": []string{"quic"}, "timeout": "500ms"})
	}
	telegram, err := s.telegramRules(p.index, clients, ingress)
	if err != nil {
		return nil, err
	}
	if s.home {
		// Only intercepted LAN traffic can be routed. Direct connections to
		// the redirect port must never loop back into this same listener.
		local := s.listen + "/32"
		telegram = append([]pilotObject{
			{"inbound": "idrug-lan", "source_ip_cidr": local, "action": "reject"},
			{"inbound": "idrug-lan", "ip_cidr": local, "action": "reject"},
		}, telegram...)
	}
	rules = append(telegram, rules...)
	route := pilotObject{}
	var domestic, blockedSet bool
	for i, field := range compiled {
		rule := pilotObject{"inbound": ingress, "source_ip_cidr": s.source, "action": "route"}
		if !s.udp {
			rule["network"] = "tcp"
		}
		if s.home && i < bound {
			sources := make([]string, len(field.SourceIP))
			for j, ip := range field.SourceIP {
				sources[j] = ip + "/32"
			}
			rule["source_ip_cidr"] = sources
		}
		switch field.OutboundTag {
		case "idrug-vpn", "direct":
			rule["outbound"] = field.OutboundTag
		case "block":
			rule["action"] = "reject"
		default:
			return nil, errors.New("для маршрута Smart требуется настроенный профиль")
		}
		if len(field.Domain) == 1 && field.Domain[0] == "ext:idrug-smart.dat:blocked" {
			if s.home {
				// One inline suffix trie for all outcomes and all source groups.
				blockedSet = true
				rule["rule_set"] = "idrug-smart"
			} else {
				rule["domain_suffix"] = pilotSmartDomains()
			}
		} else if len(field.Domain) > 0 {
			domains := make([]string, len(field.Domain))
			for j, pattern := range field.Domain {
				domain, ok := strings.CutPrefix(pattern, "domain:")
				if !ok || domain == "" {
					return nil, errors.New("неподдерживаемое правило домена")
				}
				domains[j] = domain
			}
			rule["domain_suffix"] = domains
		}
		if field.DomesticFirst {
			domestic = true
			local := pilotObject{"inbound": ingress, "source_ip_cidr": rule["source_ip_cidr"], "action": "route", "outbound": "direct", "rule_set": "idrug-domestic"}
			if !s.udp {
				local["network"] = "tcp"
			}
			rules = append(rules, local)
		}
		rules = append(rules, rule)
	}
	var sets []pilotObject
	if blockedSet {
		sets = append(sets, pilotObject{"type": "inline", "tag": "idrug-smart", "rules": []pilotObject{{"domain_suffix": pilotSmartDomains()}}})
	}
	if domestic {
		sets = append(sets, pilotObject{"type": "inline", "tag": "idrug-domestic", "rules": []pilotObject{
			{"domain_suffix": policy.SmartDirectSuffixes()},
			{"domain": policy.SmartDirectExact()},
			{"ip_cidr": policy.SmartDirectIPv4()},
		}})
	}
	if len(sets) > 0 {
		route["rule_set"] = sets
	}
	rules = append(rules, pilotObject{"inbound": ingress, "action": "reject"})
	if s.home {
		// Local health check only. Always force this through the VPN group,
		// independently of Smart defaults or a specific device's overrides.
		inbounds = append(inbounds, pilotObject{"type": "socks", "tag": "idrug-probe", "listen": "127.0.0.1", "listen_port": 38921})
		rules = append(rules, pilotObject{"inbound": "idrug-probe", "source_ip_cidr": "127.0.0.1/32", "network": "tcp", "action": "route", "outbound": "idrug-vpn"},
			pilotObject{"inbound": "idrug-probe", "action": "reject"})
	}
	config := pilotObject{"log": pilotObject{"level": "info"}, "outbounds": out, "route": route}
	if s.dns {
		inbounds = append(inbounds, pilotObject{"type": "direct", "tag": "idrug-dns", "listen": s.listen, "listen_port": 38918})
		rules = append(rules, pilotObject{"inbound": "idrug-dns", "source_ip_cidr": s.source, "action": "hijack-dns"}, pilotObject{"inbound": "idrug-dns", "action": "reject"})
		route["default_domain_resolver"] = "lan"
		local := append([]string{"lan", "local", "home.arpa", "in-addr.arpa", "ip6.arpa"}, servers...)
		config["dns"] = pilotObject{"servers": []pilotObject{
			{"type": "udp", "tag": "lan", "server": "127.0.0.1"},
			{"type": "https", "tag": "inside", "server": "1.1.1.1", "server_port": 443, "tls": pilotObject{"enabled": true, "server_name": "cloudflare-dns.com"}, "detour": "idrug-vpn"},
		}, "rules": []pilotObject{{"domain_suffix": local, "action": "route", "server": "lan"}}, "final": "inside", "strategy": "ipv4_only", "cache_capacity": 1024, "reverse_mapping": s.home}
	}
	config["inbounds"], route["rules"] = inbounds, rules
	return json.Marshal(config)
}

func pilotSmartDomains() []string {
	return slices.Compact(strings.Split(strings.TrimSuffix(policy.SmartSites(), "\n"), "\n"))
}
