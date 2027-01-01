package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
	"time"

	"idrug.local/router/internal/policy"
)

const (
	pilotTestMAC = "02:1D:00:00:00:23"
	pilotTestIP  = "192.168.7.23"
	pilotTestLAN = "192.168.7.1"
	pilotTestOut = `{"type":"vless","tag":"old","server":"192.0.2.1","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001","tls":{"enabled":true,"server_name":"test.example"},"transport":{"type":"ws","path":"/example"},"packet_encoding":"xudp"}`
)

func pilotTestPlan(t *testing.T, c policy.Config) plan {
	t.Helper()
	idx, err := policy.NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	return plan{Config: c, index: idx, Version: 1}
}

func TestPilotConfig(t *testing.T) {
	smart, err := builtInSmart()
	if err != nil {
		t.Fatal(err)
	}
	p := pilotTestPlan(t, policy.Config{Default: "smart", Smart: smart, Rules: []policy.Rule{
		{Device: "*", Domain: "example.com", Route: "block"},
		{Device: pilotTestMAC, Domain: "video.example.com", Route: "vpn"},
		{Device: pilotTestMAC, Domain: "local.video.example.com", Route: "direct"},
	}})
	data, err := pilotConfig(p, pilotTestMAC, pilotTestIP, pilotTestLAN, []byte(pilotTestOut))
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Log                 map[string]string
		Inbounds, Outbounds []map[string]any
		Route               struct {
			Rules []struct {
				Action, Outbound, Timeout, Inbound, Network string
				Sniffer                                     []string
				Source                                      string   `json:"source_ip_cidr"`
				Domains                                     []string `json:"domain_suffix"`
			}
		}
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		t.Fatal(err)
	}
	if len(cfg.Log) != 1 || cfg.Log["level"] != "info" || len(cfg.Inbounds) != 1 || len(cfg.Outbounds) != 2 {
		t.Fatal("unexpected configuration shape")
	}
	in, proxy, direct := cfg.Inbounds[0], cfg.Outbounds[0], cfg.Outbounds[1]
	if in["type"] != "redirect" || in["listen"] != pilotTestLAN || in["listen_port"] != float64(38919) || in["tag"] != "idrug-lan" {
		t.Fatal("bad listener")
	}
	if proxy["type"] != "vless" || proxy["tag"] != "idrug-vpn" || proxy["transport"].(map[string]any)["path"] != "/example" ||
		proxy["tls"].(map[string]any)["server_name"] != "test.example" || direct["tag"] != "direct" || direct["type"] != "direct" {
		t.Fatal("bad outbounds")
	}
	fields, err := p.index.CompileFields(map[string]string{pilotTestMAC: pilotTestIP})
	rules := cfg.Route.Rules
	if len(rules) == 0 || rules[0].Source != pilotTestIP+"/32" || rules[0].Outbound != "idrug-vpn" || rules[0].Network != "tcp" {
		t.Fatal("missing Telegram app route")
	}
	rules = rules[1:]
	if err != nil || len(rules) != len(fields)+3 {
		t.Fatal("unexpected rule count", err)
	}
	if rules[0].Action != "sniff" || !slices.Equal(rules[0].Sniffer, []string{"http", "tls"}) || rules[0].Timeout != "500ms" ||
		rules[len(rules)-1].Action != "reject" || rules[len(rules)-1].Source != "" {
		t.Fatal("missing sniff or source guard")
	}
	external := 0
	for i, field := range fields {
		pos := i + 1
		if field.DomesticFirst {
			if rules[pos].Outbound != "direct" {
				t.Fatal("missing domestic rule")
			}
			pos++
		}
		r := rules[pos]
		if r.Source != pilotTestIP+"/32" || r.Inbound != "idrug-lan" || r.Network != "tcp" {
			t.Fatalf("unscoped rule %d", i)
		}
		action, target := "route", field.OutboundTag
		if target == "block" {
			action, target = "reject", ""
		}
		if r.Action != action || r.Outbound != target {
			t.Fatalf("wrong action %d", i)
		}
		if len(field.Domain) == 1 && field.Domain[0] == "ext:idrug-smart.dat:blocked" {
			external++
			if strings.Join(r.Domains, "\n")+"\n" != policy.SmartSites() || !slices.IsSorted(r.Domains) || len(slices.Compact(r.Domains)) != len(r.Domains) {
				t.Fatal("incomplete or duplicated Smart domains")
			}
			continue
		}
		if len(field.Domain) != len(r.Domains) {
			t.Fatalf("wrong suffix count %d", i)
		}
		for j, d := range r.Domains {
			if "domain:"+d != field.Domain[j] {
				t.Fatalf("suffix order at %d/%d", i, j)
			}
		}
	}
	if external != 1 {
		t.Fatal("expected one Smart list")
	}
	if bin := os.Getenv("SING_BOX_BIN"); bin != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, bin, "--disable-color", "check", "-c", "stdin")
		cmd.Stdin = bytes.NewReader(data)
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("sing-box check: %v %s", err, output)
		}
	}
}

func TestPilotConfigRejects(t *testing.T) {
	p := pilotTestPlan(t, policy.Config{Default: "direct"})
	for _, bad := range []string{
		"[]", pilotTestOut + "{}", strings.Replace(pilotTestOut, `"vless"`, `"direct"`, 1),
		strings.Replace(pilotTestOut, "true", "false", 1), strings.Replace(pilotTestOut, `"server_port":443`, `"server_port":0`, 1),
		strings.Replace(pilotTestOut, "{", `{"detour":"secret-field",`, 1),
	} {
		if data, err := pilotConfig(p, pilotTestMAC, pilotTestIP, pilotTestLAN, []byte(bad)); err == nil || data != nil || strings.Contains(err.Error(), "secret-field") {
			t.Fatal("invalid outbound accepted or disclosed")
		}
	}
	for _, addr := range []string{"0.0.0.0", "::1", "127.0.0.1", pilotTestIP} {
		if _, err := pilotConfig(p, pilotTestMAC, pilotTestIP, addr, []byte(pilotTestOut)); err == nil {
			t.Fatal("invalid listener", addr)
		}
	}
	p = pilotTestPlan(t, policy.Config{Default: "smart"})
	if _, err := pilotConfig(p, pilotTestMAC, pilotTestIP, pilotTestLAN, []byte(pilotTestOut)); err == nil {
		t.Fatal("unresolved Smart accepted")
	}
}

func pilotProfiles(n int) []byte {
	profiles := []string{pilotTestOut}
	for i := 1; i < n; i++ {
		profiles = append(profiles, strings.Replace(pilotTestOut, "192.0.2.1", "192.0.2."+string(rune('1'+i)), 1))
	}
	return []byte("[" + strings.Join(profiles, ",") + "]")
}

func TestPilotHomeConfig(t *testing.T) {
	const tv, tablet, blocked = "02:1D:00:00:00:24", "02:1D:00:00:00:25", "02:1D:00:00:00:26"
	smart, err := builtInSmart()
	if err != nil {
		t.Fatal(err)
	}
	p := pilotTestPlan(t, policy.Config{Default: "smart", Smart: smart,
		Devices: map[string]string{blocked: "block", "02:00:00:00:00:00": "block"},
		Bypass:  map[string]bool{tablet: true, blocked: true},
		Services: []policy.ServiceRule{
			{Device: tv, Service: "youtube", Route: "direct"},
			{Device: tv, Service: "telegram", Route: "direct"},
			{Device: tv, Service: "blocked", Route: "direct"},
			{Device: pilotTestMAC, Service: "blocked", Route: "block"},
		},
		Rules: []policy.Rule{
			{Device: "*", Domain: "example.com", Route: "block"},
			{Device: tv, Domain: "video.example.com", Route: "vpn"},
			{Device: tv, Domain: "local.video.example.com", Route: "direct"},
			{Device: "*", Domain: "m.youtube.com", Route: "block"},
		},
		Lists: []policy.CustomList{{Name: "Дом", Domains: []string{"films.example"}, Route: "vpn", Devices: map[string]string{tv: "direct"}}},
	})
	clients := map[string]string{pilotTestMAC: pilotTestIP, tv: "192.168.7.24", tablet: "192.168.7.25", blocked: "192.168.7.26"}
	lan := netip.MustParsePrefix(pilotTestLAN + "/24")
	data, err := pilotHomeConfig(p, clients, lan, pilotProfiles(3), true)
	if err != nil {
		t.Fatal(err)
	}
	if path := os.Getenv("IDRUG_HOME_CONFIG"); path != "" {
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	var cfg struct {
		Inbounds, Outbounds []map[string]any
		Route               struct {
			RuleSets []struct {
				Rules []struct {
					Domains []string `json:"domain_suffix"`
				}
			} `json:"rule_set"`
			Rules []map[string]any
		}
		DNS struct {
			Final   string
			Servers []map[string]any
			Reverse bool `json:"reverse_mapping"`
		}
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		t.Fatal(err)
	}
	if len(cfg.Inbounds) != 4 || len(cfg.Outbounds) != 5 || len(cfg.Route.RuleSets) != 2 || len(cfg.Route.RuleSets[0].Rules) != 1 ||
		strings.Join(cfg.Route.RuleSets[0].Rules[0].Domains, "\n")+"\n" != policy.SmartSites() {
		t.Fatal("missing or repeated Smart set")
	}
	if cfg.DNS.Final != "inside" || !cfg.DNS.Reverse || cfg.DNS.Servers[1]["detour"] != "idrug-vpn" {
		t.Fatal("DNS is not tunneled")
	}
	for index, kind := range []string{"redirect", "tproxy", "socks", "direct"} {
		in := cfg.Inbounds[index]
		addr := pilotTestLAN
		if kind == "tproxy" || kind == "socks" {
			addr = "127.0.0.1"
		}
		if in["type"] != kind || in["listen"] != addr || in["listen_port"] != float64([]int{38919, 38920, 38921, 38918}[index]) {
			t.Fatal("bad listener", kind)
		}
	}
	group := cfg.Outbounds[3]
	if group["type"] != "urltest" || group["tag"] != "idrug-vpn" || group["url"] != "https://www.gstatic.com/generate_204" || group["interval"] != "1m" || group["interrupt_exist_connections"] != false {
		t.Fatal("missing probe policy")
	}
	tags := group["outbounds"].([]any)
	if len(tags) != 3 {
		t.Fatal("wrong number of probe candidates")
	}
	for i, tag := range tags {
		if tag != cfg.Outbounds[i]["tag"] || cfg.Outbounds[i]["type"] != "vless" {
			t.Fatal("non-proxy candidate")
		}
	}

	// Simulate first-match field selection from the emitted JSON, independent
	// of the policy compiler. Compare all devices including an unknown one.
	values := func(v any) []any {
		if arr, ok := v.([]any); ok {
			return arr
		}
		return []any{v}
	}
	matches := func(domain string, suffixes []any) bool {
		for _, v := range suffixes {
			d := v.(string)
			if domain == d || strings.HasSuffix(domain, "."+d) {
				return true
			}
		}
		return false
	}
	external := cfg.Route.RuleSets[0].Rules[0].Domains
	smartSuffix := external[len(external)/2]
	lookup := func(inbound, ip, domain string) string {
		for _, rule := range cfg.Route.Rules {
			if rule["action"] == "sniff" || rule["ip_cidr"] != nil || !slices.Contains(values(rule["inbound"]), any(inbound)) {
				continue
			}
			if raw := rule["source_ip_cidr"]; raw != nil {
				found := false
				for _, source := range values(raw) {
					if netip.MustParsePrefix(source.(string)).Contains(netip.MustParseAddr(ip)) {
						found = true
						break
					}
				}
				if !found {
					continue
				}
			}
			if raw := rule["domain_suffix"]; raw != nil && !matches(domain, values(raw)) {
				continue
			}
			if rule["rule_set"] == "idrug-domestic" && !policy.SmartDomestic(domain) || rule["rule_set"] == "idrug-smart" && !slices.Contains(external, domain) {
				continue
			}
			switch rule["action"] {
			case "reject":
				return "block"
			case "hijack-dns":
				return "dns"
			case "route":
				return strings.TrimPrefix(rule["outbound"].(string), "idrug-")
			}
		}
		return "unmatched"
	}
	clients["02:1D:00:00:00:88"] = "192.168.7.88"
	for mac, ip := range clients {
		for _, d := range []string{"", "youtube.com", "m.youtube.com", smartSuffix, "local.video.example.com", "video.example.com", "example.com", "films.example", "example.ru"} {
			want, err := p.index.Resolve(mac, d)
			if err != nil {
				t.Fatal(err)
			}
			for _, inbound := range []string{"idrug-lan", "idrug-udp"} {
				if got := lookup(inbound, ip, d); got != want.Route {
					t.Errorf("%s %s %s got %s want %s", inbound, ip, d, got, want.Route)
				}
			}
		}
	}
	for _, inbound := range []string{"idrug-lan", "idrug-udp", "idrug-dns", "idrug-probe"} {
		if lookup(inbound, "192.168.8.9", "youtube.com") != "block" {
			t.Fatal("unscoped ingress", inbound)
		}
	}
	if lookup("idrug-probe", "127.0.0.1", "example.com") != "vpn" || lookup("idrug-dns", pilotTestLAN, "example.com") != "dns" {
		t.Fatal("local probes unavailable")
	}
}

func TestPilotHomeGuards(t *testing.T) {
	lan := netip.MustParsePrefix(pilotTestLAN + "/24")
	p := pilotTestPlan(t, policy.Config{Default: "direct"})
	single, err := pilotHomeConfig(p, nil, lan, []byte(pilotTestOut), false)
	if err != nil {
		t.Fatal(err)
	}
	array, err := pilotHomeConfig(p, nil, lan, pilotProfiles(1), false)
	if err != nil || !bytes.Equal(single, array) {
		t.Fatal("one-element array changed the connection")
	}
	for _, disallowed := range []string{"urltest", "tproxy", "idrug-udp", "idrug-vpn-1", "38920"} {
		if bytes.Contains(single, []byte(disallowed)) {
			t.Fatal("unexpected listener or backup", disallowed)
		}
	}
	for _, input := range []string{"192.168.7.0/24", "192.168.7.255/24", "192.168.7.2/31", "192.168.7.1/8", "172.16.0.1/11", "10.0.0.1/7", "1.1.1.1/24", "::1/128"} {
		if _, err := pilotHomeConfig(p, nil, netip.MustParsePrefix(input), []byte(pilotTestOut), false); err == nil {
			t.Error("bad subnet accepted", input)
		}
	}
	for _, clients := range []map[string]string{
		{"broken": pilotTestIP}, {pilotTestMAC: pilotTestLAN}, {pilotTestMAC: "192.168.7.0"}, {pilotTestMAC: "192.168.7.255"},
		{pilotTestMAC: "192.168.8.9"}, {pilotTestMAC: "invalid"}, {pilotTestMAC: pilotTestIP, "02:00:00:00:00:27": pilotTestIP},
	} {
		if _, err := pilotHomeConfig(p, clients, lan, []byte(pilotTestOut), false); err == nil {
			t.Error("bad lease accepted", clients)
		}
	}
	for _, input := range [][]byte{
		pilotProfiles(4), []byte("[]"), []byte("[" + pilotTestOut + ",null]"),
		[]byte("[" + pilotTestOut + "," + pilotTestOut + "]"),
		[]byte(strings.Replace(string(pilotProfiles(2)), `"type":"vless"`, `"detour":"secret-field","type":"vless"`, 1)),
	} {
		if data, err := pilotHomeConfig(p, nil, lan, input, false); err == nil || data != nil || strings.Contains(err.Error(), "secret-field") {
			t.Fatal("invalid subscription accepted or disclosed")
		}
	}
}

func TestTelegramAppRules(t *testing.T) {
	const tv, tablet, denied = "02:00:00:00:00:22", "02:00:00:00:00:33", "02:00:00:00:00:44"
	smart, err := builtInSmart()
	if err != nil {
		t.Fatal(err)
	}
	c := policy.Config{Default: "smart", Smart: smart, Bypass: map[string]bool{tablet: true, denied: true}, Devices: map[string]string{denied: "block"},
		Services: []policy.ServiceRule{{Device: tv, Service: "telegram", Route: "direct"}},
		Lists:    []policy.CustomList{{Name: "Связь", Domains: []string{"telegram.org"}, Devices: map[string]string{pilotTestMAC: "vpn"}}}}
	for _, off := range []bool{false, true} {
		if off {
			c.Services = append(c.Services, policy.ServiceRule{Device: "*", Service: "telegram", Route: "direct"})
		}
		p := pilotTestPlan(t, c)
		clients := map[string]string{tv: "192.168.7.22", pilotTestMAC: pilotTestIP, tablet: "192.168.7.33", denied: "192.168.7.44"}
		raw, err := pilotHomeConfig(p, clients, netip.MustParsePrefix(pilotTestLAN+"/24"), []byte(pilotTestOut), true)
		if err != nil {
			t.Fatal(err)
		}
		var cfg struct {
			Route struct{ Rules []map[string]any }
		}
		if err := json.Unmarshal(raw, &cfg); err != nil {
			t.Fatal(err)
		}
		home := "idrug-vpn"
		if off {
			home = "direct"
		}
		for ip, want := range map[string]string{pilotTestIP: "idrug-vpn", "192.168.7.22": "direct", "192.168.7.33": "direct", "192.168.7.44": "reject", "192.168.7.55": home} {
			var got string
			for _, r := range cfg.Route.Rules {
				if r["ip_cidr"] == pilotTestLAN+"/32" {
					continue
				}
				if r["action"] == "sniff" {
					break
				}
				if !netip.MustParsePrefix(r["source_ip_cidr"].(string)).Contains(netip.MustParseAddr(ip)) {
					continue
				}
				cidrs := r["ip_cidr"].([]any)
				if len(cidrs) != 9 || !slices.Contains(cidrs, any("149.154.160.0/20")) || !slices.Contains(cidrs, any("91.108.56.0/22")) || len(r["inbound"].([]any)) != 2 || r["network"] != nil {
					t.Fatal("Telegram scope")
				}
				if r["action"] == "reject" {
					got = "reject"
				} else {
					got = r["outbound"].(string)
				}
				break
			}
			if got != want {
				t.Fatalf("off=%v %s got %s want %s", off, ip, got, want)
			}
		}
	}
}
