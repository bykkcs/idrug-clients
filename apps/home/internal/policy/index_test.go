package policy

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"testing"
)

func TestCatalog(t *testing.T) {
	c, err := parseCatalog(CatalogJSON)
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"youtube", "telegram", "discord", "steam", "playstation", "netflix", "spotify", "twitch"} {
		if len(c.domains[id]) == 0 {
			t.Errorf("missing %s", id)
		}
	}
	for _, data := range []string{
		"invalid", "[]", "[{}]",
		`[{"id":"a","name":"A","domains":["invalid"]}]`,
		`[{"id":"a","name":"A","domains":["a.org","a.org"]}]`,
		`[{"id":"a","name":"A","domains":["a.org"]},{"id":"a","name":"B","domains":["b.org"]}]`,
		`[{"id":"a","name":"A","domains":["cdn.b.org"]},{"id":"b","name":"B","domains":["b.org"]}]`,
	} {
		if _, err := parseCatalog([]byte(data)); err == nil {
			t.Errorf("unexpectedly accepted %q", data)
		}
	}
}

func TestRejectInvalidServices(t *testing.T) {
	for _, services := range [][]ServiceRule{
		{{"*", "unknown", "smart"}},
		{{"*", "telegram", "vpp"}},
		{{"00", "youtube", "block"}},
		{{phone, "youtube", "direct"}, {phone, "youtube", "vpn"}},
		{{"*", "discord", "block"}, {"*", "discord", "block"}},
		make([]ServiceRule, maxRules+1),
	} {
		c := Config{Default: "direct", Services: services}
		if idx, err := NewIndex(c); err == nil || idx != nil {
			t.Errorf("accepted invalid service configuration of length %d", len(services))
		}
	}
}

func serviceFixture() Config {
	return Config{
		Default: "smart",
		Devices: map[string]string{tv: "direct", phone: "block"},
		Rules: []Rule{
			{"*", "m.youtube.com", "block"},
			{"*", "music.m.youtube.com", "direct"},
			{tv, "live.youtube.com", "block"},
			{tv, "img.live.youtube.com", "smart"},
			{tv, "googleapis.com", "direct"},
		},
		Services: []ServiceRule{
			{"*", "youtube", "smart"}, {tv, "youtube", "vpn"}, {phone, "youtube", "direct"},
			{"*", "telegram", "block"}, {tv, "spotify", "direct"},
		},
	}
}

func TestIndexPrecedenceAndIsolation(t *testing.T) {
	c := serviceFixture()
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	// The index must not retain the caller's mutable maps or slices.
	clear(c.Devices)
	clear(c.Services)
	clear(c.Rules)
	c.Default = "block"
	for _, tc := range []struct {
		device, domain string
		want           Decision
	}{
		{phone, "youtube.com", Decision{"block", "device", "", ""}},
		{tv, "img.live.youtube.com", Decision{"smart", "rule", "img.live.youtube.com", ""}},
		{tv, "live.youtube.com", Decision{"block", "rule", "live.youtube.com", ""}},
		{tv, "youtubei.googleapis.com", Decision{"direct", "rule", "googleapis.com", ""}},
		{tv, "music.m.youtube.com", Decision{"vpn", "service", "youtube.com", "youtube"}},
		{tv, "cdn.googlevideo.com", Decision{"vpn", "service", "googlevideo.com", "youtube"}},
		{tv, "music.spotify.com", Decision{"direct", "service", "spotify.com", "spotify"}},
		{tablet, "music.m.youtube.com", Decision{"direct", "global", "music.m.youtube.com", ""}},
		{tablet, "m.youtube.com", Decision{"block", "global", "m.youtube.com", ""}},
		{tablet, "youtube.com", Decision{"smart", "global-service", "youtube.com", "youtube"}},
		{tv, "t.me", Decision{"block", "global-service", "t.me", "telegram"}},
		{tv, "notyoutube.com", Decision{"direct", "device", "", ""}},
		{tablet, "youtube.com.other.com", Decision{"smart", "default", "", ""}},
		{tv, "", Decision{"direct", "device", "", ""}},
		{tablet, "", Decision{"smart", "default", "", ""}},
	} {
		got, err := idx.Resolve(tc.device, tc.domain)
		if err != nil || tc.want != got {
			t.Errorf("index %s %s got %+v, %v want %+v", tc.device, tc.domain, got, err, tc.want)
		}
		once, err := Resolve(serviceFixture(), tc.device, tc.domain)
		if err != nil || once != got {
			t.Errorf("one-off query disagreed: %+v, %v", once, err)
		}
	}
}

func TestXrayServices(t *testing.T) {
	c := serviceFixture()
	_, clients := xrayFixture()
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	rules, err := CompileXray(c, clients)
	if err != nil {
		t.Fatal(err)
	}
	// No (client, suffix) pair should occur twice, even if an explicit rule
	// shadows a service or two scopes target the same suffix.
	seen := map[[2]string]bool{}
	for _, r := range rules {
		for _, ip := range r.SourceIP {
			for _, pattern := range r.Domain {
				key := [2]string{ip, pattern}
				if seen[key] {
					t.Errorf("duplicate pattern %v", key)
				}
				seen[key] = true
			}
		}
	}
	domains := []string{"", "notyoutube.com", "foo.local"}
	for suffix := range catalog.byDomain {
		domains = append(domains, suffix, "sub."+suffix)
	}
	for _, r := range c.Rules {
		domains = append(domains, r.Domain, "foo."+r.Domain)
	}
	for mac, ip := range clients {
		for _, domain := range domains {
			d, err := idx.Resolve(mac, domain)
			if err != nil {
				t.Fatal(err)
			}
			got := strings.TrimPrefix(firstOutbound(rules, "idrug-lan", ip, domain), "idrug-")
			if got != d.Route {
				t.Errorf("client %s domain %q got %q want %+v", mac, domain, got, d)
			}
		}
	}
	before, _ := json.Marshal(rules)
	slices.Reverse(c.Services)
	slices.Reverse(c.Rules)
	reversed, err := CompileXray(c, clients)
	if err != nil {
		t.Fatal(err)
	}
	after, _ := json.Marshal(reversed)
	if string(before) != string(after) {
		t.Fatal("unstable export after changing rule order")
	}
}

func TestXrayGroupsSharedActions(t *testing.T) {
	_, clients := xrayFixture()
	c := Config{
		Default: "direct",
		Devices: map[string]string{tv: "direct", phone: "direct"},
		Services: []ServiceRule{
			{tv, "youtube", "vpn"}, {tablet, "youtube", "vpn"}, {phone, "youtube", "vpn"},
			{"*", "youtube", "block"}, {"*", "telegram", "vpn"},
		},
		Rules: []Rule{{"*", "youtube.com", "direct"}, {tv, "youtube.com", "vpn"}},
	}
	rules, err := CompileXray(c, clients)
	if err != nil {
		t.Fatal(err)
	}
	want := len(catalog.domains["youtube"]) + len(catalog.domains["telegram"])
	if len(rules) != 2 || len(rules[0].SourceIP) != 3 || len(rules[0].Domain) != want || rules[0].OutboundTag != "idrug-vpn" ||
		len(rules[1].SourceIP) != 3 || len(rules[1].Domain) != 0 || rules[1].OutboundTag != "direct" {
		t.Errorf("expected 1 domain rule and 1 fallback, got %+v", rules)
	}
}

func BenchmarkIndexResolve(b *testing.B) {
	for _, count := range []int{0, maxRules} {
		c := Config{Default: "smart", Services: []ServiceRule{{tv, "youtube", "vpn"}}}
		for i := 0; i < count; i++ {
			c.Rules = append(c.Rules, Rule{tv, fmt.Sprintf("x%d.example.org", i), "direct"})
		}
		idx, err := NewIndex(c)
		if err != nil {
			b.Fatal(err)
		}
		b.Run(fmt.Sprintf("%d-rules", count), func(b *testing.B) {
			b.ReportAllocs()
			for i := 0; i < b.N; i++ {
				d, err := idx.Resolve(tv, "cdn.video.youtube.com")
				if err != nil || d.Route != "vpn" {
					b.Fatal(d, err)
				}
			}
		})
	}
}

func BenchmarkIndexCompileXray(b *testing.B) {
	clients := make(map[string]string, 64)
	for i := 1; i <= 64; i++ {
		clients[fmt.Sprintf("02:00:00:00:00:%02X", i)] = fmt.Sprintf("192.168.1.%d", i)
	}
	c := Config{Default: "smart"}
	for i := 0; i < maxRules; i++ {
		c.Rules = append(c.Rules, Rule{"*", fmt.Sprintf("x%d.example.org", i), "vpn"})
	}
	idx, err := NewIndex(c)
	if err != nil {
		b.Fatal(err)
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out, err := idx.CompileXray(clients)
		if err != nil || len(out) != 2 || len(out[0].Domain) != maxRules || len(out[0].SourceIP) != len(clients) {
			b.Fatal("unexpected grouping", len(out), err)
		}
	}
}

func TestXrayGlobalOnly(t *testing.T) {
	_, clients := xrayFixture()
	idx, err := NewIndex(Config{
		Default: "smart",
		Rules: []Rule{
			{"*", "googleapis.com", "direct"},
			{"*", "special.youtube.com", "block"},
		},
		Services: []ServiceRule{{"*", "youtube", "vpn"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	out, err := idx.CompileXray(clients)
	if err != nil {
		t.Fatal(err)
	}
	for domain, tag := range map[string]string{
		"youtubei.googleapis.com": "direct", "special.youtube.com": "block",
		"youtube.com": "idrug-vpn", "other.com": "idrug-smart",
	} {
		for _, ip := range clients {
			if got := firstOutbound(out, "idrug-lan", ip, domain); got != tag {
				t.Errorf("domain %q IP %q got %q want %q", domain, ip, got, tag)
			}
		}
	}
}
