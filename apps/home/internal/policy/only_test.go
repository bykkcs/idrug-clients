package policy

import (
	"encoding/json"
	"fmt"
	"maps"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func TestOnlyValidation(t *testing.T) {
	for _, only := range []map[string][]string{
		{"*": {}}, {"02:aa:00:00:00:01": {"youtube"}}, {"invalid": {}}, {tv: nil}, {tv: {""}},
		{tv: {"youtube", "unknown"}}, {tv: {"Youtube"}}, {tv: {"blocked", "youtube", "blocked"}},
	} {
		if Validate(Config{Default: "direct", Only: only}) == nil {
			t.Errorf("accepted %+v", only)
		}
	}
	all := slices.Sorted(maps.Keys(catalog.domains))
	cfg := Config{Default: "vpn", Only: map[string][]string{}}
	clients := map[string]string{}
	for i := 0; i < maxDevices; i++ {
		mac := fmt.Sprintf("02:00:00:00:00:%02X", i)
		cfg.Only[mac] = all
		clients[mac] = fmt.Sprintf("192.168.%d.%d", i/254, i%254+1)
	}
	fields, err := CompileXray(cfg, clients)
	if err != nil {
		t.Fatal(err)
	}
	// One named-service set, one external entry, one terminal direct field.
	if len(fields) != 3 || fields[2].OutboundTag != "direct" {
		t.Fatal("selection expanded per client")
	}
	for _, rule := range fields {
		if len(rule.SourceIP) != maxDevices {
			t.Fatal("lost client")
		}
	}
	cfg.Only["02:00:00:00:01:00"] = []string{}
	if Validate(cfg) == nil {
		t.Fatal("accepted 257 selections")
	}
}

func TestOnlyIndependentSelection(t *testing.T) {
	external, _ := blockedExample(t)
	_, clients := xrayFixture()
	cfg := Config{
		Default:  "vpn",
		Devices:  map[string]string{tv: "vpn"},
		Only:     map[string][]string{tv: {"youtube", blockedID}, phone: {"youtube", "telegram"}, tablet: {}},
		Services: []ServiceRule{{tv, "youtube", "direct"}, {"*", "telegram", "direct"}, {tv, "discord", "vpn"}},
		Rules:    []Rule{{tv, "youtube.com", "direct"}, {"*", "gaming.org", "vpn"}, {"*", "youtube.com", "block"}},
		Lists:    []CustomList{{Name: "Свои", Domains: []string{"list.org"}, Route: "vpn", Devices: map[string]string{tv: "block"}}},
	}
	idx, err := NewIndex(cfg)
	if err != nil {
		t.Fatal(err)
	}
	before, err := idx.CompileXray(clients)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Only[tv][0] != "youtube" {
		t.Fatal("index changed saved order")
	}
	cfg.Only[tv][0] = "discord"
	delete(cfg.Only, phone)
	after, err := idx.CompileXray(clients)
	if err != nil || !reflect.DeepEqual(before, after) {
		t.Fatal("index aliases mutable input")
	}
	for mac, values := range map[string]map[string]Decision{
		tv:     {"m.youtube.com": {"vpn", "only", "youtube.com", "youtube"}, "cdn." + external: {"vpn", "only", external, blockedID}},
		phone:  {"m.youtube.com": {"vpn", "only", "youtube.com", "youtube"}, "telegram.org": {"vpn", "only", "telegram.org", "telegram"}},
		tablet: {},
	} {
		for _, host := range []string{"", "m.youtube.com", "notyoutube.com", "telegram.org", "discord.com", "www.gaming.org", "list.org", "cdn." + external, "unknown.net"} {
			want, ok := values[host]
			if !ok {
				want = Decision{Route: "direct", Source: "only"}
			}
			got, err := idx.Resolve(mac, host)
			if err != nil || got != want {
				t.Errorf("resolve %s %s: %+v %v want %+v", mac, host, got, err, want)
			}
			tag := strings.TrimPrefix(firstOutbound(before, "idrug-lan", clients[mac], host), "idrug-")
			if tag != want.Route {
				t.Errorf("compiled %s %s: got %s want %s", mac, host, tag, want.Route)
			}
		}
	}
	if shared, err := idx.ResolveNetwork("youtube.com"); err != nil || shared.Route != "block" {
		t.Fatal("overrode shared rule")
	}
	delete(cfg.Only, tv)
	for host, want := range map[string]string{"youtube.com": "direct", "telegram.org": "direct", "list.org": "block", "discord.com": "vpn", "gaming.org": "vpn"} {
		if d, err := Resolve(cfg, tv, host); err != nil || d.Route != want {
			t.Fatalf("restore %s: %+v %v", host, d, err)
		}
	}
}

func TestOnlyEmptyRoundTripAndPrecedence(t *testing.T) {
	cfg := Config{Default: "vpn", Only: map[string][]string{tv: {}, phone: {"blocked"}, tablet: {"youtube"}},
		Bypass: map[string]bool{phone: true, tablet: true}, Devices: map[string]string{tablet: "block"}}
	raw, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	var saved Config
	if err = json.Unmarshal(raw, &saved); err != nil || saved.Only[tv] == nil {
		t.Fatal("empty selection lost")
	}
	idx, err := NewIndex(saved)
	if err != nil {
		t.Fatal(err)
	}
	_, clients := xrayFixture()
	rules, err := idx.CompileFields(clients)
	if err != nil {
		t.Fatal(err)
	}
	external, _ := blockedExample(t)
	for mac, want := range map[string]Decision{tv: {Route: "direct", Source: "only"}, phone: {Route: "direct", Source: "bypass"}, tablet: {Route: "block", Source: "device"}} {
		for _, host := range []string{"", external, "youtu.be"} {
			if got, err := idx.Resolve(mac, host); err != nil || got != want {
				t.Errorf("resolve %s: %+v %v", mac, got, err)
			}
			if got := firstOutbound(rules, "idrug-lan", clients[mac], host); got != want.Route {
				t.Errorf("compiled %s: %s", mac, got)
			}
		}
	}
}
