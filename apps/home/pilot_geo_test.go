package main

import (
	"encoding/json"
	"net/netip"
	"slices"
	"strings"
	"testing"

	"idrug.local/router/internal/policy"
)

// sing-box accepts a scalar or an array for the same matcher.
type geoValues []string

func (v *geoValues) UnmarshalJSON(raw []byte) error {
	if len(raw) > 0 && raw[0] == '"' {
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return err
		}
		*v = geoValues{s}
		return nil
	}
	return json.Unmarshal(raw, (*[]string)(v))
}

type geoRule struct {
	Inbound, Domain           geoValues
	Sources                   geoValues `json:"source_ip_cidr"`
	Networks                  geoValues `json:"ip_cidr"`
	Suffixes                  geoValues `json:"domain_suffix"`
	Sets                      geoValues `json:"rule_set"`
	Action, Outbound, Network string
}

func (v geoValues) contains(ip string) bool {
	addr := netip.MustParseAddr(ip)
	for _, raw := range v {
		if netip.MustParsePrefix(raw).Contains(addr) {
			return true
		}
	}
	return false
}

func (r geoRule) matches(host, dst string) bool {
	if slices.Contains(r.Domain, host) || r.Networks.contains(dst) {
		return true
	}
	for _, suffix := range r.Suffixes {
		if host == suffix || strings.HasSuffix(host, "."+suffix) {
			return true
		}
	}
	return false
}

func TestPilotGeoSmartHome(t *testing.T) {
	const (
		bypass   = "02:00:00:00:00:24"
		denied   = "02:00:00:00:00:25"
		direct   = "02:00:00:00:00:26"
		fresh    = "192.168.7.88"
		ru       = "77.88.8.8"
		abroad   = "1.1.1.1"
		telegram = "149.154.167.50"
		vpn      = "idrug-vpn"
	)
	smart, err := builtInSmart()
	if err != nil {
		t.Fatal(err)
	}
	p := pilotTestPlan(t, policy.Config{
		Default: "smart", Smart: smart,
		Bypass:  map[string]bool{bypass: true, denied: true},
		Devices: map[string]string{denied: "block", direct: "direct"},
		Services: []policy.ServiceRule{
			{Device: pilotTestMAC, Service: "youtube", Route: "direct"},
			{Device: pilotTestMAC, Service: "telegram", Route: "direct"},
		},
		Rules: []policy.Rule{
			{Device: "*", Domain: "company.example.net", Route: "direct"},
			{Device: "*", Domain: "forced.example.ru", Route: "vpn"},
			{Device: "*", Domain: "deny.example.ru", Route: "block"},
		},
	})
	clients := map[string]string{pilotTestMAC: pilotTestIP, bypass: "192.168.7.24", denied: "192.168.7.25", direct: "192.168.7.26"}
	raw, err := pilotHomeConfig(p, clients, netip.MustParsePrefix(pilotTestLAN+"/24"), pilotProfiles(2), true)
	if err != nil {
		t.Fatal(err)
	}
	check := pilotRouteCheck(t, raw)
	for _, in := range []string{"idrug-lan", "idrug-udp"} {
		for _, src := range []string{fresh, pilotTestIP} {
			for _, ip := range []string{abroad, "8.8.8.8", "9.9.9.9"} {
				check(in, src, "", ip, vpn)
			}
			check(in, src, "", ru, "direct")
			check(in, src, "cdn.example.net", abroad, vpn)
			check(in, src, "www.example.ru", abroad, "direct")
			check(in, src, "example.xn--p1ai", abroad, "direct")
			check(in, src, "news.yandex.com", abroad, "direct")
			check(in, src, "kp-config-smart-tv.akamaized.net", abroad, "direct")
			check(in, src, "child.kp-config-smart-tv.akamaized.net", abroad, vpn)
			check(in, src, "store.steampowered.com", abroad, vpn)
			check(in, src, "www.twitch.tv", abroad, vpn)
			check(in, src, "company.example.net", abroad, "direct")
			check(in, src, "forced.example.ru", ru, vpn)
			check(in, src, "deny.example.ru", ru, "reject")
		}
		check(in, fresh, "youtube.com", ru, vpn)
		check(in, pilotTestIP, "youtube.com", abroad, "direct")
		check(in, fresh, "", telegram, vpn)
		check(in, pilotTestIP, "", telegram, "direct")
		check(in, clients[direct], "", abroad, "direct")
		check(in, clients[bypass], "youtube.com", abroad, "direct")
		check(in, clients[denied], "www.example.ru", ru, "reject")
		check(in, "192.168.8.88", "", abroad, "reject")
	}
	check("idrug-dns", fresh, "www.example.ru", ru, "hijack-dns")
	check("idrug-dns", pilotTestLAN, "www.gstatic.com", abroad, "hijack-dns")
	check("idrug-probe", "127.0.0.1", "www.example.ru", ru, vpn)
}

func pilotRouteCheck(t *testing.T, raw []byte) func(string, string, string, string, string) {
	t.Helper()
	var cfg struct {
		Route struct {
			Rules []geoRule
			Sets  []struct {
				Tag, Type string
				Rules     []geoRule
			} `json:"rule_set"`
		}
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		t.Fatal(err)
	}
	sets := map[string][]geoRule{}
	for _, set := range cfg.Route.Sets {
		if _, duplicate := sets[set.Tag]; duplicate || set.Type != "inline" {
			t.Fatalf("invalid or duplicate set %q", set.Tag)
		}
		sets[set.Tag] = set.Rules
	}
	local := sets["idrug-domestic"]
	if len(local) != 3 || !slices.Equal(local[0].Suffixes, policy.SmartDirectSuffixes()) ||
		!slices.Equal(local[1].Domain, policy.SmartDirectExact()) || !slices.Equal(local[2].Networks, policy.SmartDirectIPv4()) {
		t.Fatal("domestic routes must reuse one complete set of suffix, exact and IPv4 matchers")
	}

	// First match over the generated configuration, without invoking the policy
	// resolver. A sniffed hostname and the destination address are independent.
	lookup := func(in, src, host, dst string) string {
		for _, r := range cfg.Route.Rules {
			if r.Action == "sniff" || !slices.Contains(r.Inbound, in) || len(r.Sources) > 0 && !r.Sources.contains(src) {
				continue
			}
			if r.Network == "tcp" && in == "idrug-udp" || r.Network == "udp" && in == "idrug-lan" {
				continue
			}
			if len(r.Domain)+len(r.Suffixes)+len(r.Networks)+len(r.Sets) > 0 {
				match := r.matches(host, dst)
				for _, tag := range r.Sets {
					for _, rule := range sets[tag] {
						if rule.matches(host, dst) {
							match = true
							break
						}
					}
				}
				if !match {
					continue
				}
			}
			if r.Action == "route" {
				return r.Outbound
			}
			return r.Action
		}
		return "unmatched"
	}
	check := func(in, src, host, dst, want string) {
		t.Helper()
		if got := lookup(in, src, host, dst); got != want {
			t.Errorf("%s from %s to %q (%s): got %q want %q", in, src, host, dst, got, want)
		}
	}

	return check
}
