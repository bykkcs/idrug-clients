package main

import (
	"net/netip"
	"slices"
	"strings"
	"testing"

	"idrug.local/router/internal/openwrt"
	"idrug.local/router/internal/policy"
)

func TestHouseOnlyBindings(t *testing.T) {
	const denied, off, other = "02:10:22:33:44:A1", "02:10:22:33:44:A2", "02:10:22:33:44:A3"
	cfg := policy.Config{
		Only:    map[string][]string{pilotTestMAC: {"youtube"}, denied: {"youtube"}, off: {}},
		Devices: map[string]string{denied: "block"},
		Bypass:  map[string]bool{denied: true, off: true},
	}
	lan := netip.MustParsePrefix(pilotTestLAN + "/24")
	for _, udp := range []bool{false, true} {
		for _, ip := range []string{"", pilotTestIP, "192.168.7.29", "192.168.8.8"} {
			leases := []openwrt.Client{{MAC: other, IP: "192.168.7.90"}, {MAC: pilotTestMAC, IP: ip}}
			clients, bypass := houseBindings(cfg, leases, lan)
			if !slices.Equal(bypass, []string{off}) || clients[other] != "" {
				t.Fatal("unexpected bypass or binding")
			}
			h, err := houseNetwork(lan, bypass, udp)
			if err != nil {
				t.Fatal(err)
			}
			if err = h.devices(clients, cfg); err != nil {
				t.Fatal(err)
			}
			raw := h.rules()
			if !slices.Equal(h.denied, []string{denied}) || slices.Contains(h.bypass, denied) || slices.Contains(h.bypass, pilotTestMAC) {
				t.Fatal("block or lease checks bypassed")
			}
			if ip == "" || ip == "192.168.8.8" {
				if len(clients) != 0 || !slices.Equal(h.waiting, []string{pilotTestMAC}) || !strings.Contains(raw, "ether saddr != @only_wait ip daddr") {
					t.Fatal("unbound selection inherited household routing")
				}
				pos := strings.Index(raw, "ether saddr @only_wait return")
				for _, guard := range []string{"ether saddr @deny_mac counter drop", "ip saddr @client_ip counter drop"} {
					if before := strings.Index(raw, guard); before < 0 || before >= pos {
						t.Fatal("unbound client bypassed " + guard)
					}
				}
			} else if clients[pilotTestMAC] != ip || !slices.Equal(h.pairs, []string{pilotTestMAC + " . " + ip}) || strings.Contains(raw, "only_wait") {
				t.Fatal("missing or stale binding")
			}
			if !strings.Contains(raw, "ip saddr @client_ip counter drop") || !strings.Contains(raw, "ether saddr @client_mac counter drop") {
				t.Fatal("missing lease swap guard")
			}
			for _, rule := range strings.Split(raw, "\n") {
				if strings.Contains(rule, "redirect to :38918") && strings.Contains(rule, "@only_wait") {
					t.Fatal("lost DNS protection")
				}
			}
		}
	}
}
