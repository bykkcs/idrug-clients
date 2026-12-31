package policy

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestNetwork(t *testing.T) {
	for _, plan := range []*Network{
		nil, {},
		{Name: strings.Repeat("я", 40), SSID: strings.Repeat("ж", 16), Guest: strings.Repeat("a", 32), Band: "both", DNS: "cloudflare", OnFailure: "direct"},
		{Band: "2.4", DNS: "auto", OnFailure: "block"},
		{Band: "5", DNS: "quad9", Guest: "Гости"},
		{DNS: "custom", CustomDNS: "192.168.3.5"},
		{DNS: "custom", CustomDNS: "1.1.1.1"},
	} {
		c := Config{Default: "vpn", Network: plan}
		got, err := Resolve(c, tv, "www.example.org")
		if err != nil || got != (Decision{Route: "vpn", Source: "default"}) {
			t.Errorf("plan %+v changed route %v (%v)", plan, got, err)
		}
	}
	raw, err := json.Marshal(Network{DNS: "custom", CustomDNS: "9.9.9.9", OnFailure: "block"})
	if err != nil || string(raw) != `{"dns":"custom","customDNS":"9.9.9.9","onFailure":"block"}` {
		t.Errorf("unexpected sparse JSON %s (%v)", raw, err)
	}
}

func TestRejectInvalidNetwork(t *testing.T) {
	plans := []Network{
		{Name: " name"}, {Name: "имя\nсети"}, {Name: strings.Repeat("я", 41)},
		{SSID: "  "}, {Guest: "Гости "}, {SSID: "a\x00b"}, {Guest: "\xff"}, {SSID: "wifi", Guest: "wifi"},
		{SSID: strings.Repeat("ж", 17)}, {Guest: strings.Repeat("x", 33)},
		{Band: "6"}, {DNS: "private"}, {DNS: "auto", CustomDNS: "10.1.2.3"},
		{CustomDNS: "1.2.3.4"}, {OnFailure: "vpn"},
	}
	for _, ip := range []string{"", "example.org", " http://1.2.3.4", "1.2.3.4:53", "1.2.3.4/32", "::1", "::ffff:8.8.8.8",
		"0.0.0.0", "127.0.0.1", "127.20.30.40", "224.1.2.3", "239.255.255.255", "255.255.255.255"} {
		plans = append(plans, Network{DNS: "custom", CustomDNS: ip})
	}
	for i := range plans {
		if err := Validate(Config{Default: "direct", Network: &plans[i]}); err == nil {
			t.Errorf("accepted %+v", plans[i])
		}
	}
}
