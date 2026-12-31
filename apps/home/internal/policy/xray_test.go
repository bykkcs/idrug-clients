package policy

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
	"time"
)

func xrayFixture() (Config, map[string]string) {
	const offline = "02:00:00:00:00:FF"
	c := Config{
		Default: "smart",
		Devices: map[string]string{phone: "block", tv: "direct", offline: "block"},
		Rules: []Rule{
			{"*", "example.org", "vpn"},
			{"*", "api.example.org", "block"},
			{tv, "example.org", "direct"},
			{tv, "video.example.org", "vpn"},
			{phone, "example.org", "direct"},
			{tablet, "video.example.org", "direct"},
			{offline, "example.org", "direct"},
			{"*", "example.com", "direct"},
		},
	}
	return c, map[string]string{tv: "192.168.1.12", phone: "192.168.1.13", tablet: "192.168.1.14"}
}

// Emulate the first matching field rule for a single source and visible domain.
func firstOutbound(rules []XrayRule, inbound, ip, domain string) string {
	for _, r := range rules {
		if !slices.Contains(r.InboundTag, inbound) || !slices.Contains(r.SourceIP, ip) {
			continue
		}
		if len(r.Domain) == 0 {
			return r.OutboundTag
		}
		for _, d := range r.Domain {
			if d == blockedMatcher {
				if blockedSuffix(domain) != "" {
					return r.OutboundTag
				}
				continue
			}
			suffix := strings.TrimPrefix(d, "domain:")
			if domain == suffix || strings.HasSuffix(domain, "."+suffix) {
				return r.OutboundTag
			}
		}
	}
	return ""
}

func TestCompileXrayMatchesResolve(t *testing.T) {
	c, clients := xrayFixture()
	for _, defaultRoute := range []string{"smart", "vpn", "block", "direct"} {
		c.Default = defaultRoute
		rules, err := CompileXray(c, clients)
		if err != nil {
			t.Fatal(err)
		}
		for _, rule := range rules {
			if rule.Type != "field" || !slices.Equal(rule.InboundTag, []string{"idrug-lan"}) || len(rule.SourceIP) == 0 {
				t.Fatalf("unscoped rule: %+v", rule)
			}
			for _, d := range rule.Domain {
				if !strings.HasPrefix(d, "domain:") {
					t.Fatalf("not a dot-boundary matcher: %q", d)
				}
			}
		}
		for _, domain := range []string{"", "example.org", "api.example.org", "video.example.org", "sub.video.example.org", "notexample.org", "example.com"} {
			for mac, ip := range clients {
				decision, err := Resolve(c, mac, domain)
				if err != nil {
					t.Fatal(err)
				}
				want := map[string]string{"smart": "idrug-smart", "vpn": "idrug-vpn", "block": "block", "direct": "direct"}[decision.Route]
				if got := firstOutbound(rules, "idrug-lan", ip, domain); got != want {
					t.Errorf("%s %q: got %q, want %q", mac, domain, got, want)
				}
				if got := firstOutbound(rules, "control", ip, domain); got != "" {
					t.Errorf("matched control inbound: %q", got)
				}
			}
			if got := firstOutbound(rules, "idrug-lan", "192.168.1.254", domain); got != "" {
				t.Errorf("matched unknown lease: %q", got)
			}
		}
	}
}

func TestCompileXrayStableJSON(t *testing.T) {
	c, clients := xrayFixture()
	original := slices.Clone(c.Rules)
	encode := func() string {
		t.Helper()
		rules, err := CompileXray(c, clients)
		if err != nil {
			t.Fatal(err)
		}
		data, err := json.Marshal(rules)
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
	first := encode()
	if !slices.Equal(c.Rules, original) {
		t.Fatal("CompileXray mutated input")
	}
	slices.Reverse(c.Rules)
	if second := encode(); first != second {
		t.Fatalf("non-deterministic export: %s vs %s", first, second)
	}
	clients = map[string]string{phone: "192.168.1.13"}
	if got := encode(); got != `[{"type":"field","inboundTag":["idrug-lan"],"sourceIP":["192.168.1.13"],"outboundTag":"block"}]` {
		t.Fatalf("unexpected block JSON: %s", got)
	}
	clients = map[string]string{}
	if got := encode(); got != "[]" {
		t.Fatalf("expected [] for empty leases, got %s", got)
	}
}

func TestCompileXrayInvalid(t *testing.T) {
	c, clients := xrayFixture()
	if rules, err := CompileXray(Config{}, clients); err == nil || rules != nil {
		t.Fatal("accepted invalid policy")
	}
	for _, bad := range []map[string]string{
		{"*": "192.168.1.1"},
		{tv: "192.168.1.2", phone: "192.168.1.2"},
		{tv: "0.0.0.0/0"}, {tv: "::1"}, {tv: "::ffff:192.168.1.1"},
		{tv: "127.0.0.1"}, {tv: "224.1.2.3"}, {tv: ""},
	} {
		if rules, err := CompileXray(c, bad); err == nil || rules != nil {
			t.Errorf("accepted leases: %+v", bad)
		}
	}
}

// Optional parser check against a local Xray executable. No listeners or live
// outbounds are configured. The binary receives the test config over stdin.
func TestXrayConfig(t *testing.T) {
	binary := os.Getenv("XRAY_BIN")
	if binary == "" {
		t.Skip("set XRAY_BIN to run Xray's offline configuration check")
	}
	c, clients := xrayFixture()
	c.Lists = []CustomList{{Name: "Видео", Domains: []string{"video.test"}, Route: "vpn", Devices: map[string]string{tv: "direct"}}}
	rules, err := CompileXray(c, clients)
	if err != nil {
		t.Fatal(err)
	}
	var outbounds []map[string]string
	tags := []string{"block", "direct", "idrug-vpn", "idrug-smart"}
	for _, tag := range tags {
		outbounds = append(outbounds, map[string]string{"tag": tag, "protocol": "blackhole"})
	}
	data, err := json.Marshal(map[string]any{"outbounds": outbounds, "routing": map[string]any{"rules": rules}})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, binary, "run", "-test", "-config", "stdin:", "-format=json")
	cmd.Stdin = bytes.NewReader(data)
	output, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("xray -test failed: %v\n%s", err, output)
	}
	t.Log(string(output))
}
