package policy

import (
	"fmt"
	"strings"
	"testing"
)

func TestBypassPrecedence(t *testing.T) {
	external, _ := blockedExample(t)
	c := Config{
		Default:  "smart",
		Smart:    &Smart{Name: "Дом", Fallback: "direct", Services: map[string]string{"youtube": "vpn", "blocked": "vpn"}},
		Devices:  map[string]string{tv: "vpn", phone: "block"},
		Bypass:   map[string]bool{tv: true, phone: true},
		Rules:    []Rule{{tv, "ads.test", "block"}, {"*", "global.test", "block"}},
		Services: []ServiceRule{{tv, "discord", "block"}, {"*", "telegram", "vpn"}},
		Lists:    []CustomList{{Name: "Медиа", Domains: []string{"list.test"}, Route: "vpn", Devices: map[string]string{tv: "block"}}},
	}
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	delete(c.Bypass, tv) // The active index must retain the saved override.
	_, clients := xrayFixture()
	xray, err := idx.CompileXray(clients)
	if err != nil {
		t.Fatal(err)
	}
	for _, domain := range []string{"", "ads.test", "global.test", "discord.com", "telegram.org", "cdn.list.test", "youtube.com", external} {
		home, err := idx.ResolveNetwork(domain)
		if err != nil {
			t.Fatal(err)
		}
		for mac, want := range map[string]Decision{
			tv:     {Route: "direct", Source: "bypass"},
			phone:  {Route: "block", Source: "device"},
			tablet: home,
		} {
			if got, err := idx.Resolve(mac, domain); err != nil || got != want {
				t.Errorf("%s %q: got %+v, %v; want %+v", mac, domain, got, err, want)
			}
			if got := strings.TrimPrefix(firstOutbound(xray, "idrug-lan", clients[mac], domain), "idrug-"); got != want.Route {
				t.Errorf("Xray %s %q: got %s, want %s", mac, domain, got, want.Route)
			}
		}
	}
	for domain, source := range map[string]string{"": "device", "ads.test": "rule", "discord.com": "service", "cdn.list.test": "list"} {
		if got, err := Resolve(c, tv, domain); err != nil || got.Source != source {
			t.Errorf("after bypass removal %s: got %+v, %v; want %s", domain, got, err, source)
		}
	}
}

func TestBypassOverridesHouseBlock(t *testing.T) {
	c := Config{Default: "block", Bypass: map[string]bool{tv: true, phone: true}}
	rules, err := CompileXray(c, map[string]string{tv: "192.168.1.1", phone: "192.168.1.2"})
	if err != nil || len(rules) != 1 || rules[0].OutboundTag != "direct" || len(rules[0].Domain) != 0 || len(rules[0].SourceIP) != 2 {
		t.Fatalf("bypass-only plan: %+v, %v", rules, err)
	}
	if got, err := Resolve(c, phone, ""); err != nil || got != (Decision{Route: "direct", Source: "bypass"}) {
		t.Fatalf("bypass-only plan: %+v, %v", got, err)
	}
}

func TestBypassValidation(t *testing.T) {
	c := Config{Default: "direct"}
	for _, invalid := range []map[string]bool{{"*": true}, {"02:aa:00:00:00:01": true}, {phone: false}} {
		c.Bypass = invalid
		if Validate(c) == nil {
			t.Errorf("accepted %+v", invalid)
		}
	}
	c.Bypass = map[string]bool{}
	for i := 0; i < 256; i++ {
		c.Bypass[fmt.Sprintf("02:00:00:00:00:%02X", i)] = true
	}
	if err := Validate(c); err != nil {
		t.Fatal(err)
	}
	c.Bypass["02:00:00:00:01:00"] = true
	if Validate(c) == nil {
		t.Fatal("accepted 257 devices")
	}
}
