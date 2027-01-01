package policy

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestBlockedAsset(t *testing.T) {
	if catalog.domains[blockedID] == nil || len(catalog.domains[blockedID]) != 0 {
		t.Fatal("external service missing or expanded into named services")
	}
	for _, data := range []string{
		`[{"id":"blocked","name":"Other","domains":[]}]`,
		`[{"id":"blocked","name":"Other","domains":[],"count":1}]`,
		`[{"id":"blocked","name":"Other","domains":["other.test"]}]`,
	} {
		if _, err := parseCatalog([]byte(data)); err == nil {
			t.Errorf("accepted inconsistent metadata %s", data)
		}
	}
	var prev string
	for rest := SmartSites(); rest != ""; {
		domain, tail, lf := strings.Cut(rest, "\n")
		if !lf || !validDomain(domain) || domain <= prev || !containsSite(blockedSites, domain) {
			t.Fatalf("invalid, unsorted, or missing external entry %q", domain)
		}
		for suffix := domain; suffix != ""; _, suffix, _ = strings.Cut(suffix, ".") {
			if id := catalog.byDomain[suffix]; id != "" {
				t.Fatalf("external entry %q covered by %s", domain, id)
			}
		}
		if _, parent, _ := strings.Cut(domain, "."); blockedSuffix(parent) != "" {
			t.Fatalf("external entry %q has a redundant parent", domain)
		}
		prev, rest = domain, tail
	}
	for domain := range catalog.byDomain {
		if blockedSuffix(domain) != "" {
			t.Fatalf("named service domain %q covered by external entry", domain)
		}
	}
	for _, domain := range []string{"", "a", "ax", "example", "z"} {
		if containsSite("aa\nabc\nexample.org\ny\n", domain) {
			t.Errorf("matched incomplete line %q", domain)
		}
	}
}

func TestNamedServices(t *testing.T) {
	for domain, id := range map[string]string{
		"chatgpt.com": "openai", "instagram.com": "instagram", "tiktok.com": "tiktok",
		"claude.ai": "claude", "play.google.com": "googleplay", "githubcopilot.com": "github-copilot",
		"notion.so": "notion", "wa.me": "whatsapp",
	} {
		if catalog.byDomain[domain] != id {
			t.Errorf("%s not assigned to %s", domain, id)
		}
	}
	c := Config{Default: "direct"}
	for id := range catalog.domains {
		if id != blockedID {
			c.Services = append(c.Services, ServiceRule{"*", id, "vpn"})
		}
	}
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	rules, err := idx.CompileXray(map[string]string{tv: "192.168.3.2"})
	if err != nil {
		t.Fatal(err)
	}
	for _, rule := range rules {
		for _, matcher := range rule.Domain {
			if matcher == blockedMatcher {
				t.Fatal("external service was not enabled")
			}
		}
	}
	for domain, id := range catalog.byDomain {
		want := Decision{"vpn", "global-service", domain, id}
		got, err := idx.ResolveNetwork(domain)
		if got != want || err != nil {
			t.Errorf("named service got %+v %v, want %+v", got, err, want)
		}
		if firstOutbound(rules, "idrug-lan", "192.168.3.2", domain) != "idrug-vpn" {
			t.Errorf("Xray missed %s %s", id, domain)
		}
	}
}

// Use a real entry with a configurable parent; names change between releases.
func blockedExample(t *testing.T) (string, string) {
	t.Helper()
	for rest := SmartSites(); rest != ""; {
		domain, tail, _ := strings.Cut(rest, "\n")
		rest = tail
		_, parent, _ := strings.Cut(domain, ".")
		if len(domain) < 180 && len(parent) > 10 && validDomain(parent) {
			return domain, parent
		}
	}
	t.Fatal("no external service subdomain")
	return "", ""
}

func TestBlockedService(t *testing.T) {
	root, parent := blockedExample(t)
	child := "cdn." + root
	c := Config{
		Default: "direct", Devices: map[string]string{phone: "block"},
		Services: []ServiceRule{{"*", blockedID, "vpn"}, {tv, blockedID, "direct"}},
	}
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		mac, domain string
		want        Decision
	}{
		{phone, root, Decision{Route: "block", Source: "device"}},
		{tv, child, Decision{"direct", "service", root, blockedID}},
		{tablet, root, Decision{"vpn", "global-service", root, blockedID}},
		{tablet, child, Decision{"vpn", "global-service", root, blockedID}},
		{tablet, parent, Decision{Route: "direct", Source: "default"}},
		{tablet, root + ".example.test", Decision{Route: "direct", Source: "default"}},
	} {
		got, err := idx.Resolve(tc.mac, tc.domain)
		if err != nil || got != tc.want {
			t.Errorf("%s %s got %+v %v, want %+v", tc.mac, tc.domain, got, err, tc.want)
		}
	}
	if allocs := testing.AllocsPerRun(100, func() { _, _ = idx.Resolve(tv, child) }); allocs != 0 {
		t.Errorf("external lookup allocated %f times per query", allocs)
	}
	c.Rules = []Rule{{"*", parent, "block"}}
	idx, err = NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := idx.ResolveNetwork(child); got != (Decision{"block", "global", parent, ""}) {
		t.Errorf("home site should outrank home service: %+v", got)
	}
	if got, _ := idx.Resolve(tv, child); got != (Decision{"direct", "service", root, blockedID}) {
		t.Errorf("personal service should outrank home site: %+v", got)
	}
}

func TestBlockedSmartPreview(t *testing.T) {
	root, _ := blockedExample(t)
	idx, err := NewIndex(Config{Default: "smart", Smart: &Smart{Name: "Дом", Fallback: "direct", Services: map[string]string{blockedID: "vpn"}}})
	if err != nil {
		t.Fatal(err)
	}
	if got, err := idx.ResolveNetwork("cdn." + root); err != nil || got != (Decision{"vpn", "smart-service", root, blockedID}) {
		t.Fatal(got, err)
	}
	_, clients := xrayFixture()
	rules, err := idx.CompileXray(clients)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := json.Marshal(rules)
	if err != nil || len(rules) != 2 || len(raw) > 1024 || len(rules[0].Domain) != 1 ||
		rules[0].Domain[0] != "ext:idrug-smart.dat:blocked" || rules[0].OutboundTag != "idrug-vpn" ||
		len(rules[0].SourceIP) != len(clients) || rules[1].OutboundTag != "direct" {
		t.Fatalf("expected a grouped external matcher and default, got %d rules / %d bytes: %v", len(rules), len(raw), err)
	}
}

func TestBlockedXrayPrecedence(t *testing.T) {
	root, parent := blockedExample(t)
	_, clients := xrayFixture()
	profile := &Smart{Name: "Дом", Fallback: "direct", Services: map[string]string{blockedID: "vpn", "youtube": "vpn"}}
	for _, c := range []Config{
		{
			Default: "smart", Smart: profile,
			Services: []ServiceRule{{tv, blockedID, "vpn"}, {"*", blockedID, "block"}},
			Rules:    []Rule{{"*", parent, "direct"}, {"*", "m.youtube.com", "direct"}, {tv, "own." + root, "block"}},
			Lists:    []CustomList{{Name: "Экран", Domains: []string{"list." + root}, Devices: map[string]string{tv: "direct"}}},
		},
		{
			Default: "direct", Smart: profile,
			Services: []ServiceRule{{"*", blockedID, "block"}, {tablet, blockedID, "direct"}},
			Rules:    []Rule{{"*", parent, "smart"}, {"*", "child." + root, "block"}, {tv, "own." + root, "direct"}},
		},
		{
			Default: "block", Smart: profile,
			Services: []ServiceRule{{"*", blockedID, "direct"}, {tv, blockedID, "block"}},
			Lists:    []CustomList{{Name: "Список", Domains: []string{parent}, Route: "block", Devices: map[string]string{tv: "smart"}}},
		},
		{
			Default: "direct", Smart: profile, Devices: map[string]string{tv: "smart", phone: "block"},
			Rules:    []Rule{{"*", "child." + root, "smart"}, {tv, parent, "direct"}},
			Services: []ServiceRule{{tablet, blockedID, "smart"}},
		},
		{
			Default: "smart", Smart: profile,
			Lists:    []CustomList{{Name: "Общие", Domains: []string{parent}, Route: "direct"}},
			Services: []ServiceRule{{tv, blockedID, "smart"}},
		},
		{
			Default: "vpn", Smart: &Smart{Name: "Дом", Fallback: "block", Services: map[string]string{}},
			Services: []ServiceRule{{"*", blockedID, "smart"}},
		},
		{Default: "direct", Services: []ServiceRule{{tv, blockedID, "smart"}, {"*", blockedID, "vpn"}}},
	} {
		idx, err := NewIndex(c)
		if err != nil {
			t.Fatal(err)
		}
		rules, err := idx.CompileXray(clients)
		if err != nil {
			t.Fatal(err)
		}
		for mac, ip := range clients {
			for _, domain := range []string{"", parent, root, "cdn." + root, "own." + root, "list." + root, "child." + root, "m.youtube.com", "youtube.com", "unknown.test"} {
				d, err := idx.Resolve(mac, domain)
				got := strings.TrimPrefix(firstOutbound(rules, "idrug-lan", ip, domain), "idrug-")
				if err != nil || got != d.Route {
					t.Errorf("%+v %s %s got %s want %+v %v", c, mac, domain, got, d, err)
				}
			}
		}
	}
}
