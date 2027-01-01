package policy

import (
	"strings"
	"testing"
)

func TestSupportedRoutes(t *testing.T) {
	outbounds := map[string]string{"smart": "idrug-smart", "vpn": "idrug-vpn", "direct": "direct", "block": "block"}
	if len(routeOrder) != len(outbounds) {
		t.Fatalf("unexpected route set: %v", routeOrder)
	}
	_, clients := xrayFixture()
	for route, want := range outbounds {
		c := Config{
			Default:  route,
			Devices:  map[string]string{tv: route},
			Rules:    []Rule{{"*", "example.com", route}},
			Services: []ServiceRule{{tablet, "steam", route}},
			Lists:    []CustomList{{Name: "Дом", Domains: []string{"list.test"}, Route: route, Devices: map[string]string{phone: route}}},
		}
		idx, err := NewIndex(c)
		if err != nil {
			t.Fatal(err)
		}
		fields, err := idx.CompileXray(clients)
		if err != nil {
			t.Fatal(err)
		}
		for _, tc := range []struct{ mac, domain string }{
			{tv, ""}, {phone, ""}, {phone, "www.example.com"}, {tablet, "steamcommunity.com"},
			{phone, "list.test"}, {tablet, "sub.list.test"},
		} {
			d, err := idx.Resolve(tc.mac, tc.domain)
			tag := firstOutbound(fields, "idrug-lan", clients[tc.mac], tc.domain)
			if err != nil || d.Route != route || tag != want {
				t.Errorf("expected %q for %+v, got %+v, %q (%v)", route, tc, d, tag, err)
			}
		}
	}
}

func TestRejectUnsupportedRoutes(t *testing.T) {
	for _, route := range []string{"vpn-de", "VPN", "unknown"} {
		for _, c := range []Config{
			{Default: route},
			{Default: "direct", Devices: map[string]string{tv: route}},
			{Default: "direct", Rules: []Rule{{"*", "site.test", route}}},
			{Default: "direct", Services: []ServiceRule{{tv, "youtube", route}}},
			{Default: "direct", Lists: []CustomList{{Name: "Дом", Domains: []string{"site.test"}, Route: route}}},
			{Default: "direct", Lists: []CustomList{{Name: "Дом", Domains: []string{"site.test"}, Devices: map[string]string{tv: route}}}},
			{Default: "smart", Smart: &Smart{Name: "Дом", Fallback: route, Services: map[string]string{}}},
			{Default: "smart", Smart: &Smart{Name: "Дом", Fallback: "direct", Services: map[string]string{"youtube": route}}},
		} {
			if idx, err := NewIndex(c); err == nil || idx != nil {
				t.Errorf("accepted %q in %+v", route, c)
			}
		}
	}
}

func TestSmartValidation(t *testing.T) {
	for _, profile := range []Smart{
		{Name: "", Fallback: "vpn", Services: map[string]string{}},
		{Name: " Home", Fallback: "vpn", Services: map[string]string{}},
		{Name: strings.Repeat("a", 41), Fallback: "vpn", Services: map[string]string{}},
		{Name: "Home", Fallback: "vpn"},
		{Name: "Home", Fallback: "smart", Services: map[string]string{}},
		{Name: "Home", Fallback: "other", Services: map[string]string{}},
		{Name: "Home", Fallback: "direct", Services: map[string]string{"other": "vpn"}},
		{Name: "Home", Fallback: "direct", Services: map[string]string{"youtube": "smart"}},
		{Name: "Home", Fallback: "direct", Services: map[string]string{"telegram": "unknown"}},
	} {
		if err := Validate(Config{Default: "smart", Smart: &profile}); err == nil {
			t.Errorf("accepted %+v", profile)
		}
	}
	c := Config{Default: "smart", Smart: &Smart{Name: "Дом", Fallback: "block", Services: map[string]string{}}}
	if d, err := Resolve(c, phone, "telegram.org"); err != nil || d != (Decision{Route: "block", Source: "smart-default"}) {
		t.Errorf("empty services %v (%v)", d, err)
	}
}

func TestPersonalSmart(t *testing.T) {
	c := Config{
		Default: "smart",
		Devices: map[string]string{phone: "block", tv: "direct"},
		Rules: []Rule{
			{"*", "youtube.com", "direct"},
			{"*", "music.youtube.com", "smart"},
			{tv, "m.youtube.com", "smart"},
			{tv, "news.example.org", "smart"},
			{phone, "music.youtube.com", "smart"},
		},
		Services: []ServiceRule{{tv, "telegram", "smart"}, {"*", "netflix", "direct"}},
		Smart:    &Smart{Name: "Дом", Fallback: "block", Services: map[string]string{"youtube": "vpn", "telegram": "block", "netflix": "block"}},
	}
	idx, err := NewIndex(c)
	if err != nil {
		t.Fatal(err)
	}
	c.Smart.Services["youtube"] = "direct"
	c.Smart.Fallback = "direct"
	_, clients := xrayFixture()
	fields, err := idx.CompileXray(clients)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		mac, domain string
		want        Decision
	}{
		{tablet, "", Decision{"block", "smart-default", "", ""}},
		{tablet, "cdn.googlevideo.com", Decision{"vpn", "smart-service", "googlevideo.com", "youtube"}},
		{tablet, "m.youtube.com", Decision{"direct", "global", "youtube.com", ""}},
		{tablet, "music.youtube.com", Decision{"vpn", "smart-service", "youtube.com", "youtube"}},
		{tablet, "netflix.com", Decision{"direct", "global-service", "netflix.com", "netflix"}},
		{tv, "img.m.youtube.com", Decision{"vpn", "smart-service", "youtube.com", "youtube"}},
		{tv, "news.example.org", Decision{"block", "smart-default", "", ""}},
		{tv, "t.me", Decision{"block", "smart-service", "t.me", "telegram"}},
		{tv, "googlevideo.com", Decision{"direct", "device", "", ""}},
		{phone, "music.youtube.com", Decision{"block", "device", "", ""}},
	} {
		d, err := idx.Resolve(tc.mac, tc.domain)
		got := strings.TrimPrefix(firstOutbound(fields, "idrug-lan", clients[tc.mac], tc.domain), "idrug-")
		if err != nil || d != tc.want || got != tc.want.Route {
			t.Errorf("%s %q got %v Xray=%s (%v) want %v", tc.mac, tc.domain, d, got, err, tc.want)
		}
	}
}

func TestSmartXrayEquivalence(t *testing.T) {
	_, clients := xrayFixture()
	for _, device := range []string{"", "smart", "direct", "block", "vpn"} {
		for _, base := range []string{"smart", "direct", "vpn", "block"} {
			for _, fallback := range []string{"vpn", "block", "direct"} {
				c := Config{
					Default: base, Devices: map[string]string{},
					Rules: []Rule{{"*", "googleapis.com", "smart"}, {"*", "direct.youtube.com", "direct"}, {"*", "sub.direct.youtube.com", "smart"}},
					Smart: &Smart{Name: "Дом", Fallback: fallback, Services: map[string]string{"youtube": "vpn", "twitch": "block"}},
				}
				if device != "" {
					c.Devices[tv] = device
				}
				idx, err := NewIndex(c)
				if err != nil {
					t.Fatal(err)
				}
				out, err := idx.CompileXray(clients)
				if err != nil {
					t.Fatal(err)
				}
				for mac, ip := range clients {
					for _, domain := range []string{"", "www.test.com", "m.youtube.com", "direct.youtube.com", "sub.direct.youtube.com", "x.sub.direct.youtube.com", "googleapis.com", "youtubei.googleapis.com", "googlevideo.com", "twitch.tv"} {
						d, err := idx.Resolve(mac, domain)
						got := strings.TrimPrefix(firstOutbound(out, "idrug-lan", ip, domain), "idrug-")
						if err != nil || got != d.Route || got == "smart" {
							t.Fatalf("device=%s base=%s fallback=%s mac=%s domain=%s got %s want %+v (%v)", device, base, fallback, mac, domain, got, d, err)
						}
					}
				}
			}
		}
	}
}
