package policy

import (
	"fmt"
	"slices"
	"strings"
	"testing"
)

const (
	tv     = "02:00:00:00:00:01"
	phone  = "AE:B0:CC:0D:20:22"
	tablet = "00:11:22:33:44:55"
)

func TestResolve(t *testing.T) {
	cfg := Config{
		Default: "smart",
		Devices: map[string]string{tv: "direct", phone: "block"},
		Rules: []Rule{
			{"*", "example.org", "block"},
			{"*", "api.example.org", "direct"},
			{"*", "cdn.example.com", "block"},
			{tv, "example.com", "vpn"},
			{tv, "video.example.com", "direct"},
			{phone, "example.com", "vpn"},
			{tablet, "video.example.com", "block"},
			{"*", "xn--e1afmkfd.xn--p1ai", "vpn"},
		},
	}
	cases := []struct {
		device, domain string
		want           Decision
	}{
		{tablet, "", Decision{"smart", "default", "", ""}},
		{tv, "", Decision{"direct", "device", "", ""}},
		{phone, "example.com", Decision{"block", "device", "", ""}},
		{phone, "api.example.org", Decision{"block", "device", "", ""}},
		{tv, "example.com", Decision{"vpn", "rule", "example.com", ""}},
		{tv, "sub.cdn.example.com", Decision{"vpn", "rule", "example.com", ""}},
		{tv, "sub.video.example.com", Decision{"direct", "rule", "video.example.com", ""}},
		{tv, "example.org", Decision{"block", "global", "example.org", ""}},
		{tv, "a.api.example.org", Decision{"direct", "global", "api.example.org", ""}},
		{tablet, "cdn.example.com", Decision{"block", "global", "cdn.example.com", ""}},
		{tablet, "example.com", Decision{"smart", "default", "", ""}},
		{tablet, "video.example.com", Decision{"block", "rule", "video.example.com", ""}},
		{tv, "notexample.com", Decision{"direct", "device", "", ""}},
		{tv, "example.com.other.net", Decision{"direct", "device", "", ""}},
		{tablet, "xn--e1afmkfd.xn--p1ai", Decision{"vpn", "global", "xn--e1afmkfd.xn--p1ai", ""}},
	}
	for i := 0; i < 2; i++ {
		for _, tc := range cases {
			got, err := Resolve(cfg, tc.device, tc.domain)
			if err != nil || got != tc.want {
				t.Errorf("Resolve(%q, %q) = %+v, %v, want %+v", tc.device, tc.domain, got, err, tc.want)
			}
		}
		slices.Reverse(cfg.Rules)
	}
}

func TestRejectInvalidNames(t *testing.T) {
	for _, domain := range []string{
		"example", "example.com.", "Example.com", ".example.com", "a..com", "example.org ",
		"https://example.org", "example.org/path", "example.org:443", "127.0.0.1", "::1",
		"пример.рф", "*.test.dev", "bad_name.com", "a.-b.com", "a.b-.com", "a.com\n",
		strings.Repeat("x", 64) + ".org", strings.Repeat(strings.Repeat("a", 63)+".", 3) + strings.Repeat("b", 62),
	} {
		c := Config{Default: "smart"}
		if _, err := Resolve(c, tv, domain); err == nil {
			t.Errorf("Resolve accepted %q", domain)
		}
		c.Rules = []Rule{{"*", domain, "vpn"}}
		if err := Validate(c); err == nil {
			t.Errorf("Validate accepted %q", domain)
		}
	}
	for _, mac := range []string{"", "a", "01:02:03:04:05", strings.ToLower(phone), "00-11-22-33-44-55", tv + "\n", "AA:ZZ:00:00:00:00"} {
		c := Config{Default: "smart"}
		if _, err := Resolve(c, mac, ""); err == nil {
			t.Errorf("Resolve accepted %q", mac)
		}
		c.Rules = []Rule{{mac, "example.com", "vpn"}}
		if err := Validate(c); err == nil {
			t.Errorf("Validate accepted %q", mac)
		}
	}
	if _, err := Resolve(Config{Default: "direct"}, "*", ""); err == nil {
		t.Error("Resolve accepted wildcard MAC")
	}
}

func TestRejectInvalidConfig(t *testing.T) {
	for _, c := range []Config{
		{},
		{Default: "VPN"},
		{Default: "smart", Devices: map[string]string{"*": "direct"}},
		{Default: "smart", Devices: map[string]string{tv: "unknown"}},
		{Default: "smart", Rules: []Rule{{tv, "", "block"}}},
		{Default: "smart", Rules: []Rule{{"*", "a.org", "allow"}}},
		{Default: "smart", Rules: []Rule{{tv, "a.org", "direct"}, {tv, "a.org", "vpn"}}},
		{Default: "smart", Rules: []Rule{{"*", "a.org", "vpn"}, {"*", "a.org", "vpn"}}},
	} {
		if err := Validate(c); err == nil {
			t.Errorf("Validate accepted %+v", c)
		}
		if d, err := Resolve(c, phone, ""); err == nil || d != (Decision{}) {
			t.Errorf("Resolve with invalid config %+v got %+v, %v", c, d, err)
		}
	}
}

func TestLimits(t *testing.T) {
	c := Config{Default: "block", Devices: map[string]string{}}
	for i := 0; i < maxDevices; i++ {
		c.Devices[fmt.Sprintf("02:00:00:00:%02X:%02X", i/256, i%256)] = "direct"
	}
	for i := 0; i < maxRules; i++ {
		c.Rules = append(c.Rules, Rule{"*", fmt.Sprintf("%d.example.com", i), "vpn"})
	}
	if err := Validate(c); err != nil {
		t.Fatalf("at limit: %v", err)
	}
	c.Devices[phone] = "vpn"
	if err := Validate(c); err == nil {
		t.Error("too many devices accepted")
	}
	delete(c.Devices, phone)
	c.Rules = append(c.Rules, Rule{"*", "extra.example.com", "vpn"})
	if err := Validate(c); err == nil {
		t.Error("too many rules accepted")
	}
}

func TestDeviceNames(t *testing.T) {
	c := Config{Default: "direct", Aliases: map[string]string{tv: "Кухня"}}
	if err := Validate(c); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{"", " Test", "Test\nTV", "\u202ehi", strings.Repeat("Ф", 41)} {
		c.Aliases[tv] = s
		if Validate(c) == nil {
			t.Errorf("accepted alias %q", s)
		}
	}
	c.Aliases = map[string]string{"*": "Спальня"}
	if Validate(c) == nil {
		t.Fatal("accepted wildcard alias")
	}
}

func TestResolveNetwork(t *testing.T) {
	idx, err := NewIndex(Config{Default: "direct", Rules: []Rule{{tv, "example.com", "vpn"}, {"*", "cdn.example.com", "block"}}})
	if err != nil {
		t.Fatal(err)
	}
	for domain, want := range map[string]Decision{
		"example.com":     {"direct", "default", "", ""},
		"cdn.example.com": {"block", "global", "cdn.example.com", ""},
	} {
		if got, err := idx.ResolveNetwork(domain); err != nil || got != want {
			t.Errorf("%s got %+v, %v, want %+v", domain, got, err, want)
		}
	}
}
