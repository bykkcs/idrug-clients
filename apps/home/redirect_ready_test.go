package main

import (
	"encoding/json"
	"idrug.local/router/internal/policy"
	"net/netip"
	"strings"
	"testing"
)

func TestRedirectReadiness(t *testing.T) {
	input := "1: 0107A8C0:9807 00000000:0000 01 00:00 00:00 0000 0 0 50\n2: 0107A8C0:9807 00000000:0000 0A 00:00 00:00 0000 0 0 83\n"
	if redirectSocket(strings.NewReader(input), netip.MustParseAddr("192.168.7.1")) != "83" || redirectSocket(strings.NewReader(input), netip.MustParseAddr("192.168.7.2")) != "" {
		t.Fatal("wrong listener")
	}
	config, err := pilotHomeConfig(pilotTestPlan(t, policy.Config{Default: "direct"}), map[string]string{}, netip.MustParsePrefix("192.168.7.1/24"), []byte(pilotTestOut), true)
	if err != nil {
		t.Fatal(err)
	}
	var result struct {
		Route struct{ Rules []map[string]any }
	}
	if json.Unmarshal(config, &result) != nil || len(result.Route.Rules) < 2 {
		t.Fatal("bad routes")
	}
	for n, key := range []string{"source_ip_cidr", "ip_cidr"} {
		rule := result.Route.Rules[n]
		if rule[key] != "192.168.7.1/32" || rule["action"] != "reject" || rule["inbound"] != "idrug-lan" {
			t.Fatal("no local loop guard")
		}
	}
}
